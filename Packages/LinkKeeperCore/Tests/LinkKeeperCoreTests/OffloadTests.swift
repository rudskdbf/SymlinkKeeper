import Darwin
import Foundation
import Testing
@testable import LinkKeeperCore

@Suite("자동 옮기기 규칙")
final class OffloadTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    private func rule(_ source: String, _ destination: String) -> OffloadRule {
        OffloadRule(sourceFolder: source, destinationFolder: destination, settleSeconds: 60)
    }

    @Test("후보 거르기: 숨김·다운로드 중·이미 링크·규칙 밖 종류·처음부터 있던 항목·건너뛴 항목")
    func filtering() throws {
        let inbox = try box.mkdir("Inbox")
        let ssd = try box.mkdir("SSD")
        try box.mkdir("Inbox/Pack A")
        try box.writeRandom(inbox + "/loop.wav", bytes: 1000)
        try box.writeRandom(inbox + "/big.zip.download", bytes: 1000)
        try box.writeRandom(inbox + "/.hidden", bytes: 10)
        try box.writeRandom(inbox + "/.Pack.lk-partial-1234", bytes: 10)
        symlink(ssd, inbox + "/already-link")
        try box.mkdir("Inbox/Old Pack")
        try box.mkdir("Inbox/Failed Pack")

        var r = rule(inbox, ssd)
        r.ignoredNames = ["Old Pack"]
        r.skipped = ["Failed Pack": "같은 이름이 이미 있음"]
        #expect(OffloadScanner.children(of: r).map(Paths.name) == ["Pack A", "loop.wav"])

        r.includeFiles = false
        #expect(OffloadScanner.children(of: r).map(Paths.name) == ["Pack A"])
        r.includeFiles = true
        r.includeFolders = false
        #expect(OffloadScanner.children(of: r).map(Paths.name) == ["loop.wav"])
    }

    @Test("안정 판단: 처음 보면 대기, 크기가 바뀌면 다시 대기, 시간 동안 그대로면 준비")
    func settling() throws {
        var tracker = SettleTracker()
        let old = Date(timeIntervalSince1970: 1_000_000)
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        var candidate = OffloadCandidate(path: "/x/Pack", isDirectory: true, totalBytes: 100, allocatedBytes: 100,
                                         fileCount: 1, newestModification: old)
        // Finder 복사처럼 수정 시각은 옛날이어도 처음 본 순간에는 기다린다
        #expect(tracker.observe(candidate, now: t0, settle: 60) == .waiting(until: t0.addingTimeInterval(60)))
        // 30초 뒤 크기가 늘었음 → 다시 처음부터
        candidate.totalBytes = 500
        #expect(tracker.observe(candidate, now: t0.addingTimeInterval(30), settle: 60) == .waiting(until: t0.addingTimeInterval(90)))
        // 60초 동안 그대로 → 준비
        #expect(tracker.observe(candidate, now: t0.addingTimeInterval(95), settle: 60) == .ready)

        // 방금 수정된 항목은 수정 후 settle 시간이 지나야 준비
        var fresh = candidate
        fresh.path = "/x/Fresh"
        fresh.newestModification = t0.addingTimeInterval(100)
        _ = tracker.observe(fresh, now: t0.addingTimeInterval(100), settle: 60)
        if case .waiting = tracker.observe(fresh, now: t0.addingTimeInterval(130), settle: 60) {} else { Issue.record("아직 대기여야 함") }
        #expect(tracker.observe(fresh, now: t0.addingTimeInterval(161), settle: 60) == .ready)

        tracker.retain(only: ["/x/Fresh"])
        #expect(tracker.trackedPaths == ["/x/Fresh"])
    }

    @Test("항목 크기·최근 수정 시각 재기")
    func inspect() throws {
        let pack = try box.mkdir("Inbox/Pack")
        try box.writeRandom(pack + "/a.wav", bytes: 2000)
        try box.writeRandom(pack + "/b.wav", bytes: 3000)
        let candidate = try OffloadScanner.inspect(pack)
        #expect(candidate.isDirectory && candidate.fileCount == 2 && candidate.totalBytes == 5000)
        #expect(abs(candidate.newestModification.timeIntervalSinceNow) < 60)
    }

    @Test("규칙 검사: 서로 안에 있으면 막고, 디스크가 없으면 경고, 이미 링크인 폴더는 경고")
    func validation() throws {
        let inbox = try box.mkdir("Inbox")
        #expect(rule(inbox, inbox + "/sub").validate(policy: box.policy).contains { $0.code == "destInsideSource" })
        #expect(rule(inbox, box.root).validate(policy: box.policy).contains { $0.code == "sourceInsideDest" })
        #expect(rule(inbox, "/Volumes/LKNoSuchDisk/x").validate(policy: box.policy).contains { $0.code == "destUnavailable" })
        let ssd = try box.mkdir("SSD")
        symlink(ssd, box.path("LinkedInbox"))
        #expect(rule(box.path("LinkedInbox"), try box.mkdir("SSD2")).validate(policy: box.policy).contains { $0.code == "sourceIsLink" })
        #expect(!rule(inbox, ssd).validate(policy: box.policy).hasBlocker)
    }

    @Test("규칙 파일: 없는 값은 기본값으로 읽음")
    func decoding() throws {
        let json = #"{"id":"22BCCD1B-386E-47B3-BB24-59DF989ACB1B","sourceFolder":"/a","destinationFolder":"/b"}"#
        let r = try JSONDecoder().decode(OffloadRule.self, from: Data(json.utf8))
        #expect(r.enabled && r.settleSeconds == 60 && r.includeFolders && r.autoRepair && r.skipped.isEmpty)
    }
}
