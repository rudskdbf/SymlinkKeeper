import Foundation

/// 쓰기 권한이 없는 위치를 다룰 때, 같은 핵심 로직을 관리자 권한으로 실행하기 위한 요청.
/// 앱이 요청 파일을 쓰고 → osascript로 관리자 암호를 받아 앱 실행 파일을 헬퍼 모드로 실행 → 결과 파일을 읽는다.
public enum PrivilegedRequest: Codable, Sendable {
    case move(source: String, destinationDirectory: String, operationID: UUID, hashVerify: Bool)
    case restore(linkPath: String, expectedTarget: String?, operationID: UUID, hashVerify: Bool, deleteTarget: Bool)
    case retargetMove(linkPath: String, newDirectory: String, expectedCurrent: String?, operationID: UUID, hashVerify: Bool, deleteOld: Bool)
    case repoint(linkPath: String, newTarget: String, expectedCurrent: String?, operationID: UUID)
    case linkOnly(original: String, linkDirectory: String, linkName: String?, operationID: UUID)
    /// 망가진 링크 복구
    case repair(linkPath: String, targetPath: String, mode: RepairMode, operationID: UUID, keepBackups: Bool, hashVerify: Bool)
    /// 링크만 지우기 (원본은 그대로)
    case removeLink(linkPath: String, expectedTarget: String)
    /// 작업 중 남은 임시 항목(.lk- 표시가 있는 것만) 정리
    case removeLeftover(path: String)
    /// 두 단계 옮기기의 2단계: 원본을 치우고 링크를 놓는다 (외장 디스크는 건드리지 않음)
    case swapInLink(source: String, finalTarget: String, aside: String, manifest: Manifest)
    /// 링크만 새로 만들기 (대상은 열어 보지 않음)
    case createLink(linkPath: String, target: String)
    /// 링크가 expectedRaw를 가리킬 때만 newTarget으로 바꾸기 (대상은 열어 보지 않음)
    case replaceLink(linkPath: String, expectedRaw: String?, newTarget: String, operationID: UUID)
    /// 되돌리기의 관리자 단계: 링크를 치우고 미리 준비한 복사본을 그 자리에
    case swapOutLink(linkPath: String, expectedRaw: String, replacement: String, aside: String)
    /// 여러 작업을 관리자 암호 한 번으로 차례대로 (하나가 실패해도 나머지는 계속)
    case batch([PrivilegedRequest])

    /// 결과를 항목별로 구분할 때 쓰는 경로
    public var primaryPath: String {
        switch self {
        case .move(let source, _, _, _): source
        case .restore(let link, _, _, _, _), .retargetMove(let link, _, _, _, _, _), .repoint(let link, _, _, _),
             .repair(let link, _, _, _, _, _), .removeLink(let link, _): link
        case .linkOnly(let original, _, _, _): original
        case .swapInLink(let source, _, _, _): source
        case .createLink(let link, _), .replaceLink(let link, _, _, _), .swapOutLink(let link, _, _, _): link
        case .removeLeftover(let path): path
        case .batch: ""
        }
    }
}

public struct PrivilegedEnvelope: Codable, Sendable {
    public var request: PrivilegedRequest
    /// 관리자 권한으로 실행되면 홈이 /var/root가 되므로 실제 사용자 홈을 넘긴다
    public var userHome: String
    public var progressPath: String
    public var cancelPath: String
    public var resultPath: String
}

public struct PrivilegedResponse: Codable, Sendable {
    public var success: Bool
    public var cancelled = false
    public var errorMessage: String?
    public var record: LinkRecord?
    public var newTarget: String?
    public var targetVolume: VolumeInfo?
    public var leftoverPaths: [String] = []
    public var backupPaths: [String] = []
    /// batch: 성공한 항목의 기록
    public var records: [LinkRecord] = []
    /// batch: 실패한 항목 (primaryPath → 이유)
    public var failures: [String: String] = [:]
}

public enum PrivilegedHelper {
    public static let argumentFlag = "--lk-privileged-helper"

    /// 관리자 권한으로 손대기 전에 시스템 보호 영역이 아닌지 확인
    static func requireUnprotected(_ path: String, policy: PathPolicy) throws {
        if let tree = policy.protectedTree(containing: path) {
            throw LKError.blocked([.block("system", "시스템 보호 영역(\(tree))에는 손대지 않습니다.")])
        }
    }

