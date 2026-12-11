import Darwin
import Foundation

public struct RepointPlan: Codable, Sendable {
    public var operationID: UUID
    public var linkPath: String
    public var currentTarget: String?
    public var newTarget: String
    public var isDirectory = false
    public var issues: [PreflightIssue] = []
    public var requiresPrivilege = false

    public var isBlocked: Bool { issues.hasBlocker }
}

public struct RetargetMovePlan: Codable, Sendable {
    public var operationID: UUID
    public var linkPath: String
    public var oldTarget: String = ""
    public var newDirectory: String
    public var finalTargetPath: String = ""
    public var tempCopyPath: String = ""
    public var isDirectory = false
    public var fileCount = 0
    public var totalBytes: Int64 = 0
    /// 실제 디스크 사용량 (sparse 파일이 있으면 totalBytes보다 작음)
    public var allocatedBytes: Int64 = 0
    public var requiredBytes: Int64 = 0
    public var availableBytes: Int64 = 0
    public var issues: [PreflightIssue] = []
    public var requiresPrivilege = false

    public var isBlocked: Bool { issues.hasBlocker }
}

public struct RetargetResult: Sendable {
    public var linkPath: String
    public var newTarget: String
    public var targetVolume: VolumeInfo?
    public var leftoverPath: String?
}

/// 대상 변경: (A) 링크만 다른 경로로 바꾸기, (B) 데이터를 새 위치로 옮기고 링크 바꾸기.
public enum RetargetOperation {
    // MARK: A. 링크만 바꾸기

    public static func planRepoint(linkPath rawLink: String, newTarget rawTarget: String,
                                   expectedCurrent: String? = nil, operationID: UUID = UUID(),
                                   cancel: CancellationToken? = nil) throws -> RepointPlan {
        let link = Paths.canonical(rawLink)
        let newTarget = Paths.canonical(rawTarget)
        var plan = RepointPlan(operationID: operationID, linkPath: link, newTarget: newTarget)

        guard Paths.isSymlink(link) else {
            plan.issues.append(.block("notLink", "이 자리는 심볼릭 링크가 아닙니다: \(link)"))
            return plan
        }
        let current = SymlinkOps.resolvedDestination(of: link)
        plan.currentTarget = current
        if let expectedCurrent, let current, !Paths.isSame(expectedCurrent, current) {
            plan.issues.append(.block("pointsElsewhere", "링크가 기록과 다른 곳을 가리킵니다. 목록을 새로고침하세요.\n실제: \(current)"))
        }
        if let current, Paths.isSame(current, newTarget) {
            plan.issues.append(.block("same", "이미 그 위치를 가리키고 있습니다."))
        }
        if Paths.isSame(link, newTarget) {
            plan.issues.append(.block("self", "링크가 자기 자신을 가리킬 수는 없습니다."))
        }
        guard let newStat = Paths.statInfo(newTarget) else {
            plan.issues.append(.block("newMissing", "새 위치에 항목이 없습니다: \(newTarget)"))
            return plan
        }
        plan.isDirectory = Paths.isDirectory(newStat)

        if let current, let currentStat = Paths.statInfo(current) {
            if Paths.isDirectory(currentStat) != plan.isDirectory {
                plan.issues.append(.warn("typeMismatch", "기존 대상과 종류(폴더/파일)가 다릅니다."))
            } else if let a = try? TreeScanner.scan(current, cancel: cancel),
                      let b = try? TreeScanner.scan(newTarget, cancel: cancel),
                      let difference = a.difference(to: b, copyCheck: true) {
                plan.issues.append(.warn("contentDiffers", "기존 위치와 내용이 다릅니다 (\(difference)). 파일 \(a.fileCount)개 → \(b.fileCount)개"))
            }
        }
        plan.requiresPrivilege = Transfer.needsPrivilege(nil, writableDirectories: [Paths.parent(link)])
        if plan.requiresPrivilege { plan.issues.appendUnique(Transfer.privilegeNotice) }
        return plan
    }

