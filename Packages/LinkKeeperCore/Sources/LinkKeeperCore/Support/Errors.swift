import Foundation

public enum LKError: Error, LocalizedError, Sendable {
    case blocked([PreflightIssue])
    case cancelled
    case posix(operation: String, path: String, code: Int32)
    case verificationFailed(String)
    case sourceChanged(String)
    case invalidState(String)
    case unsupported(String)
    case rolledBack(reason: String, problems: [String])
    case registryCorrupted(String)
    case injectedFault(String)
    case simulatedCrash(String)

    public var errorDescription: String? {
        switch self {
        case .blocked(let issues):
            let lines = issues.filter { $0.severity == .block }.map { "• " + $0.message }
            return "작업을 진행할 수 없습니다.\n" + lines.joined(separator: "\n")
        case .cancelled:
            return "작업을 취소했습니다."
        case .posix(let operation, let path, let code):
            return "\(operation) 실패: \(path)\n(\(String(cString: strerror(code))), 오류 코드 \(code))"
        case .verificationFailed(let detail):
            return "복사본 검증 실패: \(detail)"
        case .sourceChanged(let detail):
            return "복사하는 동안 원본이 바뀌었습니다: \(detail)\n원본을 쓰고 있는 앱을 종료한 뒤 다시 시도하세요."
        case .invalidState(let detail), .unsupported(let detail):
            return detail
        case .rolledBack(let reason, let problems):
            if problems.isEmpty {
                return "\(reason)\n\n원래 상태로 되돌렸습니다. 원본은 그대로 있습니다."
            }
            return "\(reason)\n\n되돌리는 중 문제가 생겼습니다. 아래 항목을 직접 확인하세요:\n"
                + problems.map { "• " + $0 }.joined(separator: "\n")
        case .registryCorrupted(let detail):
            return "기록 파일을 읽을 수 없습니다: \(detail)"
        case .injectedFault(let point):
            return "테스트용 오류 주입: \(point)"
        case .simulatedCrash(let point):
            return "테스트용 비정상 종료: \(point)"
        }
    }

    public var isCancellation: Bool {
        if case .cancelled = self { return true }
        if case .rolledBack(let reason, _) = self { return reason == LKError.cancelled.errorDescription }
        return false
    }
}

func posixError(_ operation: String, _ path: String, code: Int32 = errno) -> LKError {
    .posix(operation: operation, path: path, code: code)
}

func describe(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
}
