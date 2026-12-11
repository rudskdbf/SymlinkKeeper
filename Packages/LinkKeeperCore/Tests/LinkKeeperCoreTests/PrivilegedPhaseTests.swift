import Darwin
import Foundation
import Testing
@testable import LinkKeeperCore

/// 관리자 소유 위치용 두 단계 작업 (사용자 단계 + 관리자 단계). 여기서는 둘 다 사용자 권한으로 흉내 낸다.
@Suite("두 단계 작업 (관리자 소유 위치용)")
final class PrivilegedPhaseTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    private func moved() throws -> (link: String, target: String, before: [String: String]) {
        let source = try box.makeSampleLibrary()
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: try box.mkdir("SSD"), policy: box.policy)
        let result = try MoveAndLinkOperation.execute(plan)
        return (source, result.record.targetPath, before)
    }

    private func leftovers() -> [String] {
        (contents(of: box.root) + contents(of: box.path("SSD"))).filter { $0.contains(".lk-") }
    }

    @Test("되돌리기: 같은 디스크의 사용자 폴더에 준비 → 관리자 단계에서 바꿔치기 → 외장 원본 삭제")
    func restore() throws {
        let (link, target, before) = try moved()
        let plan = try RestoreOperation.plan(linkPath: link, policy: box.policy)
        let staging = try #require(RestoreOperation.stagingPath(for: plan, home: box.path("home")))
        let manifest = try RestoreOperation.stage(plan, at: staging)
        #expect(manifest.fileCount > 0)
        #expect(Paths.isSymlink(link))   // 1단계에서는 링크를 건드리지 않음
        try LinkSwap.swapOutLink(at: link, expectedRaw: target, replacement: staging, aside: plan.asideLinkPath)
        let left = try RestoreOperation.finishAfterSwap(plan, deleteTarget: true)
        #expect(left.isEmpty)
        #expect(try fingerprint(link) == before)
        #expect(!Paths.existsNoFollow(target))
        #expect(!Paths.existsNoFollow(staging))
        #expect(leftovers().isEmpty)
    }

    @Test("되돌리기: 관리자 단계가 실패하면 링크 그대로")
    func restoreSwapFails() throws {
        let (link, target, _) = try moved()
        let plan = try RestoreOperation.plan(linkPath: link, policy: box.policy)
        let staging = try #require(RestoreOperation.stagingPath(for: plan, home: box.path("home")))
        _ = try RestoreOperation.stage(plan, at: staging)
        #expect(throws: LKError.self) {
            try LinkSwap.swapOutLink(at: link, expectedRaw: "/somewhere/else", replacement: staging, aside: plan.asideLinkPath)
        }
        #expect(SymlinkOps.rawDestination(of: link) == target)
        try TreeRemover.remove(staging)
        #expect(leftovers().isEmpty)
    }

    @Test("대상 변경(데이터 옮기기): 사용자 단계에서 복사 → 관리자 단계에서 링크만 바꿈 → 옛 위치 삭제")
    func retargetMove() throws {
        let (link, target, before) = try moved()
        let newSSD = try box.mkdir("NewSSD")
        let plan = try RetargetOperation.planMove(linkPath: link, newDirectory: newSSD, policy: box.policy)
        _ = try RetargetOperation.stageMove(plan)
        #expect(SymlinkOps.rawDestination(of: link) == target)
        try LinkSwap.replaceLink(at: link, expectedRaw: target, newTarget: plan.finalTargetPath)
        #expect(try RetargetOperation.finishAfterRepoint(plan, deleteOld: true) == nil)
        #expect(SymlinkOps.rawDestination(of: link) == newSSD + "/Samples")
        #expect(try fingerprint(newSSD + "/Samples") == before)
        #expect(!Paths.existsNoFollow(target))
    }

    @Test("대상 변경: 관리자 단계 실패 시 새 복사본 정리, 링크 그대로")
    func retargetSwapFails() throws {
        let (link, target, before) = try moved()
        let newSSD = try box.mkdir("NewSSD")
        let plan = try RetargetOperation.planMove(linkPath: link, newDirectory: newSSD, policy: box.policy)
        _ = try RetargetOperation.stageMove(plan)
        #expect(throws: LKError.self) {
            try LinkSwap.replaceLink(at: link, expectedRaw: "/not/current", newTarget: plan.finalTargetPath)
        }
        #expect(RetargetOperation.discardStagedMove(plan) == nil)
        #expect(SymlinkOps.rawDestination(of: link) == target)
        #expect(try fingerprint(target) == before)
        #expect(contents(of: newSSD).isEmpty)
    }

    @Test("링크 복구(새 버전으로 교체): 사용자 단계 → 관리자 단계 swapInLink, 실패하면 옛 버전 복원")
    func repairReplace() throws {
        let (link, target, before) = try moved()
        unlink(link)
        try FileManager.default.copyItem(atPath: target, toPath: link)
        try Data("update".utf8).write(to: URL(fileURLWithPath: link + "/new.txt"))
        let newVersion = try fingerprint(link)

        // 실패 → 되돌림
        var plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        _ = try RepairOperation.stage(plan, mode: .replaceWithLocal)
        #expect(try fingerprint(target) == newVersion)
        #expect(RepairOperation.undoStage(plan, mode: .replaceWithLocal).isEmpty)
        #expect(try fingerprint(target) == before)
        #expect(!Paths.existsNoFollow(plan.previousTargetPath))

        // 성공
        plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        let manifest = try RepairOperation.stage(plan, mode: .replaceWithLocal)
        let leftover = try MoveAndLinkOperation.swapInLink(sourcePath: link, finalTargetPath: target,
                                                           asidePath: plan.localBackupPath, manifest: manifest, policy: box.policy)
        #expect(leftover == nil)
        #expect(SymlinkOps.rawDestination(of: link) == target)
        #expect(try fingerprint(target) == newVersion)
        #expect(try fingerprint(plan.previousTargetPath) == before)
    }

    @Test("링크 복구(외장 쪽 유지): 링크 자리 항목을 치우고 링크만 다시")
    func repairKeepTarget() throws {
        let (link, target, before) = try moved()
        unlink(link)
        try box.mkdir("Samples")
        let plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: box.policy)
        let manifest = try RepairOperation.stage(plan, mode: .keepTarget)
        _ = try MoveAndLinkOperation.swapInLink(sourcePath: link, finalTargetPath: target,
                                                asidePath: plan.localBackupPath, manifest: manifest, policy: box.policy)
        #expect(SymlinkOps.rawDestination(of: link) == target)
        #expect(try fingerprint(target) == before)
        #expect(throws: LKError.self) { try RepairOperation.stage(plan, mode: .merge) }
    }

    @Test("링크만 만들기·바꾸기: 대상은 열어 보지 않음")
    func linkOnlyOps() throws {
        let link = box.path("L")
        try LinkSwap.createLink(at: link, pointingTo: "/Volumes/LKNoSuchDisk/a")
        #expect(SymlinkOps.rawDestination(of: link) == "/Volumes/LKNoSuchDisk/a")
        #expect(throws: LKError.self) { try LinkSwap.createLink(at: link, pointingTo: "/x") }
        try LinkSwap.replaceLink(at: link, expectedRaw: "/Volumes/LKNoSuchDisk/a", newTarget: "/Volumes/LKNoSuchDisk/b")
        #expect(SymlinkOps.rawDestination(of: link) == "/Volumes/LKNoSuchDisk/b")
        #expect(throws: LKError.self) { try LinkSwap.replaceLink(at: link, expectedRaw: "/wrong", newTarget: "/c") }
    }
}
