import Foundation

public enum LinkKind: String, Codable, Sendable, CaseIterable {
    /// 원본을 다른 곳으로 옮기고 원래 자리에 링크를 남김
    case moved
    /// 원본은 그대로 두고 링크만 만듦
    case linkOnly
    /// 이 앱으로 만들지 않은 기존 링크를 가져옴
    case imported

    public var label: String {
        switch self {
        case .moved: "옮김"
        case .linkOnly: "링크만"
        case .imported: "가져옴"
        }
    }
}

public struct LinkRecord: Codable, Identifiable, Sendable, Hashable {
    public var id: UUID
    /// 심볼릭 링크가 있는 자리
    public var linkPath: String
    /// 링크가 가리키는 실제 위치 (절대경로)
    public var targetPath: String
    public var kind: LinkKind
    public var createdAt: Date
    public var isDirectory: Bool
    public var sizeBytes: Int64?
    public var fileCount: Int?
    /// 대상이 있던 볼륨 (디스크 연결 여부 판단용)
    public var targetVolume: VolumeInfo?
    /// 사용자가 붙인 태그 (예: 샘플, 앱)
    public var tags: [String]
    /// 업데이트 등으로 링크 자리가 실제 항목으로 바뀌면 자동으로 '새 버전으로 교체'
    public var autoRepair: Bool

    public init(id: UUID = UUID(), linkPath: String, targetPath: String, kind: LinkKind,
                createdAt: Date = Date(), isDirectory: Bool, sizeBytes: Int64? = nil,
                fileCount: Int? = nil, targetVolume: VolumeInfo? = nil, tags: [String] = [],
                autoRepair: Bool = false) {
        self.id = id
        self.linkPath = linkPath
        self.targetPath = targetPath
        self.kind = kind
        self.createdAt = createdAt
        self.isDirectory = isDirectory
        self.sizeBytes = sizeBytes
        self.fileCount = fileCount
        self.targetVolume = targetVolume
        self.tags = tags
        self.autoRepair = autoRepair
    }

    /// 태그가 없던 예전 기록 파일도 읽을 수 있게 tags는 없어도 된다.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        linkPath = try container.decode(String.self, forKey: .linkPath)
        targetPath = try container.decode(String.self, forKey: .targetPath)
        kind = try container.decode(LinkKind.self, forKey: .kind)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        isDirectory = try container.decode(Bool.self, forKey: .isDirectory)
        sizeBytes = try container.decodeIfPresent(Int64.self, forKey: .sizeBytes)
        fileCount = try container.decodeIfPresent(Int.self, forKey: .fileCount)
        targetVolume = try container.decodeIfPresent(VolumeInfo.self, forKey: .targetVolume)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        autoRepair = try container.decodeIfPresent(Bool.self, forKey: .autoRepair) ?? false
    }

    /// 앞뒤 공백을 없앤 태그 이름. 비어 있으면 nil.
    public static func normalizedTag(_ raw: String) -> String? {
        let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return tag.isEmpty ? nil : tag
    }

    public var name: String { Paths.name(linkPath) }
}
