import AppKit
import LinkKeeperCore
import SwiftUI

enum SidebarFilter: Hashable {
    case all
    case health(LinkHealth.Category)
    case kind(LinkKind)
    case tag(String)
}

/// 태그 이름 입력 창 (새 태그 / 이름 바꾸기)
struct TagPrompt: Identifiable {
    enum Purpose {
        case add(Set<UUID>)
        case rename(String)
    }

    let id = UUID()
    var purpose: Purpose
}

/// 태그 목록 파일(tags.json)에 저장되는 태그 정의. 붙인 항목이 없어도 남는다.
struct TagDefinition: Codable, Hashable {
    var name: String
    /// nil이면 색 없음 (Finder처럼 빈 동그라미)
    var color: TagPalette?

    init(name: String, color: TagPalette? = nil) {
        self.name = name
        self.color = color
    }

    /// 모르는 색 이름이 있어도 파일 전체를 버리지 않도록 색만 무시한다.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        color = (try? container.decodeIfPresent(String.self, forKey: .color)).flatMap { $0.flatMap(TagPalette.init(rawValue:)) }
    }
}

/// Finder 태그와 같은 7가지 색.
enum TagPalette: String, Codable, CaseIterable, Identifiable {
    case red, orange, yellow, green, blue, purple, gray

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        case .gray: .gray
        }
    }

    var label: String {
        switch self {
        case .red: "빨간색"
        case .orange: "주황색"
        case .yellow: "노란색"
        case .green: "초록색"
        case .blue: "파란색"
        case .purple: "보라색"
        case .gray: "회색"
        }
    }
}

@MainActor
enum TagStyle {
    /// 처음 실행할 때 태그 목록에 넣어 두는 기본 태그
    static let presets: [TagDefinition] = [
        TagDefinition(name: "샘플", color: .blue),
        TagDefinition(name: "앱", color: .purple),
        TagDefinition(name: "플러그인", color: .orange),
        TagDefinition(name: "라이브러리", color: .green),
        TagDefinition(name: "프로젝트", color: .yellow),
    ]

    /// 색 없는 태그는 nil
    static func color(_ tag: String) -> Color? {
        AppModel.shared.tagPalette(tag)?.color
    }
}

/// Finder 태그처럼 색 동그라미.
struct TagDot: View {
    let tag: String
    var size: CGFloat = 8

    var body: some View {
        if let color = TagStyle.color(tag) {
            Circle().fill(color).frame(width: size, height: size)
        } else {
            Circle().strokeBorder(.secondary, lineWidth: 1.2).frame(width: size, height: size)
        }
    }
}

/// 색 동그라미 + 이름. onRemove가 있으면 빼기 버튼이 붙는다.
struct TagChip: View {
    let tag: String
    var onRemove: (() -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            TagDot(tag: tag)
            Text(tag).lineLimit(1)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("태그 빼기")
            }
        }
        .font(.callout)
        .padding(.horizontal, onRemove == nil ? 0 : 7)
        .padding(.vertical, onRemove == nil ? 0 : 3)
        .background {
            if onRemove != nil { Capsule().fill(.quaternary.opacity(0.6)) }
        }
    }
}

/// 칩을 줄바꿈하며 늘어놓는 레이아웃.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(subviews, width: bounds.width)
        for (index, origin) in result.origins.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, maxWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            maxWidth = max(maxWidth, x - spacing)
        }
        return (origins, CGSize(width: maxWidth, height: y + lineHeight))
    }
}

/// 작업 결과 (일반 실행이든 관리자 헬퍼 실행이든 같은 모양으로).
struct OpOutcome: Sendable {
    var record: LinkRecord?
    var newTarget: String?
    var targetVolume: VolumeInfo?
    var leftovers: [String] = []
    var backups: [String] = []
    /// 여러 개를 한 번에 옮겼을 때 (관리자 암호 한 번으로)
    var records: [LinkRecord] = []
    var failures: [String: String] = [:]
    /// 두 단계 옮기기 1단계에서 복사한 원본 목록
    var manifest: Manifest?
}

