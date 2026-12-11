import AppKit
import CoreServices
import LinkKeeperCore

/// 자동 옮기기: 규칙 폴더를 지켜보다가 복사·다운로드가 끝난 새 항목을 하나씩 옮긴다.
@MainActor
final class OffloadEngine {
    private weak var model: AppModel?
    private var tracker = SettleTracker()
    private var stream: FSEventStreamRef?
    private var watched: Set<String> = []
    private var pendingEvaluation: DispatchWorkItem?
    private var evaluating = false
    private var evaluateAgain = false
    private var queue: [(rule: UUID, path: String)] = []
    private var draining = false
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var movedNames: [String] = []
    private var privilegeNames: [String] = []
    private var movedBytes: Int64 = 0

    init(model: AppModel) {
        self.model = model
        // 놓친 변화가 있어도 1분마다 한 번은 확인
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule(after: 3) }
        }
    }

    /// 규칙이 바뀌면 감시 폴더를 다시 정하고 바로 확인한다.
    func rulesChanged() {
        rewatch()
        schedule(after: 0.5)
    }

    func schedule(after seconds: TimeInterval) {
        pendingEvaluation?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        pendingEvaluation = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func evaluate() {
        guard let model else { return }
        if evaluating {
            evaluateAgain = true
            return
        }
        let queuedPaths = Set(queue.map(\.path))
        var work: [(rule: OffloadRule, path: String)] = []
        for rule in model.rules where rule.enabled && rule.destinationAvailable && !rule.validate().hasBlocker {
            for path in OffloadScanner.children(of: rule) where !queuedPaths.contains(path) {
                work.append((rule, path))
            }
        }
        tracker.retain(only: Set(work.map(\.path)))
        model.offloadWaiting = Dictionary(grouping: work, by: { $0.rule.id }).mapValues { $0.map { Paths.name($0.path) } }
        guard !work.isEmpty else {
            drain()
            return
        }

        evaluating = true
        Task {
            var nextCheck: Date?
            for item in work {
                let path = item.path
                guard let candidate = try? await Task.detached(priority: .utility, operation: {
                    try OffloadScanner.inspect(path)
                }).value else { continue }
                let state = tracker.observe(candidate, now: Date(), settle: TimeInterval(item.rule.settleSeconds))
                switch state {
                case .ready:
                    tracker.forget(path)
                    if candidate.totalBytes >= item.rule.minimumBytes {
                        queue.append((item.rule.id, path))
                    }
                case .waiting(let until):
                    nextCheck = min(nextCheck ?? until, until)
                }
            }
            evaluating = false
            if let nextCheck { schedule(after: max(1, nextCheck.timeIntervalSinceNow + 0.5)) }
            if evaluateAgain {
                evaluateAgain = false
                schedule(after: 1)
            }
            drain()
        }
    }

    private func drain() {
        guard !draining, let model, !queue.isEmpty else {
            if queue.isEmpty { flushSummary() }
            return
        }
        guard !model.isBusy else {
            schedule(after: 5)   // 사용자가 다른 작업 중이면 조금 뒤에
            return
        }
        draining = true
        Task {
            while !queue.isEmpty, let model = self.model, !model.isBusy {
                let next = queue.removeFirst()
                model.offloadMoving = Paths.name(next.path)
                guard let rule = model.rules.first(where: { $0.id == next.rule }), rule.enabled else { continue }
                switch await model.runAutoOffload(rule: rule, path: next.path) {
                case .moved(let record):
                    movedNames.append(record.name)
                    movedBytes += record.sizeBytes ?? 0
                case .needsPrivilege(let name):
                    privilegeNames.append(name)
                case .skipped:
                    break
                }
            }
            self.model?.offloadMoving = nil
            draining = false
            if queue.isEmpty { flushSummary() } else { schedule(after: 5) }
            schedule(after: 2)
        }
    }

    /// 옮긴 것을 한 번에 알린다 (항목마다 알림이 쏟아지지 않게).
    private func flushSummary() {
        if !privilegeNames.isEmpty {
            let names = privilegeNames.prefix(5).joined(separator: ", ") + (privilegeNames.count > 5 ? " 외 \(privilegeNames.count - 5)개" : "")
            Notifier.send(title: "관리자 암호가 필요한 항목 \(privilegeNames.count)개", body: names + "\n자동 옮기기 창에서 '관리자 암호로 모두 옮기기'를 누르면 암호 한 번으로 옮깁니다.",
                          recordID: nil, repairable: false)
            privilegeNames = []
        }
        guard !movedNames.isEmpty else { return }
        let names = movedNames.prefix(5).joined(separator: ", ") + (movedNames.count > 5 ? " 외 \(movedNames.count - 5)개" : "")
        Notifier.send(title: "자동으로 \(movedNames.count)개 옮김 (\(Paths.formatBytes(movedBytes)))", body: names,
                      recordID: nil, repairable: false)
        movedNames = []
        movedBytes = 0
    }

    // MARK: - 폴더 감시

    private func rewatch() {
        let folders = Set((model?.rules ?? []).filter(\.enabled).map(\.sourceFolder).filter { Paths.statInfo($0) != nil })
        guard folders != watched else { return }
        watched = folders
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        guard !folders.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let engine = Unmanaged<OffloadEngine>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { engine.schedule(after: 3) }
        }
        stream = FSEventStreamCreate(nil, callback, &context, Array(folders) as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2.0,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
            FSEventStreamStart(stream)
        }
    }
}
