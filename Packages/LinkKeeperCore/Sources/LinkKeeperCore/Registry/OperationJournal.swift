import Darwin
import Foundation

/// 작업 시작 전에 쓰고 끝나면 지우는 일지. 앱이 중간에 죽으면 다음 실행 때 남은 일지로 복구한다.
public struct JournalEntry: Codable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case move, restore, retargetMove, repair
    }

    public var id: UUID
    public var kind: Kind
    public var startedAt: Date
    /// move: 원본(=링크가 생길) 자리, restore/retargetMove: 링크 자리
    public var linkPath: String
    public var tempPath: String
    /// move: 치워둔 원본, restore: 치워둔 링크
    public var asidePath: String?
    /// move: 옮긴 뒤 위치, restore: 외장 쪽 원본, retargetMove: 새 위치
    public var targetPath: String
    /// retargetMove: 옛 위치, repair: 옛 외장 버전을 치워둔 곳
    public var oldTargetPath: String?
    /// repair(합치기): 덮어쓴 파일 백업 폴더
    public var backupPath: String?
    public var isDirectory: Bool

    public init(move plan: MovePlan) {
        id = plan.operationID
        kind = .move
        startedAt = Date()
        linkPath = plan.sourcePath
        tempPath = plan.tempCopyPath
        asidePath = plan.asidePath
        targetPath = plan.finalTargetPath
        isDirectory = plan.isDirectory
    }

    public init(restore plan: RestorePlan) {
        id = plan.operationID
        kind = .restore
        startedAt = Date()
        linkPath = plan.linkPath
        tempPath = plan.tempCopyPath
        asidePath = plan.asideLinkPath
        targetPath = plan.targetPath
        isDirectory = plan.isDirectory
    }

    public init(retargetMove plan: RetargetMovePlan) {
        id = plan.operationID
        kind = .retargetMove
        startedAt = Date()
        linkPath = plan.linkPath
        tempPath = plan.tempCopyPath
        targetPath = plan.finalTargetPath
        oldTargetPath = plan.oldTarget
        isDirectory = plan.isDirectory
    }

    public init(repair plan: RepairPlan, mode: RepairMode) {
        id = plan.operationID
        kind = .repair
        startedAt = Date()
        linkPath = plan.linkPath
        tempPath = plan.tempPath
        asidePath = plan.localBackupPath
        targetPath = plan.targetPath
        oldTargetPath = plan.previousTargetPath
        backupPath = mode == .merge ? plan.mergeBackupPath : nil
        isDirectory = plan.localIsDirectory
    }

    public var summary: String {
        switch kind {
        case .move: "옮기기: \(linkPath) → \(targetPath)"
        case .restore: "되돌리기: \(targetPath) → \(linkPath)"
        case .retargetMove: "대상 변경: \(oldTargetPath ?? "?") → \(targetPath)"
        case .repair: "링크 복구: \(linkPath)"
        }
    }
}

public final class OperationJournal: @unchecked Sendable {
    public let directory: URL

    public init(directory: URL = RegistryStore.defaultDirectory.appendingPathComponent("journal", isDirectory: true)) {
        self.directory = directory
    }

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    public func begin(_ entry: JournalEntry) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(entry).write(to: url(for: entry.id), options: .atomic)
    }

    public func end(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(for: id))
    }

    public func pending() -> [JournalEntry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(JournalEntry.self, from: Data(contentsOf: $0)) }
            .sorted { $0.startedAt < $1.startedAt }
    }
}

public struct RecoveryReport: Sendable {
    public enum Outcome: Sendable {
        /// 작업 전 상태로 돌아감
        case returnedToOriginal
        /// 옮기기가 사실상 끝나 있었음 → 기록 추가 필요
        case moveCompleted(LinkRecord)
        /// 되돌리기가 끝나 있었음 → 기록 제거 필요
        case restoreCompleted(linkPath: String)
        /// 대상 변경이 끝나 있었음 → 기록의 대상 경로 갱신 필요
        case retargetCompleted(linkPath: String, newTarget: String)
        /// 링크 복구가 끝나 있었음 → 남은 백업 정리 예약
        case repairCompleted(linkPath: String, backups: [String])
        /// 자동으로 판단할 수 없음
        case needsAttention
    }

    public var outcome: Outcome
    public var message: String
}

/// 남은 일지와 실제 파일 상태를 보고 안전한 쪽으로 마무리한다.
/// 원칙: 원본이 온전히 남아 있으면 작업 전으로, 검증된 복사본과 링크가 이미 자리 잡았으면 완료로.
public enum JournalRecovery {
    public static func recover(_ entry: JournalEntry) -> RecoveryReport {
        switch entry.kind {
        case .move: recoverMove(entry)
        case .restore: recoverRestore(entry)
        case .retargetMove: recoverRetarget(entry)
        case .repair: recoverRepair(entry)
        }
    }

