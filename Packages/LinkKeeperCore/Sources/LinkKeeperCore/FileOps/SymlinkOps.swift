import Darwin
import Foundation

public enum SymlinkOps {
    /// 절대경로 심볼릭 링크를 만든다.
    public static func create(at link: String, pointingTo target: String) throws {
        guard target.hasPrefix("/") else {
            throw LKError.invalidState("링크 대상은 절대경로여야 합니다: \(target)")
        }
        if symlink(target, link) != 0 { throw posixError("심볼릭 링크 만들기", link) }
    }

    /// 링크에 적힌 경로 그대로 (상대경로일 수 있음).
    public static func rawDestination(of link: String) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = buffer.withUnsafeMutableBufferPointer { ptr in
            ptr.baseAddress!.withMemoryRebound(to: CChar.self, capacity: ptr.count) {
                readlink(link, $0, ptr.count - 1)
            }
        }
        guard length >= 0 else { return nil }
        return String(decoding: buffer[0..<length], as: UTF8.self)
    }

    /// 상대 링크는 링크가 있는 폴더 기준으로 풀어서 절대경로로 돌려준다.
    public static func resolvedDestination(of link: String) -> String? {
        guard let raw = rawDestination(of: link) else { return nil }
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw).standardized.path }
        return URL(fileURLWithPath: Paths.join(Paths.parent(link), raw)).standardized.path
    }

    /// 새 링크를 임시 이름으로 만든 뒤 rename으로 덮어써서, 링크가 없는 순간이 없게 바꾼다.
    public static func replaceAtomically(at link: String, newTarget: String, operationID: UUID = UUID()) throws {
        guard Paths.isSymlink(link) else {
            throw LKError.invalidState("심볼릭 링크가 아닙니다: \(link)")
        }
        let temp = Paths.join(Paths.parent(link), ".\(Paths.name(link)).lk-newlink-\(Paths.shortID(operationID))")
        try create(at: temp, pointingTo: newTarget)
        if rename(temp, link) != 0 {
            let code = errno
            unlink(temp)
            throw posixError("링크 교체", link, code: code)
        }
    }
}

enum TreeRemover {
    /// 폴더나 파일을 통째로 지운다. 루트·볼륨 루트·홈 같은 위치는 어떤 경우에도 지우지 않는다.
    static func remove(_ path: String, reporter: ProgressReporter? = nil, itemsTotal: Int = 0) throws {
        try guardDeletable(path)
        guard let st = Paths.lstatInfo(path) else { return }
        reporter?.begin(.deleting, itemsTotal: itemsTotal)
        if !Paths.isDirectory(st) {
            if unlink(path) != 0 { throw posixError("삭제", path) }
            return
        }
        var done = 0
        try withFTS(path, options: FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV) { fts in
            while let ent = fts_read(fts) {
                let info = Int32(ent.pointee.fts_info)
                let p = String(cString: ent.pointee.fts_path)
                switch info {
                case FTS_D:
                    // 읽기 전용 폴더는 안을 지울 수 있게 소유자 권한을 더한다
                    if access(p, R_OK | W_OK | X_OK) != 0 {
                        chmod(p, (ent.pointee.fts_statp.pointee.st_mode & 0o7777) | S_IRWXU)
                    }
                    continue
                case FTS_DP:
                    if rmdir(p) != 0 && errno != ENOENT { throw posixError("폴더 삭제", p) }
                case FTS_DNR, FTS_ERR, FTS_NS:
                    // exFAT 등에서는 파일을 지우면 짝인 "._" 파일이 함께 사라진다
                    if ent.pointee.fts_errno == ENOENT { continue }
                    throw posixError("삭제할 항목 읽기", p, code: ent.pointee.fts_errno)
                default:
                    if unlink(p) != 0 && errno != ENOENT { throw posixError("삭제", p) }
                }
                done += 1
                if done % 200 == 0 { reporter?.update(itemsDone: done, currentPath: p) }
            }
        }
        reporter?.update(itemsDone: done)
    }

    static func guardDeletable(_ path: String) throws {
        let components = (path as NSString).pathComponents
        var forbidden = path == "/" || !path.hasPrefix("/") || components.count < 3
        if VolumeInfo.mountPoint(of: path) == path { forbidden = true }
        let homes = [Paths.userHome, NSHomeDirectory()]
        if homes.contains(where: { Paths.isSame($0, path) }) { forbidden = true }
        if PathPolicy.standard().isProtectedExact(path) { forbidden = true }
        if forbidden {
            throw LKError.invalidState("안전을 위해 이 위치는 지우지 않습니다: \(path)")
        }
    }
}
