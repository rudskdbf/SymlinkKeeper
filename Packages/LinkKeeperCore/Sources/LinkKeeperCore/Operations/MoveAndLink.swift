import Darwin
import Foundation

public struct MovePlan: Codable, Sendable {
    public var operationID: UUID
    public var sourcePath: String
    public var destinationDirectory: String
    /// 옮긴 뒤 실제 위치 (링크가 가리킬 곳)
    public var finalTargetPath: String
    public var tempCopyPath: String
    /// 링크를 만드는 동안 원본을 잠시 치워둘 이름
    public var asidePath: String
    public var isDirectory = false
    public var fileCount = 0
    public var totalBytes: Int64 = 0
    /// 실제 디스크 사용량 (sparse 파일이 있으면 totalBytes보다 작음)
    public var allocatedBytes: Int64 = 0
    public var requiredBytes: Int64 = 0
    public var availableBytes: Int64 = 0
    public var issues: [PreflightIssue] = []
    public var requiresPrivilege = false
    public var destinationVolume: VolumeInfo?

    public var isBlocked: Bool { issues.hasBlocker }
}

public struct MoveResult: Sendable {
    public var record: LinkRecord
    /// 링크는 정상인데 치워둔 원본을 지우지 못했을 때 그 경로
    public var leftoverPath: String?
}

/// 원본을 외장 디스크 등으로 옮기고 원래 자리에 절대경로 링크를 남긴다.
///
/// 순서: 복사(임시 이름) → 검증 → 최종 이름으로 → 원본이 그동안 안 바뀌었는지 확인
///      → 원본을 옆으로 치움 → 링크 생성·확인 → 치운 원본 삭제.
/// 링크가 동작하는 것을 확인하기 전에는 원본을 절대 지우지 않는다.
public enum MoveAndLinkOperation {
    public static func plan(source rawSource: String, destinationDirectory rawDestination: String,
                            policy: PathPolicy = .standard(), operationID: UUID = UUID(),
                            cancel: CancellationToken? = nil, onScan: ((Int) -> Void)? = nil) throws -> MovePlan {
        let source = Paths.canonical(rawSource)
        let destination = Paths.canonicalDirectory(rawDestination)
        let name = Paths.name(source)
        let short = Paths.shortID(operationID)
        var plan = MovePlan(
            operationID: operationID,
            sourcePath: source,
            destinationDirectory: destination,
            finalTargetPath: Paths.join(destination, name),
            tempCopyPath: Paths.join(destination, ".\(name).lk-partial-\(short)"),
            asidePath: Paths.join(Paths.parent(source), ".\(name).lk-old-\(short)"),
            destinationVolume: VolumeInfo.of(path: destination)
        )

        guard let sourceStat = Paths.lstatInfo(source) else {
            plan.issues.append(.block("missing", "원본이 없습니다: \(source)"))
            return plan
        }
        if Paths.isSymlink(sourceStat) {
            plan.issues.append(.block("alreadyLink", "이미 심볼릭 링크입니다. 링크가 가리키는 실제 항목을 옮기려면 관리 앱의 '대상 변경'을 쓰세요."))
            return plan
        }
        plan.isDirectory = Paths.isDirectory(sourceStat)
        plan.issues.appendUnique(contentsOf: policy.sourceIssues(source))

        guard let destinationStat = Paths.statInfo(destination), Paths.isDirectory(destinationStat) else {
            plan.issues.append(.block("destMissing", "대상 폴더가 없습니다: \(destination)"))
            return plan
        }
        plan.issues.appendUnique(contentsOf: policy.destinationIssues(destination, purpose: "옮길"))
        if Paths.isSameOrAncestor(source, of: destination) {
            plan.issues.append(.block("destInsideSource", "대상 폴더가 옮길 항목 안에 있습니다."))
        }
        if Paths.existsNoFollow(plan.finalTargetPath) {
            plan.issues.append(.block("nameTaken", "대상 폴더에 같은 이름의 항목이 이미 있습니다: \(plan.finalTargetPath)"))
        }
        if sourceStat.st_dev == destinationStat.st_dev {
            plan.issues.append(.warn("sameVolume", "같은 디스크 안에서 옮기는 것이라 공간이 확보되지 않습니다."))
        }
        if let volume = plan.destinationVolume, !volume.preservesMacMetadata {
            plan.issues.append(.warn("filesystem", "대상 디스크 형식(\(volume.fileSystemType))은 권한·심볼릭 링크·확장 속성을 완전히 보존하지 못할 수 있습니다. APFS 또는 Mac OS 확장 형식을 권장합니다."))
        }
        if plan.issues.hasBlocker { return plan }

        let manifest = try TreeScanner.scan(source, cancel: cancel, onProgress: onScan)
        plan.fileCount = manifest.fileCount
        plan.totalBytes = manifest.totalBytes
        plan.allocatedBytes = manifest.allocatedBytes
        plan.issues.appendUnique(contentsOf: Transfer.manifestIssues(manifest))
        plan.requiredBytes = Transfer.requiredSpace(manifest)
        plan.availableBytes = VolumeInfo.availableBytes(at: destination)
        if let issue = Transfer.spaceIssue(required: plan.requiredBytes, available: plan.availableBytes, where: "대상 디스크") {
            plan.issues.append(issue)
        }
        plan.requiresPrivilege = Transfer.needsPrivilege(manifest, writableDirectories: [Paths.parent(source), destination])
        if plan.requiresPrivilege { plan.issues.appendUnique(Transfer.privilegeNotice) }
        return plan
    }

