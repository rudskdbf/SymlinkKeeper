import Foundation
import LinkKeeperCore

// 개발·테스트용 명령줄 도구. 앱과 같은 핵심 로직을 쓴다.
// 기록 위치는 LK_REGISTRY_DIR 환경 변수로 바꿀 수 있다 (기본: ~/Library/Application Support/SymlinkKeeper).

let usage = """
사용법:
  lk plan-move <원본> <대상폴더>
  lk move <원본> <대상폴더> [--hash]
  lk link <원본> <링크둘폴더> [이름]
  lk restore <링크> [--keep]
  lk repoint <링크> <새대상>
  lk retarget-move <링크> <새폴더> [--keep]
  lk status
  lk scan <폴더>
  lk recover
"""

var args = Array(CommandLine.arguments.dropFirst())
if args.first == PrivilegedHelper.argumentFlag, args.count >= 2 {
    exit(PrivilegedHelper.run(envelopePath: args[1]))
}
let flags = Set(args.filter { $0.hasPrefix("--") })
args.removeAll { $0.hasPrefix("--") }
guard let command = args.first else { print(usage); exit(64) }
let params = Array(args.dropFirst())

let registryDirectory = ProcessInfo.processInfo.environment["LK_REGISTRY_DIR"]
    .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? RegistryStore.defaultDirectory
let registry = RegistryStore(directory: registryDirectory)
let journal = OperationJournal(directory: registryDirectory.appendingPathComponent("journal", isDirectory: true))

func need(_ count: Int) {
    if params.count < count { print(usage); exit(64) }
}

func printIssues(_ issues: [PreflightIssue]) {
    for issue in issues {
        print(issue.severity == .block ? "  ⛔️ \(issue.message)" : "  ⚠️ \(issue.message)")
    }
}

let progress: ProgressHandler = { p in
    let percent = p.fraction.map { String(format: "%5.1f%%", $0 * 100) } ?? "  ..."
    FileHandle.standardError.write(Data("\r\(p.phase.label) \(percent) \(p.itemsDone)/\(p.itemsTotal)        ".utf8))
}

func run() throws {
    switch command {
    case "plan-move":
        need(2)
        let plan = try MoveAndLinkOperation.plan(source: params[0], destinationDirectory: params[1])
        print("원본: \(plan.sourcePath)\n옮길 위치: \(plan.finalTargetPath)")
        print("파일 \(plan.fileCount)개, \(Paths.formatBytes(plan.totalBytes)) / 남은 공간 \(Paths.formatBytes(plan.availableBytes))")
        print("관리자 권한 필요: \(plan.requiresPrivilege ? "예" : "아니오")")
        printIssues(plan.issues)

    case "move":
        need(2)
        let plan = try MoveAndLinkOperation.plan(source: params[0], destinationDirectory: params[1])
        printIssues(plan.issues)
        guard !plan.isBlocked else { exit(1) }
        try journal.begin(JournalEntry(move: plan))
        defer { journal.end(plan.operationID) }
        let result = try MoveAndLinkOperation.execute(plan, options: TransferOptions(hashVerify: flags.contains("--hash")), progress: progress)
        try registry.upsert(result.record)
        print("\n완료: \(result.record.linkPath) → \(result.record.targetPath)")
        if let leftover = result.leftoverPath { print("⚠️ 치워둔 원본을 지우지 못했습니다: \(leftover)") }

    case "link":
        need(2)
        let plan = LinkOnlyOperation.plan(original: params[0], linkDirectory: params[1], linkName: params.count > 2 ? params[2] : nil)
        printIssues(plan.issues)
        guard !plan.isBlocked else { exit(1) }
        let record = try LinkOnlyOperation.execute(plan)
        try registry.upsert(record)
        print("완료: \(record.linkPath) → \(record.targetPath)")

    case "restore":
        need(1)
        let link = Paths.canonical(params[0])
        let existing = try registry.load().first { Paths.isSame($0.linkPath, link) }
        let plan = try RestoreOperation.plan(linkPath: link, expectedTarget: existing?.targetPath)
        printIssues(plan.issues)
        guard !plan.isBlocked else { exit(1) }
        try journal.begin(JournalEntry(restore: plan))
        defer { journal.end(plan.operationID) }
        let result = try RestoreOperation.execute(plan, options: TransferOptions(deleteOld: !flags.contains("--keep")), progress: progress)
        if let existing { try registry.remove(id: existing.id) }
        print("\n완료: \(result.restoredPath)")
        for leftover in result.leftoverPaths { print("⚠️ 남은 항목: \(leftover)") }

    case "repoint":
        need(2)
        let plan = try RetargetOperation.planRepoint(linkPath: params[0], newTarget: params[1])
        printIssues(plan.issues)
        guard !plan.isBlocked else { exit(1) }
        let result = try RetargetOperation.executeRepoint(plan)
        try registry.modify { records in
            for index in records.indices where Paths.isSame(records[index].linkPath, result.linkPath) {
                records[index].targetPath = result.newTarget
                records[index].targetVolume = result.targetVolume
            }
        }
        print("완료: \(result.linkPath) → \(result.newTarget)")

    case "retarget-move":
        need(2)
        let plan = try RetargetOperation.planMove(linkPath: params[0], newDirectory: params[1])
        printIssues(plan.issues)
        guard !plan.isBlocked else { exit(1) }
        try journal.begin(JournalEntry(retargetMove: plan))
        defer { journal.end(plan.operationID) }
        let result = try RetargetOperation.executeMove(plan, options: TransferOptions(deleteOld: !flags.contains("--keep")), progress: progress)
        try registry.modify { records in
            for index in records.indices where Paths.isSame(records[index].linkPath, result.linkPath) {
                records[index].targetPath = result.newTarget
                records[index].targetVolume = result.targetVolume
            }
        }
        print("\n완료: \(result.linkPath) → \(result.newTarget)")

    case "status":
        let mounted = MountedVolumes.current()
        for record in try registry.load() {
            let health = LinkHealthChecker.check(record, mounted: mounted)
            let tags = record.tags.isEmpty ? "" : " #" + record.tags.joined(separator: " #")
            print("[\(health.label)] \(record.linkPath) → \(record.targetPath) (\(record.kind.label))\(tags)")
        }

    case "scan":
        need(1)
        for link in try SymlinkScanner.scan(directory: params[0]) {
            print("\(link.destinationExists ? "✓" : "✗") \(link.linkPath) → \(link.rawDestination)")
        }

    case "recover":
        for entry in journal.pending() {
            let report = JournalRecovery.recover(entry)
            print("\(entry.summary)\n  \(report.message)")
            journal.end(entry.id)
        }

    default:
        print(usage)
        exit(64)
    }
}

do {
    try run()
} catch {
    print("\n오류: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
    exit(1)
}
