import Darwin
import Foundation

/// 외부 프로그램 때문에 망가진 링크의 상황.
public enum RepairSituation: String, Codable, Sendable {
    /// 링크 자리에 실제 파일·폴더가 생김 (업데이트가 덮어씀, 디스크가 빠졌을 때 새로 만들어짐)
    case replacedByItem
    /// 링크가 없어짐
    case linkMissing
    /// 링크가 기록과 다른 곳을 가리킴
    case pointsElsewhere
}

public enum RepairMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 링크 자리에 생긴 항목을 새 버전으로 보고 외장으로 옮김 (옛 외장 버전은 백업)
    case replaceWithLocal
    /// 링크 자리에 새로 생겼거나 더 최신인 파일만 외장으로 복사
    case merge
    /// 링크 자리에 생긴 항목을 버리고 외장 쪽을 그대로 씀
    case keepTarget
    /// 없어진 링크를 다시 만듦
    case recreateLink
    /// 기록된 위치를 가리키도록 링크를 되돌림
    case restoreLink

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .replaceWithLocal: "새 버전으로 교체"
        case .merge: "합치기"
        case .keepTarget: "외장 쪽 유지"
        case .recreateLink: "링크 다시 만들기"
        case .restoreLink: "기록대로 되돌리기"
        }
    }

    public var explanation: String {
        switch self {
        case .replaceWithLocal:
            "링크 자리에 생긴 항목을 최신 버전으로 보고 외장 디스크로 옮긴 뒤 다시 링크합니다. 외장의 옛 버전은 백업으로 남깁니다. 업데이트가 링크를 덮어썼을 때 쓰세요."
        case .merge:
            "링크 자리에 새로 생겼거나 더 최신인 파일만 외장으로 복사하고 다시 링크합니다. 외장에만 있던 파일은 그대로 두고, 덮어쓴 파일은 백업합니다. 디스크가 빠진 동안 파일이 생겼을 때 쓰세요."
        case .keepTarget:
            "링크 자리에 생긴 항목을 치우고 외장 쪽을 그대로 다시 링크합니다. 치운 항목은 백업으로 남깁니다."
        case .recreateLink:
            "없어진 링크를 기록된 실제 위치로 다시 만듭니다."
        case .restoreLink:
            "링크가 다시 기록된 실제 위치를 가리키게 바꿉니다."
        }
    }
}

public struct RepairPlan: Codable, Sendable {
    public var operationID: UUID
    public var linkPath: String
    public var targetPath: String
    public var situation: RepairSituation = .replacedByItem
    /// pointsElsewhere일 때 지금 링크가 가리키는 곳
    public var currentDestination: String?
    public var localIsDirectory = false
    public var targetExists = false
    public var targetVolumeAvailable = false
    public var comparison: TreeComparison?
    public var availableModes: [RepairMode] = []
    public var recommendedMode: RepairMode?
    public var issues: [PreflightIssue] = []
    public var requiresPrivilege = false
    public var tempPath: String
    public var localBackupPath: String
    public var previousTargetPath: String
    public var mergeBackupPath: String
    public var availableBytes: Int64 = 0

    public var isBlocked: Bool { issues.hasBlocker || availableModes.isEmpty }
}

public struct RepairOptions: Sendable {
    /// 덮어쓰거나 치운 쪽(옛 외장 버전, 링크 자리에 생겼던 항목, 합치며 덮어쓴 파일)을 지우지 않고 남겨둠
    public var keepBackups: Bool
    public var hashVerify: Bool
    var faults: FaultInjector?

    public init(keepBackups: Bool = true, hashVerify: Bool = false) {
        self.keepBackups = keepBackups
        self.hashVerify = hashVerify
    }
}

public struct RepairResult: Sendable {
    public var linkPath: String
    public var targetPath: String
    public var mode: RepairMode
    /// 남겨둔 백업 (이름에 .lk- 표시가 있어 나중에 정리할 수 있음)
    public var backupPaths: [String] = []
    /// 지우려 했지만 지우지 못한 항목
    public var leftovers: [String] = []
    public var copiedFiles = 0
}

