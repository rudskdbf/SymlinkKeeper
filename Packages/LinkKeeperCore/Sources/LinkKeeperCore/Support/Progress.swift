import Foundation

public enum OperationPhase: String, Codable, Sendable {
    case preparing, scanning, copying, verifying, finalizing, deleting, rollingBack, done

    public var label: String {
        switch self {
        case .preparing: "준비 중"
        case .scanning: "항목 확인 중"
        case .copying: "복사 중"
        case .verifying: "복사본 검증 중"
        case .finalizing: "링크 정리 중"
        case .deleting: "원본 삭제 중"
        case .rollingBack: "원래대로 되돌리는 중"
        case .done: "완료"
        }
    }
}

public struct OperationProgress: Codable, Sendable, Equatable {
    public var phase: OperationPhase
    public var bytesDone: Int64 = 0
    public var bytesTotal: Int64 = 0
    public var itemsDone: Int = 0
    public var itemsTotal: Int = 0
    public var currentPath: String?

    public init(phase: OperationPhase, bytesDone: Int64 = 0, bytesTotal: Int64 = 0,
                itemsDone: Int = 0, itemsTotal: Int = 0, currentPath: String? = nil) {
        self.phase = phase
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.itemsDone = itemsDone
        self.itemsTotal = itemsTotal
        self.currentPath = currentPath
    }

    /// 0...1, 알 수 없으면 nil
    public var fraction: Double? {
        if bytesTotal > 0 { return min(1, Double(bytesDone) / Double(bytesTotal)) }
        if itemsTotal > 0 { return min(1, Double(itemsDone) / Double(itemsTotal)) }
        return nil
    }
}

public typealias ProgressHandler = @Sendable (OperationProgress) -> Void

/// 작업 스레드 하나에서만 쓰는 진행률 전달기. UI가 버벅이지 않게 호출 빈도를 줄인다.
final class ProgressReporter: @unchecked Sendable {
    private let handler: ProgressHandler?
    private var lastEmit: UInt64 = 0
    private let interval: UInt64 = 80_000_000
    private(set) var current = OperationProgress(phase: .preparing)

    init(_ handler: ProgressHandler?) {
        self.handler = handler
    }

    func begin(_ phase: OperationPhase, bytesTotal: Int64 = 0, itemsTotal: Int = 0) {
        current = OperationProgress(phase: phase, bytesTotal: bytesTotal, itemsTotal: itemsTotal)
        emit(force: true)
    }

    func update(bytesDone: Int64? = nil, itemsDone: Int? = nil, currentPath: String? = nil) {
        if let bytesDone { current.bytesDone = bytesDone }
        if let itemsDone { current.itemsDone = itemsDone }
        if let currentPath { current.currentPath = currentPath }
        emit(force: false)
    }

    private func emit(force: Bool) {
        guard let handler else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if force || now &- lastEmit >= interval {
            lastEmit = now
            handler(current)
        }
    }
}

/// 여러 스레드에서 안전한 취소 신호. 외부 조건(예: 취소 파일)도 주기적으로 확인한다.
public final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var lastExternalCheck: UInt64 = 0
    private let external: (@Sendable () -> Bool)?

    public init(external: (@Sendable () -> Bool)? = nil) {
        self.external = external
    }

    public func cancel() {
        lock.withLock { flag = true }
    }

    public var isCancelled: Bool {
        lock.withLock {
            if flag { return true }
            if let external {
                let now = DispatchTime.now().uptimeNanoseconds
                if now &- lastExternalCheck > 200_000_000 {
                    lastExternalCheck = now
                    if external() { flag = true }
                }
            }
            return flag
        }
    }

    func check() throws {
        if isCancelled { throw LKError.cancelled }
    }
}

extension Optional where Wrapped == CancellationToken {
    func check() throws { try self?.check() }
}
