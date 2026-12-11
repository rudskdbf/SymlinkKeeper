import LinkKeeperCore
import SwiftUI

/// 자동 옮기기 규칙 창: 감시할 폴더 → 옮길 위치, 조건, 옮긴 뒤 붙일 태그.
struct RulesView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: UUID?
    @State private var deletion: UUID?

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(model.rules) { rule in
                    RuleRow(rule: rule).tag(rule.id)
                }
            }
            .overlay {
                if model.rules.isEmpty {
                    ContentUnavailableView("규칙이 없습니다", systemImage: "arrow.right.doc.on.clipboard",
                                           description: Text("아래 ＋ 버튼으로 감시할 폴더를 추가하세요."))
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 2) {
                    Button { if let id = model.addRuleChoosingFolders() { selection = id } } label: {
                        Image(systemName: "plus").frame(width: 24, height: 20)
                    }
                    .help("새 규칙 만들기")
                    Button { deletion = selection } label: {
                        Image(systemName: "minus").frame(width: 24, height: 20)
                    }
                    .disabled(selection == nil)
                    .help("선택한 규칙 지우기")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(8)
            }
        } detail: {
            if let id = selection, model.rules.contains(where: { $0.id == id }) {
                RuleEditor(ruleID: id).id(id)
            } else {
                ContentUnavailableView {
                    Label("자동 옮기기", systemImage: "arrow.right.doc.on.clipboard")
                } description: {
                    Text("감시할 폴더에 새로 넣은 파일·폴더를, 복사나 다운로드가 끝나면 자동으로 외장 디스크로 옮기고 원래 자리에 링크를 남깁니다.")
                } actions: {
                    Button("새 규칙 만들기…") { if let id = model.addRuleChoosingFolders() { selection = id } }
                }
            }
        }
        .confirmationDialog("규칙을 지울까요?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        )) {
            Button("규칙 지우기", role: .destructive) {
                if let deletion { model.deleteRule(deletion) }
                selection = nil
            }
        } message: {
            Text("자동 옮기기만 멈춥니다. 이미 옮긴 항목과 링크는 그대로입니다.")
        }
        .onAppear {
            model.load()
            if selection == nil { selection = model.rules.first?.id }
        }
    }
}

private struct RuleRow: View {
    @Environment(AppModel.self) private var model
    let rule: OffloadRule