/// 외부 프로그램 때문에 망가진 링크를 고친다. 모든 방법은 실패하면 원래 상태로 되돌린다.
public enum RepairOperation {
    public static func plan(linkPath rawLink: String, targetPath rawTarget: String,
                            policy: PathPolicy = .standard(), operationID: UUID = UUID(),
                            cancel: CancellationToken? = nil, onScan: ((Int) -> Void)? = nil) throws -> RepairPlan {
        let link = Paths.canonical(rawLink)
        let target = URL(fileURLWithPath: rawTarget).standardized.path
        let short = Paths.shortID(operationID)
        let targetName = Paths.name(target)
        var plan = RepairPlan(
            operationID: operationID, linkPath: link, targetPath: target,
            tempPath: Paths.join(Paths.parent(target), ".\(targetName).lk-partial-\(short)"),
            localBackupPath: Paths.join(Paths.parent(link), ".\(Paths.name(link)).lk-replaced-\(short)"),
            previousTargetPath: Paths.join(Paths.parent(target), ".\(targetName).lk-prev-\(short)"),
            mergeBackupPath: Paths.join(Paths.parent(target), ".\(targetName).lk-merge-\(short)")
        )
        plan.targetVolumeAvailable = Paths.statInfo(Paths.parent(target)).map(Paths.isDirectory) ?? false
        let targetStat = Paths.lstatInfo(target)
        if let targetStat, Paths.isSymlink(targetStat) {
            plan.issues.append(.block("chain", "기록된 실제 위치가 또 다른 링크입니다: \(target)"))
            return plan
        }
        plan.targetExists = targetStat != nil

        guard let linkStat = Paths.lstatInfo(link) else {
            plan.situation = .linkMissing
            if plan.targetExists {
                plan.availableModes = [.recreateLink]
                plan.recommendedMode = .recreateLink
            } else {
                plan.issues.append(.block("nothing", "링크도 실제 위치도 없습니다. 외장 디스크가 연결되어 있는지 확인하세요."))
            }
            plan.requiresPrivilege = Transfer.needsPrivilege(nil, writableDirectories: [Paths.parent(link)])
            return plan
        }

        if Paths.isSymlink(linkStat) {
            let destination = SymlinkOps.resolvedDestination(of: link)
            plan.currentDestination = destination
            if let destination, Paths.isSame(destination, target) {
                plan.issues.append(.block("notBroken", plan.targetExists
                    ? "링크는 정상입니다."
                    : "링크는 기록대로입니다. 실제 위치가 없으니 외장 디스크 연결을 확인하세요."))
                return plan
            }
            plan.situation = .pointsElsewhere
            if plan.targetExists {
                plan.availableModes = [.restoreLink]
                plan.recommendedMode = .restoreLink
            } else {
                plan.issues.append(.block("targetMissing", "기록된 실제 위치가 없어 되돌릴 수 없습니다: \(target)"))
            }
            plan.requiresPrivilege = Transfer.needsPrivilege(nil, writableDirectories: [Paths.parent(link)])
            return plan
        }

        // 링크 자리에 실제 항목이 있음
        plan.situation = .replacedByItem
        plan.localIsDirectory = Paths.isDirectory(linkStat)
        plan.issues.appendUnique(contentsOf: policy.sourceIssues(link).blockers)
        guard plan.targetVolumeAvailable else {
            plan.issues.append(.block("volume", "실제 위치가 있던 디스크가 연결되어 있지 않습니다: \(Paths.parent(target))"))
            return plan
        }
        let local = try TreeScanner.scan(link, cancel: cancel, onProgress: onScan)
        plan.issues.appendUnique(contentsOf: Transfer.manifestIssues(local))
        var targetManifest: Manifest?
        if plan.targetExists {
            let scanned = try TreeScanner.scan(target, cancel: cancel, onProgress: onScan)
            targetManifest = scanned
            plan.comparison = TreeComparison.compare(local: local, target: scanned)
        }
        let targetIsDirectory = targetStat.map(Paths.isDirectory) ?? false

        var modes: [RepairMode] = [.replaceWithLocal]
        if plan.targetExists && plan.localIsDirectory && targetIsDirectory { modes.append(.merge) }
        if plan.targetExists { modes.append(.keepTarget) }
        plan.availableModes = modes
        plan.recommendedMode = recommend(plan.comparison, modes: modes)

        plan.availableBytes = VolumeInfo.availableBytes(at: Paths.parent(target))
        if plan.availableBytes < Transfer.requiredSpace(local) {
            plan.issues.append(.warn("space", "외장 디스크 공간이 부족해서 '새 버전으로 교체'는 실패할 수 있습니다 (필요: 약 \(Paths.formatBytes(Transfer.requiredSpace(local))), 남은 공간: \(Paths.formatBytes(plan.availableBytes)))."))
        }
        let targetLocked = !(targetManifest?.nonWritableDirectories.isEmpty ?? true) || !(targetManifest?.unreadablePaths.isEmpty ?? true)
        plan.requiresPrivilege = !Paths.isRoot && (targetLocked
            || Transfer.needsPrivilege(local, writableDirectories: [Paths.parent(link), Paths.parent(target)]))
        if plan.requiresPrivilege { plan.issues.appendUnique(Transfer.privilegeNotice) }
        return plan
    }

