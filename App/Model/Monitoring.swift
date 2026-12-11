import AppKit
import CoreServices
import LinkKeeperCore
import ServiceManagement
import UserNotifications

/// 링크가 있는 폴더들을 FSEvents로 지켜보다가 바뀌면 상태를 다시 검사하게 한다.
/// 깨어날 때, 디스크를 연결·분리할 때, 앱으로 돌아올 때, 10분마다도 검사한다.
@MainActor
final class LinkMonitor {
    private var stream: FSEventStreamRef?
    private var watched: Set<String> = []
    private let onChange: @MainActor () -> Void
    private var pendingRefresh: DispatchWorkItem?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
            MainActor.assumeIsolated { onChange() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onChange() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { onChange() }
        })
    }

    /// 지켜볼 링크 목록이 바뀌면 그 부모 폴더들로 감시를 다시 시작한다.
    func watch(_ linkPaths: [String]) {
        let parents = Set(linkPaths.map { Paths.parent($0) }.filter { Paths.statInfo($0) != nil })
        guard parents != watched else { return }
        watched = parents
        stopStream()
        guard !parents.isEmpty else { return }

        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let monitor = Unmanaged<LinkMonitor>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.scheduleRefresh() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFileEvents)
        stream = FSEventStreamCreate(nil, callback, &context, Array(parents) as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
            FSEventStreamStart(stream)
        }
    }

    /// 업데이트 프로그램은 파일을 여러 번 건드리므로 잠잠해질 때까지 조금 기다린다.
    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.onChange() }
        }
        pendingRefresh = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: item)
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}

/// macOS 알림. "고치기" 버튼을 누르면 앱이 해당 항목의 복구 창을 연다.
enum Notifier {
    static let category = "linkProblem"
    static let repairAction = "repair"

    @MainActor
    static func setUp(delegate: UNUserNotificationCenterDelegate) {
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        let repair = UNNotificationAction(identifier: repairAction, title: "고치기", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: category, actions: [repair], intentIdentifiers: []),
        ])
    }

    static func send(title: String, body: String, recordID: UUID?, repairable: Bool) {
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            if let recordID { content.userInfo = ["recordID": recordID.uuidString] }
            if repairable { content.categoryIdentifier = category }
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}

/// 로그인할 때 메뉴 막대에서 조용히 실행 (Contents/Library/LaunchAgents 의 plist를 등록).
enum LoginItem {
    static let plistName = "com.ryan.SymlinkKeeper.agent.plist"
    static let backgroundArgument = "--background"

    private static var service: SMAppService { SMAppService.agent(plistName: plistName) }

    static var isEnabled: Bool { [.enabled, .requiresApproval].contains(service.status) }
    static var needsApproval: Bool { service.status == .requiresApproval }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled { try service.register() } else { try service.unregister() }
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

enum AppLaunch {
    /// 로그인 항목으로 창 없이 실행됐는지
    nonisolated(unsafe) static var background = false
}