/// 자동 옮기기 한 건의 결과
enum AutoOffloadResult {
    case moved(LinkRecord)
    case needsPrivilege(String)
    case skipped
}

struct AppError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func errorText(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
}

struct UserMessage: Identifiable {
    let id = UUID()
    var title: String
    var body: String
    var revealPaths: [String] = []
    /// 이름에 .lk- 표시가 있는 임시 항목 → "남은 항목 정리" 버튼
    var leftoverPaths: [String] = []
}

struct ActiveOperation {
    var title: String
    var progress = OperationProgress(phase: .preparing)
    let token: CancellationToken
    var isPlanning: Bool
    var copyStartedAt: Date?
    var bytesPerSecond: Double?

    mutating func update(_ value: OperationProgress) {
        if value.phase == .copying {
            let start = copyStartedAt ?? Date()
            copyStartedAt = start
            let elapsed = Date().timeIntervalSince(start)
            if elapsed > 1 { bytesPerSecond = Double(value.bytesDone) / elapsed }
        }
        progress = value
    }

    /// 원본을 치우거나 지우는 단계부터는 취소하지 않는다 (코어도 무시함)
    var canCancel: Bool {
        ![.finalizing, .deleting, .rollingBack, .done].contains(progress.phase)
    }

    var remainingSeconds: Double? {
        guard progress.phase == .copying, let rate = bytesPerSecond, rate > 0 else { return nil }
        return Double(progress.bytesTotal - progress.bytesDone) / rate
    }
}

/// 확인창에 띄울 작업.
enum PendingAction: Identifiable {
    case move(MovePlan, position: Int, total: Int)
    case linkOnly(LinkOnlyPlan, position: Int, total: Int)
    case restore(RestorePlan, LinkRecord)
    case repoint(RepointPlan, LinkRecord)
    case retargetMove(RetargetMovePlan, LinkRecord)
    case repair(RepairPlan, LinkRecord)

    var id: UUID {
        switch self {
        case .move(let plan, _, _): plan.operationID
        case .linkOnly(let plan, _, _): plan.operationID
        case .restore(let plan, _): plan.operationID
        case .repoint(let plan, _): plan.operationID
        case .retargetMove(let plan, _): plan.operationID
        case .repair(let plan, _): plan.operationID
        }
    }

    var issues: [PreflightIssue] {
        switch self {
        case .move(let plan, _, _): plan.issues
        case .linkOnly(let plan, _, _): plan.issues
        case .restore(let plan, _): plan.issues
        case .repoint(let plan, _): plan.issues
        case .retargetMove(let plan, _): plan.issues
        case .repair(let plan, _): plan.issues
        }
    }

    var requiresPrivilege: Bool {
        switch self {
        case .move(let plan, _, _): plan.requiresPrivilege
        case .linkOnly(let plan, _, _): plan.requiresPrivilege
        case .restore(let plan, _): plan.requiresPrivilege
        case .repoint(let plan, _): plan.requiresPrivilege
        case .retargetMove(let plan, _): plan.requiresPrivilege
        case .repair(let plan, _): plan.requiresPrivilege
        }
    }

    var isBlocked: Bool {
        if case .repair(let plan, _) = self { return plan.isBlocked }
        return issues.hasBlocker
    }
}

struct ConfirmOptions {
    var hashVerify: Bool
    var deleteOld: Bool
    /// 링크 복구: 고른 방법과 백업 보관 여부
    var repairMode: RepairMode?
    var keepBackups = true
}

/// 복구할 때 남겨둔 백업 (보관 기간이 지나면 자동으로 지움)
struct BackupItem: Codable, Identifiable, Hashable {
    var path: String
    var label: String
    var deleteAfter: Date
    var id: String { path }
}