    /// 비교 결과로 고를 방법을 추천한다.
    static func recommend(_ comparison: TreeComparison?, modes: [RepairMode]) -> RepairMode {
        guard let comparison else { return .replaceWithLocal }
        if comparison.localAddsNothing { return .keepTarget }
        if comparison.targetBytes == 0 || Double(comparison.localBytes) >= Double(comparison.targetBytes) * 0.5 {
            return .replaceWithLocal
        }
        return modes.contains(.merge) ? .merge : .replaceWithLocal
    }

    public static func execute(_ plan: RepairPlan, mode: RepairMode, options: RepairOptions = .init(),
                               progress: ProgressHandler? = nil, cancel: CancellationToken? = nil) throws -> RepairResult {
        guard !plan.issues.hasBlocker else { throw LKError.blocked(plan.issues) }
        guard plan.availableModes.contains(mode) else {
            throw LKError.invalidState("이 상황에서는 '\(mode.title)'을(를) 쓸 수 없습니다.")
        }
        let reporter = ProgressReporter(progress)
        let link = plan.linkPath, target = plan.targetPath
        var result = RepairResult(linkPath: link, targetPath: target, mode: mode)

        switch mode {
        case .recreateLink:
            guard !Paths.existsNoFollow(link) else {
                throw LKError.invalidState("링크 자리에 이미 항목이 있습니다: \(link)")
            }
            try SymlinkOps.create(at: link, pointingTo: target)
            try Transfer.verifyLink(link, target: target, isDirectory: Paths.statInfo(target).map(Paths.isDirectory) ?? false)
            return result

        case .restoreLink:
            guard Paths.isSymlink(link), SymlinkOps.resolvedDestination(of: link) == plan.currentDestination else {
                throw LKError.invalidState("링크 상태가 바뀌었습니다. 다시 확인하세요: \(link)")
            }
            try SymlinkOps.replaceAtomically(at: link, newTarget: target, operationID: plan.operationID)
            try Transfer.verifyLink(link, target: target, isDirectory: Paths.statInfo(target).map(Paths.isDirectory) ?? false)
            return result

        case .replaceWithLocal, .merge, .keepTarget:
            guard let st = Paths.lstatInfo(link), !Paths.isSymlink(st) else {
                throw LKError.invalidState("링크 자리 상태가 바뀌었습니다. 다시 확인하세요: \(link)")
            }
            guard Paths.existsNoFollow(target) == plan.targetExists else {
                throw LKError.invalidState("실제 위치 상태가 바뀌었습니다. 다시 확인하세요: \(target)")
            }
            for path in [plan.tempPath, plan.localBackupPath, plan.previousTargetPath, plan.mergeBackupPath]
            where Paths.existsNoFollow(path) {
                throw LKError.invalidState("작업에 쓸 자리에 이미 항목이 있습니다: \(path)")
            }
        }

        switch mode {
        case .replaceWithLocal:
            try replaceWithLocal(plan, options: options, reporter: reporter, cancel: cancel, result: &result)
        case .merge:
            try merge(plan, options: options, reporter: reporter, cancel: cancel, result: &result)
        case .keepTarget:
            try relinkAfterSettingAside(plan, options: options, result: &result) { }
        case .recreateLink, .restoreLink:
            break
        }
        reporter.begin(.done)
        return result
    }

