import Darwin
import Foundation
import Testing
@testable import LinkKeeperCore

/// 실제 외장 디스크 흉내: 디스크 이미지를 만들어 /Volumes에 붙였다 뗐다 한다.
/// 느리고 hdiutil이 필요하므로 LK_VOLUME_TESTS=1 일 때만 실행.
@Suite("디스크 이미지로 외장 디스크 흉내", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["LK_VOLUME_TESTS"] == "1"))
final class VolumeTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    struct DiskImage {
        let imagePath: String
        let name: String
        var mountPoint: String

        static func create(in box: Sandbox, fileSystem: String) throws -> DiskImage {
            let name = "LK\(UUID().uuidString.prefix(6))" // exFAT 볼륨 이름은 11자 이하
            let base = box.path(name)
            // exFAT은 sparse 이미지를 만들 수 없어서 일반 이미지로
            let sparse = fileSystem == "APFS"
            let created = shell("/usr/bin/hdiutil", "create", "-size", "600m", "-type", sparse ? "SPARSE" : "UDIF",
                                "-fs", fileSystem, "-volname", name, base)
            guard created.status == 0 else { throw LKError.invalidState("hdiutil create 실패: \(created.output)") }
            var image = DiskImage(imagePath: base + (sparse ? ".sparseimage" : ".dmg"), name: name, mountPoint: "")
            try image.attach()
            return image
        }

        mutating func attach() throws {
            let result = shell("/usr/bin/hdiutil", "attach", "-nobrowse", "-plist", imagePath)
            guard result.status == 0,
                  let plist = try PropertyListSerialization.propertyList(from: Data(result.output.utf8), format: nil) as? [String: Any],
                  let entities = plist["system-entities"] as? [[String: Any]],
                  let mount = entities.compactMap({ $0["mount-point"] as? String }).first else {
                throw LKError.invalidState("hdiutil attach 실패: \(result.output)")
            }
            mountPoint = mount
        }

