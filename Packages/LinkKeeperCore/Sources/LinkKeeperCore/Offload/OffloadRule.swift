import Darwin
import Foundation

/// 자동 옮기기 규칙: sourceFolder 바로 아래에 새로 생긴 항목을 destinationFolder로 옮기고 링크를 남긴다.
public struct OffloadRule: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var sourceFolder: String
    public var destinationFolder: String
    public var enabled: Bool
    /// 크기·수정 시각이 이 시간 동안 안 바뀌어야 옮김 (복사·다운로드가 끝났다고 봄)
    public var settleSeconds: Int
    /// 이보다 작은 항목은 옮기지 않음
    public var minimumBytes: Int64
    public var includeFiles: Bool
    public var includeFolders: Bool
    /// 옮긴 항목에 붙일 태그
    public var tags: [String]
    /// 옮긴 항목에 자동 복구를 켤지
    public var autoRepair: Bool
    /// 규칙을 만들 때 이미 있던 항목 (옮기지 않음)
    public var ignoredNames: [String]
    /// 옮기지 못한 항목과 이유 (다시 시도하기 전까지 건너뜀)
    public var skipped: [String: String]
    public var lastMoved: Date?

    public init(id: UUID = UUID(), sourceFolder: String, destinationFolder: String, enabled: Bool = true,
                settleSeconds: Int = 60, minimumBytes: Int64 = 0, includeFiles: Bool = true, includeFolders: Bool = true,
                tags: [String] = [], autoRepair: Bool = true, ignoredNames: [String] = [], skipped: [String: String] = [:],
                lastMoved: Date? = nil) {
        self.id = id
        self.sourceFolder = sourceFolder
        self.destinationFolder = destinationFolder
        self.enabled = enabled
        self.settleSeconds = settleSeconds
        self.minimumBytes = minimumBytes
        self.includeFiles = includeFiles
        self.includeFolders = includeFolders
        self.tags = tags
        self.autoRepair = autoRepair
        self.ignoredNames = ignoredNames
        self.skipped = skipped
        self.lastMoved = lastMoved
    }

    /// 나중에 항목이 늘어도 예전 규칙 파일을 읽을 수 있도록 없는 값은 기본값으로.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        sourceFolder = try c.decode(String.self, forKey: .sourceFolder)
        destinationFolder = try c.decode(String.self, forKey: .destinationFolder)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        settleSeconds = try c.decodeIfPresent(Int.self, forKey: .settleSeconds) ?? 60
        minimumBytes = try c.decodeIfPresent(Int64.self, forKey: .minimumBytes) ?? 0
        includeFiles = try c.decodeIfPresent(Bool.self, forKey: .includeFiles) ?? true
        includeFolders = try c.decodeIfPresent(Bool.self, forKey: .includeFolders) ?? true
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        autoRepair = try c.decodeIfPresent(Bool.self, forKey: .autoRepair) ?? true
        ignoredNames = try c.decodeIfPresent([String].self, forKey: .ignoredNames) ?? []
        skipped = try c.decodeIfPresent([String: String].self, forKey: .skipped) ?? [:]
        lastMoved = try c.decodeIfPresent(Date.self, forKey: .lastMoved)
    }

    /// 옮길 위치의 디스크가 연결되어 있는지
    public var destinationAvailable: Bool {
        Paths.statInfo(destinationFolder).map(Paths.isDirectory) ?? false
    }

    /// 규칙 설정에 대한 문제 (막힘/경고)
    public func validate(policy: PathPolicy = .standard()) -> [PreflightIssue] {
        var issues: [PreflightIssue] = []
        guard let sourceStat = Paths.lstatInfo(sourceFolder) else {
            return [.block("sourceMissing", "감시할 폴더가 없습니다: \(sourceFolder)")]
        }
        if Paths.isSymlink(sourceStat) {
            issues.append(.warn("sourceIsLink", "감시할 폴더가 이미 링크입니다. 그 안에 넣는 파일은 이미 링크가 가리키는 곳에 저장되므로 이 규칙이 필요 없을 수 있습니다."))
        } else if !Paths.isDirectory(sourceStat) {
            issues.append(.block("sourceNotFolder", "감시할 위치가 폴더가 아닙니다: \(sourceFolder)"))
        } else if !Paths.isRoot && !Paths.isWritableDirectory(sourceFolder) {
            issues.append(.warn("sourceNotWritable", "이 폴더는 관리자(root) 소유라 옮길 때마다 관리자 암호가 필요합니다. 자동으로는 옮기지 않고 '옮기지 못한 항목'에 모아 두니, '관리자 암호로 모두 옮기기'로 한 번에 옮기세요."))
        }
        let source = Paths.realPath(sourceFolder) ?? sourceFolder
        let destination = Paths.realPath(destinationFolder) ?? destinationFolder
        if Paths.isSameOrAncestor(source, of: destination) {
            issues.append(.block("destInsideSource", "옮길 위치가 감시할 폴더 안에 있습니다."))
        }
        if Paths.isSameOrAncestor(destination, of: source) {
            issues.append(.block("sourceInsideDest", "감시할 폴더가 옮길 위치 안에 있습니다."))
        }
        if let tree = policy.protectedTree(containing: source) {
            issues.append(.block("system", "시스템 보호 영역(\(tree))은 감시할 수 없습니다."))
        }
        if !destinationAvailable {
            issues.append(.warn("destUnavailable", "옮길 위치가 지금 없습니다(디스크 연결 안 됨?). 연결되면 그때 옮깁니다."))
        } else {
            issues.appendUnique(contentsOf: policy.destinationIssues(destination, purpose: "옮길"))
            if let volume = VolumeInfo.of(path: destination), !volume.preservesMacMetadata {
                issues.append(.warn("filesystem", "옮길 디스크 형식(\(volume.fileSystemType))은 권한·링크·확장 속성을 완전히 보존하지 못할 수 있습니다."))
            }
            if let a = Paths.lstatInfo(source), let b = Paths.statInfo(destination), a.st_dev == b.st_dev {
                issues.append(.warn("sameVolume", "같은 디스크 안으로 옮기는 규칙이라 공간이 확보되지 않습니다."))
            }
        }
        return issues
    }
}

