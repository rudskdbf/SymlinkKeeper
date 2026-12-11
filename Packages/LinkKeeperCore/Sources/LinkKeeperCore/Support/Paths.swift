import Darwin
import Foundation

public enum Paths {
    public static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public static func expand(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardized.path
    }

    /// 부모 폴더까지만 실제 경로로 바꾸고 마지막 구성 요소는 따라가지 않는다 (링크 자체를 가리키도록).
    public static func canonical(_ path: String) -> String {
        let standardized = expand(path)
        if standardized == "/" { return "/" }
        guard let parent = realPath(self.parent(standardized)) else { return standardized }
        return join(parent, name(standardized))
    }

    /// 폴더 경로를 끝까지 실제 경로로 바꾼다 (대상 폴더용).
    public static func canonicalDirectory(_ path: String) -> String {
        realPath(expand(path)) ?? canonical(path)
    }

    public static func join(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/" + name : directory + "/" + name
    }

    public static func parent(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    public static func name(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// APFS 기본값(대소문자·유니코드 정규화 무시)에 맞춘 비교용 키.
    public static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// a가 b와 같거나 b의 상위 폴더인가.
    public static func isSameOrAncestor(_ a: String, of b: String) -> Bool {
        let ka = key(a), kb = key(b)
        if ka == kb || ka == "/" { return true }
        return kb.hasPrefix(ka + "/")
    }

    public static func isSame(_ a: String, _ b: String) -> Bool {
        key(a) == key(b)
    }

    public static func lstatInfo(_ path: String) -> stat? {
        var st = stat()
        return Darwin.lstat(path, &st) == 0 ? st : nil
    }

    public static func statInfo(_ path: String) -> stat? {
        var st = stat()
        return stat(path, &st) == 0 ? st : nil
    }

    public static func existsNoFollow(_ path: String) -> Bool {
        lstatInfo(path) != nil
    }

    public static func isSymlink(_ path: String) -> Bool {
        guard let st = lstatInfo(path) else { return false }
        return isSymlink(st)
    }

    public static func isSymlink(_ st: stat) -> Bool { (st.st_mode & S_IFMT) == S_IFLNK }
    public static func isDirectory(_ st: stat) -> Bool { (st.st_mode & S_IFMT) == S_IFDIR }

    /// 링크를 따라가지 않고 실제 폴더인지.
    public static func isRealDirectory(_ path: String) -> Bool {
        guard let st = lstatInfo(path) else { return false }
        return isDirectory(st)
    }

    public static func isWritableDirectory(_ path: String) -> Bool {
        access(path, W_OK | X_OK) == 0
    }

    public static var isRoot: Bool { geteuid() == 0 }

    public static var userHome: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).lowercased()
    }

    /// 대상에 같은 이름이 있으면 실패하는 원자적 이름 변경 (같은 볼륨 안에서만).
    static func renameExclusive(_ from: String, _ to: String) throws {
        if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return }
        var code = errno
        // exFAT·FAT 등은 RENAME_EXCL을 지원하지 않으므로 확인 후 일반 rename
        if code == ENOTSUP || code == EINVAL {
            guard !existsNoFollow(to) else {
                throw posixError("이름 변경(\(name(from)) → \(name(to)))", to, code: EEXIST)
            }
            if rename(from, to) == 0 { return }
            code = errno
        }
        throw posixError("이름 변경(\(name(from)) → \(name(to)))", to, code: code)
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