struct ImportState {
    var directory: String
    var scanning = true
    var visited = 0
    var found: [FoundSymlink] = []
    var selected: Set<String> = []
    var alreadyRegistered: Set<String> = []
    let token = CancellationToken()
}

enum ActiveSheet: Identifiable {
    case progress
    case confirm(PendingAction)
    case importer

    var id: String {
        switch self {
        case .progress: "progress"
        case .confirm(let action): "confirm-\(action.id)"
        case .importer: "import"
        }
    }
}

enum Fmt {
    static let home = Paths.userHome

    static func abbreviate(_ path: String) -> String {
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    static func parent(_ path: String) -> String { abbreviate(Paths.parent(path)) }

    static func bytes(_ value: Int64?) -> String { value.map(Paths.formatBytes) ?? "—" }

    static func count(_ value: Int) -> String { value.formatted(.number) }

    /// "64GB (실제 사용 20GB) · 파일 3개" — VM 디스크 같은 sparse 파일이 있으면 실제 사용량도 보여준다
    static func size(_ total: Int64, allocated: Int64, files: Int) -> String {
        var text = bytes(total)
        if allocated > 0 && Double(allocated) < Double(total) * 0.9 {
            text += " (실제 사용 \(bytes(allocated)))"
        }
        return text + " · 파일 \(count(files))개"
    }

    static func duration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .short
        return formatter.string(from: max(seconds, 1)) ?? ""
    }
}

@MainActor
enum Panels {
    static func chooseItems(message: String, prompt: String) -> [String] {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = prompt
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        return panel.runModal() == .OK ? panel.urls.map(\.path) : []
    }

    static func chooseFolder(message: String, prompt: String, startingAt: String? = nil) -> String? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = prompt
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let startingAt { panel.directoryURL = URL(fileURLWithPath: startingAt, isDirectory: true) }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    static func chooseItem(message: String, prompt: String, startingAt: String? = nil) -> String? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = prompt
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        if let startingAt { panel.directoryURL = URL(fileURLWithPath: startingAt, isDirectory: true) }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

extension LinkRecord {
    /// 정렬용 (모르는 크기는 맨 뒤)
    var sortSize: Int64 { sizeBytes ?? -1 }
    var parentPath: String { Paths.parent(linkPath) }
    var tagSortKey: String { tags.sorted().joined(separator: " ") }
}

extension LinkHealth {
    /// 외부 프로그램 등으로 망가져서 '링크 복구'로 고칠 수 있는 상태
    var isRepairable: Bool {
        switch self {
        case .notASymlink, .linkMissing, .pointsElsewhere: true
        default: false
        }
    }

    /// 알림을 보낼 상태 (디스크를 뺀 것은 흔한 일이라 알리지 않음)
    var shouldNotify: Bool {
        isRepairable || self == .targetMissing
    }

    /// 표에 넣을 짧은 이름 (자세한 내용은 툴팁·정보 패널)
    var shortLabel: String {
        switch self {
        case .volumeDisconnected: "디스크 연결 안 됨"
        case .differentVolume: "다른 디스크"
        default: label
        }
    }

    var symbol: String {
        switch category {
        case .ok: "checkmark.circle.fill"
        case .disconnected: "externaldrive.badge.xmark"
        case .missing: "xmark.octagon.fill"
        case .problem: "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch category {
        case .ok: .green
        case .disconnected: .orange
        case .missing: .red
        case .problem: .yellow
        }
    }
}

extension LinkHealth.Category {
    var label: String {
        switch self {
        case .ok: "정상"
        case .disconnected: "디스크 연결 안 됨"
        case .missing: "원본 없음"
        case .problem: "기타 문제"
        }
    }

    var symbol: String {
        switch self {
        case .ok: "checkmark.circle"
        case .disconnected: "externaldrive.badge.xmark"
        case .missing: "xmark.octagon"
        case .problem: "exclamationmark.triangle"
        }
    }
}