    // MARK: - 새 버전으로 교체

    private static func replaceWithLocal(_ plan: RepairPlan, options: RepairOptions, reporter: ProgressReporter,
                                         cancel: CancellationToken?, result: inout RepairResult) throws {
        let link = plan.linkPath, target = plan.targetPath
        let faults = options.faults
        let manifest = try Transfer.scanForCopy(link, reporter: reporter, cancel: cancel)
        var tempCreated = false, previousMoved = false, placed = false, localAside = false, linkCreated = false

        do {
            try Transfer.copyAndVerify(manifest, to: plan.tempPath,
                                       options: TransferOptions(hashVerify: options.hashVerify).with(faults: faults),
                                       reporter: reporter, cancel: cancel, created: &tempCreated)
            reporter.begin(.finalizing)
            try Transfer.ensureUnchanged(manifest, cancel: cancel)
            try cancel.check()
            try faults.hit(.beforeAside)
            if Paths.existsNoFollow(target) {
                try Paths.renameExclusive(target, plan.previousTargetPath)
                previousMoved = true
            }
            try Paths.renameExclusive(plan.tempPath, target)
            tempCreated = false
            placed = true
            try Paths.renameExclusive(link, plan.localBackupPath)
            localAside = true
            try faults.hit(.beforeSymlink)
            try SymlinkOps.create(at: link, pointingTo: target)
            linkCreated = true
            try faults.hit(.afterSymlink)
            try Transfer.verifyLink(link, target: target, isDirectory: plan.localIsDirectory)
        } catch {
            if isSimulatedCrash(error) { throw error }
            reporter.begin(.rollingBack)
            var problems: [String] = []
            if linkCreated && unlink(link) != 0 { problems.append("만든 링크를 지우지 못했습니다: \(link)") }
            if localAside && !Paths.existsNoFollow(link) && rename(plan.localBackupPath, link) != 0 {
                problems.append("링크 자리에 있던 항목이 임시 이름으로 남아 있습니다: \(plan.localBackupPath)")
            }
            if placed {
                if rename(target, plan.tempPath) == 0 { tempCreated = true } else {
                    problems.append("새로 놓은 복사본을 치우지 못했습니다: \(target)")
                }
            }
            if previousMoved && !Paths.existsNoFollow(target) && rename(plan.previousTargetPath, target) != 0 {
                problems.append("외장의 옛 버전이 임시 이름으로 남아 있습니다: \(plan.previousTargetPath)")
            }
            if tempCreated, let problem = Transfer.removeQuietly(plan.tempPath, label: "임시 복사본") {
                problems.append(problem)
            }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }

        result.copiedFiles = manifest.fileCount
        finishBackups([plan.localBackupPath] + (previousMoved ? [plan.previousTargetPath] : []),
                      keep: options.keepBackups, reporter: reporter, faults: faults, result: &result)
    }

    // MARK: - 외장 쪽 유지 (그리고 합치기의 마지막 단계)

