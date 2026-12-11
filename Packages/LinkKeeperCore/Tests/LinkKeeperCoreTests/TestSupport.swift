import CryptoKit
import Darwin
import Foundation
@testable import LinkKeeperCore

/// 테스트마다 새로 만드는 임시 폴더. 끝나면 권한을 풀고 지운다.
final class Sandbox {
    let root: String

    init() throws {
        let base = Paths.realPath(NSTemporaryDirectory())! + "/lk-tests"
        root = base + "/" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/home", withIntermediateDirectories: true)
    }

    deinit {
        Sandbox.forceRemove(root)
    }

    static func forceRemove(_ path: String) {
        shell("/usr/bin/chflags", "-R", "nouchg", path)
        shell("/bin/chmod", "-R", "u+rwx", path)
        try? FileManager.default.removeItem(atPath: path)
    }

    func path(_ relative: String) -> String { root + "/" + relative }

    func mkdir(_ relative: String) throws -> String {
        let p = path(relative)
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }

    var policy: PathPolicy {
        var policy = PathPolicy.standard(home: path("home"))
        policy.protectedTrees.removeAll { ["/private", "/var", "/tmp"].contains($0) }
        return policy
    }

    /// 음악 샘플 폴더 흉내: 중첩 폴더, 빈 폴더, 한글(NFD) 이름, 내부 상대 링크, 읽기 전용 폴더, 확장 속성, 큰 파일.
    @discardableResult
    func makeSampleLibrary(_ relative: String = "Samples") throws -> String {
        let root = try mkdir(relative)
        try writeRandom(root + "/Kick 01.wav", bytes: 300_000)
        let korean = "한글 폴더".decomposedStringWithCanonicalMapping
        try FileManager.default.createDirectory(atPath: root + "/" + korean, withIntermediateDirectories: true)
        try writeRandom(root + "/" + korean + "/" + "스네어.wav".decomposedStringWithCanonicalMapping, bytes: 120_000)
        try FileManager.default.createDirectory(atPath: root + "/empty", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/nested/a/b/c", withIntermediateDirectories: true)
        try Data("deep".utf8).write(to: URL(fileURLWithPath: root + "/nested/a/b/c/deep.txt"))
        try writeRandom(root + "/big.bin", bytes: 6 * 1024 * 1024)
        symlink("Kick 01.wav", root + "/kick-link")
        symlink("/nonexistent/broken", root + "/broken-link")
        let value = Array("hello-xattr".utf8)
        setxattr(root + "/Kick 01.wav", "com.example.test", value, value.count, 0, 0)
        try FileManager.default.createDirectory(atPath: root + "/readonly", withIntermediateDirectories: true)
        try Data("ro".utf8).write(to: URL(fileURLWithPath: root + "/readonly/file.txt"))
        chmod(root + "/readonly", 0o555)
        try Data(".hidden".utf8).write(to: URL(fileURLWithPath: root + "/.DS_Store"))
        return root
    }

    func writeRandom(_ path: String, bytes: Int) throws {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, bytes) }
        try data.write(to: URL(fileURLWithPath: path))
    }
}

/// 트리 전체의 지문: 경로·종류·권한·내용 해시·링크 대상·확장 속성.
func fingerprint(_ root: String) throws -> [String: String] {
    let manifest = try TreeScanner.scan(root)
    var result: [String: String] = [:]
    for entry in manifest.entries {
        let p = entry.relPath.isEmpty ? root : root + "/" + entry.relPath
        let st = Paths.lstatInfo(p)!
        var line = "\(entry.type.rawValue) mode=\(String(st.st_mode & 0o7777, radix: 8))"
        switch entry.type {
        case .file:
            let data = try Data(contentsOf: URL(fileURLWithPath: p))
            line += " sha=" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            line += " mtime=\(entry.mtimeSec)"
        case .symlink:
            line += " -> \(entry.linkDestination ?? "")"
        default:
            break
        }
        line += " xattr=" + xattrs(p).joined(separator: ",")
        result[entry.relPath] = line
    }
    return result
}

func xattrs(_ path: String) -> [String] {
    let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
    guard size > 0 else { return [] }
    var buffer = [CChar](repeating: 0, count: size)
    listxattr(path, &buffer, size, XATTR_NOFOLLOW)
    let names = buffer.split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    return names.sorted().map { name in
        let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        var value = [UInt8](repeating: 0, count: max(length, 0))
        getxattr(path, name, &value, value.count, 0, XATTR_NOFOLLOW)
        return name + "=" + String(decoding: value, as: UTF8.self)
    }
}

func contents(of directory: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
}

@discardableResult
func shell(_ launchPath: String, _ arguments: String...) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: launchPath)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try? process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

extension FaultInjector {
    static func fail(_ points: FaultPoint...) -> FaultInjector { FaultInjector(points: Set(points)) }
    static func crash(_ point: FaultPoint) -> FaultInjector { FaultInjector(points: [point], crash: true) }
}

func options(_ faults: FaultInjector?, hash: Bool = false, deleteOld: Bool = true) -> TransferOptions {
    var options = TransferOptions(hashVerify: hash, deleteOld: deleteOld)
    options.faults = faults
    return options
}
