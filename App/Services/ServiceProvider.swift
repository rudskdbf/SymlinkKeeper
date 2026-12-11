import AppKit
import os

/// Finder 우클릭 > 서비스 메뉴를 처리한다. 메뉴 이름과 메시지 이름은 Support/Info.plist의 NSServices에 있다.
final class ServiceProvider: NSObject {
    /// "외장 디스크로 옮기기 (원래 자리엔 링크)…"
    @objc(moveAndLink:userData:error:)
    func moveAndLink(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        handle(pasteboard, service: "moveAndLink", error: error) { $0.beginMove($1) }
    }

    /// "링크만 만들기 (원본은 그대로)…"
    @objc(createLink:userData:error:)
    func createLink(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        handle(pasteboard, service: "createLink", error: error) { $0.beginLinkOnly($1) }
    }

    private func handle(_ pasteboard: NSPasteboard, service: String, error: AutoreleasingUnsafeMutablePointer<NSString?>,
                        start: @escaping @MainActor (AppModel, [String]) -> Void) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let paths = urls.map(\.path)
        appLog.notice("서비스 \(service, privacy: .public): \(paths.joined(separator: ", "), privacy: .public)")
        guard !paths.isEmpty else {
            error.pointee = "선택한 파일이나 폴더가 없습니다." as NSString
            return
        }
        // 서비스 요청은 메인 스레드로 들어온다. 현재 처리가 끝난 뒤 창을 띄우도록 한 박자 늦춘다.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                NSApp.activate()
                NSApp.windows.first { $0.identifier?.rawValue == "main" || $0.title == "링크 관리자" }?.makeKeyAndOrderFront(nil)
                start(AppModel.shared, paths)
            }
        }
    }
}
