import AppKit
import LinkKeeperCore
import Observation
import os
import SwiftUI

let appLog = Logger(subsystem: "com.ryan.SymlinkKeeper", category: "app")

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    var records: [LinkRecord] = []
    var health: [UUID: LinkHealth] = [:]
    var filter: SidebarFilter = .all
    var selection: Set<LinkRecord.ID> = []
    var searchText = ""
    var pending: PendingAction?
    var operation: ActiveOperation?
    var message: UserMessage?
    var registryError: String?
    var recoveryEntries: [JournalEntry] = []
    var importState: ImportState?
    var removalCandidates: [LinkRecord] = []
    var unlinkCandidate: LinkRecord?
    var tagCatalog: [TagDefinition] = []
    var backups: [BackupItem] = []
    var rules: [OffloadRule] = []
    /// 규칙별로 복사·다운로드가 끝나길 기다리는 항목 이름
    var offloadWaiting: [UUID: [String]] = [:]
    /// 지금 자동으로 옮기는 항목
    var offloadMoving: String?
    var loginItemEnabled = LoginItem.isEnabled
    var tagPrompt: TagPrompt?
    var tagDeletionCandidate: String?
    var sizing: Set<UUID> = []

    /// 테스트용으로 LK_REGISTRY_DIR 환경 변수가 있으면 그 폴더에 기록한다.
    @ObservationIgnored private let dataDirectory = ProcessInfo.processInfo.environment["LK_REGISTRY_DIR"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? RegistryStore.defaultDirectory
    @ObservationIgnored lazy var registry = RegistryStore(directory: dataDirectory)
    @ObservationIgnored lazy var journal = OperationJournal(directory: dataDirectory.appendingPathComponent("journal", isDirectory: true))
    @ObservationIgnored private lazy var tagCatalogURL = dataDirectory.appendingPathComponent("tags.json")
    @ObservationIgnored private lazy var backupsURL = dataDirectory.appendingPathComponent("backups.json")
    @ObservationIgnored private lazy var rulesURL = dataDirectory.appendingPathComponent("rules.json")
    @ObservationIgnored private var offloadEngine: OffloadEngine?
    @ObservationIgnored private var notifiedHealth: [UUID: LinkHealth] = [:]
    @ObservationIgnored private var autoRepairTried: Set<UUID> = []
    @ObservationIgnored private var monitor: LinkMonitor?
    /// 작업이 시작·끝날 때마다 바뀜. 검사 도중 작업이 있었으면 그 결과로 알림·자동 복구를 하지 않는다.
    @ObservationIgnored private var operationEpoch = 0
    /// 창이 없을 때도 창을 열 수 있도록 메뉴 막대 쪽 뷰가 넣어 준다
    @ObservationIgnored var openWindowAction: OpenWindowAction?
    @ObservationIgnored private var moveQueue: [String] = []
    @ObservationIgnored private var moveDestination = ""
    @ObservationIgnored private var moveTotal = 0
    @ObservationIgnored private var linkQueue: [String] = []
    @ObservationIgnored private var linkDirectory = ""
    @ObservationIgnored private var linkTotal = 0
    @ObservationIgnored private var didLoad = false

    var hashVerifyDefault: Bool { UserDefaults.standard.bool(forKey: "hashVerify") }

    var lastDestination: String? {
        get { UserDefaults.standard.string(forKey: "lastDestination") }
        set { UserDefaults.standard.set(newValue, forKey: "lastDestination") }
    }

    var isBusy: Bool { operation != nil || pending != nil || importState != nil }

    var activeSheet: ActiveSheet? {
        if operation != nil { return .progress }
        if let pending { return .confirm(pending) }
        if importState != nil { return .importer }
        return nil
    }

    func sheetDismissed() {
        if pending != nil { cancelPending() }
        if let importState { importState.token.cancel(); self.importState = nil }
    }

    // MARK: - 목록

    var filteredRecords: [LinkRecord] {
        records.filter { matches($0, filter) }.filter { record in
            searchText.isEmpty
                || record.linkPath.localizedCaseInsensitiveContains(searchText)
                || record.targetPath.localizedCaseInsensitiveContains(searchText)
                || record.tags.contains { $0.localizedCaseInsensitiveContains(searchText) }
        }
    }

    func count(_ filter: SidebarFilter) -> Int {
        records.filter { matches($0, filter) }.count
    }

    private func matches(_ record: LinkRecord, _ filter: SidebarFilter) -> Bool {
        switch filter {
        case .all: true
        case .health(let category): health[record.id]?.category == category
        case .kind(let kind): record.kind == kind
        case .tag(let tag): record.tags.contains(tag)
        }
    }

    // MARK: - 태그

    /// 태그 목록(tags.json)과 항목에 붙은 태그를 합친 전체 태그 (이름순)
    var allTags: [String] {
        var names = Set(tagCatalog.map(\.name))
        for record in records { names.formUnion(record.tags) }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var tagCounts: [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for record in records {
            for tag in record.tags { counts[tag, default: 0] += 1 }
        }
        return allTags.map { ($0, counts[$0] ?? 0) }
    }

    var tagSuggestions: [String] { allTags }

    func usageCount(of tag: String) -> Int {
        records.filter { $0.tags.contains(tag) }.count
    }

    func tagPalette(_ tag: String) -> TagPalette? {
        tagCatalog.first { $0.name == tag }?.color
    }

    private func loadTagCatalog() {
        if let data = try? Data(contentsOf: tagCatalogURL),
           let catalog = try? JSONDecoder().decode([TagDefinition].self, from: data) {
            tagCatalog = catalog
        } else if !FileManager.default.fileExists(atPath: tagCatalogURL.path) {
            tagCatalog = TagStyle.presets
            saveTagCatalog()
        }
    }

    private func saveTagCatalog() {
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            try encoder.encode(tagCatalog).write(to: tagCatalogURL, options: .atomic)
        } catch {
            message = UserMessage(title: "태그 목록 저장 실패", body: errorText(error))
        }
    }

    private func ensureInCatalog(_ tag: String) {
        guard !tagCatalog.contains(where: { $0.name == tag }) else { return }
        tagCatalog.append(TagDefinition(name: tag))
        saveTagCatalog()
    }

    /// 새 태그를 목록에 만든다. 만든(또는 이미 있던) 이름을 돌려준다.
    @discardableResult
    func createTag(_ raw: String? = nil) -> String? {
        let name: String
        if let raw {
            guard let normalized = LinkRecord.normalizedTag(raw) else { return nil }
            name = normalized
        } else {
            let existing = Set(allTags)
            var candidate = "새 태그"
            var number = 2
            while existing.contains(candidate) { candidate = "새 태그 \(number)"; number += 1 }
            name = candidate
        }
        ensureInCatalog(name)
        return name
    }

    func setTagColor(_ tag: String, _ palette: TagPalette?) {
        ensureInCatalog(tag)
        if let index = tagCatalog.firstIndex(where: { $0.name == tag }) {
            tagCatalog[index].color = palette
            saveTagCatalog()
        }
    }

    func setTag(_ raw: String, on ids: Set<UUID>, enabled: Bool) {
        guard let tag = LinkRecord.normalizedTag(raw), !ids.isEmpty else { return }
        if enabled { ensureInCatalog(tag) }
        changeRegistry { records in
            for index in records.indices where ids.contains(records[index].id) {
                if enabled {
                    if !records[index].tags.contains(tag) { records[index].tags.append(tag) }
                } else {
                    records[index].tags.removeAll { $0 == tag }
                }
            }
        }
    }

    func renameTag(_ old: String, to raw: String) {
        guard let new = LinkRecord.normalizedTag(raw), new != old else { return }
        let oldColor = tagCatalog.first { $0.name == old }?.color
        tagCatalog.removeAll { $0.name == old }
        if let index = tagCatalog.firstIndex(where: { $0.name == new }) {
            if tagCatalog[index].color == nil { tagCatalog[index].color = oldColor }
        } else {
            tagCatalog.append(TagDefinition(name: new, color: oldColor))
        }
        saveTagCatalog()
        changeRegistry { records in
            for index in records.indices where records[index].tags.contains(old) {
                records[index].tags.removeAll { $0 == old }
                if !records[index].tags.contains(new) { records[index].tags.append(new) }
            }
        }
        if filter == .tag(old) { filter = .tag(new) }
    }

    func deleteTag(_ tag: String) {
        tagDeletionCandidate = nil
        tagCatalog.removeAll { $0.name == tag }
        saveTagCatalog()
        changeRegistry { records in
            for index in records.indices { records[index].tags.removeAll { $0 == tag } }
        }
        if filter == .tag(tag) { filter = .all }
    }

    func submitTagPrompt(_ text: String) {
        guard let prompt = tagPrompt else { return }
        tagPrompt = nil
        switch prompt.purpose {
        case .add(let ids): setTag(text, on: ids, enabled: true)
        case .rename(let old): renameTag(old, to: text)
        }
    }

    var selectedRecords: [LinkRecord] {
        records.filter { selection.contains($0.id) }
    }

    func record(_ id: UUID) -> LinkRecord? {
        records.first { $0.id == id }
    }

    // MARK: - 불러오기·상태

    func load() {
        guard !didLoad else { return }
        didLoad = true
        reloadRegistry()
        loadTagCatalog()
        loadBackups()
        recoveryEntries = journal.pending()
        monitor = LinkMonitor { [weak self] in self?.refreshHealth() }
        monitor?.watch(records.map(\.linkPath))
        loadRules()
        offloadEngine = OffloadEngine(model: self)
        offloadEngine?.rulesChanged()
    }

    // MARK: - 자동 옮기기 규칙

    private func loadRules() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: rulesURL), let items = try? decoder.decode([OffloadRule].self, from: data) {
            rules = items
        }
    }

    private func saveRules() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        do {
            try encoder.encode(rules).write(to: rulesURL, options: .atomic)
        } catch {
            message = UserMessage(title: "자동 옮기기 규칙 저장 실패", body: errorText(error))
        }
    }

    /// 감시할 폴더와 옮길 위치를 골라 새 규칙을 만든다. 지금 들어 있는 항목은 옮기지 않는다.
    @discardableResult
    func addRuleChoosingFolders() -> UUID? {
        guard let source = Panels.chooseFolder(
            message: "감시할 폴더를 고르세요.\n이 폴더에 새로 넣는 파일·폴더가 자동으로 외장 디스크로 옮겨지고 링크가 남습니다.",
            prompt: "이 폴더 감시"
        ) else { return nil }
        guard let destination = Panels.chooseFolder(
            message: "어디로 옮길까요? 외장 디스크의 폴더를 고르세요.", prompt: "여기로 옮기기",
            startingAt: lastDestination ?? "/Volumes"
        ) else { return nil }
        lastDestination = destination
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: source)) ?? []
        let rule = OffloadRule(sourceFolder: Paths.canonical(source), destinationFolder: Paths.canonicalDirectory(destination),
                               ignoredNames: existing)
        rules.append(rule)
        saveRules()
        offloadEngine?.rulesChanged()
        return rule.id
    }

    func updateRule(_ rule: OffloadRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[index] = rule
        saveRules()
        offloadEngine?.rulesChanged()
    }

    func deleteRule(_ id: UUID) {
        rules.removeAll { $0.id == id }
        offloadWaiting[id] = nil
        saveRules()
        offloadEngine?.rulesChanged()
    }

    /// 규칙을 만들 때 있던 항목도 옮기도록 한다.
    func includeExistingItems(_ id: UUID) {
        guard var rule = rules.first(where: { $0.id == id }) else { return }
        rule.ignoredNames = []
        updateRule(rule)
    }

    func retrySkipped(_ id: UUID, name: String? = nil) {
        guard var rule = rules.first(where: { $0.id == id }) else { return }
        if let name { rule.skipped[name] = nil } else { rule.skipped = [:] }
        updateRule(rule)
    }

    func checkRulesNow() {
        offloadEngine?.schedule(after: 0)
    }

    static let privilegeSkipReason = "관리자 소유 위치라 관리자 암호가 필요합니다. '관리자 암호로 모두 옮기기'를 누르면 암호 한 번으로 옮깁니다."

    /// 관리자 암호만 있으면 옮길 수 있어서 건너뛴 항목인지 (예전 문구도 포함)
    func isPrivilegeSkip(_ reason: String) -> Bool {
        reason == Self.privilegeSkipReason || reason.hasPrefix("쓰기 권한이 없는")
    }

    private func markSkipped(_ ruleID: UUID, name: String, reason: String, notify: Bool = true) {
        guard var rule = rules.first(where: { $0.id == ruleID }) else { return }
        rule.skipped[name] = reason
        updateRule(rule)
        if notify {
            Notifier.send(title: "자동으로 옮기지 못함: \(name)", body: reason + "\n자동 옮기기 규칙 창에서 다시 시도할 수 있습니다.",
                          recordID: nil, repairable: false)
        }
    }

    /// 관리자 암호가 필요해서 건너뛴 항목들을 암호 한 번으로 옮긴다. names가 없으면 그런 항목 전부.
    func movePrivilegedSkipped(_ ruleID: UUID, names: [String]? = nil) {
        guard !isBusy else { return busyNotice() }
        guard let rule = rules.first(where: { $0.id == ruleID }) else { return }
        let targets = (names ?? rule.skipped.filter { isPrivilegeSkip($0.value) }.map(\.key)).sorted()
        guard !targets.isEmpty else { return }
        Task {
            // 먼저 사용자 권한으로 계획을 세워서 막히는 항목을 거르고, 일지에 쓸 작업 번호를 정한다
            var plans: [MovePlan] = []
            var failures: [String: String] = [:]
            for name in targets {
                let path = Paths.join(rule.sourceFolder, name)
                let destination = rule.destinationFolder
                do {
                    let plan = try await Task.detached(priority: .userInitiated) {
                        try MoveAndLinkOperation.plan(source: path, destinationDirectory: destination)
                    }.value
                    if plan.isBlocked {
                        failures[name] = plan.issues.blockers.first?.message ?? "옮길 수 없는 항목입니다."
                    } else {
                        plans.append(plan)
                    }
                } catch {
                    failures[name] = errorText(error)
                }
            }
            var moved: [LinkRecord] = []
            if !plans.isEmpty {
                do {
                    let result = try await runTwoPhaseMoves(plans, hashVerify: hashVerifyDefault)
                    moved = result.records
                    failures.merge(result.failures) { $1 }
                    addBackups(result.leftovers.filter(LinkRemoval.isLeftover), label: Paths.name(rule.sourceFolder))
                } catch {
                    if !isCancellation(error) { show(error, title: "관리자 권한으로 옮기지 못했습니다") }
                    return
                }
            }

            for var record in moved {
                record.tags = rule.tags
                record.autoRepair = rule.autoRepair
                upsertRecord(record, select: false)
            }
            for tag in rule.tags { ensureInCatalog(tag) }
            if var updated = rules.first(where: { $0.id == ruleID }) {
                for record in moved { updated.skipped[record.name] = nil }
                for (name, reason) in failures { updated.skipped[name] = reason }
                if !moved.isEmpty { updated.lastMoved = Date() }
                updateRule(updated)
            }
            refreshHealth()
            let size = moved.reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) }
            var body = "\(moved.count)개를 옮겼습니다 (\(Paths.formatBytes(size)))."
            if !failures.isEmpty {
                // 항목마다 같은 '되돌렸습니다' 문구가 반복되지 않게 첫 문단만
                body += "\n\n옮기지 못한 항목 \(failures.count)개 (원본은 모두 그대로 있습니다):\n" + failures.sorted { $0.key < $1.key }
                    .map { "• \($0.key): \($0.value.components(separatedBy: "\n\n").first ?? $0.value)" }
                    .joined(separator: "\n")
            }
            message = UserMessage(title: "관리자 권한으로 옮기기", body: body)
        }
    }

    /// 관리자 소유 위치의 항목을 두 단계로 옮긴다.
    /// 1단계: 앱(사용자 권한)이 외장으로 복사·검증 — 관리자(root)는 macOS 개인정보 보호 때문에 외장 디스크에 못 들어갈 수 있다.
    /// 2단계: 관리자 암호 한 번으로 원래 자리의 원본을 치우고 링크를 놓는다 (외장 디스크는 건드리지 않음).
    /// 결과의 failures는 항목 이름 → 이유. 사용자가 암호 입력을 취소하면 복사본을 지우고 취소를 던진다.
    private func runTwoPhaseMoves(_ plans: [MovePlan], hashVerify: Bool)
        async throws -> (records: [LinkRecord], failures: [String: String], leftovers: [String]) {
        var failures: [String: String] = [:]
        var copied: [(plan: MovePlan, manifest: Manifest)] = []
        let transfer = TransferOptions(hashVerify: hashVerify)
        for plan in plans { try? journal.begin(JournalEntry(move: plan)) }
        defer { for plan in plans { journal.end(plan.operationID) } }

        func discardAll() {
            for item in copied { _ = MoveAndLinkOperation.discardCopy(item.plan) }
        }

        for (index, plan) in plans.enumerated() {
            let name = Paths.name(plan.sourcePath)
            do {
                let outcome = try await perform(
                    "외장으로 복사 (\(index + 1)/\(plans.count)): \(name)", entry: nil, privileged: false,
                    request: .batch([])
                ) { progress, token in
                    OpOutcome(manifest: try MoveAndLinkOperation.copyToTarget(plan, options: transfer, progress: progress, cancel: token))
                }
                if let manifest = outcome.manifest { copied.append((plan, manifest)) }
            } catch {
                if isCancellation(error) {
                    discardAll()
                    throw LKError.cancelled
                }
                failures[name] = errorText(error)
            }
        }
        guard !copied.isEmpty else { return ([], failures, []) }

        let requests = copied.map {
            PrivilegedRequest.swapInLink(source: $0.plan.sourcePath, finalTarget: $0.plan.finalTargetPath,
                                         aside: $0.plan.asidePath, manifest: $0.manifest)
        }
        var swapFailures: [String: String] = [:]   // 원본 경로 → 이유
        var leftovers: [String] = []
        do {
            let outcome = try await perform(
                "원래 자리에 링크 놓기 (\(copied.count)개)", entry: nil, privileged: true,
                request: requests.count == 1 ? requests[0] : .batch(requests)
            ) { _, _ in throw AppError(message: "관리자 권한이 필요합니다.") }
            swapFailures = outcome.failures
            leftovers = outcome.leftovers
        } catch {
            if isCancellation(error) {
                discardAll()
                throw LKError.cancelled
            }
            for item in copied { swapFailures[item.plan.sourcePath] = errorText(error) }
        }

        var records: [LinkRecord] = []
        for item in copied {
            let name = Paths.name(item.plan.sourcePath)
            if let reason = swapFailures[item.plan.sourcePath] {
                if let problem = MoveAndLinkOperation.discardCopy(item.plan) {
                    failures[name] = reason + "\n" + problem
                } else {
                    failures[name] = reason
                }
                continue
            }
            do {
                records.append(try MoveAndLinkOperation.finishedRecord(item.plan, manifest: item.manifest))
            } catch {
                failures[name] = "링크는 만들었지만 확인하지 못했습니다: \(errorText(error))"
            }
        }
        return (records, failures, leftovers)
    }

    /// 자동 옮기기 한 건. 관리자 암호가 필요하거나 막히면 건너뛴 목록에 넣는다.
    func runAutoOffload(rule: OffloadRule, path: String) async -> AutoOffloadResult {
        let name = Paths.name(path)
        do {
            let destination = rule.destinationFolder
            let plan = try await Task.detached(priority: .utility) {
                try MoveAndLinkOperation.plan(source: path, destinationDirectory: destination)
            }.value
            if plan.isBlocked {
                markSkipped(rule.id, name: name, reason: plan.issues.blockers.first?.message ?? "옮길 수 없는 항목입니다.")
                return .skipped
            }
            if plan.requiresPrivilege {
                // 항목마다 알리지 않고, 다 모아서 한 번에 알린다 (OffloadEngine)
                markSkipped(rule.id, name: name, reason: Self.privilegeSkipReason, notify: false)
                return .needsPrivilege(name)
            }
            let transfer = TransferOptions(hashVerify: hashVerifyDefault)
            let outcome = try await perform(
                "자동 옮기기: \(name)", entry: JournalEntry(move: plan), privileged: false,
                request: .move(source: plan.sourcePath, destinationDirectory: plan.destinationDirectory,
                               operationID: plan.operationID, hashVerify: transfer.hashVerify)
            ) { progress, token in
                let result = try MoveAndLinkOperation.execute(plan, options: transfer, progress: progress, cancel: token)
                return OpOutcome(record: result.record, leftovers: result.leftoverPath.map { [$0] } ?? [])
            }
            guard var record = outcome.record else { return .skipped }
            record.tags = rule.tags
            record.autoRepair = rule.autoRepair
            for tag in rule.tags { ensureInCatalog(tag) }
            upsertRecord(record, select: false)
            if var updated = rules.first(where: { $0.id == rule.id }) {
                updated.lastMoved = Date()
                updateRule(updated)
            }
            if !outcome.leftovers.isEmpty {
                addBackups(outcome.leftovers.filter(LinkRemoval.isLeftover), label: name)
            }
            refreshHealth()
            return .moved(record)
        } catch {
            markSkipped(rule.id, name: name,
                        reason: isCancellation(error) ? "옮기는 도중 취소했습니다." : errorText(error))
            return .skipped
        }
    }

    var retentionDays: Int { max(1, UserDefaults.standard.integer(forKey: "retentionDays")) }

    var problemRecords: [LinkRecord] {
        records.filter { health[$0.id]?.shouldNotify == true }
    }

    func reloadRegistry() {
        do {
            records = try registry.load()
            registryError = nil
        } catch {
            registryError = errorText(error)
        }
        refreshHealth()
    }

    func restoreRegistryFromBackup() {
        do {
            try registry.restoreFromBackup()
            reloadRegistry()
        } catch {
            registryError = "백업에서 복원하지 못했습니다: \(errorText(error))"
        }
    }

    func refreshHealth() {
        let snapshot = records
        let epoch = operationEpoch
        Task.detached(priority: .utility) { [weak self] in
            let mounted = MountedVolumes.current()
            var result: [UUID: LinkHealth] = [:]
            for record in snapshot {
                result[record.id] = LinkHealthChecker.check(record, mounted: mounted)
            }
            await self?.applyHealth(result, epoch: epoch)
        }
    }

    private func applyHealth(_ result: [UUID: LinkHealth], epoch: Int) {
        health = result
        monitor?.watch(records.map(\.linkPath))
        guard operation == nil else { return }
        guard epoch == operationEpoch else {
            refreshHealth()
            return
        }
        handleHealthChanges(result)
        purgeExpiredBackups()
        let unknownSizes = records.filter { $0.sizeBytes == nil && result[$0.id] == .ok && !sizing.contains($0.id) }
        if !unknownSizes.isEmpty { recomputeSizes(Set(unknownSizes.map(\.id))) }
    }

    func recomputeSizes(_ ids: Set<UUID>) {
        let targets = records.filter { ids.contains($0.id) && !sizing.contains($0.id) }
        guard !targets.isEmpty else { return }
        sizing.formUnion(targets.map(\.id))
        Task.detached(priority: .utility) { [weak self] in
            for record in targets {
                let manifest = Paths.statInfo(record.targetPath) == nil ? nil : try? TreeScanner.scan(record.targetPath)
                await self?.applySize(record.id, bytes: manifest?.totalBytes, files: manifest?.fileCount)
            }
        }
    }

    private func applySize(_ id: UUID, bytes: Int64?, files: Int?) {
        sizing.remove(id)
        guard let bytes else { return }
        changeRegistry { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else { return }
            records[index].sizeBytes = bytes
            records[index].fileCount = files
        }
    }

    private func changeRegistry(_ change: (inout [LinkRecord]) -> Void) {
        guard registryError == nil else { return }
        do {
            records = try registry.modify(change)
        } catch {
            registryError = errorText(error)
        }
    }

    private func upsertRecord(_ record: LinkRecord, select: Bool = true) {
        changeRegistry { records in
            records.removeAll { Paths.isSame($0.linkPath, record.linkPath) }
            records.append(record)
        }
        if select { selection = [record.id] }
    }

    private func updateTarget(linkPath: String, newTarget: String, volume: VolumeInfo?) {
        changeRegistry { records in
            for index in records.indices where Paths.isSame(records[index].linkPath, linkPath) {
                records[index].targetPath = newTarget
                records[index].targetVolume = volume ?? VolumeInfo.of(path: newTarget)
            }
        }
    }

    // MARK: - Finder

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // MARK: - 옮기고 링크 남기기

    func beginMoveChoosingItems() {
        let items = Panels.chooseItems(message: "외장 디스크로 옮길 폴더나 파일을 고르세요.", prompt: "선택")
        if !items.isEmpty { beginMove(items) }
    }

    func beginMove(_ paths: [String]) {
        guard !isBusy else { return busyNotice() }
        guard let destination = Panels.chooseFolder(
            message: "어디로 옮길까요? 외장 디스크의 폴더를 고르세요.\n옮긴 뒤 원래 자리에는 링크가 남습니다.",
            prompt: "여기로 옮기기", startingAt: lastDestination
        ) else { return }
        lastDestination = destination
        moveQueue = paths
        moveDestination = destination
        moveTotal = paths.count
        planNextMove()
    }

    private func planNextMove() {
        guard !moveQueue.isEmpty else { return }
        let source = moveQueue.removeFirst()
        let destination = moveDestination
        let position = moveTotal - moveQueue.count
        let total = moveTotal
        Task {
            do {
                let plan = try await runPlanning("항목 확인: \(Paths.name(source))") { token, onScan in
                    try MoveAndLinkOperation.plan(source: source, destinationDirectory: destination, cancel: token, onScan: onScan)
                }
                pending = .move(plan, position: position, total: total)
            } catch {
                if !isCancellation(error) { show(error, title: "확인 실패: \(Paths.name(source))") }
                planNextMove()
            }
        }
    }

    // MARK: - 링크만 만들기

    func beginLinkOnlyChoosingItems() {
        let items = Panels.chooseItems(message: "링크를 만들 원본(폴더나 파일)을 고르세요. 원본은 그대로 둡니다.", prompt: "선택")
        if !items.isEmpty { beginLinkOnly(items) }
    }

    func beginLinkOnly(_ paths: [String]) {
        guard !isBusy else { return busyNotice() }
        guard let directory = Panels.chooseFolder(
            message: "링크를 어느 폴더에 만들까요?\n원본은 그대로 두고, 고른 폴더에 원본을 가리키는 링크만 생깁니다.",
            prompt: "여기에 링크 만들기", startingAt: paths.first.map { Paths.parent($0) }
        ) else { return }
        linkQueue = paths
        linkDirectory = directory
        linkTotal = paths.count
        planNextLink()
    }

    private func planNextLink() {
        guard !linkQueue.isEmpty else { return }
        let original = linkQueue.removeFirst()
        let plan = LinkOnlyOperation.plan(original: original, linkDirectory: linkDirectory)
        // 메뉴를 잘못 골랐을 때 알아챌 수 있도록 링크만 만들 때도 항상 확인창을 띄운다
        pending = .linkOnly(plan, position: linkTotal - linkQueue.count, total: linkTotal)
    }

    // MARK: - 되돌리기 · 대상 변경 · 링크 삭제

    func beginRestore(_ record: LinkRecord) {
        guard !isBusy else { return busyNotice() }
        Task {
            do {
                let plan = try await runPlanning("되돌리기 확인: \(record.name)") { token, onScan in
                    try RestoreOperation.plan(linkPath: record.linkPath, expectedTarget: record.targetPath, cancel: token, onScan: onScan)
                }
                pending = .restore(plan, record)
            } catch {
                if !isCancellation(error) { show(error, title: "되돌리기 확인 실패") }
            }
        }
    }

    func beginRepoint(_ record: LinkRecord, newTarget suggested: String? = nil) {
        guard !isBusy else { return busyNotice() }
        let start = record.targetVolume.map { $0.mountPath } ?? Paths.parent(record.targetPath)
        guard let newTarget = suggested ?? Panels.chooseItem(
            message: "링크가 새로 가리킬 항목을 고르세요.\n(데이터를 이미 새 위치에 옮겨 둔 경우)", prompt: "이 항목으로 바꾸기",
            startingAt: Paths.statInfo(start) != nil ? start : "/Volumes"
        ) else { return }
        Task {
            do {
                let plan = try await runPlanning("대상 확인: \(record.name)") { token, _ in
                    try RetargetOperation.planRepoint(linkPath: record.linkPath, newTarget: newTarget,
                                                      expectedCurrent: record.targetPath, cancel: token)
                }
                pending = .repoint(plan, record)
            } catch {
                if !isCancellation(error) { show(error, title: "대상 변경 확인 실패") }
            }
        }
    }

    func beginRetargetMove(_ record: LinkRecord) {
        guard !isBusy else { return busyNotice() }
        guard let directory = Panels.chooseFolder(
            message: "데이터를 어느 폴더로 옮길까요? (예: 새 SSD)\n옮긴 뒤 링크가 새 위치를 가리키게 바뀝니다.",
            prompt: "여기로 옮기기", startingAt: "/Volumes"
        ) else { return }
        Task {
            do {
                let plan = try await runPlanning("대상 확인: \(record.name)") { token, onScan in
                    try RetargetOperation.planMove(linkPath: record.linkPath, newDirectory: directory,
                                                   expectedCurrent: record.targetPath, cancel: token, onScan: onScan)
                }
                pending = .retargetMove(plan, record)
            } catch {
                if !isCancellation(error) { show(error, title: "대상 변경 확인 실패") }
            }
        }
    }

    func performUnlink(_ record: LinkRecord) {
        unlinkCandidate = nil
        Task {
            do {
                _ = try await perform("링크 삭제: \(record.name)", entry: nil,
                                      privileged: LinkRemoval.needsPrivilege(linkPath: record.linkPath),
                                      request: .removeLink(linkPath: record.linkPath, expectedTarget: record.targetPath)) { _, _ in
                    try LinkRemoval.remove(linkPath: record.linkPath, expectedTarget: record.targetPath)
                    return OpOutcome()
                }
                changeRegistry { $0.removeAll { $0.id == record.id } }
            } catch {
                if !isCancellation(error) { show(error, title: "링크 삭제 실패") }
            }
            refreshHealth()
        }
    }

    func removeFromList(_ records: [LinkRecord]) {
        removalCandidates = []
        let ids = Set(records.map(\.id))
        changeRegistry { $0.removeAll { ids.contains($0.id) } }
        selection.subtract(ids)
    }

    // MARK: - 확인 후 실행

    func cancelPending() {
        guard let action = pending else { return }
        pending = nil
        switch action {
        case .move: planNextMove()
        case .linkOnly: planNextLink()
        default: break
        }
    }

    func confirm(_ action: PendingAction, options: ConfirmOptions) {
        pending = nil
        appLog.notice("실행: \(self.failureTitle(action).replacingOccurrences(of: " 실패", with: ""), privacy: .public)")
        Task {
            do {
                try await execute(action, options: options)
            } catch {
                if !isCancellation(error) { show(error, title: failureTitle(action)) }
            }
            switch action {
            case .move: planNextMove()
            case .linkOnly: planNextLink()
            default: break
            }
            refreshHealth()
        }
    }

    private func failureTitle(_ action: PendingAction) -> String {
        switch action {
        case .move(let plan, _, _): "옮기기 실패: \(Paths.name(plan.sourcePath))"
        case .linkOnly(let plan, _, _): "링크 만들기 실패: \(Paths.name(plan.originalPath))"
        case .restore(_, let record): "되돌리기 실패: \(record.name)"
        case .repoint(_, let record), .retargetMove(_, let record): "대상 변경 실패: \(record.name)"
        case .repair(_, let record): "링크 복구 실패: \(record.name)"
        }
    }

    private func execute(_ action: PendingAction, options: ConfirmOptions) async throws {
        let transfer = TransferOptions(hashVerify: options.hashVerify, deleteOld: options.deleteOld)
        switch action {
        case .move(let plan, _, _) where plan.requiresPrivilege:
            let result = try await runTwoPhaseMoves([plan], hashVerify: options.hashVerify)
            if let reason = result.failures.values.first { throw AppError(message: reason) }
            if let record = result.records.first { upsertRecord(record) }
            reportLeftovers(result.leftovers, title: "옮기기는 끝났지만 정리하지 못한 항목이 있습니다",
                            body: "링크는 정상입니다. 원본을 잠시 치워둔 임시 항목을 지우지 못했습니다.")

        case .move(let plan, _, _):
            let outcome = try await perform(
                "옮기기: \(Paths.name(plan.sourcePath))", entry: JournalEntry(move: plan), privileged: plan.requiresPrivilege,
                request: .move(source: plan.sourcePath, destinationDirectory: plan.destinationDirectory,
                               operationID: plan.operationID, hashVerify: options.hashVerify)
            ) { progress, token in
                let result = try MoveAndLinkOperation.execute(plan, options: transfer, progress: progress, cancel: token)
                return OpOutcome(record: result.record, leftovers: result.leftoverPath.map { [$0] } ?? [])
            }
            if let record = outcome.record { upsertRecord(record) }
            reportLeftovers(outcome.leftovers, title: "옮기기는 끝났지만 정리하지 못한 항목이 있습니다",
                            body: "링크는 정상입니다. 원본을 잠시 치워둔 임시 항목을 지우지 못했습니다.")

        case .linkOnly(let plan, _, _) where plan.requiresPrivilege:
            // 관리자 단계는 링크만 만들고 원본(외장 디스크일 수 있음)은 열어 보지 않는다
            _ = try await perform(
                "링크 만들기: \(Paths.name(plan.originalPath))", entry: nil, privileged: true,
                request: .createLink(linkPath: plan.linkPath, target: plan.originalPath)
            ) { _, _ in throw AppError(message: "관리자 권한이 필요합니다.") }
            upsertRecord(try LinkOnlyOperation.finishedRecord(plan))

        case .linkOnly(let plan, _, _):
            let outcome = try await perform(
                "링크 만들기: \(Paths.name(plan.originalPath))", entry: nil, privileged: plan.requiresPrivilege,
                request: .linkOnly(original: plan.originalPath, linkDirectory: plan.linkDirectory,
                                   linkName: Paths.name(plan.linkPath), operationID: plan.operationID)
            ) { _, _ in
                OpOutcome(record: try LinkOnlyOperation.execute(plan))
            }
            if let record = outcome.record { upsertRecord(record) }

        case .restore(var plan, let record) where plan.requiresPrivilege:
            // 1단계(사용자): 외장 원본을 같은 디스크의 사용자 폴더에 복사 → 2단계(관리자): 링크와 바꿔치기 → 3단계(사용자): 외장 원본 삭제
            guard let staging = RestoreOperation.stagingPath(for: plan) else {
                throw AppError(message: "원래 자리와 같은 디스크에 임시 공간을 만들 수 없어서 되돌릴 수 없습니다.")
            }
            let expectedRaw = SymlinkOps.rawDestination(of: plan.linkPath) ?? plan.targetPath
            plan.tempCopyPath = staging
            let entry = JournalEntry(restore: plan)
            try? journal.begin(entry)
            defer { journal.end(entry.id) }
            let staged = plan
            _ = try await perform("되돌리기 준비(복사): \(record.name)", entry: nil, privileged: false, request: .batch([])) { progress, token in
                OpOutcome(manifest: try RestoreOperation.stage(staged, at: staging, options: transfer, progress: progress, cancel: token))
            }
            do {
                _ = try await perform(
                    "원래 자리로 바꾸기: \(record.name)", entry: nil, privileged: true,
                    request: .swapOutLink(linkPath: plan.linkPath, expectedRaw: expectedRaw, replacement: staging,
                                          aside: plan.asideLinkPath)
                ) { _, _ in throw AppError(message: "관리자 권한이 필요합니다.") }
            } catch {
                try? LinkRemoval.removeLeftover(staging)
                throw error
            }
            let leftovers = try RestoreOperation.finishAfterSwap(plan, deleteTarget: options.deleteOld)
            changeRegistry { $0.removeAll { $0.id == record.id } }
            reportLeftovers(leftovers, title: "되돌리기는 끝났지만 정리하지 못한 항목이 있습니다",
                            body: "원본은 원래 자리로 돌아왔습니다. 아래 항목은 직접 확인해서 지워주세요.")

        case .restore(let plan, let record):
            let outcome = try await perform(
                "되돌리기: \(record.name)", entry: JournalEntry(restore: plan), privileged: plan.requiresPrivilege,
                request: .restore(linkPath: plan.linkPath, expectedTarget: plan.targetPath, operationID: plan.operationID,
                                  hashVerify: options.hashVerify, deleteTarget: options.deleteOld)
            ) { progress, token in
                let result = try RestoreOperation.execute(plan, options: transfer, progress: progress, cancel: token)
                return OpOutcome(leftovers: result.leftoverPaths)
            }
            changeRegistry { $0.removeAll { $0.id == record.id } }
            reportLeftovers(outcome.leftovers, title: "되돌리기는 끝났지만 정리하지 못한 항목이 있습니다",
                            body: "원본은 원래 자리로 돌아왔습니다. 아래 항목은 직접 확인해서 지워주세요.")

        case .repoint(let plan, let record) where plan.requiresPrivilege:
            _ = try await perform(
                "대상 변경: \(record.name)", entry: nil, privileged: true,
                request: .replaceLink(linkPath: plan.linkPath, expectedRaw: SymlinkOps.rawDestination(of: plan.linkPath),
                                      newTarget: plan.newTarget, operationID: plan.operationID)
            ) { _, _ in throw AppError(message: "관리자 권한이 필요합니다.") }
            try RetargetOperation.verifyRepointed(plan)
            updateTarget(linkPath: plan.linkPath, newTarget: plan.newTarget, volume: VolumeInfo.of(path: plan.newTarget))

        case .repoint(let plan, let record):
            let outcome = try await perform(
                "대상 변경: \(record.name)", entry: nil, privileged: plan.requiresPrivilege,
                request: .repoint(linkPath: plan.linkPath, newTarget: plan.newTarget,
                                  expectedCurrent: plan.currentTarget, operationID: plan.operationID)
            ) { _, _ in
                let result = try RetargetOperation.executeRepoint(plan)
                return OpOutcome(newTarget: result.newTarget, targetVolume: result.targetVolume)
            }
            updateTarget(linkPath: plan.linkPath, newTarget: outcome.newTarget ?? plan.newTarget, volume: outcome.targetVolume)

        case .retargetMove(let plan, let record) where plan.requiresPrivilege:
            // 1단계(사용자): 새 위치로 복사 → 2단계(관리자): 링크만 바꿈 → 3단계(사용자): 옛 위치 삭제
            let entry = JournalEntry(retargetMove: plan)
            try? journal.begin(entry)
            defer { journal.end(entry.id) }
            let expectedRaw = SymlinkOps.rawDestination(of: plan.linkPath)
            _ = try await perform("새 위치로 복사: \(record.name)", entry: nil, privileged: false, request: .batch([])) { progress, token in
                OpOutcome(manifest: try RetargetOperation.stageMove(plan, options: transfer, progress: progress, cancel: token))
            }
            do {
                _ = try await perform(
                    "링크 바꾸기: \(record.name)", entry: nil, privileged: true,
                    request: .replaceLink(linkPath: plan.linkPath, expectedRaw: expectedRaw,
                                          newTarget: plan.finalTargetPath, operationID: plan.operationID)
                ) { _, _ in throw AppError(message: "관리자 권한이 필요합니다.") }
            } catch {
                _ = RetargetOperation.discardStagedMove(plan)
                throw error
            }
            let leftover = try RetargetOperation.finishAfterRepoint(plan, deleteOld: options.deleteOld)
            updateTarget(linkPath: plan.linkPath, newTarget: plan.finalTargetPath, volume: VolumeInfo.of(path: plan.finalTargetPath))
            reportLeftovers(leftover.map { [$0] } ?? [], title: "대상 변경은 끝났지만 옛 위치를 지우지 못했습니다",
                            body: "링크는 새 위치를 가리킵니다. 옛 위치의 데이터는 직접 확인해서 지워주세요.")

        case .retargetMove(let plan, let record):
            let outcome = try await perform(
                "대상 변경: \(record.name)", entry: JournalEntry(retargetMove: plan), privileged: plan.requiresPrivilege,
                request: .retargetMove(linkPath: plan.linkPath, newDirectory: plan.newDirectory,
                                       expectedCurrent: plan.oldTarget, operationID: plan.operationID,
                                       hashVerify: options.hashVerify, deleteOld: options.deleteOld)
            ) { progress, token in
                let result = try RetargetOperation.executeMove(plan, options: transfer, progress: progress, cancel: token)
                return OpOutcome(newTarget: result.newTarget, targetVolume: result.targetVolume,
                                 leftovers: result.leftoverPath.map { [$0] } ?? [])
            }
            updateTarget(linkPath: plan.linkPath, newTarget: outcome.newTarget ?? plan.finalTargetPath, volume: outcome.targetVolume)
            reportLeftovers(outcome.leftovers, title: "대상 변경은 끝났지만 옛 위치를 지우지 못했습니다",
                            body: "링크는 새 위치를 가리킵니다. 옛 위치의 데이터는 직접 확인해서 지워주세요.")

        case .repair(let plan, let record):
            guard let mode = options.repairMode ?? plan.recommendedMode else { return }
            try await runRepair(plan, record: record, mode: mode, keepBackups: options.keepBackups, hashVerify: options.hashVerify)
        }
    }

    // MARK: - 링크 복구

    func beginRepair(_ record: LinkRecord) {
        guard !isBusy else { return busyNotice() }
        Task {
            do {
                let plan = try await runPlanning("복구 확인: \(record.name)") { token, onScan in
                    try RepairOperation.plan(linkPath: record.linkPath, targetPath: record.targetPath, cancel: token, onScan: onScan)
                }
                pending = .repair(plan, record)
            } catch {
                if !isCancellation(error) { show(error, title: "복구 확인 실패") }
            }
        }
    }

    /// 링크가 다른 곳을 가리킬 때, 지금 가리키는 곳을 새 기록으로 받아들인다.
    func acceptCurrentDestination(_ record: LinkRecord) {
        pending = nil
        guard let actual = SymlinkOps.resolvedDestination(of: record.linkPath) else { return }
        updateTarget(linkPath: record.linkPath, newTarget: actual, volume: nil)
        refreshHealth()
    }

    /// 관리자 소유 위치의 링크 복구. 외장 디스크는 앱(사용자 권한)이 다루고, 관리자 단계는 링크 자리만 바꾼다.
    private func runPrivilegedRepair(_ plan: RepairPlan, record: LinkRecord, mode: RepairMode,
                                     keepBackups: Bool, hashVerify: Bool) async throws -> OpOutcome {
        let denied: @Sendable (@escaping ProgressHandler, CancellationToken) throws -> OpOutcome = { _, _ in
            throw AppError(message: "관리자 권한이 필요합니다.")
        }
        switch mode {
        case .recreateLink:
            return try await perform("링크 다시 만들기: \(record.name)", entry: nil, privileged: true,
                                     request: .createLink(linkPath: plan.linkPath, target: plan.targetPath), local: denied)
        case .restoreLink:
            return try await perform("링크 되돌리기: \(record.name)", entry: nil, privileged: true,
                                     request: .replaceLink(linkPath: plan.linkPath, expectedRaw: SymlinkOps.rawDestination(of: plan.linkPath),
                                                           newTarget: plan.targetPath, operationID: plan.operationID),
                                     local: denied)
        case .merge:
            throw AppError(message: "관리자 권한이 필요한 위치에서는 '합치기'를 쓸 수 없습니다. '새 버전으로 교체'나 '외장 쪽 유지'를 쓰세요.")
        case .replaceWithLocal, .keepTarget:
            let entry = JournalEntry(repair: plan, mode: mode)
            try? journal.begin(entry)
            defer { journal.end(entry.id) }
            let options = RepairOptions(keepBackups: keepBackups, hashVerify: hashVerify)
            let staged = try await perform("링크 복구 준비(\(mode.title)): \(record.name)", entry: nil, privileged: false,
                                           request: .batch([])) { progress, token in
                OpOutcome(manifest: try RepairOperation.stage(plan, mode: mode, options: options, progress: progress, cancel: token))
            }
            guard let manifest = staged.manifest else { throw AppError(message: "복구할 항목을 확인하지 못했습니다.") }
            let swapped: OpOutcome
            do {
                swapped = try await perform(
                    "링크 자리 바꾸기: \(record.name)", entry: nil, privileged: true,
                    request: .swapInLink(source: plan.linkPath, finalTarget: plan.targetPath, aside: plan.localBackupPath, manifest: manifest),
                    local: denied
                )
            } catch {
                let problems = RepairOperation.undoStage(plan, mode: mode)
                if problems.isEmpty || isCancellation(error) { throw error }
                throw AppError(message: errorText(error) + "\n\n" + problems.joined(separator: "\n"))
            }
            var result = OpOutcome(leftovers: swapped.leftovers)
            // 치워둔 링크 자리 항목은 관리자 단계에서 지웠다. 외장의 옛 버전(prev)은 사용자 권한으로 보관하거나 지운다.
            if Paths.existsNoFollow(plan.previousTargetPath) {
                if keepBackups {
                    result.backups = [plan.previousTargetPath]
                } else if (try? LinkRemoval.removeLeftover(plan.previousTargetPath)) == nil {
                    result.leftovers.append(plan.previousTargetPath)
                }
            }
            return result
        }
    }

    private func runRepair(_ plan: RepairPlan, record: LinkRecord, mode: RepairMode,
                           keepBackups: Bool, hashVerify: Bool) async throws {
        let needsJournal = [.replaceWithLocal, .merge, .keepTarget].contains(mode)
        let outcome: OpOutcome
        if plan.requiresPrivilege {
            outcome = try await runPrivilegedRepair(plan, record: record, mode: mode, keepBackups: keepBackups, hashVerify: hashVerify)
        } else {
            outcome = try await perform(
                "링크 복구(\(mode.title)): \(record.name)",
                entry: needsJournal ? JournalEntry(repair: plan, mode: mode) : nil,
                privileged: false,
                request: .repair(linkPath: plan.linkPath, targetPath: plan.targetPath, mode: mode,
                                 operationID: plan.operationID, keepBackups: keepBackups, hashVerify: hashVerify)
            ) { progress, token in
                let result = try RepairOperation.execute(plan, mode: mode,
                                                         options: RepairOptions(keepBackups: keepBackups, hashVerify: hashVerify),
                                                         progress: progress, cancel: token)
                return OpOutcome(leftovers: result.leftovers, backups: result.backupPaths)
            }
        }
        addBackups(outcome.backups, label: record.name)
        if mode == .replaceWithLocal || mode == .merge { recomputeSizes([record.id]) }
        autoRepairTried.remove(record.id)
        notifiedHealth[record.id] = nil
        reportLeftovers(outcome.leftovers, title: "복구는 끝났지만 정리하지 못한 항목이 있습니다",
                        body: "링크는 정상입니다. 아래 항목은 직접 확인해서 지워주세요.")
    }

    func setAutoRepair(_ enabled: Bool, for id: UUID) {
        changeRegistry { records in
            if let index = records.firstIndex(where: { $0.id == id }) { records[index].autoRepair = enabled }
        }
    }

    // MARK: - 감시 · 알림 · 자동 복구

    private func handleHealthChanges(_ result: [UUID: LinkHealth]) {
        for record in records {
            guard let current = result[record.id] else { continue }
            if current == .ok || !current.shouldNotify {
                notifiedHealth[record.id] = nil
                if current == .ok { autoRepairTried.remove(record.id) }
                continue
            }
            if current == .notASymlink && record.autoRepair && !autoRepairTried.contains(record.id) {
                autoRepairTried.insert(record.id)
                autoRepair(record)
                continue
            }
            if notifiedHealth[record.id] != current {
                notifiedHealth[record.id] = current
                Notifier.send(title: "링크 확인 필요: \(record.name)", body: current.detail, recordID: record.id,
                              repairable: current.isRepairable)
            }
        }
    }

    /// 업데이트로 링크가 덮어써졌을 때 '새 버전으로 교체'를 자동으로 한다. 조건이 안 맞으면 알림만 보낸다.
    private func autoRepair(_ record: LinkRecord) {
        guard !isBusy else {
            Notifier.send(title: "자동 복구를 미뤘습니다: \(record.name)", body: "다른 작업이 끝난 뒤 직접 '링크 복구'를 해주세요.",
                          recordID: record.id, repairable: true)
            return
        }
        Task {
            do {
                let plan = try await Task.detached {
                    try RepairOperation.plan(linkPath: record.linkPath, targetPath: record.targetPath)
                }.value
                if let reason = autoRepairRefusal(plan) {
                    Notifier.send(title: "자동 복구하지 않았습니다: \(record.name)", body: reason + " 직접 확인한 뒤 '링크 복구'를 해주세요.",
                                  recordID: record.id, repairable: true)
                    return
                }
                try await runRepair(plan, record: record, mode: .replaceWithLocal, keepBackups: true,
                                    hashVerify: hashVerifyDefault)
                Notifier.send(title: "자동 복구했습니다: \(record.name)",
                              body: "링크 자리에 생긴 새 버전을 외장으로 옮기고 다시 링크했습니다. 옛 버전은 \(retentionDays)일 동안 보관합니다.",
                              recordID: record.id, repairable: false)
            } catch {
                if isCancellation(error) { return }
                Notifier.send(title: "자동 복구 실패: \(record.name)", body: errorText(error), recordID: record.id, repairable: true)
            }
            refreshHealth()
        }
    }

    private func autoRepairRefusal(_ plan: RepairPlan) -> String? {
        if plan.isBlocked { return plan.issues.blockers.first?.message ?? "지금은 고칠 수 없는 상태입니다." }
        if plan.requiresPrivilege { return "관리자 암호가 필요한 위치입니다." }
        if let comparison = plan.comparison, comparison.targetBytes > 0,
           Double(comparison.localBytes) < Double(comparison.targetBytes) * 0.5 {
            return "링크 자리에 생긴 항목(\(Paths.formatBytes(comparison.localBytes)))이 외장 쪽(\(Paths.formatBytes(comparison.targetBytes)))보다 너무 작아서, 업데이트가 아니라 디스크가 빠졌을 때 생긴 폴더일 수 있습니다."
        }
        return nil
    }

    // MARK: - 백업 보관

    private func loadBackups() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: backupsURL), let items = try? decoder.decode([BackupItem].self, from: data) {
            backups = items
        }
        purgeExpiredBackups()
    }

    private func saveBackups() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try? encoder.encode(backups).write(to: backupsURL, options: .atomic)
    }

    private func addBackups(_ paths: [String], label: String) {
        guard !paths.isEmpty else { return }
        let deadline = Date().addingTimeInterval(TimeInterval(retentionDays) * 86_400)
        backups.append(contentsOf: paths.map { BackupItem(path: $0, label: label, deleteAfter: deadline) })
        saveBackups()
    }

    /// 보관 기간이 지난 백업을 지운다. all이 true면 기간과 상관없이 모두.
    func purgeExpiredBackups(all: Bool = false) {
        let now = Date()
        let due = backups.filter { all || $0.deleteAfter <= now }
        guard !due.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            var removed: [String] = []
            for item in due {
                if !Paths.existsNoFollow(item.path) {
                    removed.append(item.path)
                } else if (try? LinkRemoval.removeLeftover(item.path)) != nil {
                    removed.append(item.path)
                }
            }
            await self?.finishPurge(removed)
        }
    }

    private func finishPurge(_ removed: [String]) {
        guard !removed.isEmpty else { return }
        backups.removeAll { removed.contains($0.path) }
        saveBackups()
    }

    // MARK: - 창 · 로그인 항목

    func showMainWindow(select id: UUID? = nil) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if let window = NSApp.windows.first(where: { $0.title == "링크 관리자" && $0.styleMask.contains(.titled) }) {
            window.makeKeyAndOrderFront(nil)
        } else if let openWindowAction {
            openWindowAction(id: "main")
        } else {
            // 창이 하나도 없으면 자기 자신을 다시 열어서(reopen) 기본 창을 띄운다
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: NSWorkspace.OpenConfiguration())
        }
        if let id {
            filter = .all
            selection = [id]
        }
    }

    func setLoginItem(_ enabled: Bool) {
        do {
            try LoginItem.setEnabled(enabled)
        } catch {
            message = UserMessage(title: "로그인 항목 설정 실패", body: errorText(error))
        }
        loginItemEnabled = LoginItem.isEnabled
        if enabled && LoginItem.needsApproval {
            message = UserMessage(title: "로그인 항목 허용이 필요합니다",
                                  body: "시스템 설정 › 일반 › 로그인 항목 및 확장 프로그램에서 '링크 관리자'(SymlinkKeeper)를 허용해 주세요.")
            LoginItem.openSettings()
        }
    }

    private func reportLeftovers(_ paths: [String], title: String, body: String) {
        guard !paths.isEmpty else { return }
        message = UserMessage(title: title, body: body + "\n\n" + paths.joined(separator: "\n"),
                              revealPaths: paths, leftoverPaths: paths.filter(LinkRemoval.isLeftover))
    }

    func cleanUpLeftovers(_ paths: [String]) {
        message = nil
        Task {
            for path in paths {
                do {
                    let privileged = !Paths.isRoot && !Paths.isWritableDirectory(Paths.parent(path))
                    _ = try await perform("남은 항목 정리", entry: nil, privileged: privileged,
                                          request: .removeLeftover(path: path)) { _, _ in
                        try LinkRemoval.removeLeftover(path)
                        return OpOutcome()
                    }
                } catch {
                    if !isCancellation(error) { show(error, title: "정리 실패") }
                }
            }
        }
    }

    // MARK: - 기존 링크 가져오기

    func beginImport() {
        guard !isBusy else { return busyNotice() }
        guard let directory = Panels.chooseFolder(message: "심볼릭 링크를 찾을 폴더를 고르세요. 하위 폴더까지 모두 찾습니다.", prompt: "스캔") else { return }
        var state = ImportState(directory: directory)
        state.alreadyRegistered = Set(records.map { Paths.key($0.linkPath) })
        importState = state
        let token = state.token
        let report: @Sendable (Int) -> Void = { [weak self] visited in
            Task { @MainActor in self?.importState?.visited = visited }
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result {
                try SymlinkScanner.scan(directory: directory, cancel: token) { visited, _ in report(visited) }
            }
            await self?.finishImportScan(result)
        }
    }

    private func finishImportScan(_ result: Result<[FoundSymlink], Error>) {
        guard var state = importState else { return }
        switch result {
        case .success(let found):
            state.found = found.sorted { $0.linkPath.localizedStandardCompare($1.linkPath) == .orderedAscending }
            state.selected = Set(found.filter { !state.alreadyRegistered.contains(Paths.key($0.linkPath)) }.map(\.id))
            state.scanning = false
            importState = state
        case .failure(let error):
            importState = nil
            if !isCancellation(error) { show(error, title: "스캔 실패") }
        }
    }

    func confirmImport() {
        guard let state = importState else { return }
        importState = nil
        let chosen = state.found.filter { state.selected.contains($0.id) && !state.alreadyRegistered.contains(Paths.key($0.linkPath)) }
        guard !chosen.isEmpty else { return }
        let newRecords = chosen.map(LinkRecord.imported(from:))
        changeRegistry { $0.append(contentsOf: newRecords) }
        filter = .kind(.imported)
        refreshHealth()
    }

    // MARK: - 미완료 작업 복구

    func runRecovery() {
        let entries = recoveryEntries
        recoveryEntries = []
        Task {
            var lines: [String] = []
            for entry in entries {
                let report = await Task.detached { JournalRecovery.recover(entry) }.value
                switch report.outcome {
                case .moveCompleted(let record): upsertRecord(record)
                case .restoreCompleted(let linkPath): changeRegistry { $0.removeAll { Paths.isSame($0.linkPath, linkPath) } }
                case .retargetCompleted(let linkPath, let newTarget): updateTarget(linkPath: linkPath, newTarget: newTarget, volume: nil)
                case .repairCompleted(let linkPath, let backups): addBackups(backups, label: Paths.name(linkPath))
                case .returnedToOriginal, .needsAttention: break
                }
                journal.end(entry.id)
                lines.append("■ \(entry.summary)\n\(report.message)")
            }
            message = UserMessage(title: "복구 결과", body: lines.joined(separator: "\n\n"))
            refreshHealth()
        }
    }

    func postponeRecovery() {
        recoveryEntries = []
    }

    // MARK: - 실행 도우미

    private func runPlanning<T: Sendable>(
        _ title: String,
        _ work: @escaping @Sendable (CancellationToken, @escaping @Sendable (Int) -> Void) throws -> T
    ) async throws -> T {
        let token = CancellationToken()
        operation = ActiveOperation(title: title, progress: OperationProgress(phase: .scanning), token: token, isPlanning: true)
        defer { operation = nil }
        let onScan: @Sendable (Int) -> Void = { [weak self] visited in
            Task { @MainActor in self?.operation?.progress = OperationProgress(phase: .scanning, itemsDone: visited) }
        }
        return try await Task.detached(priority: .userInitiated) { try work(token, onScan) }.value
    }

    private func perform(
        _ title: String, entry: JournalEntry?, privileged: Bool, request: PrivilegedRequest,
        local: @escaping @Sendable (@escaping ProgressHandler, CancellationToken) throws -> OpOutcome
    ) async throws -> OpOutcome {
        let token = CancellationToken()
        operation = ActiveOperation(title: title, token: token, isPlanning: false)
        operationEpoch += 1
        defer {
            operation = nil
            operationEpoch += 1
        }
        if let entry { try journal.begin(entry) }
        defer { if let entry { journal.end(entry.id) } }
        let progress: ProgressHandler = { [weak self] value in
            Task { @MainActor in self?.operation?.update(value) }
        }

        if privileged {
            guard let executable = Bundle.main.executablePath else {
                throw AppError(message: "앱 실행 파일 경로를 찾을 수 없습니다.")
            }
            let runner = PrivilegedRunner(executablePath: executable)
            let response = try await runner.run(request, reason: "링크 관리자가 '\(title)' 작업을 하려면 관리자 암호가 필요합니다.",
                                                progress: progress, cancel: token)
            guard response.success else {
                if response.cancelled { throw LKError.cancelled }
                throw AppError(message: response.errorMessage ?? "알 수 없는 오류")
            }
            return OpOutcome(record: response.record, newTarget: response.newTarget,
                             targetVolume: response.targetVolume, leftovers: response.leftoverPaths,
                             records: response.records, failures: response.failures)
        }
        return try await Task.detached(priority: .userInitiated) { try local(progress, token) }.value
    }

    func cancelOperation() {
        operation?.token.cancel()
    }

    private func isCancellation(_ error: Error) -> Bool {
        (error as? LKError)?.isCancellation ?? false
    }

    func show(_ error: Error, title: String) {
        message = UserMessage(title: title, body: errorText(error))
    }

    private func busyNotice() {
        let alert = NSAlert()
        alert.messageText = "다른 작업이 진행 중입니다"
        alert.informativeText = "지금 작업(또는 확인창)이 끝난 뒤 다시 시도하세요."
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }
}