    /// 헬퍼 모드로 실행된 프로세스에서 호출한다. 반환값은 종료 코드.
    public static func run(envelopePath: String) -> Int32 {
        guard let data = FileManager.default.contents(atPath: envelopePath),
              let envelope = try? JSONDecoder().decode(PrivilegedEnvelope.self, from: data) else {
            FileHandle.standardError.write(Data("요청 파일을 읽을 수 없습니다: \(envelopePath)\n".utf8))
            return 2
        }
        let response = handle(envelope)
        if let encoded = try? JSONEncoder().encode(response) {
            try? encoded.write(to: URL(fileURLWithPath: envelope.resultPath), options: .atomic)
        }
        return response.success ? 0 : 1
    }

    static func handle(_ envelope: PrivilegedEnvelope) -> PrivilegedResponse {
        let policy = PathPolicy.standard(home: envelope.userHome)
        let cancelPath = envelope.cancelPath
        let cancel = CancellationToken(external: { FileManager.default.fileExists(atPath: cancelPath) })
        let progressURL = URL(fileURLWithPath: envelope.progressPath)
        let progress: ProgressHandler = { value in
            if let data = try? JSONEncoder().encode(value) { try? data.write(to: progressURL, options: .atomic) }
        }

        if case .batch(let requests) = envelope.request {
            var combined = PrivilegedResponse(success: true)
            for (index, request) in requests.enumerated() {
                if cancel.isCancelled {
                    for rest in requests[index...] { combined.failures[rest.primaryPath] = LKError.cancelled.errorDescription }
                    combined.cancelled = true
                    break
                }
                var single = envelope
                single.request = request
                let result = handle(single)
                if result.success {
                    if let record = result.record { combined.records.append(record) }
                    combined.leftoverPaths += result.leftoverPaths
                    combined.backupPaths += result.backupPaths
                } else {
                    combined.failures[request.primaryPath] = result.errorMessage ?? "알 수 없는 오류"
                    if result.cancelled { combined.cancelled = true }
                }
            }
            return combined
        }

        do {
            switch envelope.request {
            case .batch:
                return PrivilegedResponse(success: false, errorMessage: "잘못된 요청입니다.")
            case let .move(source, destination, id, hash):
                let plan = try MoveAndLinkOperation.plan(source: source, destinationDirectory: destination,
                                                         policy: policy, operationID: id, cancel: cancel)
                let result = try MoveAndLinkOperation.execute(plan, options: TransferOptions(hashVerify: hash),
                                                              progress: progress, cancel: cancel)
                return PrivilegedResponse(success: true, record: result.record,
                                          leftoverPaths: result.leftoverPath.map { [$0] } ?? [])
            case let .restore(link, expected, id, hash, deleteTarget):
                let plan = try RestoreOperation.plan(linkPath: link, expectedTarget: expected, policy: policy,
                                                     operationID: id, cancel: cancel)
                let result = try RestoreOperation.execute(plan, options: TransferOptions(hashVerify: hash, deleteOld: deleteTarget),
                                                          progress: progress, cancel: cancel)
                return PrivilegedResponse(success: true, leftoverPaths: result.leftoverPaths)
            case let .retargetMove(link, directory, expected, id, hash, deleteOld):
                let plan = try RetargetOperation.planMove(linkPath: link, newDirectory: directory, expectedCurrent: expected,
                                                          policy: policy, operationID: id, cancel: cancel)
                let result = try RetargetOperation.executeMove(plan, options: TransferOptions(hashVerify: hash, deleteOld: deleteOld),
                                                               progress: progress, cancel: cancel)
                return PrivilegedResponse(success: true, newTarget: result.newTarget, targetVolume: result.targetVolume,
                                          leftoverPaths: result.leftoverPath.map { [$0] } ?? [])
            case let .repoint(link, newTarget, expected, id):
                let plan = try RetargetOperation.planRepoint(linkPath: link, newTarget: newTarget,
                                                             expectedCurrent: expected, operationID: id, cancel: cancel)
                let result = try RetargetOperation.executeRepoint(plan)
                return PrivilegedResponse(success: true, newTarget: result.newTarget, targetVolume: result.targetVolume)
            case let .linkOnly(original, directory, name, id):
                let plan = LinkOnlyOperation.plan(original: original, linkDirectory: directory, linkName: name,
                                                  policy: policy, operationID: id)
                return PrivilegedResponse(success: true, record: try LinkOnlyOperation.execute(plan))
            case let .repair(link, target, mode, id, keepBackups, hash):
                let plan = try RepairOperation.plan(linkPath: link, targetPath: target, policy: policy,
                                                    operationID: id, cancel: cancel)
                let result = try RepairOperation.execute(plan, mode: mode,
                                                         options: RepairOptions(keepBackups: keepBackups, hashVerify: hash),
                                                         progress: progress, cancel: cancel)
                return PrivilegedResponse(success: true, leftoverPaths: result.leftovers, backupPaths: result.backupPaths)
            case let .swapInLink(source, target, aside, manifest):
                let leftover = try MoveAndLinkOperation.swapInLink(sourcePath: source, finalTargetPath: target, asidePath: aside,
                                                                    manifest: manifest, policy: policy, cancel: cancel)
                return PrivilegedResponse(success: true, leftoverPaths: leftover.map { [$0] } ?? [])
            case let .createLink(link, target):
                try requireUnprotected(Paths.parent(link), policy: policy)
                try LinkSwap.createLink(at: link, pointingTo: target)
                return PrivilegedResponse(success: true)
            case let .replaceLink(link, expected, newTarget, id):
                try requireUnprotected(Paths.parent(link), policy: policy)
                try LinkSwap.replaceLink(at: link, expectedRaw: expected, newTarget: newTarget, operationID: id)
                return PrivilegedResponse(success: true)
            case let .swapOutLink(link, expected, replacement, aside):
                try requireUnprotected(link, policy: policy)
                try LinkSwap.swapOutLink(at: link, expectedRaw: expected, replacement: replacement, aside: aside)
                return PrivilegedResponse(success: true)
            case let .removeLink(link, expected):
                try LinkRemoval.remove(linkPath: link, expectedTarget: expected)
                return PrivilegedResponse(success: true)
            case let .removeLeftover(path):
                try LinkRemoval.removeLeftover(path)
                return PrivilegedResponse(success: true)
            }
        } catch {
            let cancelled = (error as? LKError)?.isCancellation ?? false
            return PrivilegedResponse(success: false, cancelled: cancelled, errorMessage: describe(error))
        }
    }
}