    /// 링크 자리의 항목을 옆으로 치우고 링크를 만든다. beforeAside 안에서 실패하면 함께 되돌린다.
    private static func relinkAfterSettingAside(_ plan: RepairPlan, options: RepairOptions,
                                                result: inout RepairResult, undo: () -> Void) throws {
        let link = plan.linkPath, target = plan.targetPath
        let faults = options.faults
        var localAside = false, linkCreated = false
        do {
            try faults.hit(.beforeAside)
            try Paths.renameExclusive(link, plan.localBackupPath)
            localAside = true
            try faults.hit(.beforeSymlink)
            try SymlinkOps.create(at: link, pointingTo: target)
            linkCreated = true
            try faults.hit(.afterSymlink)
            try Transfer.verifyLink(link, target: target, isDirectory: Paths.statInfo(target).map(Paths.isDirectory) ?? false)
        } catch {
            if isSimulatedCrash(error) { throw error }
            var problems: [String] = []
            if linkCreated && unlink(link) != 0 { problems.append("만든 링크를 지우지 못했습니다: \(link)") }
            if localAside && !Paths.existsNoFollow(link) && rename(plan.localBackupPath, link) != 0 {
                problems.append("링크 자리에 있던 항목이 임시 이름으로 남아 있습니다: \(plan.localBackupPath)")
            }
            undo()
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }
        if result.mode == .keepTarget {
            finishBackups([plan.localBackupPath], keep: options.keepBackups, reporter: nil, faults: faults, result: &result)
        }
    }

    // MARK: - 합치기

    private enum MergeAction {
        case createdDirectory(String)
        case createdFile(String)
        case replacedFile(String)
    }

