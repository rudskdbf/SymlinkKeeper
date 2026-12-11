import Foundation

public struct LinkOnlyPlan: Codable, Sendable {
    public var operationID: UUID
    public var originalPath: String
    public var linkDirectory: String
    public var linkPath: String
    public var isDirectory = false
    public var issues: [PreflightIssue] = []
    public var requiresPrivilege = false

    public var isBlocked: Bool { issues.hasBlocker }
}

/// 원본은 그대로 두고, 고른 폴더에 원본을 가리키는 절대경로 링크만 만든다.
public enum LinkOnlyOperation {
    public static func plan(original rawOriginal: String, linkDirectory rawDirectory: String,
                            linkName: String? = nil, policy: PathPolicy = .standard(),
                            operationID: UUID = UUID()) -> LinkOnlyPlan {
        let original = Paths.canonical(rawOriginal)
        let directory = Paths.canonicalDirectory(rawDirectory)
        let name = (linkName?.isEmpty == false ? linkName! : Paths.name(original))
        var plan = LinkOnlyPlan(operationID: operationID, originalPath: original, linkDirectory: directory,
                                linkPath: Paths.join(directory, name))

        guard let originalStat = Paths.lstatInfo(original) else {
            plan.issues.append(.block("missing", "원본이 없습니다: \(original)"))
            return plan
        }
        if Paths.isSymlink(originalStat) {
            plan.issues.append(.warn("originalIsLink", "원본이 이미 심볼릭 링크입니다. 링크를 가리키는 링크가 만들어집니다."))
        }
        plan.isDirectory = Paths.statInfo(original).map(Paths.isDirectory) ?? false

        guard let directoryStat = Paths.statInfo(directory), Paths.isDirectory(directoryStat) else {
            plan.issues.append(.block("destMissing", "링크를 둘 폴더가 없습니다: \(directory)"))
            return plan
        }
        plan.issues.appendUnique(contentsOf: policy.destinationIssues(directory, purpose: "링크를 만들"))
        if name.contains("/") {
            plan.issues.append(.block("badName", "링크 이름에 '/'를 쓸 수 없습니다."))
        }
        if Paths.existsNoFollow(plan.linkPath) {
            plan.issues.append(.block("nameTaken", "그 폴더에 같은 이름의 항목이 이미 있습니다: \(plan.linkPath)"))
        }
        if plan.isDirectory && Paths.isSameOrAncestor(original, of: directory) {
            plan.issues.append(.warn("loop", "원본 폴더 안에 링크를 만들면 일부 프로그램이 같은 폴더를 끝없이 탐색할 수 있습니다."))
        }
        plan.requiresPrivilege = Transfer.needsPrivilege(nil, writableDirectories: [directory])
        if plan.requiresPrivilege { plan.issues.appendUnique(Transfer.privilegeNotice) }
        return plan
    }

    public static func execute(_ plan: LinkOnlyPlan) throws -> LinkRecord {
        guard !plan.isBlocked else { throw LKError.blocked(plan.issues) }
        guard Paths.existsNoFollow(plan.originalPath) else {
            throw LKError.invalidState("원본이 없습니다: \(plan.originalPath)")
        }
        try SymlinkOps.create(at: plan.linkPath, pointingTo: plan.originalPath)
        try Transfer.verifyLink(plan.linkPath, target: plan.originalPath, isDirectory: plan.isDirectory)
        return LinkRecord(
            id: plan.operationID, linkPath: plan.linkPath, targetPath: plan.originalPath, kind: .linkOnly,
            isDirectory: plan.isDirectory, targetVolume: VolumeInfo.of(path: plan.originalPath)
        )
    }
}
