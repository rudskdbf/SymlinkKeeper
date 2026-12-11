import Darwin
import Foundation

public enum EntryType: String, Codable, Sendable {
    case file, directory, symlink, other
}

public struct ManifestEntry: Codable, Sendable, Equatable {
    /// 최상위 항목은 ""
    public var relPath: String
    public var type: EntryType
    public var size: Int64
    public var mtimeSec: Int
    public var mtimeNsec: Int
    public var linkDestination: String?
}

/// 폴더(또는 파일) 하나의 전체 목록과 복사 가능 여부 판단에 필요한 정보.
public struct Manifest: Codable, Sendable {
    public var rootPath: String
    /// 상위 폴더가 항상 하위 항목보다 먼저 나온다
    public var entries: [ManifestEntry] = []
    public var fileCount = 0
    public var directoryCount = 0
    public var symlinkCount = 0
    public var otherCount = 0
    /// 겉보기 크기 합계 (sparse 파일은 빈 구간까지 포함)
    public var totalBytes: Int64 = 0
    /// 실제로 디스크를 차지하는 크기 합계
    public var allocatedBytes: Int64 = 0
    /// 대상 디스크에서 필요한 공간 추정 (실제 사용량 기준, 4KB 블록 단위 올림)
    public var allocationEstimate: Int64 = 0
    public var unreadablePaths: [String] = []
    public var nonWritableDirectories: [String] = []
    public var lockedPaths: [String] = []
    public var datalessCount = 0
    public var foreignDevicePaths: [String] = []
    public var errors: [String] = []

    public var rootType: EntryType { entries.first?.type ?? .other }
    public var itemCount: Int { entries.count }

    /// 같은 내용인지 비교해서 첫 차이를 설명한다. 같으면 nil.
    /// - copyCheck: 복사본 검증일 때 true (수정 시각은 비교하지 않고, AppleDouble "._" 추가 파일은 허용)
    func difference(to other: Manifest, copyCheck: Bool) -> String? {
        var others: [String: ManifestEntry] = [:]
        others.reserveCapacity(other.entries.count)
        for entry in other.entries { others[entry.relPath] = entry }

        func show(_ rel: String) -> String { rel.isEmpty ? "(최상위 항목)" : rel }

        for entry in entries {
            guard let match = others.removeValue(forKey: entry.relPath) else {
                return "없어진 항목: \(show(entry.relPath))"
            }
            if match.type != entry.type {
                return "종류가 다름: \(show(entry.relPath)) (\(entry.type.rawValue) → \(match.type.rawValue))"
            }
            switch entry.type {
            case .file:
                if match.size != entry.size {
                    return "크기가 다름: \(show(entry.relPath)) (\(entry.size) → \(match.size) 바이트)"
                }
                if !copyCheck && (match.mtimeSec != entry.mtimeSec || match.mtimeNsec != entry.mtimeNsec) {
                    return "수정됨: \(show(entry.relPath))"
                }
            case .symlink:
                if match.linkDestination != entry.linkDestination {
                    return "링크 대상이 다름: \(show(entry.relPath))"
                }
            case .directory, .other:
                break
            }
        }
        let extras = others.keys.filter { key in
            !(copyCheck && Paths.name(key).hasPrefix("._"))
        }
        if let first = extras.sorted().first {
            return "새로 생긴 항목: \(show(first))" + (extras.count > 1 ? " 외 \(extras.count - 1)개" : "")
        }
        return nil
    }
}

func withFTS<R>(_ root: String, options: Int32, _ body: (UnsafeMutablePointer<FTS>) throws -> R) throws -> R {
    guard let cRoot = strdup(root) else { throw posixError("메모리 할당", root) }
    defer { free(cRoot) }
    var argv: [UnsafeMutablePointer<CChar>?] = [cRoot, nil]
    guard let fts = fts_open(&argv, options, nil) else {
        throw posixError("폴더 탐색 시작", root)
    }
    defer { fts_close(fts) }
    return try body(fts)
}

