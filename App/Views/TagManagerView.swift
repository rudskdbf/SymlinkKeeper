import LinkKeeperCore
import SwiftUI

/// 태그 관리자 창: 태그 만들기·이름 바꾸기·색 정하기·지우기, 태그별로 붙일 항목 고르기.
struct TagManagerView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: String?
    @State private var deletion: String?

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(model.tagCounts, id: \.tag) { item in
                    HStack {
                        TagDot(tag: item.tag, size: 11)
                        Text(item.tag)
                        Spacer()
                        Text("\(item.count)").foregroundStyle(.secondary).monospacedDigit()
                    }
                    .tag(item.tag)
                    .contextMenu {
                        Button("태그 지우기…") { deletion = item.tag }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 2) {
                    Button { selection = model.createTag() } label: {
                        Image(systemName: "plus").frame(width: 24, height: 20)
                    }
                    .help("새 태그 만들기")
                    Button { deletion = selection } label: {
                        Image(systemName: "minus").frame(width: 24, height: 20)
                    }
                    .disabled(selection == nil)
                    .help("선택한 태그 지우기")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(8)
            }
        } detail: {
            if let tag = selection, model.allTags.contains(tag) {
                TagDetail(tag: tag) { selection = $0 }
                    .id(tag)
            } else {
                ContentUnavailableView("태그를 선택하세요", systemImage: "tag",
                                       description: Text("왼쪽 아래 ＋ 버튼으로 새 태그를 만들 수 있습니다."))
            }
        }
        .confirmationDialog("태그를 지울까요?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { tag in
            Button("'\(tag)' 태그 지우기", role: .destructive) {
                model.deleteTag(tag)
                if selection == tag { selection = nil }
            }
        } message: { tag in
            Text("태그 목록과 모든 항목에서 '\(tag)'를 뺍니다 (\(model.usageCount(of: tag))개 항목). 파일과 링크는 그대로입니다.")
        }
        .onAppear {
            // 앱을 다시 열 때 이 창이 먼저 복원될 수 있으므로 여기서도 불러온다 (한 번만 실행됨)
            model.load()
            if selection == nil { selection = model.allTags.first }
        }
    }
}

private struct TagDetail: View {
    @Environment(AppModel.self) private var model
    let tag: String
    let onRename: (String) -> Void
    @State private var name = ""
    @State private var search = ""

    var body: some View {
        let records = model.records
            .filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.linkPath.localizedCaseInsensitiveContains(search) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        Form {
            Section {
                LabeledContent("이름") {
                    HStack {
                        TextField("이름", text: $name)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(rename)
                        Button("이름 바꾸기", action: rename)
                            .disabled(LinkRecord.normalizedTag(name) == nil || LinkRecord.normalizedTag(name) == tag)
                    }
                }
                LabeledContent("색") {
                    HStack(spacing: 7) {
                        colorButton(nil)
                        ForEach(TagPalette.allCases) { colorButton($0) }
                    }
                }
                LabeledContent("미리보기") { TagChip(tag: tag) }
                LabeledContent("붙은 항목", value: "\(model.usageCount(of: tag))개")
            }

            Section("항목 — 체크하면 이 태그가 붙습니다") {
                TextField("항목 검색", text: $search, prompt: Text("이름이나 경로로 찾기"))
                if model.records.isEmpty {
                    Text("아직 목록에 항목이 없습니다.").foregroundStyle(.secondary)
                }
                ForEach(records) { record in
                    Toggle(isOn: Binding(
                        get: { record.tags.contains(tag) },
                        set: { model.setTag(tag, on: [record.id], enabled: $0) }
                    )) {
                        HStack {
                            Image(systemName: record.isDirectory ? "folder.fill" : "doc.fill")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(record.name)
                                Text(Fmt.abbreviate(record.linkPath))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { name = tag }
    }

    /// Finder 태그 색 고르기처럼 동그라미 버튼. nil은 색 없음.
    private func colorButton(_ palette: TagPalette?) -> some View {
        let selected = model.tagPalette(tag) == palette
        return Button { model.setTagColor(tag, palette) } label: {
            ZStack {
                if let palette {
                    Circle().fill(palette.color)
                } else {
                    Circle().strokeBorder(.secondary, lineWidth: 1.2)
                }
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(palette == nil ? Color.secondary : .white)
                }
            }
            .frame(width: 18, height: 18)
        }
        .buttonStyle(.plain)
        .help(palette?.label ?? "색 없음")
        .accessibilityLabel(palette?.label ?? "색 없음")
    }

    private func rename() {
        guard let newName = LinkRecord.normalizedTag(name), newName != tag else { return }
        model.renameTag(tag, to: newName)
        onRename(newName)
    }
}

/// 메뉴·툴바에서 태그 관리자 창을 여는 버튼.
struct OpenTagManagerButton: View {
    @Environment(\.openWindow) private var openWindow
    var title = "태그 관리자…"
    var symbol = "tag"

    var body: some View {
        Button(title, systemImage: symbol) { openWindow(id: "tags") }
    }
}
