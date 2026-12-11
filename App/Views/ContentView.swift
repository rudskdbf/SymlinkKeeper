import AppKit
import LinkKeeperCore
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("showInspector") private var showInspector = false
    @State private var tagText = ""

    var body: some View {
        events(tagDialogs(dialogs(alerts(base))))
    }

    // 본문이 길면 타입 검사가 끝나지 않아서 몇 덩어리로 나눈다

    private var base: some View {
        @Bindable var model = model
        return NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            LinkTableView()
                .inspector(isPresented: $showInspector) {
                    InspectorView()
                        .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
                }
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "경로 검색")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("옮기고 링크 남기기…", systemImage: "externaldrive.badge.plus") { model.beginMoveChoosingItems() }
                    Button("링크만 만들기…", systemImage: "link.badge.plus") { model.beginLinkOnlyChoosingItems() }
                    Divider()
                    Button("폴더 스캔해서 기존 링크 가져오기…", systemImage: "magnifyingglass") { model.beginImport() }
                    Divider()
                    OpenRulesButton(title: "자동 옮기기 규칙…")
                } label: {
                    Label("추가", systemImage: "plus")
                }
                .help("옮기기 · 링크 만들기 · 기존 링크 가져오기 · 자동 옮기기")
                .disabled(model.isBusy)

                OpenTagManagerButton(title: "태그 관리자")
                    .help("태그 관리자 열기")

                Button("새로고침", systemImage: "arrow.clockwise") { model.reloadRegistry() }
                    .help("링크 상태 다시 확인")

                Button("정보", systemImage: "sidebar.right") { showInspector.toggle() }
                    .help("오른쪽 정보 패널 보기/숨기기")
            }
        }
        .sheet(item: Binding(get: { model.activeSheet }, set: { if $0 == nil { model.sheetDismissed() } })) { sheet in
            switch sheet {
            case .progress: ProgressSheet()
            case .confirm(let action):
                if case .repair(let plan, let record) = action {
                    RepairSheet(plan: plan, record: record)
                } else {
                    ConfirmSheet(action: action)
                }
            case .importer: ImportSheet()
            }
        }
    }

    private func alerts(_ content: some View) -> some View {
        @Bindable var model = model
        return content
        .sheet(item: $model.message) { message in
            MessageSheet(message: message)
        }
        .alert("지난번 작업이 끝나지 않았습니다", isPresented: Binding(
            get: { !model.recoveryEntries.isEmpty && model.activeSheet == nil },
            set: { if !$0 { model.postponeRecovery() } }
        )) {
            Button("복구") { model.runRecovery() }
            Button("나중에", role: .cancel) { model.postponeRecovery() }
        } message: {
            Text("앱이 작업 중에 종료되었습니다. 실제 파일 상태를 확인해서, 원본이 온전하면 작업 전으로 되돌리고 링크까지 완성됐으면 마무리합니다.\n\n"
                 + model.recoveryEntries.map(\.summary).joined(separator: "\n"))
        }
        .alert("기록 파일을 읽을 수 없습니다", isPresented: Binding(
            get: { model.registryError != nil }, set: { _ in }
        )) {
            Button("백업에서 복원") { model.restoreRegistryFromBackup() }
            Button("기록 폴더 열기") { model.reveal(model.registry.fileURL.path) }
            Button("종료", role: .cancel) { NSApp.terminate(nil) }
        } message: {
            Text("기록을 덮어쓰지 않도록 변경을 막았습니다.\n\(model.registryError ?? "")")
        }
    }

    private func dialogs(_ content: some View) -> some View {
        content
        .confirmationDialog("목록에서 제거할까요?", isPresented: Binding(
            get: { !model.removalCandidates.isEmpty }, set: { if !$0 { model.removalCandidates = [] } }
        )) {
            Button("목록에서 제거") { model.removeFromList(model.removalCandidates) }
        } message: {
            Text("\(model.removalCandidates.count)개 항목을 목록에서만 지웁니다. 링크와 파일은 그대로 남습니다.")
        }
        .confirmationDialog("링크를 삭제할까요?", isPresented: Binding(
            get: { model.unlinkCandidate != nil }, set: { if !$0 { model.unlinkCandidate = nil } }
        ), presenting: model.unlinkCandidate) { record in
            Button("링크 삭제", role: .destructive) { model.performUnlink(record) }
        } message: { record in
            Text("\(record.linkPath)\n\n링크만 지우고 원본(\(record.targetPath))은 그대로 둡니다. 이 링크를 쓰던 앱은 더 이상 이 경로로 찾지 못합니다.")
        }
    }

    private func tagDialogs(_ content: some View) -> some View {
        content
        .alert(tagPromptTitle, isPresented: Binding(
            get: { model.tagPrompt != nil }, set: { if !$0 { model.tagPrompt = nil } }
        )) {
            TextField("예: 샘플", text: $tagText)
            Button("확인") { model.submitTagPrompt(tagText); tagText = "" }
            Button("취소", role: .cancel) { tagText = "" }
        } message: {
            Text(tagPromptMessage)
        }
        .confirmationDialog("태그를 지울까요?", isPresented: Binding(
            get: { model.tagDeletionCandidate != nil }, set: { if !$0 { model.tagDeletionCandidate = nil } }
        ), presenting: model.tagDeletionCandidate) { tag in
            Button("'\(tag)' 태그 지우기", role: .destructive) { model.deleteTag(tag) }
        } message: { tag in
            Text("모든 항목에서 '\(tag)' 태그를 뺍니다. 파일과 링크는 그대로입니다.")
        }
    }

    private func events(_ content: some View) -> some View {
        content
        .task { model.load() }
    }

    private var tagPromptTitle: String {
        if case .rename(let old) = model.tagPrompt?.purpose { return "'\(old)' 태그 이름 바꾸기" }
        return "새 태그"
    }

    private var tagPromptMessage: String {
        if case .add(let ids) = model.tagPrompt?.purpose { return "선택한 \(ids.count)개 항목에 붙일 태그 이름" }
        return "모든 항목에서 이 태그의 이름이 바뀝니다."
    }
}

