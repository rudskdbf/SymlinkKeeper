import Darwin
import Foundation

public struct FoundSymlink: Codable, Sendable, Hashable, Identifiable {
    public var linkPath: String
    public var rawDestination: String
    public var resolvedDestination: String
    public var destinationExists: Bool
    public var destinationIsDirectory: Bool

    public var id: String { linkPath }
    public var isRelative: Bool { !rawDestination.hasPrefix("/") }
}

/// 폴더를 훑어서 기존 심볼릭 링크를 찾는다 (이 앱으로 만들지 않은 링크 가져오기용).
public enum SymlinkScanner {
    static let skippedNames: Set<String> = [".Trashes", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", ".TemporaryItems", ".MobileBackups"]

    public static func scan(directory rawDirectory: String, skipPackages: Bool = true, crossVolumes: Bool = false,
                            cancel: CancellationToken? = nil,
                            onProgress: ((_ visited: Int, _ found: Int) -> Void)? = nil) throws -> [FoundSymlink] {
        let root = Paths.canonicalDirectory(rawDirectory)
        var found: [FoundSymlink] = []
        var visited = 0
        var options = FTS_PHYSICAL | FTS_NOCHDIR
        if !crossVolumes { options |= FTS_XDEV }

        try withFTS(root, options: options) { fts in
            while let ent = fts_read(fts) {
                try cancel.check()
                let info = Int32(ent.pointee.fts_info)
                let path = String(cString: ent.pointee.fts_path)
                switch info {
                case FTS_D:
                    let name = Paths.name(path)
                    let ext = (path as NSString).pathExtension.lowercased()
                    if path != root && (skippedNames.contains(name) || path == "/System/Volumes"
                        || (skipPackages && PathPolicy.bundleExtensions.contains(ext))) {
                        fts_set(fts, ent, FTS_SKIP)
                    }
                case FTS_SL, FTS_SLNONE:
                    if let raw = SymlinkOps.rawDestination(of: path),
                       let resolved = SymlinkOps.resolvedDestination(of: path) {
                        let st = Paths.statInfo(path)
                        found.append(FoundSymlink(linkPath: path, rawDestination: raw, resolvedDestination: resolved,
                                                  destinationExists: st != nil,
                                                  destinationIsDirectory: st.map(Paths.isDirectory) ?? false))
                    }
                default:
                    break
                }
                visited += 1
                if visited % 1000 == 0 { onProgress?(visited, found.count) }
            }
        }
        onProgress?(visited, found.count)
        return found
    }
}

extension LinkRecord {
    public static func imported(from link: FoundSymlink) -> LinkRecord {
        LinkRecord(linkPath: link.linkPath, targetPath: link.resolvedDestination, kind: .imported,
                   isDirectory: link.destinationIsDirectory,
                   targetVolume: VolumeInfo.of(path: link.resolvedDestination))
    }
}
