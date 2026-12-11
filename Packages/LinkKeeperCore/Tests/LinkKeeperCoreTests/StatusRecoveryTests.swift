import Darwin
import Foundation
import Testing
@testable import LinkKeeperCore

@Suite("상태 검사 · 스캔 · 기록 · 복구 · 헬퍼")
final class StatusRecoveryTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    // MARK: 상태

    @Test("상태: 정상 / 원본 없음 / 링크 없어짐 / 링크가 아님 / 다른 곳을 가리킴")
    func healthStates() throws {
        let target = try box.mkdir("SSD/Lib")
        let link = box.path("Lib")
        symlink(target, link)
        var record = LinkRecord(linkPath: link, targetPath: target, kind: .moved, isDirectory: true,
                                targetVolume: VolumeInfo.of(path: target))
        #expect(LinkHealthChecker.check(record) == .ok)

        try FileManager.default.moveItem(atPath: target, toPath: target + "-moved")
        #expect(LinkHealthChecker.check(record) == .targetMissing)

        record.targetPath = box.path("elsewhere")
        if case .pointsElsewhere = LinkHealthChecker.check(record) {} else { Issue.record("pointsElsewhere 기대") }

        unlink(link)
        #expect(LinkHealthChecker.check(record) == .linkMissing)

        try box.mkdir("Lib")
        #expect(LinkHealthChecker.check(record) == .notASymlink)
    }

    @Test("상태: 연결 안 된 외장 디스크와 진짜 없는 원본을 구분")
    func disconnectedVolume() throws {
        let link = box.path("Kontakt")
        let target = "/Volumes/LKNoSuchDisk-\(UUID().uuidString.prefix(6))/Libraries/Kontakt"
        symlink(target, link)
        let volume = VolumeInfo(mountPath: (target as NSString).pathComponents.prefix(3).joined(separator: "/").replacingOccurrences(of: "//", with: "/"),
                                name: "LKNoSuchDisk", uuid: "11111111-2222-3333-4444-555555555555",
                                fileSystemType: "apfs", isInternal: false)
        let record = LinkRecord(linkPath: link, targetPath: target, kind: .moved, isDirectory: true, targetVolume: volume)
        #expect(LinkHealthChecker.check(record) == .volumeDisconnected(volumeName: "LKNoSuchDisk"))

        // 같은 UUID의 디스크가 다른 경로로 붙은 상황
        let remount = try box.mkdir("FakeMount")
        try box.mkdir("FakeMount/Libraries/Kontakt")
        var moved = volume
        moved.mountPath = remount
        let mounted = MountedVolumes(volumes: [moved])
        #expect(LinkHealthChecker.check(record, mounted: mounted) == .volumeRemounted(suggestedPath: remount + "/Libraries/Kontakt"))

        // 같은 경로에 다른 디스크(UUID 다름)
        var other = volume
        other.uuid = "99999999-2222-3333-4444-555555555555"
        other.name = "Imposter"
        #expect(LinkHealthChecker.check(record, mounted: MountedVolumes(volumes: [other])) == .differentVolume(volumeName: "Imposter"))

        // 같은 디스크가 연결됐는데 경로가 없음 → 원본 없음
        #expect(LinkHealthChecker.check(record, mounted: MountedVolumes(volumes: [volume])) == .targetMissing)
    }

    // MARK: 스캔

    @Test("스캔: 기존 링크(절대·상대·깨진 링크)를 찾고, 번들 안은 건너뜀")
    func scanner() throws {
        let lib = try box.makeSampleLibrary()
        symlink(lib, box.path("abs-link"))
        try box.mkdir("Some.app/Contents")
        symlink("/tmp", box.path("Some.app/Contents/inner-link"))
        let found = try SymlinkScanner.scan(directory: box.root)
        let names = Set(found.map { Paths.name($0.linkPath) })
        #expect(names.isSuperset(of: ["abs-link", "kick-link", "broken-link"]))
        #expect(!names.contains("inner-link"))
        let relative = found.first { Paths.name($0.linkPath) == "kick-link" }!
        #expect(relative.isRelative)
        #expect(relative.resolvedDestination == lib + "/Kick 01.wav")
        #expect(found.first { Paths.name($0.linkPath) == "broken-link" }?.destinationExists == false)
        let record = LinkRecord.imported(from: found.first { Paths.name($0.linkPath) == "abs-link" }!)
        #expect(record.kind == .imported)
        #expect(LinkHealthChecker.check(record) == .ok)
    }

    // MARK: 기록

    @Test("기록: 저장·불러오기, 백업, 깨진 파일은 덮어쓰지 않음")
    func registry() throws {
        let store = RegistryStore(directory: URL(fileURLWithPath: box.path("support")))
        #expect(try store.load().isEmpty)
        let a = LinkRecord(linkPath: "/a", targetPath: "/Volumes/X/a", kind: .moved, createdAt: Date(timeIntervalSince1970: 1_800_000_000.125), isDirectory: true, sizeBytes: 10)
        try store.upsert(a)
        var b = LinkRecord(linkPath: "/b", targetPath: "/Volumes/X/b", kind: .linkOnly, isDirectory: false)
        try store.upsert(b)
        b.targetPath = "/Volumes/Y/b"
        try store.upsert(b)
        let loaded = try store.load()
        #expect(loaded.count == 2)
        #expect(loaded.first { $0.id == b.id }?.targetPath == "/Volumes/Y/b")
        #expect(loaded.first { $0.id == a.id } == a)
        #expect(FileManager.default.fileExists(atPath: store.backupURL.path))

        try Data("{ broken".utf8).write(to: store.fileURL)
        #expect(throws: LKError.self) { try store.load() }
        #expect(throws: LKError.self) { try store.upsert(a) }
        #expect(String(decoding: try Data(contentsOf: store.fileURL), as: UTF8.self) == "{ broken")
        try store.restoreFromBackup()
        #expect(try store.load().count == 2)
    }

    @Test("기록: 태그 저장, 태그 없는 예전 기록 파일도 읽음")
    func registryTags() throws {
        let store = RegistryStore(directory: URL(fileURLWithPath: box.path("support")))
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let legacy = """
        {"version":1,"records":[{"id":"22BCCD1B-386E-47B3-BB24-59DF989ACB1B","linkPath":"/a","targetPath":"/Volumes/X/a",
        "kind":"moved","createdAt":"2026-10-18T13:51:27.274Z","isDirectory":true}]}
        """
        try Data(legacy.utf8).write(to: store.fileURL)
        var records = try store.load()
        #expect(records.count == 1)
        #expect(records[0].tags.isEmpty)

        records[0].tags = ["샘플", "드럼"]
        try store.save(records)
        #expect(try store.load()[0].tags == ["샘플", "드럼"])
        #expect(LinkRecord.normalizedTag("  앱 ") == "앱")
        #expect(LinkRecord.normalizedTag("   ") == nil)
    }

    // MARK: 복구 (앱이 중간에 죽은 상황)

    @Test("옮기기 중 비정상 종료 → 원본 쪽으로 복구",
          arguments: [FaultPoint.copyFile(2), .afterCopy, .afterVerify, .beforeAside, .beforeSymlink])
    func recoverMoveToOriginal(point: FaultPoint) throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        let entry = JournalEntry(move: plan)
        #expect(throws: LKError.self) { try MoveAndLinkOperation.execute(plan, options: options(.crash(point))) }

        let report = JournalRecovery.recover(entry)
        guard case .returnedToOriginal = report.outcome else {
            Issue.record("원본 복구 기대: \(report.message)")
            return
        }
        #expect(Paths.isRealDirectory(source))
        #expect(try fingerprint(source) == before)
        #expect(contents(of: dest).isEmpty)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
    }

    @Test("옮기기 중 비정상 종료 → 링크까지 만들었으면 완료로 마무리", arguments: [FaultPoint.afterSymlink, .deleteOld])
    func recoverMoveToCompleted(point: FaultPoint) throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        let entry = JournalEntry(move: plan)
        if point == .deleteOld {
            // 삭제 단계 실패는 예외 없이 남은 항목으로 보고되므로, 그 상태를 그대로 복구에 넘긴다
            _ = try MoveAndLinkOperation.execute(plan, options: options(.fail(.deleteOld)))
        } else {
            #expect(throws: LKError.self) { try MoveAndLinkOperation.execute(plan, options: options(.crash(point))) }
        }
        let report = JournalRecovery.recover(entry)
        guard case .moveCompleted(let record) = report.outcome else {
            Issue.record("완료 기대: \(report.message)")
            return
        }
        #expect(record.targetPath == dest + "/Samples")
        #expect(Paths.isSymlink(source))
        #expect(try fingerprint(dest + "/Samples") == before)
        #expect(!Paths.existsNoFollow(plan.asidePath))
    }

    @Test("되돌리기 중 비정상 종료 복구", arguments: [FaultPoint.afterCopy, .beforeSwap, .afterSwap])
    func recoverRestore(point: FaultPoint) throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)
        let move = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        _ = try MoveAndLinkOperation.execute(move)
        let plan = try RestoreOperation.plan(linkPath: source, policy: box.policy)
        let entry = JournalEntry(restore: plan)
        #expect(throws: LKError.self) { try RestoreOperation.execute(plan, options: options(.crash(point))) }

        let report = JournalRecovery.recover(entry)
        switch report.outcome {
        case .returnedToOriginal:
            #expect(point != .afterSwap)
            #expect(Paths.isSymlink(source))
        case .restoreCompleted:
            #expect(point == .afterSwap)
            #expect(Paths.isRealDirectory(source))
            #expect(try fingerprint(source) == before)
        default:
            Issue.record("예상 밖: \(report.message)")
        }
        #expect(try fingerprint(dest + "/Samples") == before)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
    }

    @Test("대상 변경 중 비정상 종료 복구", arguments: [FaultPoint.afterCopy, .beforeRepoint, .afterSymlink])
    func recoverRetarget(point: FaultPoint) throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let newSSD = try box.mkdir("NewSSD")
        let move = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        _ = try MoveAndLinkOperation.execute(move)
        let plan = try RetargetOperation.planMove(linkPath: source, newDirectory: newSSD, policy: box.policy)
        let entry = JournalEntry(retargetMove: plan)
        #expect(throws: LKError.self) { try RetargetOperation.executeMove(plan, options: options(.crash(point))) }

        let report = JournalRecovery.recover(entry)
        switch report.outcome {
        case .returnedToOriginal:
            #expect(point != .afterSymlink)
            #expect(SymlinkOps.rawDestination(of: source) == dest + "/Samples")
            #expect(contents(of: newSSD).isEmpty)
        case .retargetCompleted(_, let newTarget):
            #expect(point == .afterSymlink)
            #expect(newTarget == newSSD + "/Samples")
        default:
            Issue.record("예상 밖: \(report.message)")
        }
    }

    @Test("일지 파일 쓰기·읽기·지우기")
    func journalFiles() throws {
        let journal = OperationJournal(directory: URL(fileURLWithPath: box.path("journal")))
        let source = try box.makeSampleLibrary()
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: try box.mkdir("SSD"), policy: box.policy)
        try journal.begin(JournalEntry(move: plan))
        #expect(journal.pending().map(\.id) == [plan.operationID])
        journal.end(plan.operationID)
        #expect(journal.pending().isEmpty)
    }

    // MARK: 관리자 헬퍼 (권한 없이 같은 경로로 실행해서 요청/응답 배관을 확인)

    @Test("헬퍼: 요청 파일 → 실행 → 결과 파일")
    func privilegedHelperPlumbing() throws {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        // 헬퍼는 표준 정책을 쓰므로 /private 아래 임시 폴더는 막힌다 → 막힘 응답이 제대로 오는지 확인
        let work = try box.mkdir("helper")
        let envelope = PrivilegedEnvelope(
            request: .move(source: source, destinationDirectory: dest, operationID: UUID(), hashVerify: false),
            userHome: box.path("home"),
            progressPath: work + "/progress.json", cancelPath: work + "/cancel", resultPath: work + "/result.json"
        )
        try JSONEncoder().encode(envelope).write(to: URL(fileURLWithPath: work + "/request.json"))
        let status = PrivilegedHelper.run(envelopePath: work + "/request.json")
        #expect(status == 1)
        let response = try JSONDecoder().decode(PrivilegedResponse.self, from: Data(contentsOf: URL(fileURLWithPath: work + "/result.json")))
        #expect(!response.success)
        #expect(response.errorMessage?.contains("시스템 보호 영역") == true)
        #expect(Paths.isRealDirectory(source))

        // 임시 항목 정리 요청은 .lk- 표시가 있는 것만 허용
        let envelope2 = PrivilegedEnvelope(request: .removeLeftover(path: source), userHome: box.path("home"),
                                           progressPath: work + "/p2", cancelPath: work + "/c2", resultPath: work + "/r2.json")
        try JSONEncoder().encode(envelope2).write(to: URL(fileURLWithPath: work + "/request2.json"))
        #expect(PrivilegedHelper.run(envelopePath: work + "/request2.json") == 1)
        #expect(Paths.isRealDirectory(source))
    }

    @Test("헬퍼: 여러 작업을 한 번에 (하나가 실패해도 나머지는 계속)")
    func privilegedBatch() throws {
        let a = try box.makeSampleLibrary("A")
        let b = box.path("Missing")
        let c = try box.mkdir("C")
        try box.writeRandom(c + "/x.bin", bytes: 1000)
        let dest = try box.mkdir("SSD")
        let work = try box.mkdir("helper")
        let requests: [PrivilegedRequest] = [a, b, c].map {
            .move(source: $0, destinationDirectory: dest, operationID: UUID(), hashVerify: false)
        }
        let envelope = PrivilegedEnvelope(request: .batch(requests), userHome: box.path("home"),
                                          progressPath: work + "/p", cancelPath: work + "/c", resultPath: work + "/r")
        // 헬퍼는 표준 정책을 쓰므로 /private 아래 테스트 폴더는 전부 '시스템 보호 영역'으로 막힌다 → 실패가 항목별로 모이는지 확인
        let response = PrivilegedHelper.handle(envelope)
        #expect(response.success)
        #expect(response.records.isEmpty)
        #expect(Set(response.failures.keys) == [a, b, c])
        #expect(response.failures[b]?.contains("원본이 없습니다") == true)
        #expect(Paths.isRealDirectory(a))
    }

    @Test("헬퍼: AppleScript 문자열 이스케이프")
    func appleScriptQuoting() {
        let script = PrivilegedRunner.appleScript(executable: "/Apps/My \"Odd\" App.app/Contents/MacOS/x",
                                                  envelope: "/tmp/a b/req.json", prompt: "암호 \\ 필요")
        #expect(script.contains("set exe to \"/Apps/My \\\"Odd\\\" App.app/Contents/MacOS/x\""))
        #expect(script.contains("quoted form of exe"))
        #expect(script.contains("with prompt \"암호 \\\\ 필요\" with administrator privileges"))
    }
}