/// 알림 창 대신 쓰는 메시지 창. 내용이 길면 스크롤되고 버튼은 항상 아래에 보인다.
struct MessageSheet: View {
    @Environment(AppModel.self) private var model
    let message: UserMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(message.title).font(.headline)
            ScrollView {
                Text(message.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: 40, maxHeight: 380)
            HStack {
                if !message.leftoverPaths.isEmpty {
                    Button("남은 항목 지우기", role: .destructive) { model.cleanUpLeftovers(message.leftoverPaths) }
                }
                if let path = message.leftoverPaths.first ?? message.revealPaths.first {
                    Button("Finder에서 보기") { model.reveal(path) }
                }
                Spacer()
                Button("확인") { model.message = nil }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.filter) {
            Section("상태") {
                row(.all, "전체", "tray.full")
                ForEach(LinkHealth.Category.allCases, id: \.self) { category in
                    row(.health(category), category.label, category.symbol)
                }
            }
            Section("종류") {
                row(.kind(.moved), "옮긴 항목", "externaldrive")
                row(.kind(.linkOnly), "링크만 만든 항목", "link")
                row(.kind(.imported), "가져온 링크", "square.and.arrow.down")
            }
            Section("태그") {
                ForEach(model.tagCounts, id: \.tag) { item in
                    Label {
                        Text(item.tag)
                    } icon: {
                        TagDot(tag: item.tag, size: 11)
                    }
                    .badge(item.count)
                    .tag(SidebarFilter.tag(item.tag))
                    .contextMenu {
                        Button("이름 바꾸기…") { model.tagPrompt = TagPrompt(purpose: .rename(item.tag)) }
                        Button("태그 지우기…") { model.tagDeletionCandidate = item.tag }
                    }
                }
                // Finder의 "모든 태그…"처럼 목록 맨 아래 줄
                OpenTagManagerButton(title: "태그 관리…", symbol: "ellipsis.circle")
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ filter: SidebarFilter, _ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .badge(model.count(filter))
            .tag(filter)
    }
}

struct HealthBadge: View {
    let health: LinkHealth?
    var compact = false

    var body: some View {
        if let health {
            Label(compact ? health.shortLabel : health.label, systemImage: health.symbol)
                .foregroundStyle(health.color)
                .help(health.detail)
        } else {
            Label("확인 중", systemImage: "circle.dotted")
                .foregroundStyle(.secondary)
        }
    }
}
