import Foundation

/// 두 폴더(링크 자리에 새로 생긴 쪽 = local, 외장 쪽 = target)의 차이.
public struct TreeComparison: Codable, Sendable, Equatable {
    /// local에만 있는 파일·링크 (폴더는 세지 않음)
    public var onlyInLocal: [String] = []
    /// target에만 있는 파일·링크
    public var onlyInTarget: [String] = []
    /// 양쪽에 있는데 내용이 다르고 local이 더 최근
    public var localNewer: [String] = []
    /// 양쪽에 있는데 내용이 다르고 target이 더 최근
    public var targetNewer: [String] = []
    /// 한쪽은 폴더, 한쪽은 파일
    public var typeConflicts: [String] = []
    public var identicalCount = 0
    public var localBytes: Int64 = 0
    public var targetBytes: Int64 = 0

    /// local에 target보다 새로운 것이 하나도 없음 (지워도 잃는 것이 없음)
    public var localAddsNothing: Bool {
        onlyInLocal.isEmpty && localNewer.isEmpty && typeConflicts.isEmpty
    }

    public static func compare(local: Manifest, target: Manifest) -> TreeComparison {
        var result = TreeComparison(localBytes: local.totalBytes, targetBytes: target.totalBytes)
        var targets: [String: ManifestEntry] = [:]
        for entry in target.entries { targets[entry.relPath] = entry }

        for entry in local.entries {
            guard let other = targets.removeValue(forKey: entry.relPath) else {
                if entry.type != .directory { result.onlyInLocal.append(entry.relPath) }
                continue
            }
            if other.type != entry.type {
                result.typeConflicts.append(entry.relPath)
                continue
            }
            switch entry.type {
            case .file:
                // exFAT 등은 시각 정밀도가 낮아서 초 단위로만 비교
                if entry.size == other.size && entry.mtimeSec == other.mtimeSec {
                    result.identicalCount += 1
                } else if entry.mtimeSec >= other.mtimeSec {
                    result.localNewer.append(entry.relPath)
                } else {
                    result.targetNewer.append(entry.relPath)
                }
            case .symlink:
                if entry.linkDestination == other.linkDestination {
                    result.identicalCount += 1
                } else {
                    result.localNewer.append(entry.relPath)
                }
            case .directory, .other:
                break
            }
        }
        for (rel, entry) in targets where entry.type != .directory {
            result.onlyInTarget.append(rel)
        }
        result.onlyInTarget.sort()
        return result
    }
}
