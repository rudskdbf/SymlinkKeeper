import LinkKeeperCore
import SwiftUI

struct LinkTableView: View {
    @Environment(AppModel.self) private var model
    @State private var sortOrder = [KeyPathComparator(\LinkRecord.createdAt, order: .reverse)]

    var body: some View {
        @Bindable var model = model
        if model.records.isEmpty {
            ContentUnavailableView {
                Label("아직 링크가 없습니다", systemImage: "link")
            } description: {
                Text("큰 폴더를 외장 디스크로 옮기고 원래 자리에 링크를 남겨보세요.\nFinder에서 우클릭하거나 아래 버튼으로 시작할 수 있습니다.")
            } actions: {
                Button("옮기고 링크 남기기…") { model.beginMoveChoosingItems() }
                Button("폴더 스캔해서 기존 링크 가져오기…") { model.beginImport() }
            }
        } else {
            Table(model.filteredRecords.sorted(using: sortOrder), selection: $model.selection, sortOrder: $sortOrder) {
                TableColumn("이름", value: \.name) { record in
                    Label {
                        Text(record.name)
                    } icon: {
                        Image(systemName: record.isDirectory ? "folder.fill" : "doc.fill")
                            .foregroundStyle(record.isDirectory ? Color.accentColor : .secondary)
                    }
                    .help(record.linkPath)
                }
                .width(min: 100, ideal: 140)

                TableColumn("링크 위치", value: \.parentPath) { record in
                    Text(Fmt.parent(record.linkPath))
                        .foregroundStyle(.secondary)
                        .truncationMode(.middle)
                        .help(record.linkPath)
                }
                .width(min: 90, ideal: 140)

                TableColumn("실제 위치", value: \.targetPath) { record in
                    Text(Fmt.abbreviate(record.targetPath))
                        .truncationMode(.middle)
                        .help(record.targetPath)
                }
                .width(min: 110, ideal: 200)

                TableColumn("크기", value: \.sortSize) { record in
                    if model.sizing.contains(record.id) && record.sizeBytes == nil {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(Fmt.bytes(record.sizeBytes)).monospacedDigit()
                    }
                }
                .width(min: 60, ideal: 80, max: 110)

                TableColumn("만든 날짜", value: \.createdAt) { record in
                    Text(record.createdAt, format: Date.FormatStyle(date: .numeric, time: .shortened))
                        .foregroundStyle(.secondary)
                }
                .width(min: 100, ideal: 120)

                TableColumn("태그", value: \.tagSortKey) { record in
                    HStack(spacing: 8) {
                        ForEach(record.tags, id: \.self) { TagChip(tag: $0) }
                    }
                    .help(record.tags.joined(separator: ", "))
                }
                .width(min: 60, ideal: 120)

                TableColumn("상태") { record in
                    HealthBadge(health: model.health[record.id], compact: true)
                }
                .width(min: 100, ideal: 140)
            }
            .contextMenu(forSelectionType: LinkRecord.ID.self) { ids in
                RecordMenu(records: ids.compactMap { model.record($0) })
            } primaryAction: { ids in
                if let id = ids.first, let record = model.record(id) {
                    model.reveal(model.health[record.id] == .ok ? record.targetPath : record.linkPath)
                }
            }
            .overlay {
                if model.filteredRecords.isEmpty {
                    ContentUnavailableView.search
                }
            }
        }
    }
}

/// 행 우클릭 메뉴와 정보 패널 버튼이 함께 쓰는 동작.
struct RecordMenu: View {
    @Environment(AppModel.self) private var model
    let records: [LinkRecord]