    public static func executeRepoint(_ plan: RepointPlan) throws -> RetargetResult {
        guard !plan.isBlocked else { throw LKError.blocked(plan.issues) }
        guard Paths.isSymlink(plan.linkPath), SymlinkOps.resolvedDestination(of: plan.linkPath) == plan.currentTarget else {
            throw LKError.invalidState("링크 상태가 바뀌었습니다. 다시 시도하세요: \(plan.linkPath)")
        }
        try SymlinkOps.replaceAtomically(at: plan.linkPath, newTarget: plan.newTarget, operationID: plan.operationID)
        try Transfer.verifyLink(plan.linkPath, target: plan.newTarget, isDirectory: plan.isDirectory)
        return RetargetResult(linkPath: plan.linkPath, newTarget: plan.newTarget,
                              targetVolume: VolumeInfo.of(path: plan.newTarget), leftoverPath: nil)
    }

    // MARK: B. 데이터를 옮기고 링크 바꾸기

    public static func planMove(linkPath rawLink: String, newDirectory rawDirectory: String,
                                expectedCurrent: String? = nil, policy: PathPolicy = .standard(),
                                operationID: UUID = UUID(), cancel: CancellationToken? = nil,
                                onScan: ((Int) -> Void)? = nil) throws -> RetargetMovePlan {
        let link = Paths.canonical(rawLink)
        let directory = Paths.canonicalDirectory(rawDirectory)
        var plan = RetargetMovePlan(operationID: operationID, linkPath: link, newDirectory: directory)

        guard Paths.isSymlink(link), let old = SymlinkOps.resolvedDestination(of: link) else {
            plan.issues.append(.block("notLink", "이 자리는 심볼릭 링크가 아닙니다: \(link)"))
            return plan
        }
        plan.oldTarget = old
        let name = Paths.name(old)
        plan.finalTargetPath = Paths.join(directory, name)
        plan.tempCopyPath = Paths.join(directory, ".\(name).lk-partial-\(Paths.shortID(operationID))")

        if let expectedCurrent, !Paths.isSame(expectedCurrent, old) {
            plan.issues.append(.block("pointsElsewhere", "링크가 기록과 다른 곳을 가리킵니다. 목록을 새로고침하세요.\n실제: \(old)"))
            return plan
        }
        guard let oldStat = Paths.lstatInfo(old) else {
            plan.issues.append(.block("oldUnavailable", "현재 대상에 접근할 수 없습니다(디스크 연결 확인): \(old)\n데이터를 이미 새 위치에 옮겨 두었다면 '링크만 바꾸기'를 쓰세요."))
            return plan
        }
        if Paths.isSymlink(oldStat) {
            plan.issues.append(.block("chain", "현재 대상이 또 다른 링크입니다: \(old)"))
            return plan
        }
        plan.isDirectory = Paths.isDirectory(oldStat)
        guard let directoryStat = Paths.statInfo(directory), Paths.isDirectory(directoryStat) else {
            plan.issues.append(.block("destMissing", "새 폴더가 없습니다: \(directory)"))
            return plan
        }
        plan.issues.appendUnique(contentsOf: policy.sourceIssues(old).blockers)
        plan.issues.appendUnique(contentsOf: policy.destinationIssues(directory, purpose: "옮길"))
        if Paths.isSameOrAncestor(old, of: directory) {
            plan.issues.append(.block("destInsideSource", "새 폴더가 현재 대상 안에 있습니다."))
        }
        if Paths.existsNoFollow(plan.finalTargetPath) {
            plan.issues.append(.block("nameTaken", "새 폴더에 같은 이름의 항목이 이미 있습니다: \(plan.finalTargetPath)"))
        }
        if oldStat.st_dev == directoryStat.st_dev {
            plan.issues.append(.warn("sameVolume", "같은 디스크 안에서 옮기는 것입니다."))
        }
        if let volume = VolumeInfo.of(path: directory), !volume.preservesMacMetadata {
            plan.issues.append(.warn("filesystem", "새 디스크 형식(\(volume.fileSystemType))은 권한·심볼릭 링크·확장 속성을 완전히 보존하지 못할 수 있습니다."))
        }
        if plan.issues.hasBlocker { return plan }

        let manifest = try TreeScanner.scan(old, cancel: cancel, onProgress: onScan)
        plan.fileCount = manifest.fileCount
        plan.totalBytes = manifest.totalBytes
        plan.allocatedBytes = manifest.allocatedBytes
        plan.issues.appendUnique(contentsOf: Transfer.manifestIssues(manifest))
        plan.requiredBytes = Transfer.requiredSpace(manifest)
        plan.availableBytes = VolumeInfo.availableBytes(at: directory)
        if let issue = Transfer.spaceIssue(required: plan.requiredBytes, available: plan.availableBytes, where: "새 디스크") {
            plan.issues.append(issue)
        }
        plan.requiresPrivilege = Transfer.needsPrivilege(manifest, writableDirectories: [Paths.parent(link), directory, Paths.parent(old)])
        if plan.requiresPrivilege { plan.issues.appendUnique(Transfer.privilegeNotice) }
        return plan
    }