    private static func exists(_ path: String) -> Bool { Paths.existsNoFollow(path) }

    private static func joined(_ base: String, _ notes: [String]) -> String {
        notes.isEmpty ? base : base + "\n" + notes.map { "• " + $0 }.joined(separator: "\n")
    }

    private static func recoverMove(_ e: JournalEntry) -> RecoveryReport {
        let source = e.linkPath, final = e.targetPath, temp = e.tempPath
        let aside = e.asidePath ?? ""
        var notes: [String] = []
        let linkToFinal = Paths.isSymlink(source) && SymlinkOps.rawDestination(of: source) == final

        func completed() -> RecoveryReport {
            if let note = Transfer.removeQuietly(temp, label: "임시 복사본") { notes.append(note) }
            if !aside.isEmpty, let note = Transfer.removeQuietly(aside, label: "치워둔 원본") { notes.append(note) }
            let manifest = try? TreeScanner.scan(final)
            let record = LinkRecord(id: e.id, linkPath: source, targetPath: final, kind: .moved,
                                    isDirectory: e.isDirectory, sizeBytes: manifest?.totalBytes,
                                    fileCount: manifest?.fileCount, targetVolume: VolumeInfo.of(path: final))
            return RecoveryReport(outcome: .moveCompleted(record),
                                  message: joined("옮기기가 거의 끝나 있었습니다. 마무리하고 목록에 추가했습니다.", notes))
        }

        // 최종 위치(final)는 검증을 통과한 뒤에만 생기므로, 링크가 final을 가리키면 완료로 본다
        if linkToFinal && exists(final) { return completed() }

        if !aside.isEmpty && exists(aside) {
            // 원본을 치운 뒤 링크 전에 멈춤 → 원본을 제자리로
            if Paths.isSymlink(source) && SymlinkOps.rawDestination(of: source) == final { unlink(source) }
            guard !exists(source) else {
                return RecoveryReport(outcome: .needsAttention,
                                      message: "원래 자리에 다른 항목이 있어 원본을 되돌리지 못했습니다.\n원본: \(aside)\n자리: \(source)")
            }
            guard rename(aside, source) == 0 else {
                return RecoveryReport(outcome: .needsAttention,
                                      message: "원본이 임시 이름으로 남아 있습니다. 직접 이름을 바꿔주세요.\n\(aside) → \(source)")
            }
        }

        if exists(source) && !Paths.isSymlink(source) {
            if let note = Transfer.removeQuietly(temp, label: "임시 복사본") { notes.append(note) }
            if exists(final) {
                if Transfer.sameContent(source, final) {
                    if let note = Transfer.removeQuietly(final, label: "복사본") { notes.append(note) }
                } else {
                    notes.append("원본과 다른 복사본이 남아 있어 지우지 않았습니다: \(final)")
                }
            }
            return RecoveryReport(outcome: .returnedToOriginal,
                                  message: joined("원본은 원래 자리에 그대로 있습니다. 남은 임시 파일을 정리했습니다.", notes))
        }

        if !exists(source) && exists(final) {
            do {
                try SymlinkOps.create(at: source, pointingTo: final)
                return completed()
            } catch {
                return RecoveryReport(outcome: .needsAttention, message: "데이터는 \(final)에 있지만 링크를 만들지 못했습니다: \(describe(error))")
            }
        }
        return RecoveryReport(outcome: .needsAttention,
                              message: "상태를 자동으로 판단할 수 없습니다. 직접 확인하세요.\n원래 자리: \(source)\n옮길 위치: \(final)")
    }

    private static func recoverRestore(_ e: JournalEntry) -> RecoveryReport {
        let link = e.linkPath, target = e.targetPath, temp = e.tempPath
        let aside = e.asidePath ?? ""
        var notes: [String] = []
        let keptNote = exists(target) ? ["외장 쪽 원본은 지우지 않고 남겨두었습니다: \(target)"] : []

        if !aside.isEmpty && exists(aside) {
            if exists(link) && !Paths.isSymlink(link) {
                unlink(aside)
                return RecoveryReport(outcome: .restoreCompleted(linkPath: link),
                                      message: joined("되돌리기가 끝나 있었습니다.", keptNote))
            }
            guard !exists(link), rename(aside, link) == 0 else {
                return RecoveryReport(outcome: .needsAttention,
                                      message: "원래 링크가 임시 이름으로 남아 있습니다: \(aside)")
            }
        }
        if Paths.isSymlink(link) {
            if let note = Transfer.removeQuietly(temp, label: "임시 복사본") { notes.append(note) }
            return RecoveryReport(outcome: .returnedToOriginal,
                                  message: joined("링크는 그대로입니다. 남은 임시 복사본을 정리했습니다.", notes))
        }
        if exists(link) {
            if let note = Transfer.removeQuietly(temp, label: "임시 복사본") { notes.append(note) }
            return RecoveryReport(outcome: .restoreCompleted(linkPath: link),
                                  message: joined("되돌리기가 끝나 있었습니다.", keptNote + notes))
        }
        return RecoveryReport(outcome: .needsAttention, message: "링크 자리에 아무것도 없습니다: \(link)\n원본: \(target)")
    }