    public static func execute(_ plan: MovePlan, options: TransferOptions = .init(),
                               progress: ProgressHandler? = nil, cancel: CancellationToken? = nil) throws -> MoveResult {
        guard !plan.isBlocked else { throw LKError.blocked(plan.issues) }
        let reporter = ProgressReporter(progress)
        let faults = options.faults
        let source = plan.sourcePath

        guard let sourceStat = Paths.lstatInfo(source), !Paths.isSymlink(sourceStat) else {
            throw LKError.invalidState("원본이 없거나 이미 링크로 바뀌었습니다: \(source)")
        }
        for path in [plan.finalTargetPath, plan.tempCopyPath, plan.asidePath] where Paths.existsNoFollow(path) {
            throw LKError.invalidState("작업에 쓸 자리에 이미 항목이 있습니다: \(path)")
        }

        let manifest = try Transfer.scanForCopy(source, reporter: reporter, cancel: cancel)
        var tempCreated = false
        var finalCreated = false
        var sourceAside = false
        var linkCreated = false

        do {
            try Transfer.copyAndVerify(manifest, to: plan.tempCopyPath, options: options,
                                       reporter: reporter, cancel: cancel, created: &tempCreated)
            try faults.hit(.afterVerify)
            reporter.begin(.finalizing)
            try Paths.renameExclusive(plan.tempCopyPath, plan.finalTargetPath)
            tempCreated = false
            finalCreated = true
            try Transfer.ensureUnchanged(manifest, cancel: cancel)
            try cancel.check()
            try faults.hit(.beforeAside)
            try Paths.renameExclusive(source, plan.asidePath)
            sourceAside = true
            try faults.hit(.beforeSymlink)
            try SymlinkOps.create(at: source, pointingTo: plan.finalTargetPath)
            linkCreated = true
            try faults.hit(.afterSymlink)
            try Transfer.verifyLink(source, target: plan.finalTargetPath, isDirectory: plan.isDirectory)
        } catch {
            if isSimulatedCrash(error) { throw error }
            reporter.begin(.rollingBack)
            var problems: [String] = []
            if linkCreated {
                if unlink(source) == 0 { linkCreated = false } else {
                    problems.append("만든 링크를 지우지 못했습니다: \(source)")
                }
            }
            if sourceAside {
                if !linkCreated && rename(plan.asidePath, source) == 0 {
                    sourceAside = false
                } else {
                    problems.append("원본이 임시 이름으로 남아 있습니다: \(plan.asidePath) → 원래 이름 '\(Paths.name(source))'으로 바꿔주세요.")
                }
            }
            if sourceAside {
                // 원본을 제자리로 못 돌렸으면 복사본은 절대 지우지 않는다
                if finalCreated { problems.append("복사본도 남겨두었습니다: \(plan.finalTargetPath)") }
            } else {
                if finalCreated, let problem = Transfer.removeQuietly(plan.finalTargetPath, label: "복사본") {
                    problems.append(problem)
                }
                if tempCreated, let problem = Transfer.removeQuietly(plan.tempCopyPath, label: "임시 복사본") {
                    problems.append(problem)
                }
            }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }

        // 링크가 동작하는 것을 확인했으니 치워둔 원본을 지운다
        var leftover: String?
        do {
            try faults.hit(.deleteOld)
            try TreeRemover.remove(plan.asidePath, reporter: reporter, itemsTotal: manifest.itemCount)
        } catch {
            leftover = plan.asidePath
        }
        reporter.begin(.done)
        let record = LinkRecord(
            id: plan.operationID, linkPath: source, targetPath: plan.finalTargetPath, kind: .moved,
            isDirectory: plan.isDirectory, sizeBytes: manifest.totalBytes, fileCount: manifest.fileCount,
            targetVolume: VolumeInfo.of(path: plan.finalTargetPath)
        )
        return MoveResult(record: record, leftoverPath: leftover)
    }

