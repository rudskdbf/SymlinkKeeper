import Darwin
import Foundation
import Testing
@testable import LinkKeeperCore

@Suite("옮기고 링크 남기기")
final class MoveTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    @Test("정상: 복사·검증 후 원본 자리에 절대경로 링크, 내용·권한·확장 속성 보존")
    func moveSucceeds() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)

        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        #expect(!plan.isBlocked, "\(plan.issues)")
        #expect(plan.issues.contains { $0.code == "sameVolume" })
        let result = try MoveAndLinkOperation.execute(plan)

        #expect(Paths.isSymlink(source))
        #expect(SymlinkOps.rawDestination(of: source) == dest + "/Samples")
        #expect(try fingerprint(dest + "/Samples") == before)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
        #expect(contents(of: dest) == ["Samples"])
        #expect(result.leftoverPath == nil)
        #expect(result.record.kind == .moved)
        #expect(result.record.fileCount == plan.fileCount)
        // 링크를 통해 원래 경로로 그대로 읽힘
        #expect(FileManager.default.fileExists(atPath: source + "/nested/a/b/c/deep.txt"))
    }

    @Test("정상: 해시 검증 옵션, 단일 파일")
    func moveSingleFileWithHash() throws {
        let file = box.path("song.wav")
        try box.writeRandom(file, bytes: 1_000_000)
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(file)
        let plan = try MoveAndLinkOperation.plan(source: file, destinationDirectory: dest, policy: box.policy)
        _ = try MoveAndLinkOperation.execute(plan, options: TransferOptions(hashVerify: true))
        #expect(Paths.isSymlink(file))
        #expect(try fingerprint(dest + "/song.wav") == before)
    }

    @Test("VM 디스크 같은 sparse 파일: 빈 구간을 유지하고, 공간 검사는 실제 사용량 기준")
    func sparseFiles() throws {
        let vm = try box.mkdir("VM.bundle-like")
        let disk = vm + "/disk.img"
        FileManager.default.createFile(atPath: disk, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: disk))
        try handle.write(contentsOf: Data(repeating: 0x5A, count: 64 * 1024))
        try handle.seek(toOffset: 4 * 1024 * 1024 * 1024 - 64 * 1024)   // 4GB 끝부분에만 데이터
        try handle.write(contentsOf: Data(repeating: 0xA5, count: 64 * 1024))
        try handle.close()
        let logical: Int64 = 4 * 1024 * 1024 * 1024
        let allocatedBefore = Int64(Paths.statInfo(disk)!.st_blocks) * 512
        #expect(Int64(Paths.statInfo(disk)!.st_size) == logical)
        #expect(allocatedBefore < 16 * 1024 * 1024, "테스트 환경이 sparse 파일을 지원해야 함")

        let dest = try box.mkdir("SSD")
        let plan = try MoveAndLinkOperation.plan(source: vm, destinationDirectory: dest, policy: box.policy)
        #expect(plan.totalBytes == logical)
        #expect(plan.allocatedBytes < 16 * 1024 * 1024)
        #expect(plan.requiredBytes < 512 * 1024 * 1024, "겉보기 4GB가 아니라 실제 사용량 + 여유분만 필요")

        _ = try MoveAndLinkOperation.execute(plan, options: TransferOptions(hashVerify: true))
        let moved = dest + "/VM.bundle-like/disk.img"
        let st = Paths.statInfo(moved)!
        #expect(Int64(st.st_size) == logical)
        #expect(Int64(st.st_blocks) * 512 < 16 * 1024 * 1024, "복사본도 빈 구간이 비어 있어야 함")

        // 되돌릴 때도 sparse 유지
        let restore = try RestoreOperation.plan(linkPath: vm, policy: box.policy)
        _ = try RestoreOperation.execute(restore)
        #expect(Int64(Paths.statInfo(disk)!.st_blocks) * 512 < 16 * 1024 * 1024)
        #expect(Int64(Paths.statInfo(disk)!.st_size) == logical)
    }

    @Test("빈 구간이 잘게 흩어진 VM 디스크(rootfs.img 같은)도 빠르고 정확하게 복사")
    func fragmentedSparse() throws {
        let vm = try box.mkdir("claudevm.bundle-like")
        let image = vm + "/rootfs.img"
        FileManager.default.createFile(atPath: image, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: image))
        // 64KB 데이터 + 64KB 빈 구간을 반복 (구간 4096개) + 뒤쪽에 큰 빈 구간
        var pattern = Data(count: 64 * 1024)
        for index in 0..<4096 {
            pattern.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
            try handle.seek(toOffset: UInt64(index) * 128 * 1024)
            try handle.write(contentsOf: pattern)
        }
        try handle.truncate(atOffset: 2 * 1024 * 1024 * 1024)
        try handle.close()

        let dest = try box.mkdir("SSD")
        let plan = try MoveAndLinkOperation.plan(source: vm, destinationDirectory: dest, policy: box.policy)
        let started = Date()
        _ = try MoveAndLinkOperation.execute(plan, options: TransferOptions(hashVerify: true))
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 30, "구간이 잘게 쪼개진 파일에서 느려지면 안 됨 (\(elapsed)초)")
        let moved = Paths.statInfo(dest + "/claudevm.bundle-like/rootfs.img")!
        #expect(Int64(moved.st_size) == 2 * 1024 * 1024 * 1024)
        // 앞쪽 512MB는 데이터로 채워질 수 있지만, 뒤쪽 1.5GB 빈 구간은 비어 있어야 함
        #expect(Int64(moved.st_blocks) * 512 < 700 * 1024 * 1024)
    }

    @Test("큰 일반 파일 복사 속도")
    func denseSpeed() throws {
        let folder = try box.mkdir("Big")
        try box.writeRandom(folder + "/a.bin", bytes: 256 * 1024 * 1024)
        let before = try fingerprint(folder)
        let dest = try box.mkdir("SSD")
        let plan = try MoveAndLinkOperation.plan(source: folder, destinationDirectory: dest, policy: box.policy)
        let started = Date()
        _ = try MoveAndLinkOperation.execute(plan)
        let elapsed = Date().timeIntervalSince(started)
        print("256MB 복사·검증: \(String(format: "%.2f", elapsed))초")
        #expect(elapsed < 20)
        #expect(try fingerprint(dest + "/Big") == before)
    }

    @Test("두 단계 옮기기 (복사는 사용자, 링크 교체는 관리자): 결과가 한 번에 옮긴 것과 같음")
    func twoPhaseMove() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        let manifest = try MoveAndLinkOperation.copyToTarget(plan)
        #expect(Paths.isRealDirectory(source))   // 1단계에서는 원본을 건드리지 않음
        let leftover = try MoveAndLinkOperation.swapInLink(sourcePath: plan.sourcePath, finalTargetPath: plan.finalTargetPath,
                                                           asidePath: plan.asidePath, manifest: manifest, policy: box.policy)
        #expect(leftover == nil)
        let record = try MoveAndLinkOperation.finishedRecord(plan, manifest: manifest)
        #expect(record.targetPath == dest + "/Samples")
        #expect(SymlinkOps.rawDestination(of: source) == dest + "/Samples")
        #expect(try fingerprint(dest + "/Samples") == before)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
    }

    @Test("두 단계 옮기기: 2단계 실패 시 원본 제자리, 복사본은 정리", arguments: [FaultPoint.beforeAside, .beforeSymlink, .afterSymlink])
    func twoPhaseRollback(point: FaultPoint) throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        let manifest = try MoveAndLinkOperation.copyToTarget(plan)
        #expect(throws: LKError.self) {
            try MoveAndLinkOperation.swapInLink(sourcePath: plan.sourcePath, finalTargetPath: plan.finalTargetPath,
                                                asidePath: plan.asidePath, manifest: manifest, policy: box.policy,
                                                cancel: nil, faults: .fail(point))
        }
        #expect(try fingerprint(source) == before)
        #expect(MoveAndLinkOperation.discardCopy(plan) == nil)
        #expect(contents(of: dest).isEmpty)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
    }

    @Test("두 단계 옮기기: 단계 사이에 원본이 바뀌면 링크로 바꾸지 않음")
    func twoPhaseSourceChanged() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        let manifest = try MoveAndLinkOperation.copyToTarget(plan)
        try Data("new".utf8).write(to: URL(fileURLWithPath: source + "/added.wav"))
        #expect(throws: LKError.self) {
            try MoveAndLinkOperation.swapInLink(sourcePath: plan.sourcePath, finalTargetPath: plan.finalTargetPath,
                                                asidePath: plan.asidePath, manifest: manifest, policy: box.policy)
        }
        #expect(Paths.isRealDirectory(source))
        #expect(FileManager.default.fileExists(atPath: source + "/added.wav"))
    }

    @Test("실패 지점마다 원래 상태로 되돌림", arguments: [
        FaultPoint.copyFile(0), .copyFile(2), .afterCopy, .afterVerify, .beforeAside, .beforeSymlink, .afterSymlink,
    ])
    func rollbackAtEveryStep(point: FaultPoint) throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)

        #expect(throws: LKError.self) {
            try MoveAndLinkOperation.execute(plan, options: options(.fail(point)))
        }
        #expect(!Paths.isSymlink(source))
        #expect(try fingerprint(source) == before)
        #expect(contents(of: dest).isEmpty)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
    }

    @Test("원본 삭제 실패 시: 링크는 정상, 남은 항목 경로를 알려줌")
    func leftoverWhenDeleteFails() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        let result = try MoveAndLinkOperation.execute(plan, options: options(.fail(.deleteOld)))
        #expect(Paths.isSymlink(source))
        #expect(result.leftoverPath == plan.asidePath)
        #expect(Paths.existsNoFollow(plan.asidePath))
    }

    @Test("취소하면 원본 그대로", arguments: [OperationPhase.copying, .verifying, .finalizing])
    func cancelKeepsSource(phase: OperationPhase) throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        let token = CancellationToken()
        do {
            _ = try MoveAndLinkOperation.execute(plan, progress: { p in
                if p.phase == phase { token.cancel() }
            }, cancel: token)
            Issue.record("취소되지 않음")
        } catch let error as LKError {
            #expect(error.isCancellation)
        }
        #expect(try fingerprint(source) == before)
        #expect(contents(of: dest).isEmpty)
    }

    @Test("복사 중에 원본이 바뀌면 지우지 않고 되돌림")
    func sourceChangedDuringCopy() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        var faults = FaultInjector()
        faults.onPoint = { point in
            if point == .afterVerify {
                try? Data("new take".utf8).write(to: URL(fileURLWithPath: source + "/new.wav"))
            }
        }
        do {
            _ = try MoveAndLinkOperation.execute(plan, options: options(faults))
            Issue.record("실패해야 함")
        } catch let LKError.rolledBack(reason, problems) {
            #expect(reason.contains("원본이 바뀌었습니다"))
            #expect(problems.isEmpty)
        }
        #expect(!Paths.isSymlink(source))
        #expect(FileManager.default.fileExists(atPath: source + "/new.wav"))
        #expect(contents(of: dest).isEmpty)
    }

    @Test("복사본이 손상되면 검증에서 잡고 되돌림")
    func corruptedCopyDetected() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        var faults = FaultInjector()
        let temp = plan.tempCopyPath
        faults.onPoint = { point in
            if point == .afterCopy { truncate(temp + "/big.bin", 10) }
        }
        do {
            _ = try MoveAndLinkOperation.execute(plan, options: options(faults))
            Issue.record("실패해야 함")
        } catch let LKError.rolledBack(reason, _) {
            #expect(reason.contains("검증 실패"))
        }
        #expect(try fingerprint(source) == before)
        #expect(contents(of: dest).isEmpty)
    }

    @Test("내용까지 바뀐(크기 같음) 복사본은 해시 검증에서 잡음")
    func hashCatchesSameSizeCorruption() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        var faults = FaultInjector()
        let temp = plan.tempCopyPath
        faults.onPoint = { point in
            if point == .afterCopy, let handle = FileHandle(forWritingAtPath: temp + "/big.bin") {
                try? handle.seek(toOffset: 1000)
                handle.write(Data(repeating: 0xAB, count: 16))
                try? handle.close()
            }
        }
        #expect(throws: LKError.self) {
            try MoveAndLinkOperation.execute(plan, options: options(faults, hash: true))
        }
        #expect(!Paths.isSymlink(source))
    }

    @Test("사전 검사: 막아야 하는 경우들")
    func preflightBlocks() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")

        // 이미 링크
        symlink(source, box.path("already-link"))
        var plan = try MoveAndLinkOperation.plan(source: box.path("already-link"), destinationDirectory: dest, policy: box.policy)
        #expect(plan.issues.contains { $0.code == "alreadyLink" })

        // 대상이 원본 안
        plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: source + "/nested", policy: box.policy)
        #expect(plan.issues.contains { $0.code == "destInsideSource" })

        // 같은 이름 존재
        try box.mkdir("SSD2/Samples")
        plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: box.path("SSD2"), policy: box.policy)
        #expect(plan.issues.contains { $0.code == "nameTaken" })

        // 앱 번들 내부
        try box.mkdir("Fake.app/Contents/Resources/Stuff")
        plan = try MoveAndLinkOperation.plan(source: box.path("Fake.app/Contents/Resources/Stuff"), destinationDirectory: dest, policy: box.policy)
        #expect(plan.issues.contains { $0.code == "insideBundle" })

        // 플러그인 번들 내부, 플러그인 자체는 경고만
        try box.mkdir("Synth.vst3/Contents/Resources")
        plan = try MoveAndLinkOperation.plan(source: box.path("Synth.vst3/Contents/Resources"), destinationDirectory: dest, policy: box.policy)
        #expect(plan.issues.contains { $0.code == "insideBundle" })
        plan = try MoveAndLinkOperation.plan(source: box.path("Synth.vst3"), destinationDirectory: dest, policy: box.policy)
        #expect(!plan.isBlocked)
        #expect(plan.issues.contains { $0.code == "plugin" })

        // 시스템 폴더, 홈 폴더 자체, 볼륨 루트
        plan = try MoveAndLinkOperation.plan(source: "/System/Library/Fonts", destinationDirectory: dest)
        #expect(plan.issues.contains { $0.code == "system" })
        plan = try MoveAndLinkOperation.plan(source: Paths.userHome + "/Documents", destinationDirectory: dest)
        #expect(plan.issues.contains { $0.code == "protected" })
        plan = try MoveAndLinkOperation.plan(source: box.path("home"), destinationDirectory: dest, policy: box.policy)
        #expect(plan.issues.contains { $0.code == "protected" })

        // 대상이 시스템 영역
        plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: "/System/Library", policy: box.policy)
        #expect(plan.issues.contains { $0.code == "destSystem" })

        // 없는 원본
        plan = try MoveAndLinkOperation.plan(source: box.path("nope"), destinationDirectory: dest, policy: box.policy)
        #expect(plan.issues.contains { $0.code == "missing" })
    }

    @Test("사전 검사: 잠긴 파일은 막음, iCloud 폴더는 경고")
    func lockedAndCaution() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        chflags(source + "/Kick 01.wav", UInt32(UF_IMMUTABLE))
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        #expect(plan.issues.contains { $0.code == "locked" })
        chflags(source + "/Kick 01.wav", 0)

        let icloud = try box.mkdir("home/Library/Mobile Documents/com~apple~CloudDocs/Stuff")
        let cautionPlan = try MoveAndLinkOperation.plan(source: icloud, destinationDirectory: dest, policy: box.policy)
        #expect(cautionPlan.issues.contains { $0.code == "caution" })
        #expect(!cautionPlan.isBlocked)
    }

    @Test("쓰기 권한 없는 위치는 관리자 권한 필요로 표시")
    func privilegeDetection() throws {
        let parent = try box.mkdir("locked-parent")
        let source = try box.makeSampleLibrary("locked-parent/Lib")
        let dest = try box.mkdir("SSD")
        chmod(parent, 0o555)
        defer { chmod(parent, 0o755) }
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        #expect(plan.requiresPrivilege)
        #expect(plan.issues.contains { $0.code == "privilege" })
        // 권한 없이 실행하면 원본은 그대로 두고 실패
        #expect(throws: LKError.self) { try MoveAndLinkOperation.execute(plan) }
        #expect(!Paths.isSymlink(source))
        #expect(contents(of: dest).isEmpty)
    }
}