    private static func recoverRepair(_ e: JournalEntry) -> RecoveryReport {
        let link = e.linkPath, target = e.targetPath
        let localBackup = e.asidePath ?? "", previous = e.oldTargetPath ?? "", mergeBackup = e.backupPath ?? ""
        var notes: [String] = []
        let linked = Paths.isSymlink(link) && SymlinkOps.rawDestination(of: link) == target

        if linked && exists(target) {
            if let note = Transfer.removeQuietly(e.tempPath, label: "임시 복사본") { notes.append(note) }
            let backups = [localBackup, previous, mergeBackup].filter { !$0.isEmpty && exists($0) }
            if !backups.isEmpty { notes.append("백업으로 남겨둔 항목: " + backups.joined(separator: ", ")) }
            return RecoveryReport(outcome: .repairCompleted(linkPath: link, backups: backups),
                                  message: joined("링크 복구가 끝나 있었습니다.", notes))
        }
        if linked { unlink(link) }
        if !localBackup.isEmpty && exists(localBackup) && !exists(link) && rename(localBackup, link) != 0 {
            return RecoveryReport(outcome: .needsAttention, message: "링크 자리에 있던 항목이 임시 이름으로 남아 있습니다: \(localBackup)")
        }
        if !previous.isEmpty && exists(previous) {
            // 옛 외장 버전을 치운 뒤 멈췄다면, 그 자리에 놓인 것은 링크 자리 항목의 복사본이므로 지우고 되돌린다
            if exists(target) && exists(link) && !Paths.isSymlink(link) {
                if let note = Transfer.removeQuietly(target, label: "새로 놓은 복사본") { notes.append(note) }
            }
            if !exists(target) && rename(previous, target) != 0 {
                return RecoveryReport(outcome: .needsAttention, message: "외장의 옛 버전이 임시 이름으로 남아 있습니다: \(previous)")
            }
        }
        if let note = Transfer.removeQuietly(e.tempPath, label: "임시 복사본") { notes.append(note) }
        if !mergeBackup.isEmpty && exists(mergeBackup) {
            notes.append("합치는 중에 멈췄습니다. 외장 쪽에 일부 파일이 복사되었을 수 있고, 덮어쓴 원래 파일은 \(mergeBackup)에 있습니다.")
        }
        return RecoveryReport(outcome: .returnedToOriginal, message: joined("링크 복구 전 상태로 되돌렸습니다.", notes))
    }

    private static func recoverRetarget(_ e: JournalEntry) -> RecoveryReport {
        let link = e.linkPath, newTarget = e.targetPath, temp = e.tempPath
        let old = e.oldTargetPath ?? ""
        var notes: [String] = []
        let destination = SymlinkOps.resolvedDestination(of: link)

        if let destination, Paths.isSame(destination, newTarget) {
            if let note = Transfer.removeQuietly(temp, label: "임시 복사본") { notes.append(note) }
            if exists(old) { notes.append("옛 위치의 데이터는 남겨두었습니다: \(old)") }
            return RecoveryReport(outcome: .retargetCompleted(linkPath: link, newTarget: newTarget),
                                  message: joined("대상 변경이 끝나 있었습니다.", notes))
        }
        if let destination, Paths.isSame(destination, old) {
            if let note = Transfer.removeQuietly(temp, label: "임시 복사본") { notes.append(note) }
            if exists(newTarget) {
                if exists(old) && Transfer.sameContent(old, newTarget) {
                    if let note = Transfer.removeQuietly(newTarget, label: "새 복사본") { notes.append(note) }
                } else {
                    notes.append("새 위치의 복사본을 지우지 않았습니다: \(newTarget)")
                }
            }
            return RecoveryReport(outcome: .returnedToOriginal,
                                  message: joined("링크는 원래 대상을 그대로 가리킵니다.", notes))
        }
        return RecoveryReport(outcome: .needsAttention,
                              message: "링크 상태를 판단할 수 없습니다: \(link)\n옛 위치: \(old)\n새 위치: \(newTarget)")
    }
}
