import Darwin
import Foundation
import Testing
@testable import LinkKeeperCore

@Suite("외부 프로그램이 링크를 망가뜨렸을 때 복구")
final class RepairTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    /// 옮겨서 링크를 만든 상태
    private func moved() throws -> (link: String, target: String) {
        let source = try box.makeSampleLibrary()
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: try box.mkdir("SSD"), policy: box.policy)
        let result = try MoveAndLinkOperation.execute(plan)
        return (source, result.record.targetPath)
    }

    /// 업데이트 프로그램 흉내: 링크를 지우고 새 버전(외장 내용 + 변경)을 그 자리에 설치
    private func simulateUpdaterReplacingLink(_ link: String, target: String) throws {
        unlink(link)
        try FileManager.default.copyItem(atPath: target, toPath: link)
        try Data("new version file".utf8).write(to: URL(fileURLWithPath: link + "/added-by-update.txt"))
        try box.writeRandom(link + "/Kick 01.wav", bytes: 310_000)
        try touchFuture(link + "/Kick 01.wav")
    }

    /// 디스크가 빠졌을 때 프로그램이 같은 경로에 폴더를 새로 만든 상황
    private func simulateFolderCreatedWhileDisconnected(_ link: String) throws {
        unlink(link)
        try FileManager.default.createDirectory(atPath: link, withIntermediateDirectories: false)
        try Data("recorded while unplugged".utf8).write(to: URL(fileURLWithPath: link + "/new take.wav"))
        try box.writeRandom(link + "/Kick 01.wav", bytes: 1000)
        try touchFuture(link + "/Kick 01.wav")
    }

    private func touchFuture(_ path: String) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: path)
    }

    private func leftovers() -> [String] {
        (contents(of: box.root) + contents(of: box.path("SSD"))).filter { $0.contains(".lk-") }
    }

    @Test("업데이트가 링크를 덮어씀 → '새 버전으로 교체' 추천·실행, 옛 버전은 백업")
    func replaceWithLocal() throws {
        let (link, target) = try moved()
        try simulateUpdaterReplacingLink(link, target: target)
        let newVersion = try fingerprint(link)
        let oldVersion = try fingerprint(target)

        let plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        #expect(plan.situation == .replacedByItem)
        #expect(plan.recommendedMode == .replaceWithLocal)
        #expect(plan.comparison?.onlyInLocal == ["added-by-update.txt"])
        #expect(plan.comparison?.localNewer == ["Kick 01.wav"])
        #expect(Set(plan.availableModes) == [.replaceWithLocal, .merge, .keepTarget])

        let result = try RepairOperation.execute(plan, mode: .replaceWithLocal)
        #expect(SymlinkOps.rawDestination(of: link) == target)
        #expect(try fingerprint(target) == newVersion)
        #expect(Set(result.backupPaths) == [plan.localBackupPath, plan.previousTargetPath])
        #expect(try fingerprint(plan.previousTargetPath) == oldVersion)
    }

    @Test("백업을 남기지 않으면 깨끗하게 정리")
    func replaceWithoutBackups() throws {
        let (link, target) = try moved()
        try simulateUpdaterReplacingLink(link, target: target)
        let plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        let result = try RepairOperation.execute(plan, mode: .replaceWithLocal, options: RepairOptions(keepBackups: false))
        #expect(result.backupPaths.isEmpty && result.leftovers.isEmpty)
        #expect(leftovers().isEmpty)
    }

    @Test("디스크가 빠진 동안 생긴 폴더 → '합치기' 추천, 외장에만 있던 파일 유지, 덮어쓴 파일 백업")
    func merge() throws {
        let (link, target) = try moved()
        let originalKick = try Data(contentsOf: URL(fileURLWithPath: target + "/Kick 01.wav"))
        try simulateFolderCreatedWhileDisconnected(link)
        let newKick = try Data(contentsOf: URL(fileURLWithPath: link + "/Kick 01.wav"))

        let plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        #expect(plan.recommendedMode == .merge)
        let result = try RepairOperation.execute(plan, mode: .merge)

        #expect(SymlinkOps.rawDestination(of: link) == target)
        #expect(result.copiedFiles == 2)
        #expect(FileManager.default.fileExists(atPath: target + "/new take.wav"))
        #expect(FileManager.default.fileExists(atPath: target + "/big.bin"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: target + "/Kick 01.wav")) == newKick)
        #expect(try Data(contentsOf: URL(fileURLWithPath: plan.mergeBackupPath + "/Kick 01.wav")) == originalKick)
        #expect(result.backupPaths.contains(plan.mergeBackupPath))
    }

    @Test("링크 자리에 생긴 것이 외장보다 새로운 게 없으면 '외장 쪽 유지' 추천")
    func keepTarget() throws {
        let (link, target) = try moved()
        let before = try fingerprint(target)
        unlink(link)
        try FileManager.default.createDirectory(atPath: link, withIntermediateDirectories: false)
        try FileManager.default.copyItem(atPath: target + "/big.bin", toPath: link + "/big.bin")

        let plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        #expect(plan.comparison?.localAddsNothing == true)
        #expect(plan.recommendedMode == .keepTarget)
        let result = try RepairOperation.execute(plan, mode: .keepTarget, options: RepairOptions(keepBackups: false))
        #expect(SymlinkOps.rawDestination(of: link) == target)
        #expect(try fingerprint(target) == before)
        #expect(result.leftovers.isEmpty)
        #expect(leftovers().isEmpty)
    }

    @Test("링크 없어짐 → 다시 만들기, 다른 곳을 가리킴 → 기록대로 되돌리기, 정상이면 막음")
    func relinkCases() throws {
        let (link, target) = try moved()
        var plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        #expect(plan.issues.contains { $0.code == "notBroken" })

        unlink(link)
        plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        #expect(plan.situation == .linkMissing && plan.availableModes == [.recreateLink])
        _ = try RepairOperation.execute(plan, mode: .recreateLink)
        #expect(SymlinkOps.rawDestination(of: link) == target)

        let other = try box.mkdir("Other")
        try SymlinkOps.replaceAtomically(at: link, newTarget: other)
        plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        #expect(plan.situation == .pointsElsewhere && plan.currentDestination == other)
        _ = try RepairOperation.execute(plan, mode: .restoreLink)
        #expect(SymlinkOps.rawDestination(of: link) == target)
    }

    @Test("새 버전으로 교체 중 실패하면 양쪽 모두 그대로",
          arguments: [FaultPoint.copyFile(0), .afterCopy, .beforeAside, .beforeSymlink, .afterSymlink])
    func replaceRollback(point: FaultPoint) throws {
        let (link, target) = try moved()
        try simulateUpdaterReplacingLink(link, target: target)
        let local = try fingerprint(link), external = try fingerprint(target)
        let plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        var options = RepairOptions()
        options.faults = .fail(point)
        #expect(throws: LKError.self) { try RepairOperation.execute(plan, mode: .replaceWithLocal, options: options) }
        #expect(!Paths.isSymlink(link))
        #expect(try fingerprint(link) == local)
        #expect(try fingerprint(target) == external)
        #expect(leftovers().isEmpty)
    }

    @Test("합치기 중 실패하면 외장 쪽 원래대로", arguments: [FaultPoint.copyFile(1), .afterCopy, .beforeSymlink, .afterSymlink])
    func mergeRollback(point: FaultPoint) throws {
        let (link, target) = try moved()
        try simulateFolderCreatedWhileDisconnected(link)
        let local = try fingerprint(link), external = try fingerprint(target)
        let plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        var options = RepairOptions()
        options.faults = .fail(point)
        #expect(throws: LKError.self) { try RepairOperation.execute(plan, mode: .merge, options: options) }
        #expect(try fingerprint(link) == local)
        #expect(try fingerprint(target) == external)
        #expect(leftovers().isEmpty)
    }

    @Test("복구 중 비정상 종료 → 일지로 마무리", arguments: [FaultPoint.afterCopy, .beforeSymlink, .afterSymlink])
    func recovery(point: FaultPoint) throws {
        let (link, target) = try moved()
        try simulateUpdaterReplacingLink(link, target: target)
        let local = try fingerprint(link), external = try fingerprint(target)
        let plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        let entry = JournalEntry(repair: plan, mode: .replaceWithLocal)
        var options = RepairOptions()
        options.faults = .crash(point)
        #expect(throws: LKError.self) { try RepairOperation.execute(plan, mode: .replaceWithLocal, options: options) }

        let report = JournalRecovery.recover(entry)
        switch report.outcome {
        case .returnedToOriginal:
            #expect(point != .afterSymlink)
            #expect(try fingerprint(link) == local)
            #expect(try fingerprint(target) == external)
            #expect(leftovers().isEmpty)
        case .repairCompleted(_, let backups):
            #expect(point == .afterSymlink)
            #expect(SymlinkOps.rawDestination(of: link) == target)
            #expect(try fingerprint(target) == local)
            #expect(Set(backups) == [plan.localBackupPath, plan.previousTargetPath])
        default:
            Issue.record("예상 밖: \(report.message)")
        }
    }

    @Test("디스크가 연결되지 않았으면 막음")
    func volumeMissing() throws {
        let link = try box.mkdir("Lib")
        let plan = try RepairOperation.plan(linkPath: link, targetPath: "/Volumes/LKNoSuchDisk-\(UUID().uuidString.prefix(4))/Lib", policy: box.policy)
        #expect(plan.issues.contains { $0.code == "volume" })
    }

    @Test("이전 형식 기록 파일: autoRepair 없어도 읽음")
    func legacyAutoRepair() throws {
        let json = #"{"id":"22BCCD1B-386E-47B3-BB24-59DF989ACB1B","linkPath":"/a","targetPath":"/b","kind":"moved","createdAt":0,"isDirectory":true}"#
        let record = try JSONDecoder().decode(LinkRecord.self, from: Data(json.utf8))
        #expect(record.autoRepair == false && record.tags.isEmpty)
    }
}