    var body: some View {
        if records.count == 1, let record = records.first {
            let health = model.health[record.id]
            if health?.isRepairable == true {
                Button("링크 복구…") { model.beginRepair(record) }
                Divider()
            }
            Button("Finder에서 링크 보기") { model.reveal(record.linkPath) }
                .disabled(health == .linkMissing)
            Button("Finder에서 실제 위치 보기") { model.reveal(record.targetPath) }
                .disabled(Paths.statInfo(record.targetPath) == nil)
            Divider()
            if record.kind != .linkOnly {
                Button("되돌리기 (원래 자리로 다시 옮기기)…") { model.beginRestore(record) }
            }
            if record.kind != .moved {
                Button("링크 삭제 (원본은 그대로)…") { model.unlinkCandidate = record }
            }
            Menu("대상 변경") {
                Button("링크만 다른 경로로 바꾸기…") { model.beginRepoint(record) }
                Button("데이터를 새 위치로 옮기고 링크 바꾸기…") { model.beginRetargetMove(record) }
                if case .volumeRemounted(let suggestion) = health {
                    Divider()
                    Button("제안된 경로로 바꾸기: \(Fmt.abbreviate(suggestion))") { model.beginRepoint(record, newTarget: suggestion) }
                }
            }
            Divider()
        }
        Menu("태그") {
            let ids = Set(records.map(\.id))
            ForEach(model.tagSuggestions, id: \.self) { tag in
                Toggle(tag, isOn: Binding(
                    get: { !records.isEmpty && records.allSatisfy { $0.tags.contains(tag) } },
                    set: { model.setTag(tag, on: ids, enabled: $0) }
                ))
            }
            Divider()
            Button("새 태그…") { model.tagPrompt = TagPrompt(purpose: .add(ids)) }
            OpenTagManagerButton()
        }
        Button("크기 다시 계산") { model.recomputeSizes(Set(records.map(\.id))) }
        Button("목록에서 제거…") { model.removalCandidates = records }
    }
}

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let selected = model.selectedRecords
        if selected.count == 1, let record = selected.first {
            Details(record: record, health: model.health[record.id])
        } else {
            ContentUnavailableView(selected.isEmpty ? "항목을 선택하세요" : "\(selected.count)개 선택됨",
                                   systemImage: "sidebar.right")
        }
    }

    private struct Details: View {
        @Environment(AppModel.self) private var model
        let record: LinkRecord
        let health: LinkHealth?
        @State private var newTag = ""

        var body: some View {
            Form {
                Section {
                    LabeledContent("이름", value: record.name)
                    LabeledContent("종류", value: record.kind.label)
                    LabeledContent("상태") { HealthBadge(health: health) }
                    if let health, health != .ok {
                        Text(health.detail).font(.callout).foregroundStyle(.secondary)
                        if health.isRepairable {
                            Button("링크 복구…") { model.beginRepair(record) }
                                .disabled(model.isBusy)
                        }
                    }
                }
                Section("태그") {
                    if !record.tags.isEmpty {
                        FlowLayout {
                            ForEach(record.tags, id: \.self) { tag in
                                TagChip(tag: tag) { model.setTag(tag, on: [record.id], enabled: false) }
                            }
                        }
                    }
                    HStack {
                        TextField("태그", text: $newTag, prompt: Text("새 태그 이름"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(addTag)
                        Button("추가", action: addTag)
                            .disabled(LinkRecord.normalizedTag(newTag) == nil)
                        Menu {
                            ForEach(model.tagSuggestions.filter { !record.tags.contains($0) }, id: \.self) { tag in
                                Button(tag) { model.setTag(tag, on: [record.id], enabled: true) }
                            }
                        } label: {
                            Image(systemName: "tag")
                        }
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("자주 쓰는 태그")
                    }
                }
                Section("위치") {
                    pathRow("링크 위치", record.linkPath)
                    pathRow("실제 위치", record.targetPath)
                }
                Section("정보") {
                    LabeledContent("크기", value: Fmt.bytes(record.sizeBytes))
                    if let files = record.fileCount { LabeledContent("파일 수", value: Fmt.count(files)) }
                    LabeledContent("만든 날짜") { Text(record.createdAt, format: .dateTime) }
                    if let volume = record.targetVolume {
                        LabeledContent("대상 디스크", value: "\(volume.displayName) (\(volume.fileSystemType))")
                    }
                }
                if record.kind == .moved {
                    Section {
                        Toggle("업데이트로 덮어써지면 자동 복구", isOn: Binding(
                            get: { record.autoRepair },
                            set: { model.setAutoRepair($0, for: record.id) }
                        ))
                        Text("링크 자리가 실제 폴더나 앱으로 바뀌면 '새 버전으로 교체'를 자동으로 합니다. 옛 버전은 \(model.retentionDays)일 동안 보관합니다. 디스크가 빠졌을 때 생긴 작은 폴더처럼 보이면 자동으로 하지 않고 알림만 보냅니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    if case .volumeRemounted(let suggestion) = health {
                        Button("제안된 경로로 바꾸기") { model.beginRepoint(record, newTarget: suggestion) }
                    }
                    if record.kind != .linkOnly {
                        Button("되돌리기…") { model.beginRestore(record) }
                    }
                    if record.kind != .moved {
                        Button("링크 삭제…") { model.unlinkCandidate = record }
                    }
                    Menu("대상 변경") {
                        Button("링크만 다른 경로로 바꾸기…") { model.beginRepoint(record) }
                        Button("데이터를 새 위치로 옮기고 링크 바꾸기…") { model.beginRetargetMove(record) }
                    }
                }
                .disabled(model.isBusy)
            }
            .formStyle(.grouped)
        }

        private func addTag() {
            model.setTag(newTag, on: [record.id], enabled: true)
            newTag = ""
        }

        private func pathRow(_ title: String, _ path: String) -> some View {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).foregroundStyle(.secondary)
                    Spacer()
                    Button("Finder에서 보기", systemImage: "arrow.right.circle") { model.reveal(path) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(!Paths.existsNoFollow(path))
                        .help("Finder에서 보기")
                }
                Text(path)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