func relativePath(_ path: String, root: String) -> String {
    if path == root { return "" }
    return String(decoding: path.utf8.dropFirst(root.utf8.count + 1), as: UTF8.self)
}

public enum TreeScanner {
    static let datalessFlag: UInt32 = 0x4000_0000 // SF_DATALESS
    static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND) | UInt32(SF_IMMUTABLE | SF_APPEND)

    /// 링크는 따라가지 않고(lstat) 목록을 만든다.
    public static func scan(_ root: String, cancel: CancellationToken? = nil,
                            onProgress: ((Int) -> Void)? = nil) throws -> Manifest {
        var manifest = Manifest(rootPath: root)
        guard let rootStat = Paths.lstatInfo(root) else {
            throw posixError("항목 정보 읽기", root)
        }
        let rootDevice = rootStat.st_dev
        let checkPermissions = !Paths.isRoot
        var visited = 0

        try withFTS(root, options: FTS_PHYSICAL | FTS_NOCHDIR) { fts in
            while let ent = fts_read(fts) {
                try cancel.check()
                let info = Int32(ent.pointee.fts_info)
                if info == FTS_DP { continue }
                let path = String(cString: ent.pointee.fts_path)

                if info == FTS_ERR || info == FTS_NS || info == FTS_DC {
                    let code = ent.pointee.fts_errno
                    if code == EACCES || code == EPERM {
                        manifest.unreadablePaths.append(path)
                    } else {
                        manifest.errors.append("\(path): \(String(cString: strerror(code)))")
                    }
                    continue
                }

                let st = ent.pointee.fts_statp.pointee
                let type: EntryType
                switch info {
                case FTS_D, FTS_DNR: type = .directory
                case FTS_F: type = .file
                case FTS_SL, FTS_SLNONE: type = .symlink
                default: type = .other
                }

                if info == FTS_DNR { manifest.unreadablePaths.append(path) }
                if st.st_dev != rootDevice {
                    manifest.foreignDevicePaths.append(path)
                    if type == .directory { fts_set(fts, ent, FTS_SKIP) }
                }
                if st.st_flags & lockFlags != 0 { manifest.lockedPaths.append(path) }
                if st.st_flags & datalessFlag != 0 { manifest.datalessCount += 1 }

                var entry = ManifestEntry(
                    relPath: relativePath(path, root: root), type: type, size: 0,
                    mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec,
                    linkDestination: nil
                )
                switch type {
                case .file:
                    entry.size = Int64(st.st_size)
                    // sparse 파일은 겉보기 크기보다 실제 사용량이 훨씬 작다
                    let allocated = Int64(st.st_blocks) * 512
                    manifest.fileCount += 1
                    manifest.totalBytes += entry.size
                    manifest.allocatedBytes += allocated
                    manifest.allocationEstimate += (min(allocated, entry.size + 4095) + 4095) / 4096 * 4096
                    if checkPermissions && access(path, R_OK) != 0 { manifest.unreadablePaths.append(path) }
                case .directory:
                    manifest.directoryCount += 1
                    manifest.allocationEstimate += 4096
                    // 내 소유의 읽기 전용 폴더는 지울 때 권한을 더할 수 있으니 문제 없음
                    if checkPermissions && info == FTS_D && st.st_uid != geteuid() && !Paths.isWritableDirectory(path) {
                        manifest.nonWritableDirectories.append(path)
                    }
                case .symlink:
                    entry.linkDestination = SymlinkOps.rawDestination(of: path)
                    manifest.symlinkCount += 1
                case .other:
                    manifest.otherCount += 1
                }
                manifest.entries.append(entry)

                visited += 1
                if visited % 500 == 0 { onProgress?(visited) }
            }
        }
        onProgress?(visited)
        return manifest
    }
}
