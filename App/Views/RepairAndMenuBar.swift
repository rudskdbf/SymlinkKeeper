import LinkKeeperCore
import SwiftUI

// MARK: - 링크 복구 창

struct RepairSheet: View {
    @Environment(AppModel.self) private var model
    let plan: RepairPlan
    let record: LinkRecord
    @State private var mode: RepairMode?
    @State private var keepBackups = true
    @State private var hashVerify = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("링크 복구: \(record.name)").font(.title2.bold())
            Text(situationText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("링크 자리").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    Text(plan.linkPath).textSelection(.enabled)
                }
                GridRow {
                    Text("실제 위치").foregroundStyle(.secondary)
                    Text(plan.targetPath).textSelection(.enabled)
                }
                if let destination = plan.currentDestination {
                    GridRow {
                        Text("지금 가리키는 곳").foregroundStyle(.secondary)
                        Text(destination).textSelection(.enabled)
                    }
                }
            }
            .font(.callout)

            if let comparison = plan.comparison {
                ComparisonSummary(comparison: comparison)
            }

            if !plan.issues.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(plan.issues) { issue in
                        Label(issue.message, systemImage: issue.severity == .block ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(issue.severity == .block ? .red : .orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if modes.count > 1 {
                VStack(alignment: .leading, spacing: 10) {
                    if plan.requiresPrivilege && plan.availableModes.contains(.merge) {
                        Text("관리자 권한이 필요한 위치라 '합치기'는 쓸 수 없습니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(modes) { option in
                        Button { mode = option } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: mode == option ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(mode == option ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.title + (option == plan.recommendedMode ? " (추천)" : "")).bold()
                                    Text(option.explanation).font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if plan.situation == .replacedByItem {
                Toggle("덮어쓰거나 치운 쪽을 \(model.retentionDays)일 동안 백업으로 보관 (그 뒤 자동 삭제)", isOn: $keepBackups)
                if mode == .replaceWithLocal {
                    Toggle("파일 내용까지 비교해서 검증 (느림)", isOn: $hashVerify)
                }
            }

            HStack {
                if plan.situation == .pointsElsewhere {
                    Button("지금 경로를 기록으로 받아들이기") { model.acceptCurrentDestination(record) }
                }
                Spacer()
                Button("취소", role: .cancel) { model.cancelPending() }
                    .keyboardShortcut(.cancelAction)
                Button((mode?.title ?? "복구") + (plan.requiresPrivilege ? " (관리자 암호)" : "")) {
                    model.confirm(.repair(plan, record), options: ConfirmOptions(
                        hashVerify: hashVerify, deleteOld: !keepBackups, repairMode: mode, keepBackups: keepBackups))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan.isBlocked || mode == nil)
            }
        }
        .padding(24)
        .frame(width: 600)
        .onAppear {
            mode = modes.contains(plan.recommendedMode ?? .replaceWithLocal) ? plan.recommendedMode : modes.first
            hashVerify = model.hashVerifyDefault
        }
    }

    /// 관리자 권한이 필요한 위치에서는 되돌리기 어려운 '합치기'를 뺀다
    private var modes: [RepairMode] {
        plan.requiresPrivilege ? plan.availableModes.filter { $0 != .merge } : plan.availableModes
    }

    private var situationText: String {
        switch plan.situation {
        case .replacedByItem:
            "링크 자리에 실제 \(plan.localIsDirectory ? "폴더" : "파일")가 생겼습니다. 업데이트 프로그램이 링크를 덮어썼거나, 외장 디스크가 빠진 동안 프로그램이 새로 만들었을 수 있습니다. 양쪽을 비교한 결과를 보고 고쳐 주세요."
        case .linkMissing:
            "링크가 없어졌습니다. 실제 위치는 그대로 있으니 링크만 다시 만들면 됩니다."
        case .pointsElsewhere:
            "링크가 기록과 다른 곳을 가리킵니다. 다른 프로그램이 링크를 바꿨을 수 있습니다."
        }
    }
}

private struct ComparisonSummary: View {
    let comparison: TreeComparison

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("비교 결과").font(.headline)
            Text("링크 자리: \(Paths.formatBytes(comparison.localBytes)) · 외장 쪽: \(Paths.formatBytes(comparison.targetBytes)) · 같은 파일 \(comparison.identicalCount)개")
                .font(.callout).foregroundStyle(.secondary)
            row("링크 자리에만 있는 파일", comparison.onlyInLocal, color: .blue)
            row("링크 자리 쪽이 더 최신", comparison.localNewer, color: .blue)
            row("외장에만 있는 파일", comparison.onlyInTarget, color: .secondary)
            row("외장 쪽이 더 최신", comparison.targetNewer, color: .orange)
            row("폴더/파일 종류가 다름", comparison.typeConflicts, color: .red)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func row(_ title: String, _ items: [String], color: Color) -> some View {
        if !items.isEmpty {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items.prefix(50), id: \.self) { Text($0).font(.caption.monospaced()) }
                    if items.count > 50 { Text("… 외 \(items.count - 50)개").font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text("\(title) \(items.count)개").foregroundStyle(color)
            }
        }
    }
}

// MARK: - 메뉴 막대

struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: model.problemRecords.isEmpty ? "link" : "exclamationmark.triangle.fill")
            .onAppear {
                // 창이 모두 닫혀 있어도 알림·서비스에서 창을 열 수 있게
                model.openWindowAction = openWindow
                model.load()
            }
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let counts = Dictionary(grouping: model.records) { model.health[$0.id]?.category }
        Text("링크 \(model.records.count)개 · 정상 \(counts[.ok]?.count ?? 0) · 연결 안 됨 \(counts[.disconnected]?.count ?? 0)")

        let problems = model.problemRecords
        if !problems.isEmpty {
            Divider()
            Text("확인이 필요한 링크")
            ForEach(problems) { record in
                Button("\(record.name) — \(model.health[record.id]?.shortLabel ?? "")") {
                    model.showMainWindow(select: record.id)
                    if model.health[record.id]?.isRepairable == true { model.beginRepair(record) }
                }
            }
        }

        Divider()
        if let moving = model.offloadMoving {
            Text("자동으로 옮기는 중: \(moving)")
        }
        Button("링크 관리자 열기") { model.showMainWindow() }
        OpenTagManagerButton()
        OpenRulesButton()
        Button("상태 새로고침") { model.reloadRegistry() }
        Divider()
        Toggle("로그인 시 자동 실행", isOn: Binding(
            get: { model.loginItemEnabled }, set: { model.setLoginItem($0) }
        ))
        Button("링크 관리자 종료") { NSApp.terminate(nil) }
    }
}
