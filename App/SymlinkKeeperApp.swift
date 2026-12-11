import AppKit
import LinkKeeperCore
import SwiftUI
import UserNotifications

@main
enum Main {
    static func main() {
        // 관리자 권한 헬퍼 모드: osascript가 이 실행 파일을 root로 다시 실행할 때
        let arguments = CommandLine.arguments
        if arguments.count >= 3 && arguments[1] == PrivilegedHelper.argumentFlag {
            exit(PrivilegedHelper.run(envelopePath: arguments[2]))
        }
        UserDefaults.standard.register(defaults: ["showMenuBar": true, "retentionDays": 3])
        if arguments.contains(LoginItem.backgroundArgument) {
            // 로그인 항목으로 실행: 이미 켜져 있으면 그냥 끝낸다
            let bundleID = Bundle.main.bundleIdentifier ?? ""
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != getpid() }
            if !others.isEmpty { exit(0) }
            AppLaunch.background = true
        }
        SymlinkKeeperApp.main()
    }
}

struct SymlinkKeeperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared
    @AppStorage("showMenuBar") private var showMenuBar = true

    var body: some Scene {
        Window("링크 관리자", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 860, minHeight: 440)
        }
        .defaultSize(width: 1240, height: 660)
        .defaultLaunchBehavior(AppLaunch.background ? .suppressed : .presented)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("옮기고 링크 남기기…") { model.beginMoveChoosingItems() }
                    .keyboardShortcut("n")
                Button("링크만 만들기…") { model.beginLinkOnlyChoosingItems() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("폴더 스캔해서 기존 링크 가져오기…") { model.beginImport() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
            }
            CommandGroup(after: .toolbar) {
                Button("상태 새로고침") { model.reloadRegistry() }
                    .keyboardShortcut("r")
                OpenTagManagerButton()
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                OpenRulesButton()
                    .keyboardShortcut("a", modifiers: [.command, .option])
            }
        }

        Window("자동 옮기기", id: "rules") {
            RulesView()
                .environment(model)
                .frame(minWidth: 720, minHeight: 480)
        }
        .defaultSize(width: 860, height: 640)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("태그 관리자", id: "tags") {
            TagManagerView()
                .environment(model)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 780, height: 540)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        MenuBarExtra(isInserted: $showMenuBar) {
            MenuBarContent()
                .environment(model)
        } label: {
            MenuBarLabel()
                .environment(model)
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let serviceProvider = ServiceProvider()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Finder 우클릭 > 서비스 요청을 받을 객체 (앱이 서비스로 실행될 때도 요청보다 먼저 등록되도록 여기서)
        NSApp.servicesProvider = serviceProvider
        NSUpdateDynamicServices()
        if AppLaunch.background { NSApp.setActivationPolicy(.accessory) }
        Notifier.setUp(delegate: self)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in
            // 마지막 창을 닫으면 Dock 아이콘을 숨기고 메뉴 막대에만 남는다
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let hasWindow = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
                    if !hasWindow && UserDefaults.standard.bool(forKey: "showMenuBar") {
                        NSApp.setActivationPolicy(.accessory)
                    }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                if NSApp.keyWindow?.styleMask.contains(.titled) == true {
                    NSApp.setActivationPolicy(.regular)
                }
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 창 없이 실행돼도 기록을 불러와서 감시를 시작한다
        AppModel.shared.load()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !UserDefaults.standard.bool(forKey: "showMenuBar")
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let idString = response.notification.request.content.userInfo["recordID"] as? String
        let wantsRepair = response.actionIdentifier == Notifier.repairAction
        await MainActor.run {
            let model = AppModel.shared
            guard let idString, let id = UUID(uuidString: idString) else {
                model.showMainWindow()
                return
            }
            model.showMainWindow(select: id)
            if wantsRepair, let record = model.record(id) { model.beginRepair(record) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppModel.shared.operation != nil else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "작업이 진행 중입니다"
        alert.informativeText = "파일을 옮기는 중에는 종료할 수 없습니다. 작업을 취소하거나 끝날 때까지 기다려주세요."
        alert.addButton(withTitle: "확인")
        alert.runModal()
        return .terminateCancel
    }
}
