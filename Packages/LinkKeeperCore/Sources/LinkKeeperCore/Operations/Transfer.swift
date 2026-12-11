import Foundation

public struct TransferOptions: Sendable {
    /// 파일 수·크기 비교에 더해 내용(SHA-256)까지 비교 (느림)
    public var hashVerify: Bool
    /// 작업이 끝난 뒤 옛 원본(외장 쪽 원본 등)을 지울지
    public var deleteOld: Bool
    var faults: FaultInjector?

    public init(hashVerify: Bool = false, deleteOld: Bool = true) {
        self.hashVerify = hashVerify
        self.deleteOld = deleteOld
    }
}

/// 옮기기·되돌리기·대상 변경이 함께 쓰는 복사/검증 단계.
enum Transfer {
    static func requiredSpace(_ manifest: Manifest) -> Int64 {
        manifest.allocationEstimate + max(256 * 1024 * 1024, manifest.allocationEstimate / 100)
    }

    static func manifestIssues(_ manifest: Manifest) -> [PreflightIssue] {
        var issues: [PreflightIssue] = []
        if let first = manifest.lockedPaths.first {
            issues.append(.block("locked", "잠긴 항목이 \(manifest.lockedPaths.count)개 있습니다 (예: \(first)). Finder '정보 가져오기'에서 잠금을 해제하세요."))
        }
        if manifest.otherCount > 0 {
            issues.append(.block("special", "복사할 수 없는 특수 파일(소켓·장치 파일 등)이 \(manifest.otherCount)개 있습니다."))
        }
        if let first = manifest.foreignDevicePaths.first {
            issues.append(.block("foreignDevice", "안쪽에 다른 디스크가 연결(마운트)된 폴더가 있습니다: \(first)"))
        }
        if let first = manifest.errors.first {
            issues.append(.block("scanError", "항목을 읽는 중 오류가 났습니다: \(first)"))
        }
        if Paths.isRoot, let first = manifest.unreadablePaths.first {
            issues.append(.block("unreadable", "관리자 권한으로도 읽을 수 없는 항목이 있습니다: \(first)"))
        }
        if manifest.datalessCount > 0 {
            issues.append(.warn("dataless", "iCloud에서 아직 내려받지 않은 파일이 \(manifest.datalessCount)개 있습니다. 복사하면서 다운로드되므로 오래 걸리거나 실패할 수 있습니다."))
        }
        return issues
    }

    /// 지금 사용자 권한으로 끝까지 할 수 없으면 true (관리자 암호 필요).
    static func needsPrivilege(_ manifest: Manifest?, writableDirectories: [String]) -> Bool {
        if Paths.isRoot { return false }
        if writableDirectories.contains(where: { !Paths.isWritableDirectory($0) }) { return true }
        guard let manifest else { return false }
        return !manifest.unreadablePaths.isEmpty || !manifest.nonWritableDirectories.isEmpty
    }

    static let privilegeNotice = PreflightIssue.warn("privilege", "쓰기 권한이 없는 위치가 포함되어 있어 관리자 암호가 필요합니다.")

    static func spaceIssue(required: Int64, available: Int64, where place: String) -> PreflightIssue? {
        guard available < required else { return nil }
        return .block("space", "\(place) 공간이 부족합니다. 필요: 약 \(Paths.formatBytes(required)), 남은 공간: \(Paths.formatBytes(available))")
    }

    static func scanForCopy(_ path: String, reporter: ProgressReporter, cancel: CancellationToken?) throws -> Manifest {
        reporter.begin(.scanning)
        let manifest = try TreeScanner.scan(path, cancel: cancel) { reporter.update(itemsDone: $0) }
        if let first = manifest.unreadablePaths.first {
            throw LKError.invalidState("읽을 수 없는 항목이 있습니다(관리자 권한 필요): \(first)")
        }
        let blockers = manifestIssues(manifest).blockers
        if !blockers.isEmpty { throw LKError.blocked(blockers) }
        return manifest
    }

    static func copyAndVerify(_ manifest: Manifest, to temp: String, options: TransferOptions,
                              reporter: ProgressReporter, cancel: CancellationToken?, created: inout Bool) throws {
        try TreeCopier.copy(manifest, to: temp, reporter: reporter, cancel: cancel,
                            faults: options.faults, rootCreated: &created)
        try options.faults.hit(.afterCopy)
        try cancel.check()
        try Verifier.verify(original: manifest, copyRoot: temp, hash: options.hashVerify,
                            reporter: reporter, cancel: cancel)
    }

    /// 복사하는 동안 원본이 바뀌었으면 실패 (바뀐 채로 지우면 데이터가 사라지므로).
    static func ensureUnchanged(_ manifest: Manifest, cancel: CancellationToken?) throws {
        let again = try TreeScanner.scan(manifest.rootPath, cancel: cancel)
        if let difference = manifest.difference(to: again, copyCheck: false) {
            throw LKError.sourceChanged(difference)
        }
    }

    static func verifyLink(_ link: String, target: String, isDirectory: Bool) throws {
        guard SymlinkOps.rawDestination(of: link) == target else {
            throw LKError.invalidState("만든 링크가 올바른 위치를 가리키지 않습니다: \(link)")
        }
        guard let st = Paths.statInfo(link), Paths.isDirectory(st) == isDirectory else {
            throw LKError.invalidState("만든 링크가 실제 항목으로 이어지지 않습니다: \(link)")
        }
    }

    /// 실패해도 예외 대신 문제 설명을 돌려준다 (되돌리기 중 사용).
    static func removeQuietly(_ path: String, label: String) -> String? {
        guard Paths.existsNoFollow(path) else { return nil }
        do {
            try TreeRemover.remove(path)
            return nil
        } catch {
            return "\(label)을(를) 지우지 못했습니다: \(path)"
        }
    }

    static func sameContent(_ a: String, _ b: String) -> Bool {
        guard let ma = try? TreeScanner.scan(a), let mb = try? TreeScanner.scan(b) else { return false }
        guard ma.errors.isEmpty, mb.errors.isEmpty else { return false }
        return ma.difference(to: mb, copyCheck: true) == nil
    }
}