    // MARK: - 두 단계로 옮기기 (관리자 소유 위치용)
    //
    // 관리자(root)로 실행되는 헬퍼는 macOS 개인정보 보호 때문에 외장 디스크에 접근하지 못할 수 있다.
    // 그래서 외장 디스크로 복사하는 일은 사용자 권한(앱)이 하고, 관리자 권한으로는
    // 원래 자리의 원본을 치우고 링크를 놓는 일만 한다 (외장 디스크는 건드리지 않음).

    /// 1단계 (사용자 권한): 복사·검증 후 최종 이름으로 놓는다. 원본은 건드리지 않는다.
    /// 실패하면 만든 복사본을 지우고 던진다. 돌려준 목록은 2단계에서 원본이 그대로인지 확인할 때 쓴다.
    public static func copyToTarget(_ plan: MovePlan, options: TransferOptions = .init(),
                                    progress: ProgressHandler? = nil, cancel: CancellationToken? = nil) throws -> Manifest {
        guard !plan.issues.hasBlocker else { throw LKError.blocked(plan.issues) }
        let reporter = ProgressReporter(progress)
        guard let sourceStat = Paths.lstatInfo(plan.sourcePath), !Paths.isSymlink(sourceStat) else {
            throw LKError.invalidState("원본이 없거나 이미 링크로 바뀌었습니다: \(plan.sourcePath)")
        }
        for path in [plan.finalTargetPath, plan.tempCopyPath] where Paths.existsNoFollow(path) {
            throw LKError.invalidState("작업에 쓸 자리에 이미 항목이 있습니다: \(path)")
        }
        let manifest = try Transfer.scanForCopy(plan.sourcePath, reporter: reporter, cancel: cancel)
        var tempCreated = false
        do {
            try Transfer.copyAndVerify(manifest, to: plan.tempCopyPath, options: options,
                                       reporter: reporter, cancel: cancel, created: &tempCreated)
            try options.faults.hit(.afterVerify)
            try Paths.renameExclusive(plan.tempCopyPath, plan.finalTargetPath)
        } catch {
            if isSimulatedCrash(error) { throw error }
            var problems: [String] = []
            if tempCreated, let problem = Transfer.removeQuietly(plan.tempCopyPath, label: "임시 복사본") {
                problems.append(problem)
            }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }
        reporter.begin(.done)
        return manifest
    }

    /// 2단계 (관리자 권한): 원본이 복사하는 동안 바뀌지 않았는지 확인하고, 원본을 치운 뒤 링크를 놓고, 치운 원본을 지운다.
    /// 외장 디스크(링크 대상)는 읽지 않는다. 실패하면 원본을 제자리로 돌리고 던진다 (복사본 정리는 1단계 쪽이 한다).
    /// 돌려주는 값은 지우지 못하고 남은 치운 원본 경로.
    public static func swapInLink(sourcePath source: String, finalTargetPath target: String, asidePath aside: String,
                                  manifest: Manifest, policy: PathPolicy = .standard(),
                                  cancel: CancellationToken? = nil) throws -> String? {
        try swapInLink(sourcePath: source, finalTargetPath: target, asidePath: aside, manifest: manifest,
                       policy: policy, cancel: cancel, faults: nil)
    }

