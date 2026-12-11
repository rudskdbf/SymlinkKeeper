import Darwin
import Foundation

public struct RestorePlan: Codable, Sendable {
    public var operationID: UUID
    public var linkPath: String
    /// 지금 링크가 가리키는 실제 위치 (외장 디스크 쪽 원본)
    public var targetPath: String = ""
    public var tempCopyPath: String = ""
    /// 교체하는 동안 링크를 잠시 치워둘 이름
    public var asideLinkPath: String = ""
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

public struct RestoreResult: Sendable {
    public var restoredPath: String
    public var targetKept: Bool
    public var leftoverPaths: [String]
}

/// 되돌리기: 링크가 가리키는 원본을 링크 자리로 다시 가져오고 링크를 없앤다.
public enum RestoreOperation {
    public static func plan(linkPath rawLink: String, expectedTarget: String? = nil,
                            policy: PathPolicy = .standard(), operationID: UUID = UUID(),
                            cancel: CancellationToken? = nil, onScan: ((Int) -> Void)? = nil) throws -> RestorePlan {
        let link = Paths.canonical(rawLink)
        let name = Paths.name(link)
        let short = Paths.shortID(operationID)
        var plan = RestorePlan(operationID: operationID, linkPath: link)
        plan.tempCopyPath = Paths.join(Paths.parent(link), ".\(name).lk-partial-\(short)")
        plan.asideLinkPath = Paths.join(Paths.parent(link), ".\(name).lk-oldlink-\(short)")

        guard Paths.isSymlink(link) else {
            plan.issues.append(.block("notLink", "이 자리는 더 이상 심볼릭 링크가 아닙니다 (이미 되돌렸거나 바뀌었음): \(link)"))
            return plan
        }
        guard let target = SymlinkOps.resolvedDestination(of: link) else {
            plan.issues.append(.block("unreadableLink", "링크를 읽을 수 없습니다: \(link)"))
            return plan
        }
        plan.targetPath = target
        if let expectedTarget, !Paths.isSame(expectedTarget, target) {
            plan.issues.append(.block("pointsElsewhere", "링크가 기록과 다른 곳을 가리킵니다.\n기록: \(expectedTarget)\n실제: \(target)"))
            return plan
        }
        guard let targetStat = Paths.lstatInfo(target) else {
            plan.issues.append(.block("targetUnavailable", "실제 위치에 접근할 수 없습니다. 외장 디스크가 연결되어 있는지 확인하세요: \(target)"))
            return plan
        }
        if Paths.isSymlink(targetStat) {
            plan.issues.append(.block("chain", "링크가 또 다른 링크를 가리킵니다. 되돌릴 수 없습니다: \(target)"))
            return plan
        }
        plan.isDirectory = Paths.isDirectory(targetStat)
        if Paths.isSameOrAncestor(target, of: link) {
            plan.issues.append(.block("linkInsideTarget", "링크가 자신이 가리키는 폴더 안에 있습니다."))
        }
        plan.issues.appendUnique(contentsOf: policy.sourceIssues(target).blockers)
        plan.issues.appendUnique(contentsOf: policy.destinationIssues(Paths.parent(link), purpose: "되돌릴"))
        if plan.issues.hasBlocker { return plan }

        let manifest = try TreeScanner.scan(target, cancel: cancel, onProgress: onScan)
        plan.fileCount = manifest.fileCount
        plan.totalBytes = manifest.totalBytes
        plan.allocatedBytes = manifest.allocatedBytes
        plan.issues.appendUnique(contentsOf: Transfer.manifestIssues(manifest))
        plan.requiredBytes = Transfer.requiredSpace(manifest)
        plan.availableBytes = VolumeInfo.availableBytes(at: Paths.parent(link))
        if let issue = Transfer.spaceIssue(required: plan.requiredBytes, available: plan.availableBytes, where: "원래 위치의 디스크") {
            plan.issues.append(issue)
        }
        plan.requiresPrivilege = Transfer.needsPrivilege(manifest, writableDirectories: [Paths.parent(link), Paths.parent(target)])
        if plan.requiresPrivilege { plan.issues.appendUnique(Transfer.privilegeNotice) }
        return plan
    }

    /// options.deleteOld가 true면 성공 후 외장 쪽 원본을 지운다.
    public static func execute(_ plan: RestorePlan, options: TransferOptions = .init(),
                               progress: ProgressHandler? = nil, cancel: CancellationToken? = nil) throws -> RestoreResult {
        guard !plan.isBlocked else { throw LKError.blocked(plan.issues) }
        let reporter = ProgressReporter(progress)
        let faults = options.faults
        let link = plan.linkPath

        guard Paths.isSymlink(link), SymlinkOps.resolvedDestination(of: link) == plan.targetPath else {
            throw LKError.invalidState("링크 상태가 바뀌었습니다. 목록을 새로고침한 뒤 다시 시도하세요: \(link)")
        }
        for path in [plan.tempCopyPath, plan.asideLinkPath] where Paths.existsNoFollow(path) {
            throw LKError.invalidState("작업에 쓸 자리에 이미 항목이 있습니다: \(path)")
        }

        let manifest = try Transfer.scanForCopy(plan.targetPath, reporter: reporter, cancel: cancel)
        var tempCreated = false
        var linkAside = false
        var placed = false

        do {
            try Transfer.copyAndVerify(manifest, to: plan.tempCopyPath, options: options,
                                       reporter: reporter, cancel: cancel, created: &tempCreated)
            reporter.begin(.finalizing)
            try Transfer.ensureUnchanged(manifest, cancel: cancel)
            try cancel.check()
            try faults.hit(.beforeSwap)
            try Paths.renameExclusive(link, plan.asideLinkPath)
            linkAside = true
            try Paths.renameExclusive(plan.tempCopyPath, link)
            tempCreated = false
            placed = true
            try faults.hit(.afterSwap)
        } catch {
            if isSimulatedCrash(error) { throw error }
            reporter.begin(.rollingBack)
            var problems: [String] = []
            if placed {
                if rename(link, plan.tempCopyPath) == 0 {
                    placed = false
                    tempCreated = true
                } else {
                    problems.append("되돌린 복사본을 치우지 못했습니다: \(link)")
                }
            }
            if linkAside && !placed {
                if rename(plan.asideLinkPath, link) == 0 { linkAside = false } else {
                    problems.append("원래 링크가 임시 이름으로 남아 있습니다: \(plan.asideLinkPath)")
                }
            }
            // 외장 쪽 원본은 그대로이므로 임시 복사본은 지워도 안전
            if tempCreated, let problem = Transfer.removeQuietly(plan.tempCopyPath, label: "임시 복사본") {
                problems.append(problem)
            }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }

        var leftovers: [String] = []
        if unlink(plan.asideLinkPath) != 0 { leftovers.append(plan.asideLinkPath) }
        if options.deleteOld {
            do {
                try faults.hit(.deleteOld)
                try TreeRemover.remove(plan.targetPath, reporter: reporter, itemsTotal: manifest.itemCount)
            } catch {
                leftovers.append(plan.targetPath)
            }
        }
        reporter.begin(.done)
        return RestoreResult(restoredPath: link, targetKept: !options.deleteOld, leftoverPaths: leftovers)
    }
}
