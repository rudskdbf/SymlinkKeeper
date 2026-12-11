import Foundation

/// 테스트에서 특정 단계에 실패를 일부러 일으키기 위한 지점.
enum FaultPoint: Hashable, Sendable, CustomStringConvertible {
    case copyFile(Int)
    case afterCopy
    case afterVerify
    case beforeAside
    case beforeSymlink
    case afterSymlink
    case beforeSwap
    case afterSwap
    case beforeRepoint
    case deleteOld

    var description: String {
        switch self {
        case .copyFile(let index): "copyFile(\(index))"
        case .afterCopy: "afterCopy"
        case .afterVerify: "afterVerify"
        case .beforeAside: "beforeAside"
        case .beforeSymlink: "beforeSymlink"
        case .afterSymlink: "afterSymlink"
        case .beforeSwap: "beforeSwap"
        case .afterSwap: "afterSwap"
        case .beforeRepoint: "beforeRepoint"
        case .deleteOld: "deleteOld"
        }
    }
}

struct FaultInjector: Sendable {
    var points: Set<FaultPoint> = []
    /// true면 되돌리기 없이 그대로 멈춘다 (앱이 죽은 상황 흉내).
    var crash = false
    var onPoint: (@Sendable (FaultPoint) -> Void)?

    func hit(_ point: FaultPoint) throws {
        onPoint?(point)
        if points.contains(point) {
            throw crash ? LKError.simulatedCrash(point.description) : LKError.injectedFault(point.description)
        }
    }
}

extension Optional where Wrapped == FaultInjector {
    func hit(_ point: FaultPoint) throws { try self?.hit(point) }
}

func isSimulatedCrash(_ error: Error) -> Bool {
    if case LKError.simulatedCrash = error { return true }
    return false
}