    static func swapInLink(sourcePath source: String, finalTargetPath target: String, asidePath aside: String,
                           manifest: Manifest, policy: PathPolicy, cancel: CancellationToken?,
                           faults: FaultInjector?) throws -> String? {
        let blockers = policy.sourceIssues(source).blockers
        if !blockers.isEmpty { throw LKError.blocked(blockers) }
        guard Paths.isSame(manifest.rootPath, source) else {
            throw LKError.invalidState("원본 목록이 다른 항목의 것입니다: \(manifest.rootPath)")
        }
        guard target.hasPrefix("/"), aside.contains(".lk-") else {
            throw LKError.invalidState("잘못된 경로입니다.")
        }
        guard let st = Paths.lstatInfo(source), !Paths.isSymlink(st) else {
            throw LKError.invalidState("원본이 없거나 이미 링크로 바뀌었습니다: \(source)")
        }
        guard !Paths.existsNoFollow(aside) else {
            throw LKError.invalidState("작업에 쓸 자리에 이미 항목이 있습니다: \(aside)")
        }

        var sourceAside = false
        var linkCreated = false
        do {
            try Transfer.ensureUnchanged(manifest, cancel: cancel)
            try cancel.check()
            try faults.hit(.beforeAside)
            try Paths.renameExclusive(source, aside)
            sourceAside = true
            try faults.hit(.beforeSymlink)
            try SymlinkOps.create(at: source, pointingTo: target)
            linkCreated = true
            try faults.hit(.afterSymlink)
            // 대상(외장 디스크)은 따라가지 않고, 링크에 적힌 경로만 확인
            guard SymlinkOps.rawDestination(of: source) == target else {
                throw LKError.invalidState("만든 링크가 올바른 위치를 가리키지 않습니다: \(source)")
            }
        } catch {
            if isSimulatedCrash(error) { throw error }
            var problems: [String] = []
            if linkCreated && unlink(source) != 0 {
                problems.append("만든 링크를 지우지 못했습니다: \(source)")
                linkCreated = true
            } else {
                linkCreated = false
            }
            if sourceAside {
                if !linkCreated && rename(aside, source) == 0 {
                    sourceAside = false
                } else {
                    problems.append("원본이 임시 이름으로 남아 있습니다: \(aside) → 원래 이름 '\(Paths.name(source))'으로 바꿔주세요.")
                }
            }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }

        do {
            try faults.hit(.deleteOld)
            try TreeRemover.remove(aside)
            return nil
        } catch {
            return aside
        }
    }

    /// 2단계가 실패했을 때 (사용자 권한): 1단계에서 놓은 복사본을 지운다. 원본이 제자리에 있을 때만.
    public static func discardCopy(_ plan: MovePlan) -> String? {
        guard let st = Paths.lstatInfo(plan.sourcePath), !Paths.isSymlink(st) else {
            return "원본이 제자리에 없어서 복사본을 지우지 않았습니다: \(plan.finalTargetPath)"
        }
        return Transfer.removeQuietly(plan.finalTargetPath, label: "복사본")
    }

    /// 2단계가 끝난 뒤 (사용자 권한): 링크가 실제로 복사본으로 이어지는지 확인하고 기록을 만든다.
    public static func finishedRecord(_ plan: MovePlan, manifest: Manifest) throws -> LinkRecord {
        try Transfer.verifyLink(plan.sourcePath, target: plan.finalTargetPath, isDirectory: plan.isDirectory)
        return LinkRecord(
            id: plan.operationID, linkPath: plan.sourcePath, targetPath: plan.finalTargetPath, kind: .moved,
            isDirectory: plan.isDirectory, sizeBytes: manifest.totalBytes, fileCount: manifest.fileCount,
            targetVolume: VolumeInfo.of(path: plan.finalTargetPath)
        )
    }
}