    private static func merge(_ plan: RepairPlan, options: RepairOptions, reporter: ProgressReporter,
                              cancel: CancellationToken?, result: inout RepairResult) throws {
        let link = plan.linkPath, target = plan.targetPath
        let faults = options.faults
        let short = Paths.shortID(plan.operationID)
        let local = try Transfer.scanForCopy(link, reporter: reporter, cancel: cancel)
        let targetManifest = try TreeScanner.scan(target, cancel: cancel)
        if let problem = targetManifest.errors.first ?? targetManifest.unreadablePaths.first {
            throw LKError.invalidState("외장 쪽을 읽을 수 없습니다: \(problem)")
        }
        var existing: [String: ManifestEntry] = [:]
        for entry in targetManifest.entries { existing[entry.relPath] = entry }

        // 무엇을 복사할지 정한다
        var directories: [String] = []
        var copies: [(entry: ManifestEntry, replace: Bool)] = []
        for entry in local.entries where !entry.relPath.isEmpty {
            let other = existing[entry.relPath]
            if let other, other.type != entry.type {
                throw LKError.unsupported("폴더와 파일 종류가 다른 항목이 있어 합칠 수 없습니다: \(entry.relPath)\n'새 버전으로 교체'나 '외장 쪽 유지'를 쓰세요.")
            }
            switch entry.type {
            case .directory:
                if other == nil { directories.append(entry.relPath) }
            case .file:
                if let other {
                    let differs = other.size != entry.size || other.mtimeSec != entry.mtimeSec
                    if differs && entry.mtimeSec >= other.mtimeSec { copies.append((entry, true)) }
                } else {
                    copies.append((entry, false))
                }
            case .symlink:
                if let other {
                    if other.linkDestination != entry.linkDestination { copies.append((entry, true)) }
                } else {
                    copies.append((entry, false))
                }
            case .other:
                throw LKError.unsupported("복사할 수 없는 특수 파일입니다: \(entry.relPath)")
            }
        }

        let bytesTotal = copies.reduce(Int64(0)) { $0 + $1.entry.size }
        reporter.begin(.copying, bytesTotal: bytesTotal, itemsTotal: copies.count)
        var actions: [MergeAction] = []
        var pendingTemp: String?
        var bytesDone: Int64 = 0

        func undoMerge() -> [String] {
            var problems: [String] = []
            if let pendingTemp { unlink(pendingTemp) }
            for action in actions.reversed() {
                switch action {
                case .createdFile(let rel):
                    if unlink(target + "/" + rel) != 0 { problems.append("복사한 파일을 지우지 못했습니다: \(rel)") }
                case .replacedFile(let rel):
                    unlink(target + "/" + rel)
                    if rename(plan.mergeBackupPath + "/" + rel, target + "/" + rel) != 0 {
                        problems.append("덮어쓴 파일을 되돌리지 못했습니다(백업: \(plan.mergeBackupPath)/\(rel))")
                    }
                case .createdDirectory(let rel):
                    rmdir(target + "/" + rel)
                }
            }
            if problems.isEmpty, Paths.existsNoFollow(plan.mergeBackupPath) {
                if let problem = Transfer.removeQuietly(plan.mergeBackupPath, label: "합치기 백업") { problems.append(problem) }
            }
            return problems
        }

        do {
            for rel in directories {
                if mkdir(target + "/" + rel, 0o755) != 0 { throw posixError("폴더 만들기", target + "/" + rel) }
                actions.append(.createdDirectory(rel))
            }
            for (index, item) in copies.enumerated() {
                try cancel.check()
                try faults.hit(.copyFile(index))
                let rel = item.entry.relPath
                let source = link + "/" + rel
                let destination = target + "/" + rel
                let temp = Paths.join(Paths.parent(destination), ".\(Paths.name(destination)).lk-tmp-\(short)")
                reporter.update(currentPath: rel)
                pendingTemp = temp
                if item.entry.type == .file {
                    try TreeCopier.copyFile(source, temp, base: bytesDone, reporter: reporter, cancel: cancel)
                } else if copyfile(source, temp, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL)) != 0 {
                    throw posixError("링크 복사", source)
                }
                if item.replace {
                    let backup = plan.mergeBackupPath + "/" + rel
                    try FileManager.default.createDirectory(atPath: Paths.parent(backup), withIntermediateDirectories: true)
                    try Paths.renameExclusive(destination, backup)
                    actions.append(.replacedFile(rel))
                }
                if rename(temp, destination) != 0 { throw posixError("파일 놓기", destination) }
                pendingTemp = nil
                if !item.replace { actions.append(.createdFile(rel)) }
                bytesDone += item.entry.size
                reporter.update(bytesDone: bytesDone, itemsDone: index + 1)
            }
            reporter.begin(.verifying, itemsTotal: copies.count)
            for item in copies where item.entry.type == .file {
                let copied = Paths.lstatInfo(target + "/" + item.entry.relPath)
                guard let copied, Int64(copied.st_size) == item.entry.size else {
                    throw LKError.verificationFailed("합친 파일 크기가 다름: \(item.entry.relPath)")
                }
            }
            try faults.hit(.afterCopy)
            try Transfer.ensureUnchanged(local, cancel: cancel)
        } catch {
            if isSimulatedCrash(error) { throw error }
            reporter.begin(.rollingBack)
            throw LKError.rolledBack(reason: describe(error), problems: undoMerge())
        }

        reporter.begin(.finalizing)
        var undoProblems: [String] = []
        do {
            try relinkAfterSettingAside(plan, options: options, result: &result) { undoProblems = undoMerge() }
        } catch LKError.rolledBack(let reason, let problems) {
            throw LKError.rolledBack(reason: reason, problems: problems + undoProblems)
        }

        result.copiedFiles = copies.count
        var backups = [plan.localBackupPath]
        if Paths.existsNoFollow(plan.mergeBackupPath) { backups.append(plan.mergeBackupPath) }
        finishBackups(backups, keep: options.keepBackups, reporter: reporter, faults: faults, result: &result)
    }

    // MARK: - 공통

    private static func finishBackups(_ paths: [String], keep: Bool, reporter: ProgressReporter?,
                                      faults: FaultInjector?, result: inout RepairResult) {
        if keep {
            result.backupPaths = paths
            return
        }
        for path in paths {
            do {
                try faults.hit(.deleteOld)
                try TreeRemover.remove(path, reporter: reporter)
            } catch {
                result.leftovers.append(path)
            }
        }
    }
}

extension TransferOptions {
    func with(faults: FaultInjector?) -> TransferOptions {
        var copy = self
        copy.faults = faults
        return copy
    }
}