        func detach() {
            shell("/usr/bin/hdiutil", "detach", mountPoint, "-force")
        }
    }

    @Test("APFS 외장 디스크: 옮기기 → 분리 시 '디스크 연결 안 됨' → 다시 연결 시 정상 → 되돌리기")
    func apfsRoundTrip() throws {
        var disk = try DiskImage.create(in: box, fileSystem: "APFS")
        defer { disk.detach() }
        #expect(disk.mountPoint.hasPrefix("/Volumes/"))

        let source = try box.makeSampleLibrary()
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: disk.mountPoint, policy: box.policy)
        #expect(!plan.isBlocked, "\(plan.issues)")
        #expect(!plan.issues.contains { $0.code == "sameVolume" })
        #expect(!plan.issues.contains { $0.code == "filesystem" })
        let result = try MoveAndLinkOperation.execute(plan, options: TransferOptions(hashVerify: true))
        #expect(try fingerprint(disk.mountPoint + "/Samples") == before)
        #expect(result.record.targetVolume?.name == disk.name)
        #expect(LinkHealthChecker.check(result.record) == .ok)

        disk.detach()
        #expect(LinkHealthChecker.check(result.record) == .volumeDisconnected(volumeName: disk.name))
        // 디스크가 없으면 되돌리기는 막힘
        let blocked = try RestoreOperation.plan(linkPath: source, policy: box.policy)
        #expect(blocked.issues.contains { $0.code == "targetUnavailable" })

        try disk.attach()
        #expect(LinkHealthChecker.check(result.record) == .ok)

        // 진짜 없는 원본 vs 연결 안 됨 구분
        try FileManager.default.moveItem(atPath: disk.mountPoint + "/Samples", toPath: disk.mountPoint + "/Samples-renamed")
        #expect(LinkHealthChecker.check(result.record) == .targetMissing)
        try FileManager.default.moveItem(atPath: disk.mountPoint + "/Samples-renamed", toPath: disk.mountPoint + "/Samples")

        let restore = try RestoreOperation.plan(linkPath: source, expectedTarget: result.record.targetPath, policy: box.policy)
        #expect(!restore.isBlocked, "\(restore.issues)")
        _ = try RestoreOperation.execute(restore)
        #expect(Paths.isRealDirectory(source))
        #expect(try fingerprint(source) == before)
        #expect(!Paths.existsNoFollow(disk.mountPoint + "/Samples"))
    }

    @Test("SSD 교체: 데이터를 새 디스크로 옮기고 링크 갱신")
    func swapDisks() throws {
        let oldDisk = try DiskImage.create(in: box, fileSystem: "APFS")
        defer { oldDisk.detach() }
        let newDisk = try DiskImage.create(in: box, fileSystem: "APFS")
        defer { newDisk.detach() }
        let source = try box.makeSampleLibrary()
        let before = try fingerprint(source)
        _ = try MoveAndLinkOperation.execute(try MoveAndLinkOperation.plan(source: source, destinationDirectory: oldDisk.mountPoint, policy: box.policy))
        let plan = try RetargetOperation.planMove(linkPath: source, newDirectory: newDisk.mountPoint, policy: box.policy)
        #expect(!plan.isBlocked, "\(plan.issues)")
        let result = try RetargetOperation.executeMove(plan)
        #expect(result.newTarget == newDisk.mountPoint + "/Samples")
        #expect(try fingerprint(newDisk.mountPoint + "/Samples") == before)
        #expect(!Paths.existsNoFollow(oldDisk.mountPoint + "/Samples"))
    }

    @Test("600MB 외장 디스크에 겉보기 4GB짜리 sparse VM 디스크를 옮김 (빈 구간 유지가 안 되면 공간 부족으로 실패함)")
    func sparseAcrossVolumes() throws {
        let disk = try DiskImage.create(in: box, fileSystem: "APFS")
        defer { disk.detach() }
        let vm = try box.mkdir("VM")
        let image = vm + "/disk.img"
        FileManager.default.createFile(atPath: image, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: image))
        try handle.write(contentsOf: Data(repeating: 1, count: 1024 * 1024))
        try handle.truncate(atOffset: 4 * 1024 * 1024 * 1024)
        try handle.close()

        let plan = try MoveAndLinkOperation.plan(source: vm, destinationDirectory: disk.mountPoint, policy: box.policy)
        #expect(!plan.isBlocked, "\(plan.issues)")
        _ = try MoveAndLinkOperation.execute(plan)
        let moved = Paths.statInfo(disk.mountPoint + "/VM/disk.img")!
        #expect(Int64(moved.st_size) == 4 * 1024 * 1024 * 1024)
        #expect(Int64(moved.st_blocks) * 512 < 32 * 1024 * 1024)
    }

    @Test("exFAT 디스크: 경고를 띄우고, 보존이 안 되면 검증에서 잡아 원본을 지키는지")
    func exfat() throws {
        let disk = try DiskImage.create(in: box, fileSystem: "ExFAT")
        defer { disk.detach() }
        let source = try box.makeSampleLibrary()
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: disk.mountPoint, policy: box.policy)
        #expect(plan.issues.contains { $0.code == "filesystem" })
        do {
            let result = try MoveAndLinkOperation.execute(plan)
            print("exFAT 결과: 성공 → \(result.record.targetPath)")
            #expect(Paths.isSymlink(source))
            // 내용(해시)은 같아야 함. 권한·확장 속성은 exFAT 특성상 다를 수 있음
            let after = try TreeScanner.scan(disk.mountPoint + "/Samples")
            #expect(try TreeScanner.scan(Paths.realPath(source)!).difference(to: after, copyCheck: true) == nil)
        } catch {
            print("exFAT 결과: 실패 후 되돌림 → \(describe(error))")
            #expect(!Paths.isSymlink(source))
            #expect(try fingerprint(source) == before)
            #expect(contents(of: disk.mountPoint).filter { $0.contains(".lk-") }.isEmpty)
        }
    }
}