    var body: some View {
        HStack {
            Toggle("", isOn: Binding(
                get: { rule.enabled },
                set: { var updated = rule; updated.enabled = $0; model.updateRule(updated) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(Paths.name(rule.sourceFolder)) → \(Paths.name(rule.destinationFolder))").lineLimit(1)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var status: String {
        if !rule.enabled { return "꺼짐" }
        if !rule.destinationAvailable { return "옮길 디스크 연결 안 됨" }
        var parts: [String] = []
        if let waiting = model.offloadWaiting[rule.id], !waiting.isEmpty { parts.append("대기 \(waiting.count)") }
        if !rule.skipped.isEmpty { parts.append("건너뜀 \(rule.skipped.count)") }
        if let last = rule.lastMoved {
            parts.append("마지막 " + last.formatted(.relative(presentation: .named)))
        }
        return parts.isEmpty ? "감시 중" : parts.joined(separator: " · ")
    }
}

private struct RuleEditor: View {
    @Environment(AppModel.self) private var model
    let ruleID: UUID
    @State private var confirmExisting = false

    private var rule: OffloadRule? { model.rules.first { $0.id == ruleID } }

    private func binding<T>(_ keyPath: WritableKeyPath<OffloadRule, T>, default value: T) -> Binding<T> {
        Binding(
            get: { rule?[keyPath: keyPath] ?? value },
            set: { newValue in
                guard var updated = rule else { return }
                updated[keyPath: keyPath] = newValue
                model.updateRule(updated)
            }
        )
    }

    var body: some View {
        if let rule {
            Form {
                Section("경로") {
                    folderRow("감시할 폴더", rule.sourceFolder) { path in
                        var updated = rule
                        updated.sourceFolder = Paths.canonical(path)
                        updated.ignoredNames = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
                        updated.skipped = [:]
                        model.updateRule(updated)
                    }
                    folderRow("옮길 위치", rule.destinationFolder) { path in
                        var updated = rule
                        updated.destinationFolder = Paths.canonicalDirectory(path)
                        model.updateRule(updated)
                    }
                    ForEach(rule.validate()) { issue in
                        Label(issue.message, systemImage: issue.severity == .block ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(issue.severity == .block ? .red : .orange)
                            .font(.callout)
                    }
                }

                Section {
                    Toggle("폴더 옮기기", isOn: binding(\.includeFolders, default: true))
                    Toggle("파일 옮기기", isOn: binding(\.includeFiles, default: true))
                    LabeledContent("기다리는 시간") {
                        UnitValueField(
                            value: Binding(
                                get: { Int64(rule.settleSeconds) },
                                set: { var updated = rule; updated.settleSeconds = Int($0); model.updateRule(updated) }
                            ),
                            units: [("초", 1), ("분", 60), ("시간", 3600)],
                            presets: [("10초", 10), ("30초", 30), ("1분", 60), ("2분", 120), ("5분", 300), ("10분", 600), ("30분", 1800)],
                            range: 5...86_400
                        )
                    }
                    LabeledContent("최소 크기") {
                        UnitValueField(
                            value: binding(\.minimumBytes, default: 0),
                            units: [("MB", 1_000_000), ("GB", 1_000_000_000)],
                            presets: [("제한 없음", 0), ("10MB", 10_000_000), ("100MB", 100_000_000), ("500MB", 500_000_000),
                                      ("1GB", 1_000_000_000), ("5GB", 5_000_000_000), ("10GB", 10_000_000_000)],
                            range: 0...Int64.max / 2,
                            zeroText: "제한 없음"
                        )
                    }
                } header: {
                    Text("조건")
                } footer: {
                    Text("숫자를 직접 적거나 오른쪽 목록에서 고르세요. 폴더 바로 아래 항목만 하나씩 옮깁니다. 크기와 수정 시각이 '기다리는 시간' 동안 그대로여야 복사·다운로드가 끝난 것으로 보고 옮깁니다. 최소 크기를 0으로 두면 크기와 상관없이 옮깁니다. 숨김 파일과 .download·.part 같은 받는 중인 파일은 건드리지 않습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("옮긴 뒤") {
                    LabeledContent("붙일 태그") {
                        FlowLayout {
                            ForEach(model.allTags, id: \.self) { tag in
                                let on = rule.tags.contains(tag)
                                Button {
                                    var updated = rule
                                    if on { updated.tags.removeAll { $0 == tag } } else { updated.tags.append(tag) }
                                    model.updateRule(updated)
                                } label: {
                                    HStack(spacing: 4) {
                                        TagDot(tag: tag)
                                        Text(tag)
                                        if on { Image(systemName: "checkmark").font(.caption2.bold()) }
                                    }
                                    .font(.callout)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(on ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    Toggle("자동 복구 켜기 (업데이트로 덮어써지면 새 버전으로 교체)", isOn: binding(\.autoRepair, default: true))
                }

                Section("상태") {
                    if let moving = model.offloadMoving {
                        Label("옮기는 중: \(moving)", systemImage: "arrow.right.circle")
                    }
                    let waiting = model.offloadWaiting[rule.id] ?? []
                    if waiting.isEmpty {
                        Text("기다리는 항목 없음").foregroundStyle(.secondary)
                    } else {
                        DisclosureGroup("복사·다운로드가 끝나길 기다리는 항목 \(waiting.count)개") {
                            ForEach(waiting, id: \.self) { Text($0).font(.callout) }
                        }
                    }
                    if !rule.skipped.isEmpty {
                        let privileged = rule.skipped.filter { model.isPrivilegeSkip($0.value) }.count
                        if privileged > 0 {
                            HStack {
                                Label("관리자 암호가 필요한 항목 \(privileged)개", systemImage: "lock.fill")
                                    .foregroundStyle(.blue)
                                Spacer()
                                Button("관리자 암호로 모두 옮기기") { model.movePrivilegedSkipped(rule.id) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(model.isBusy)
                            }
                        }
                        if rule.skipped.count > privileged {
                            HStack {
                                Spacer()
                                Button("나머지 모두 다시 시도") {
                                    for (name, reason) in rule.skipped where !model.isPrivilegeSkip(reason) {
                                        model.retrySkipped(rule.id, name: name)
                                    }
                                }
                            }
                        }
                        DisclosureGroup("옮기지 못한 항목 \(rule.skipped.count)개") {
                            ForEach(rule.skipped.keys.sorted(), id: \.self) { name in
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(name)
                                        Text(rule.skipped[name] ?? "").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if model.isPrivilegeSkip(rule.skipped[name] ?? "") {
                                        Button("이것만 옮기기") { model.movePrivilegedSkipped(rule.id, names: [name]) }
                                            .disabled(model.isBusy)
                                    } else {
                                        Button("다시 시도") { model.retrySkipped(rule.id, name: name) }
                                    }
                                }
                            }
                        }
                    }
                    if !rule.ignoredNames.isEmpty {
                        HStack {
                            Text("규칙을 만들 때 있던 항목 \(rule.ignoredNames.count)개는 옮기지 않습니다.")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("이것도 옮기기…") { confirmExisting = true }
                        }
                    }
                    Button("지금 확인") { model.checkRulesNow() }
                }

                Section {
                    Text("폴더 자체를 외장으로 옮겨도 괜찮다면, 그 폴더를 통째로 '외장 디스크로 옮기기' 하는 편이 더 간단합니다. 그러면 안에 넣는 파일은 처음부터 외장에 저장됩니다. 이 규칙은 폴더는 내장에 그대로 두고 안의 항목만 옮기고 싶을 때 쓰세요.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .confirmationDialog("지금 들어 있는 항목도 옮길까요?", isPresented: $confirmExisting) {
                Button("\(rule.ignoredNames.count)개 모두 옮기기") { model.includeExistingItems(rule.id) }
            } message: {
                Text("규칙을 만들 때 이미 있던 항목들도 조건에 맞으면 외장 디스크로 옮기고 링크를 남깁니다.")
            }
        }
    }

    private func folderRow(_ title: String, _ path: String, change: @escaping (String) -> Void) -> some View {
        LabeledContent(title) {
            HStack {
                Text(Fmt.abbreviate(path))
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Button("변경…") {
                    if let picked = Panels.chooseFolder(message: "\(title)를 고르세요.", prompt: "선택", startingAt: path) {
                        change(picked)
                    }
                }
            }
        }
    }
}

struct OpenRulesButton: View {
    @Environment(\.openWindow) private var openWindow
    var title = "자동 옮기기 규칙…"

    var body: some View {
        Button(title, systemImage: "arrow.right.doc.on.clipboard") { openWindow(id: "rules") }
    }
}

/// 숫자를 직접 적고 단위를 고르거나, 목록에서 자주 쓰는 값을 고르는 칸.
/// value는 가장 작은 단위(초, 바이트)로 저장한다.
struct UnitValueField: View {
    @Binding var value: Int64
    let units: [(label: String, factor: Int64)]
    let presets: [(label: String, value: Int64)]
    let range: ClosedRange<Int64>
    var zeroText: String?

    @State private var text = ""
    @State private var unitIndex = 0
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            TextField("값", text: $text, prompt: zeroText.map { Text($0) })
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 88)
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
            Picker("단위", selection: $unitIndex) {
                ForEach(units.indices, id: \.self) { Text(units[$0].label).tag($0) }
            }
            .labelsHidden()
            .frame(width: 76)
            .onChange(of: unitIndex) { _, _ in commit() }
            Menu {
                ForEach(presets.indices, id: \.self) { index in
                    Button(presets[index].label) {
                        value = presets[index].value
                        sync()
                    }
                }
            } label: {
                Image(systemName: "list.bullet")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("자주 쓰는 값")
        }
        .onAppear(perform: sync)
        .onChange(of: value) { _, _ in if !focused { sync() } }
    }

    /// 저장된 값을 가장 큰 딱 나누어떨어지는 단위로 보여준다 (예: 120초 → 2분).
    private func sync() {
        if value == 0 && zeroText != nil {
            text = ""   // 비워 두면 '제한 없음'이 흐리게 보인다
            return
        }
        let index = units.indices.last { value != 0 && value % units[$0].factor == 0 } ?? unitIndex
        unitIndex = value == 0 ? unitIndex : index
        let number = Double(value) / Double(units[unitIndex].factor)
        text = number == number.rounded() ? String(Int64(number)) : String(format: "%.2f", number)
    }

    private func commit() {
        let cleaned = text.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty && zeroText != nil {
            value = 0
            return
        }
        guard let number = Double(cleaned), number >= 0 else {
            sync()
            return
        }
        let raw = Int64((number * Double(units[unitIndex].factor)).rounded())
        let clamped = min(max(raw, range.lowerBound), range.upperBound)
        if clamped != value { value = clamped }
        sync()
    }
}
