import Darwin
import Foundation
import Testing
@testable import LinkKeeperCore

@Suite("되돌리기 · 대상 변경 · 링크만 만들기")
final class RestoreRetargetTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    private func movedLibrary() throws -> (source: String, target: String, fingerprint: [String: String], record: LinkRecord) {
        let source = try box.makeSampleLibrary()
        let dest = try box.mkdir("SSD")
        let before = try fingerprint(source)
        let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: dest, policy: box.policy)
        let result = try MoveAndLinkOperation.execute(plan)
        return (source, result.record.targetPath, before, result.record)
    }

    @Test("되돌리기: 원본이 원래 자리로, 외장 쪽은 삭제")
    func restoreRoundTrip() throws {
        let (source, target, before, record) = try movedLibrary()
        let plan = try RestoreOperation.plan(linkPath: source, expectedTarget: record.targetPath, policy: box.policy)
        #expect(!plan.isBlocked, "\(plan.issues)")
        let result = try RestoreOperation.execute(plan)
        #expect(Paths.isRealDirectory(source))
        #expect(try fingerprint(source) == before)
        #expect(!Paths.existsNoFollow(target))
        #expect(result.leftoverPaths.isEmpty)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
    }

    @Test("되돌리기: 외장 쪽 원본 남기기")
    func restoreKeepingTarget() throws {
        let (source, target, before, _) = try movedLibrary()
        let plan = try RestoreOperation.plan(linkPath: source, policy: box.policy)
        _ = try RestoreOperation.execute(plan, options: TransferOptions(deleteOld: false))
        #expect(try fingerprint(source) == before)
        #expect(try fingerprint(target) == before)
    }

    @Test("되돌리기 실패 시 링크 상태 그대로", arguments: [FaultPoint.copyFile(1), .afterCopy, .beforeSwap, .afterSwap])
    func restoreRollback(point: FaultPoint) throws {
        let (source, target, before, _) = try movedLibrary()
        let plan = try RestoreOperation.plan(linkPath: source, policy: box.policy)
        #expect(throws: LKError.self) { try RestoreOperation.execute(plan, options: options(.fail(point))) }
        #expect(Paths.isSymlink(source))
        #expect(SymlinkOps.rawDestination(of: source) == target)
        #expect(try fingerprint(target) == before)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
    }

    @Test("되돌리기: 기록과 다른 곳을 가리키면 막음, 대상이 없으면 막음")
    func restoreBlocks() throws {
        let (source, target, _, _) = try movedLibrary()
        var plan = try RestoreOperation.plan(linkPath: source, expectedTarget: "/Volumes/Other/Samples", policy: box.policy)
        #expect(plan.issues.contains { $0.code == "pointsElsewhere" })
        try FileManager.default.moveItem(atPath: target, toPath: target + "-gone")
        plan = try RestoreOperation.plan(linkPath: source, policy: box.policy)
        #expect(plan.issues.contains { $0.code == "targetUnavailable" })
    }

    @Test("대상 변경(링크만): 새 SSD에 복사해 둔 데이터로 링크를 바꿈")
    func repoint() throws {
        let (source, target, before, record) = try movedLibrary()
        let newSSD = try box.mkdir("NewSSD")
        try FileManager.default.copyItem(atPath: target, toPath: newSSD + "/Samples")
        let plan = try RetargetOperation.planRepoint(linkPath: source, newTarget: newSSD + "/Samples", expectedCurrent: record.targetPath)
        #expect(!plan.isBlocked, "\(plan.issues)")
        let result = try RetargetOperation.executeRepoint(plan)
        #expect(SymlinkOps.rawDestination(of: source) == newSSD + "/Samples")
        #expect(result.newTarget == newSSD + "/Samples")
        #expect(try fingerprint(newSSD + "/Samples") == before)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
    }

    @Test("대상 변경(링크만): 내용이 다르면 경고, 없는 경로는 막음")
    func repointWarnings() throws {
        let (source, _, _, _) = try movedLibrary()
        let other = try box.mkdir("NewSSD/Samples")
        try Data("x".utf8).write(to: URL(fileURLWithPath: other + "/only.txt"))
        var plan = try RetargetOperation.planRepoint(linkPath: source, newTarget: other)
        #expect(plan.issues.contains { $0.code == "contentDiffers" })
        #expect(!plan.isBlocked)
        plan = try RetargetOperation.planRepoint(linkPath: source, newTarget: box.path("NewSSD/missing"))
        #expect(plan.issues.contains { $0.code == "newMissing" })
    }

    @Test("대상 변경(데이터 이동): 새 위치로 옮기고 링크 갱신, 옛 위치 삭제")
    func retargetMove() throws {
        let (source, target, before, _) = try movedLibrary()
        let newSSD = try box.mkdir("NewSSD")
        let plan = try RetargetOperation.planMove(linkPath: source, newDirectory: newSSD, policy: box.policy)
        #expect(!plan.isBlocked, "\(plan.issues)")
        let result = try RetargetOperation.executeMove(plan)
        #expect(SymlinkOps.rawDestination(of: source) == newSSD + "/Samples")
        #expect(try fingerprint(newSSD + "/Samples") == before)
        #expect(!Paths.existsNoFollow(target))
        #expect(result.leftoverPath == nil)
    }

    @Test("대상 변경(데이터 이동) 실패 시 링크와 옛 데이터 그대로",
          arguments: [FaultPoint.copyFile(0), .afterCopy, .beforeRepoint, .afterSymlink])
    func retargetMoveRollback(point: FaultPoint) throws {
        let (source, target, before, _) = try movedLibrary()
        let newSSD = try box.mkdir("NewSSD")
        let plan = try RetargetOperation.planMove(linkPath: source, newDirectory: newSSD, policy: box.policy)
        #expect(throws: LKError.self) { try RetargetOperation.executeMove(plan, options: options(.fail(point))) }
        #expect(SymlinkOps.rawDestination(of: source) == target)
        #expect(try fingerprint(target) == before)
        #expect(contents(of: newSSD).isEmpty)
        #expect(contents(of: box.root).filter { $0.contains(".lk-") }.isEmpty)
    }

    @Test("링크만 만들기: 고른 폴더에 절대경로 링크")
    func linkOnly() throws {
        let original = try box.makeSampleLibrary()
        let linkDir = try box.mkdir("Links")
        let plan = LinkOnlyOperation.plan(original: original, linkDirectory: linkDir, policy: box.policy)
        #expect(!plan.isBlocked)
        let record = try LinkOnlyOperation.execute(plan)
        #expect(SymlinkOps.rawDestination(of: linkDir + "/Samples") == original)
        #expect(record.kind == .linkOnly)
        #expect(Paths.isRealDirectory(original))

        let again = LinkOnlyOperation.plan(original: original, linkDirectory: linkDir, policy: box.policy)
        #expect(again.issues.contains { $0.code == "nameTaken" })
        let renamed = LinkOnlyOperation.plan(original: original, linkDirectory: linkDir, linkName: "Samples 2", policy: box.policy)
        #expect(!renamed.isBlocked)
        let loop = LinkOnlyOperation.plan(original: original, linkDirectory: original + "/nested", policy: box.policy)
        #expect(loop.issues.contains { $0.code == "loop" })
    }
}