/// 옮길지 판단하려고 훑어본 항목 하나.
public struct OffloadCandidate: Sendable, Hashable {
    public var path: String
    public var isDirectory: Bool
    public var totalBytes: Int64
    public var allocatedBytes: Int64
    public var fileCount: Int
    /// 안쪽 항목까지 포함한 가장 최근 수정 시각
    public var newestModification: Date

    public var name: String { Paths.name(path) }
}

public enum OffloadScanner {
    /// 다운로드·복사 중인 임시 파일 확장자
    public static let inProgressExtensions: Set<String> = [
        "download", "crdownload", "part", "partial", "tmp", "opdownload", "aria2", "filepart", "!qb", "dtapart",
    ]
    static let ignoredNames: Set<String> = ["Icon\r", ".DS_Store", ".localized"]

    /// 규칙 폴더 바로 아래 항목 중 이름·종류로 거를 수 있는 것을 거른 목록.
    public static func children(of rule: OffloadRule) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: rule.sourceFolder) else { return [] }
        let ignored = Set(rule.ignoredNames)
        return names.sorted().compactMap { name in
            if ignored.contains(name) || rule.skipped[name] != nil { return nil }
            let path = Paths.join(rule.sourceFolder, name)
            return skipReason(path: path, rule: rule) == nil ? path : nil
        }
    }

    /// 크기와 관계없이 이 항목을 건너뛰어야 하는 이유. nil이면 후보.
    public static func skipReason(path: String, rule: OffloadRule) -> String? {
        let name = Paths.name(path)
        if name.hasPrefix(".") || ignoredNames.contains(name) { return "숨김 파일" }
        if name.contains(".lk-") { return "작업 중 임시 항목" }
        if inProgressExtensions.contains((name as NSString).pathExtension.lowercased()) { return "다운로드·복사 중" }
        guard let st = Paths.lstatInfo(path) else { return "없어짐" }
        if Paths.isSymlink(st) { return "이미 링크" }
        let isDirectory = Paths.isDirectory(st)
        if isDirectory && !rule.includeFolders { return "폴더는 옮기지 않는 규칙" }
        if !isDirectory && !rule.includeFiles { return "파일은 옮기지 않는 규칙" }
        if !isDirectory && (st.st_mode & S_IFMT) != S_IFREG { return "특수 파일" }
        return nil
    }

    /// 항목 전체를 훑어서 크기와 최근 수정 시각을 잰다.
    public static func inspect(_ path: String, cancel: CancellationToken? = nil) throws -> OffloadCandidate {
        let manifest = try TreeScanner.scan(path, cancel: cancel)
        let newest = manifest.entries.map(\.mtimeSec).max() ?? 0
        return OffloadCandidate(
            path: path, isDirectory: manifest.rootType == .directory, totalBytes: manifest.totalBytes,
            allocatedBytes: manifest.allocatedBytes, fileCount: manifest.fileCount,
            newestModification: Date(timeIntervalSince1970: TimeInterval(newest))
        )
    }
}

/// 항목이 아직 복사·다운로드 중인지 판단한다.
/// 같은 항목을 settle 초 이상 간격으로 두 번 이상 봤을 때 크기와 최근 수정 시각이 그대로면 '준비됨'.
/// (Finder 복사는 원본의 수정 시각을 그대로 붙이므로 시각만으로는 판단하지 않고 크기 변화도 본다.)
public struct SettleTracker: Sendable {
    struct Observation: Sendable {
        var bytes: Int64
        var newest: Date
        var since: Date
    }

    private var observations: [String: Observation] = [:]

    public init() {}

    public enum State: Equatable, Sendable {
        case ready
        /// 이 시각 이후에 다시 확인
        case waiting(until: Date)
    }

    public mutating func observe(_ candidate: OffloadCandidate, now: Date, settle: TimeInterval) -> State {
        let current = Observation(bytes: candidate.totalBytes, newest: candidate.newestModification, since: now)
        guard let previous = observations[candidate.path],
              previous.bytes == current.bytes, previous.newest == current.newest else {
            observations[candidate.path] = current
            return .waiting(until: now.addingTimeInterval(settle))
        }
        let stableFor = now.timeIntervalSince(previous.since)
        let untouchedFor = now.timeIntervalSince(candidate.newestModification)
        if stableFor >= settle && untouchedFor >= settle { return .ready }
        let wait = max(settle - stableFor, settle - untouchedFor, 1)
        return .waiting(until: now.addingTimeInterval(wait))
    }

    public mutating func forget(_ path: String) {
        observations[path] = nil
    }

    /// 지금 지켜보고 있는 항목
    public var trackedPaths: [String] { Array(observations.keys) }

    /// 더 이상 없는 항목은 잊는다
    public mutating func retain(only paths: Set<String>) {
        observations = observations.filter { paths.contains($0.key) }
    }
}