    public static func executeMove(_ plan: RetargetMovePlan, options: TransferOptions = .init(),
                                   progress: ProgressHandler? = nil, cancel: CancellationToken? = nil) throws -> RetargetResult {
        guard !plan.isBlocked else { throw LKError.blocked(plan.issues) }
        let reporter = ProgressReporter(progress)
        let faults = options.faults
        guard Paths.isSymlink(plan.linkPath), SymlinkOps.resolvedDestination(of: plan.linkPath) == plan.oldTarget else {
            throw LKError.invalidState("링크 상태가 바뀌었습니다. 다시 시도하세요: \(plan.linkPath)")
        }
        for path in [plan.finalTargetPath, plan.tempCopyPath] where Paths.existsNoFollow(path) {
            throw LKError.invalidState("작업에 쓸 자리에 이미 항목이 있습니다: \(path)")
        }

        let manifest = try Transfer.scanForCopy(plan.oldTarget, reporter: reporter, cancel: cancel)
        let originalLinkValue = SymlinkOps.rawDestination(of: plan.linkPath) ?? plan.oldTarget
        var tempCreated = false
        var finalCreated = false
        var repointed = false

        do {
            try Transfer.copyAndVerify(manifest, to: plan.tempCopyPath, options: options,
                                       reporter: reporter, cancel: cancel, created: &tempCreated)
            reporter.begin(.finalizing)
            try Paths.renameExclusive(plan.tempCopyPath, plan.finalTargetPath)
            tempCreated = false
            finalCreated = true
            try Transfer.ensureUnchanged(manifest, cancel: cancel)
            try cancel.check()
            try faults.hit(.beforeRepoint)
            try SymlinkOps.replaceAtomically(at: plan.linkPath, newTarget: plan.finalTargetPath, operationID: plan.operationID)
            repointed = true
            try faults.hit(.afterSymlink)
            try Transfer.verifyLink(plan.linkPath, target: plan.finalTargetPath, isDirectory: plan.isDirectory)
        } catch {
            if isSimulatedCrash(error) { throw error }
            reporter.begin(.rollingBack)
            var problems: [String] = []
            if repointed {
                do {
                    try SymlinkOps.replaceAtomically(at: plan.linkPath, newTarget: originalLinkValue, operationID: UUID())
                    repointed = false
                } catch {
                    problems.append("링크를 원래 대상(\(plan.oldTarget))으로 되돌리지 못했습니다: \(plan.linkPath)")
                }
            }
            if !repointed {
                if finalCreated, let problem = Transfer.removeQuietly(plan.finalTargetPath, label: "새 복사본") {
                    problems.append(problem)
                }
                if tempCreated, let problem = Transfer.removeQuietly(plan.tempCopyPath, label: "임시 복사본") {
                    problems.append(problem)
                }
            }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }

        var leftover: String?
        if options.deleteOld {
            do {
                try faults.hit(.deleteOld)
                try TreeRemover.remove(plan.oldTarget, reporter: reporter, itemsTotal: manifest.itemCount)
            } catch {
                leftover = plan.oldTarget
            }
        }
        reporter.begin(.done)
        return RetargetResult(linkPath: plan.linkPath, newTarget: plan.finalTargetPath,
                              targetVolume: VolumeInfo.of(path: plan.finalTargetPath), leftoverPath: leftover)
    }
}
