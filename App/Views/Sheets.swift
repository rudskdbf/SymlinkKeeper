import LinkKeeperCore
import SwiftUI

// MARK: - 확인창

struct ConfirmSheet: View {
    @Environment(AppModel.self) private var model
    let action: PendingAction
    @State private var hashVerify = false
    @State private var deleteOld = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title2.bold())
                Spacer()
                if let position { Text(position).foregroundStyle(.secondary) }
            }
            Text(explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                ForEach(rows, id: \.0) { row in
                    GridRow {
                        Text(row.0).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text(row.1).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !action.issues.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(action.issues) { issue in
                        Label {
                            Text(issue.message).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: issue.severity == .block ? "xmark.octagon.fill"
                                : issue.code == "privilege" ? "lock.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(issue.severity == .block ? .red : issue.code == "privilege" ? .blue : .orange)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }

            if showsTransferOptions {
                Toggle("파일 내용까지 비교해서 검증 (느리지만 가장 확실함)", isOn: $hashVerify)
            }
            if let deleteLabel {
                Toggle(deleteLabel, isOn: $deleteOld)
            }

            HStack {
                Spacer()
                Button(cancelLabel, role: .cancel) { model.cancelPending() }
                    .keyboardShortcut(.cancelAction)
                Button(confirmLabel) {
                    model.confirm(action, options: ConfirmOptions(hashVerify: hashVerify, deleteOld: deleteOld))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(action.isBlocked)
            }
        }
        .padding(24)
        .frame(width: 560)
        .onAppear {
            hashVerify = model.hashVerifyDefault
            // 직접 옮긴 적 없는(가져온) 링크를 되돌릴 때는 원본 삭제를 기본으로 끈다
            if case .restore(_, let record) = action { deleteOld = record.kind == .moved }
        }
    }

    private var title: String {
        switch action {
        case .move: "외장 디스크로 옮기고 링크 남기기"
        case .linkOnly: "링크만 만들기"
        case .restore: "되돌리기"
        case .repoint: "대상 변경 (링크만)"
        case .retargetMove: "대상 변경 (데이터 옮기기)"
        case .repair: "링크 복구"
        }
    }

    private var position: String? {
        switch action {
        case .move(_, let p, let t) where t > 1, .linkOnly(_, let p, let t) where t > 1: "\(p) / \(t)"
        default: nil
        }
    }

    private var explanation: String {
        switch action {
        case .move:
            "원본을 외장 디스크로 옮기고, 원래 자리에는 링크를 남깁니다. 복사 → 검증 → 원본 자리에 링크 → 원본 삭제 순서로 진행합니다. 링크가 제대로 동작하는 것을 확인하기 전에는 원본을 지우지 않고, 중간에 실패하면 원래대로 되돌립니다."
        case .linkOnly:
            "원본은 옮기지 않습니다. 고른 폴더에 원본을 가리키는 링크만 하나 생깁니다.\n원본을 외장 디스크로 옮기려던 거라면 취소하고 '외장 디스크로 옮기기'를 쓰세요."
        case .restore:
            "실제 위치의 데이터를 링크 자리로 복사·검증한 뒤 링크와 바꿔치기합니다."
        case .repoint:
            "링크가 가리키는 경로만 바꿉니다. 데이터는 옮기지 않습니다."
        case .retargetMove:
            "데이터를 새 위치로 복사·검증한 뒤 링크가 새 위치를 가리키게 바꿉니다."
        case .repair:
            ""
        }
    }

    private var rows: [(String, String)] {
        switch action {
        case .move(let plan, _, _):
            return [
                ("원본", plan.sourcePath),
                ("옮길 위치", plan.finalTargetPath),
                ("크기", Fmt.size(plan.totalBytes, allocated: plan.allocatedBytes, files: plan.fileCount)),
                ("대상 디스크", "\(plan.destinationVolume?.displayName ?? "?") · 남은 공간 \(Fmt.bytes(plan.availableBytes))"),
            ]
        case .linkOnly(let plan, _, _):
            return [("원본", plan.originalPath), ("링크 위치", plan.linkPath)]
        case .restore(let plan, _):
            return [
                ("실제 위치", plan.targetPath),
                ("되돌릴 자리", plan.linkPath),
                ("크기", Fmt.size(plan.totalBytes, allocated: plan.allocatedBytes, files: plan.fileCount)),
                ("남은 공간", Fmt.bytes(plan.availableBytes)),
            ]
        case .repoint(let plan, _):
            return [("링크", plan.linkPath), ("지금 대상", plan.currentTarget ?? "?"), ("새 대상", plan.newTarget)]
        case .retargetMove(let plan, _):
            return [
                ("링크", plan.linkPath),
                ("지금 위치", plan.oldTarget),
                ("새 위치", plan.finalTargetPath),
                ("크기", Fmt.size(plan.totalBytes, allocated: plan.allocatedBytes, files: plan.fileCount)),
                ("남은 공간", Fmt.bytes(plan.availableBytes)),
            ]
        case .repair(let plan, _):
            return [("링크", plan.linkPath), ("실제 위치", plan.targetPath)]
        }
    }

    private var showsTransferOptions: Bool {
        switch action {
        case .move, .restore, .retargetMove: true
        default: false
        }
    }

    private var deleteLabel: String? {
        switch action {
        case .restore: "끝나면 실제 위치(외장 디스크)의 원본 삭제"
        case .retargetMove: "끝나면 옛 위치의 데이터 삭제"
        default: nil
        }
    }

    private var cancelLabel: String {
        if let position, !position.isEmpty { return "이 항목 건너뛰기" }
        return "취소"
    }

    private var confirmLabel: String {
        let suffix = action.requiresPrivilege ? " (관리자 암호)" : ""
        switch action {
        case .move: return "옮기기 시작" + suffix
        case .linkOnly: return "링크 만들기" + suffix
        case .restore: return (deleteOld ? "되돌리고 외장 원본 삭제" : "되돌리기") + suffix
        case .repoint: return "링크 바꾸기" + suffix
        case .retargetMove: return "옮기고 링크 바꾸기" + suffix
        case .repair: return "복구" + suffix
        }
    }
}

// MARK: - 진행률

struct ProgressSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let operation = model.operation {
            let progress = operation.progress
            VStack(alignment: .leading, spacing: 12) {
                Text(operation.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(progress.phase.label).foregroundStyle(.secondary)

                if let fraction = progress.fraction, !operation.isPlanning {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }

                HStack {
                    Text(detail(progress, planning: operation.isPlanning)).monospacedDigit()
                    Spacer()
                    if let rate = operation.bytesPerSecond, progress.phase == .copying {
                        Text("\(Fmt.bytes(Int64(rate)))/초" + (operation.remainingSeconds.map { " · 약 \(Fmt.duration($0)) 남음" } ?? ""))
                            .monospacedDigit()
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)

                Text(progress.currentPath ?? " ")
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack {
                    if !operation.canCancel {
                        Text("마무리 중에는 취소할 수 없습니다.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("취소") { model.cancelOperation() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(!operation.canCancel)
                }
            }
            .padding(24)
            .frame(width: 480)
            .interactiveDismissDisabled()
        }
    }

    private func detail(_ progress: OperationProgress, planning: Bool) -> String {
        if planning || progress.phase == .scanning {
            return "항목 \(Fmt.count(progress.itemsDone))개 확인"
        }
        var parts: [String] = []
        if progress.bytesTotal > 0 {
            parts.append("\(Fmt.bytes(progress.bytesDone)) / \(Fmt.bytes(progress.bytesTotal))")
        }
        if progress.itemsTotal > 0 {
            parts.append("항목 \(Fmt.count(progress.itemsDone)) / \(Fmt.count(progress.itemsTotal))")
        } else if progress.itemsDone > 0 {
            parts.append("항목 \(Fmt.count(progress.itemsDone))")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 기존 링크 가져오기

struct ImportSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        if let state = model.importState {
            VStack(alignment: .leading, spacing: 12) {
                Text("기존 심볼릭 링크 가져오기").font(.title2.bold())
                Text(state.directory).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)

                if state.scanning {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("찾는 중… 항목 \(Fmt.count(state.visited))개 확인").monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, minHeight: 200)
                } else if state.found.isEmpty {
                    ContentUnavailableView("심볼릭 링크가 없습니다", systemImage: "link")
                        .frame(minHeight: 200)
                } else {
                    List(state.found) { link in
                        let registered = state.alreadyRegistered.contains(Paths.key(link.linkPath))
                        Toggle(isOn: Binding(
                            get: { model.importState?.selected.contains(link.id) ?? false },
                            set: { on in
                                if on { model.importState?.selected.insert(link.id) } else { model.importState?.selected.remove(link.id) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(Paths.name(link.linkPath)).bold()
                                    if registered { Text("이미 목록에 있음").font(.caption).foregroundStyle(.secondary) }
                                    if !link.destinationExists {
                                        Label("대상 없음", systemImage: "exclamationmark.triangle.fill")
                                            .font(.caption).foregroundStyle(.orange)
                                    }
                                    if link.isRelative {
                                        Text("상대경로").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Text(Fmt.abbreviate(link.linkPath)).font(.caption).foregroundStyle(.secondary)
                                Text("→ " + Fmt.abbreviate(link.resolvedDestination)).font(.caption)
                            }
                        }
                        .disabled(registered)
                    }
                    .frame(minHeight: 280)
                }

                HStack {
                    if !state.scanning && !state.found.isEmpty {
                        Button("모두 선택") {
                            model.importState?.selected = Set(state.found.filter { !state.alreadyRegistered.contains(Paths.key($0.linkPath)) }.map(\.id))
                        }
                        Button("모두 해제") { model.importState?.selected = [] }
                    }
                    Spacer()
                    Button("취소", role: .cancel) { model.sheetDismissed() }
                        .keyboardShortcut(.cancelAction)
                    Button("\(state.selected.count)개 가져오기") { model.confirmImport() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.scanning || state.selected.isEmpty)
                }
            }
            .padding(24)
            .frame(width: 640)
        }
    }
}

// MARK: - 설정

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("hashVerify") private var hashVerify = false
    @AppStorage("showMenuBar") private var showMenuBar = true
    @AppStorage("retentionDays") private var retentionDays = 3
    @State private var confirmPurge = false

    var body: some View {
        Form {
            Section("검증") {
                Toggle("기본으로 파일 내용(해시)까지 비교", isOn: $hashVerify)
                Text("끄면 파일 수·크기·종류를 비교합니다. 켜면 모든 파일을 다시 읽어 비교하므로 시간이 두 배쯤 걸립니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("감시") {
                Toggle("메뉴 막대에 표시 (창을 닫아도 계속 감시)", isOn: $showMenuBar)
                Toggle("로그인 시 자동 실행 (창 없이 메뉴 막대에서)", isOn: Binding(
                    get: { model.loginItemEnabled }, set: { model.setLoginItem($0) }
                ))
                Text("링크가 있는 폴더를 지켜보다가 외부 프로그램이 링크를 바꾸거나 덮어쓰면 알림을 보냅니다. 앱이 켜져 있어야 감시합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("복구 백업") {
                Stepper("보관 기간: \(retentionDays)일", value: $retentionDays, in: 1...30)
                if model.backups.isEmpty {
                    Text("보관 중인 백업이 없습니다.").foregroundStyle(.secondary)
                } else {
                    ForEach(model.backups) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.label)
                                Text(Fmt.abbreviate(item.path)).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(item.deleteAfter, format: .dateTime.month().day()).font(.caption).foregroundStyle(.secondary)
                                .help("이날 이후 자동 삭제")
                            Button("보기", systemImage: "arrow.right.circle") { model.reveal(item.path) }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                    }
                    Button("지금 모두 지우기…", role: .destructive) { confirmPurge = true }
                }
            }
            Section("기록") {
                LabeledContent("기록 파일") {
                    Text(Fmt.abbreviate(model.registry.fileURL.path)).font(.caption.monospaced()).textSelection(.enabled)
                }
                Button("Finder에서 보기") {
                    let path = model.registry.fileURL.path
                    model.reveal(FileManager.default.fileExists(atPath: path) ? path : model.registry.directory.path)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 420)
        .padding(.vertical, 8)
        .confirmationDialog("보관 중인 백업을 모두 지울까요?", isPresented: $confirmPurge) {
            Button("모두 지우기", role: .destructive) { model.purgeExpiredBackups(all: true) }
        } message: {
            Text("복구할 때 남겨둔 옛 버전 \(model.backups.count)개를 지웁니다. 되돌릴 수 없습니다.")
        }
    }
}