/// 앱 쪽: 헬퍼를 관리자 권한으로 실행하고 진행률을 읽어 전달한다.
public struct PrivilegedRunner: Sendable {
    public var executablePath: String
    /// true면 osascript로 관리자 암호를 받아 실행, false면 그냥 실행 (테스트용)
    public var useAdministratorPrivileges: Bool

    public init(executablePath: String, useAdministratorPrivileges: Bool = true) {
        self.executablePath = executablePath
        self.useAdministratorPrivileges = useAdministratorPrivileges
    }

    public func run(_ request: PrivilegedRequest, reason: String, userHome: String = Paths.userHome,
                    progress: ProgressHandler? = nil, cancel: CancellationToken? = nil) async throws -> PrivilegedResponse {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("SymlinkKeeper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let envelope = PrivilegedEnvelope(
            request: request, userHome: userHome,
            progressPath: work.appendingPathComponent("progress.json").path,
            cancelPath: work.appendingPathComponent("cancel").path,
            resultPath: work.appendingPathComponent("result.json").path
        )
        let envelopeURL = work.appendingPathComponent("request.json")
        try JSONEncoder().encode(envelope).write(to: envelopeURL)

        let process = Process()
        if useAdministratorPrivileges {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", Self.appleScript(executable: executablePath, envelope: envelopeURL.path, prompt: reason)]
        } else {
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = [PrivilegedHelper.argumentFlag, envelopeURL.path]
        }
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = FileHandle.nullDevice

        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error); return }

            // 진행률·취소 감시
            let progressPath = envelope.progressPath
            let cancelPath = envelope.cancelPath
            Task.detached {
                var last: OperationProgress?
                while process.isRunning {
                    if cancel?.isCancelled == true { FileManager.default.createFile(atPath: cancelPath, contents: nil) }
                    if let data = FileManager.default.contents(atPath: progressPath),
                       let value = try? JSONDecoder().decode(OperationProgress.self, from: data), value != last {
                        last = value
                        progress?(value)
                    }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        }

        if let data = FileManager.default.contents(atPath: envelope.resultPath),
           let response = try? JSONDecoder().decode(PrivilegedResponse.self, from: data) {
            return response
        }
        let stderr = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if stderr.contains("-128") { throw LKError.cancelled }
        throw LKError.invalidState("관리자 권한 작업을 실행하지 못했습니다 (종료 코드 \(status)).\n\(stderr)")
    }

    static func appleScript(executable: String, envelope: String, prompt: String) -> String {
        func literal(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        return """
        set exe to \(literal(executable))
        set req to \(literal(envelope))
        do shell script (quoted form of exe) & " \(PrivilegedHelper.argumentFlag) " & (quoted form of req) with prompt \(literal(prompt)) with administrator privileges
        """
    }
}
