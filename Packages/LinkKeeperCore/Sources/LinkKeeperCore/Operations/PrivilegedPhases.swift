import Darwin
import Foundation

// 관리자 소유 위치(예: /Library/Arturia)의 링크를 다룰 때 쓰는 두 단계 작업.
//
// 관리자(root)로 실행되는 헬퍼는 macOS 개인정보 보호 때문에 외장 디스크에 들어가지 못할 수 있다.
// 그래서 외장 디스크를 읽고 쓰는 일(복사·검증·삭제)은 앱이 사용자 권한으로 하고,
// 관리자 권한으로는 원래 자리의 링크·항목을 바꿔치기하는 일만 한다. 관리자 단계는 외장 디스크를 열어 보지 않는다.

/// 관리자 단계에서 쓰는, 링크 자리만 바꾸는 작업들.
public enum LinkSwap {
    /// 링크를 새로 만든다. 그 자리에 이미 무언가 있으면 실패.
    public static func createLink(at link: String, pointingTo target: String) throws {
        guard !Paths.existsNoFollow(link) else {
            throw LKError.invalidState("그 자리에 이미 항목이 있습니다: \(link)")
        }
        try SymlinkOps.create(at: link, pointingTo: target)
        guard SymlinkOps.rawDestination(of: link) == target else {
            unlink(link)
            throw LKError.invalidState("만든 링크가 올바른 위치를 가리키지 않습니다: \(link)")
        }
    }

    /// 링크가 지금 expectedRaw를 가리킬 때만 newTarget을 가리키도록 한 번에 바꾼다.
    public static func replaceLink(at link: String, expectedRaw: String?, newTarget: String, operationID: UUID = UUID()) throws {
        guard Paths.isSymlink(link) else { throw LKError.invalidState("심볼릭 링크가 아닙니다: \(link)") }
        if let expectedRaw, SymlinkOps.rawDestination(of: link) != expectedRaw {
            throw LKError.invalidState("링크 상태가 바뀌었습니다. 다시 확인하세요: \(link)")
        }
        try SymlinkOps.replaceAtomically(at: link, newTarget: newTarget, operationID: operationID)
        guard SymlinkOps.rawDestination(of: link) == newTarget else {
            throw LKError.invalidState("바꾼 링크가 올바른 위치를 가리키지 않습니다: \(link)")
        }
    }

    /// 되돌리기의 관리자 단계: 링크를 치우고, 미리 같은 디스크에 준비해 둔 항목(replacement)을 그 자리에 놓는다.
    /// 실패하면 링크를 제자리로 돌린다.
    public static func swapOutLink(at link: String, expectedRaw: String, replacement: String, aside: String) throws {
        guard Paths.isSymlink(link), SymlinkOps.rawDestination(of: link) == expectedRaw else {
            throw LKError.invalidState("링크 상태가 바뀌었습니다. 다시 확인하세요: \(link)")
        }
        guard aside.contains(".lk-"), replacement.contains(".lk-") else {
            throw LKError.invalidState("잘못된 경로입니다.")
        }
        guard let replacementStat = Paths.lstatInfo(replacement), !Paths.isSymlink(replacementStat) else {
            throw LKError.invalidState("되돌릴 복사본이 없습니다: \(replacement)")
        }
        try Paths.renameExclusive(link, aside)
        do {
            try Paths.renameExclusive(replacement, link)
        } catch {
            var problems: [String] = []
            if rename(aside, link) != 0 { problems.append("원래 링크가 임시 이름으로 남아 있습니다: \(aside)") }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }
        unlink(aside)
    }
}

// MARK: - 되돌리기 (사용자 단계)

extension RestoreOperation {
    /// 되돌릴 복사본을 준비할 자리. 링크와 같은 디스크의 사용자 폴더여야 관리자 단계에서 이름만 바꿔 옮길 수 있다.
    public static func stagingPath(for plan: RestorePlan, home: String = Paths.userHome) -> String? {
        let base = Paths.join(home, "Library/Caches/\(RegistryStore.appFolderName)/staging")
        try? FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        guard let baseStat = Paths.statInfo(base), let linkParent = Paths.statInfo(Paths.parent(plan.linkPath)),
              baseStat.st_dev == linkParent.st_dev else { return nil }
        return Paths.join(base, ".\(Paths.name(plan.linkPath)).lk-staging-\(Paths.shortID(plan.operationID))")
    }

    /// 1단계: 외장 쪽 원본을 staging에 복사·검증한다. 실패하면 복사본을 지우고 던진다.
    public static func stage(_ plan: RestorePlan, at staging: String, options: TransferOptions = .init(),
                             progress: ProgressHandler? = nil, cancel: CancellationToken? = nil) throws -> Manifest {
        guard !plan.isBlocked else { throw LKError.blocked(plan.issues) }
        let reporter = ProgressReporter(progress)
        guard Paths.isSymlink(plan.linkPath), SymlinkOps.resolvedDestination(of: plan.linkPath) == plan.targetPath else {
            throw LKError.invalidState("링크 상태가 바뀌었습니다. 목록을 새로고침한 뒤 다시 시도하세요: \(plan.linkPath)")
        }
        guard !Paths.existsNoFollow(staging) else {
            throw LKError.invalidState("작업에 쓸 자리에 이미 항목이 있습니다: \(staging)")
        }
        let manifest = try Transfer.scanForCopy(plan.targetPath, reporter: reporter, cancel: cancel)
        var created = false
        do {
            try Transfer.copyAndVerify(manifest, to: staging, options: options, reporter: reporter, cancel: cancel, created: &created)
            try Transfer.ensureUnchanged(manifest, cancel: cancel)
        } catch {
            var problems: [String] = []
            if created, let problem = Transfer.removeQuietly(staging, label: "임시 복사본") { problems.append(problem) }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }
        reporter.begin(.done)
        return manifest
    }

    /// 3단계: 관리자 단계가 끝난 뒤, 원래 자리에 실제 항목이 놓였는지 확인하고 (원하면) 외장 쪽 원본을 지운다.
    /// 돌려주는 값은 지우지 못한 항목.
    public static func finishAfterSwap(_ plan: RestorePlan, deleteTarget: Bool) throws -> [String] {
        guard let st = Paths.lstatInfo(plan.linkPath), !Paths.isSymlink(st) else {
            throw LKError.invalidState("원래 자리에 복사본이 놓이지 않았습니다: \(plan.linkPath)")
        }
        guard deleteTarget else { return [] }
        do {
            try TreeRemover.remove(plan.targetPath)
            return []
        } catch {
            return [plan.targetPath]
        }
    }
}

// MARK: - 대상 변경(데이터 옮기기) (사용자 단계)

extension RetargetOperation {
    /// 1단계: 옛 위치를 새 위치로 복사·검증하고 최종 이름으로 놓는다. 링크와 옛 위치는 그대로.
    public static func stageMove(_ plan: RetargetMovePlan, options: TransferOptions = .init(),
                                 progress: ProgressHandler? = nil, cancel: CancellationToken? = nil) throws -> Manifest {
        guard !plan.isBlocked else { throw LKError.blocked(plan.issues) }
        let reporter = ProgressReporter(progress)
        guard Paths.isSymlink(plan.linkPath), SymlinkOps.resolvedDestination(of: plan.linkPath) == plan.oldTarget else {
            throw LKError.invalidState("링크 상태가 바뀌었습니다. 다시 시도하세요: \(plan.linkPath)")
        }
        for path in [plan.finalTargetPath, plan.tempCopyPath] where Paths.existsNoFollow(path) {
            throw LKError.invalidState("작업에 쓸 자리에 이미 항목이 있습니다: \(path)")
        }
        let manifest = try Transfer.scanForCopy(plan.oldTarget, reporter: reporter, cancel: cancel)
        var tempCreated = false
        var finalCreated = false
        do {
            try Transfer.copyAndVerify(manifest, to: plan.tempCopyPath, options: options,
                                       reporter: reporter, cancel: cancel, created: &tempCreated)
            try Paths.renameExclusive(plan.tempCopyPath, plan.finalTargetPath)
            tempCreated = false
            finalCreated = true
            try Transfer.ensureUnchanged(manifest, cancel: cancel)
        } catch {
            var problems: [String] = []
            if tempCreated, let problem = Transfer.removeQuietly(plan.tempCopyPath, label: "임시 복사본") { problems.append(problem) }
            if finalCreated, let problem = Transfer.removeQuietly(plan.finalTargetPath, label: "새 복사본") { problems.append(problem) }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }
        reporter.begin(.done)
        return manifest
    }

    /// 관리자 단계가 실패했을 때: 새 위치에 놓은 복사본을 지운다.
    public static func discardStagedMove(_ plan: RetargetMovePlan) -> String? {
        Transfer.removeQuietly(plan.finalTargetPath, label: "새 복사본")
    }

    /// 3단계: 링크가 새 위치를 가리키는지 확인하고 (원하면) 옛 위치를 지운다. 돌려주는 값은 지우지 못한 항목.
    public static func finishAfterRepoint(_ plan: RetargetMovePlan, deleteOld: Bool) throws -> String? {
        try Transfer.verifyLink(plan.linkPath, target: plan.finalTargetPath, isDirectory: plan.isDirectory)
        guard deleteOld else { return nil }
        do {
            try TreeRemover.remove(plan.oldTarget)
            return nil
        } catch {
            return plan.oldTarget
        }
    }
}

// MARK: - 링크 복구 (사용자 단계)

extension RepairOperation {
    /// 1단계: '새 버전으로 교체'면 링크 자리 항목을 외장으로 복사해 실제 위치에 놓고(옛 버전은 prev로 치움),
    /// '외장 쪽 유지'면 링크 자리 항목의 목록만 만든다. 돌려준 목록은 관리자 단계에서 원본이 그대로인지 확인할 때 쓴다.
    public static func stage(_ plan: RepairPlan, mode: RepairMode, options: RepairOptions = .init(),
                             progress: ProgressHandler? = nil, cancel: CancellationToken? = nil) throws -> Manifest {
        guard !plan.issues.hasBlocker, plan.situation == .replacedByItem else { throw LKError.blocked(plan.issues) }
        guard mode == .replaceWithLocal || mode == .keepTarget else {
            throw LKError.unsupported("관리자 권한이 필요한 위치에서는 '\(mode.title)'을(를) 쓸 수 없습니다. '새 버전으로 교체'나 '외장 쪽 유지'를 쓰세요.")
        }
        let reporter = ProgressReporter(progress)
        guard let st = Paths.lstatInfo(plan.linkPath), !Paths.isSymlink(st) else {
            throw LKError.invalidState("링크 자리 상태가 바뀌었습니다. 다시 확인하세요: \(plan.linkPath)")
        }
        if mode == .keepTarget {
            guard Paths.existsNoFollow(plan.targetPath) else { throw LKError.invalidState("실제 위치가 없습니다: \(plan.targetPath)") }
            return try Transfer.scanForCopy(plan.linkPath, reporter: reporter, cancel: cancel)
        }
        for path in [plan.tempPath, plan.previousTargetPath] where Paths.existsNoFollow(path) {
            throw LKError.invalidState("작업에 쓸 자리에 이미 항목이 있습니다: \(path)")
        }
        let manifest = try Transfer.scanForCopy(plan.linkPath, reporter: reporter, cancel: cancel)
        var tempCreated = false
        var previousMoved = false
        do {
            var transfer = TransferOptions(hashVerify: options.hashVerify)
            transfer.faults = options.faults
            try Transfer.copyAndVerify(manifest, to: plan.tempPath, options: transfer,
                                       reporter: reporter, cancel: cancel, created: &tempCreated)
            if Paths.existsNoFollow(plan.targetPath) {
                try Paths.renameExclusive(plan.targetPath, plan.previousTargetPath)
                previousMoved = true
            }
            try Paths.renameExclusive(plan.tempPath, plan.targetPath)
            tempCreated = false
        } catch {
            var problems: [String] = []
            if previousMoved && !Paths.existsNoFollow(plan.targetPath) && rename(plan.previousTargetPath, plan.targetPath) != 0 {
                problems.append("외장의 옛 버전이 임시 이름으로 남아 있습니다: \(plan.previousTargetPath)")
            }
            if tempCreated, let problem = Transfer.removeQuietly(plan.tempPath, label: "임시 복사본") { problems.append(problem) }
            throw LKError.rolledBack(reason: describe(error), problems: problems)
        }
        reporter.begin(.done)
        return manifest
    }

    /// 관리자 단계가 실패했을 때: '새 버전으로 교체'로 놓은 복사본을 치우고 옛 버전을 제자리로.
    public static func undoStage(_ plan: RepairPlan, mode: RepairMode) -> [String] {
        guard mode == .replaceWithLocal else { return [] }
        var problems: [String] = []
        if let problem = Transfer.removeQuietly(plan.targetPath, label: "새로 놓은 복사본") { problems.append(problem) }
        if Paths.existsNoFollow(plan.previousTargetPath) && !Paths.existsNoFollow(plan.targetPath)
            && rename(plan.previousTargetPath, plan.targetPath) != 0 {
            problems.append("외장의 옛 버전이 임시 이름으로 남아 있습니다: \(plan.previousTargetPath)")
        }
        return problems
    }
}

// MARK: - 링크만 만들기 · 링크만 바꾸기 (사용자 단계 마무리)

extension LinkOnlyOperation {
    /// 관리자 단계에서 링크를 만든 뒤, 사용자 권한으로 링크가 원본으로 이어지는지 확인하고 기록을 만든다.
    public static func finishedRecord(_ plan: LinkOnlyPlan) throws -> LinkRecord {
        try Transfer.verifyLink(plan.linkPath, target: plan.originalPath, isDirectory: plan.isDirectory)
        return LinkRecord(
            id: plan.operationID, linkPath: plan.linkPath, targetPath: plan.originalPath, kind: .linkOnly,
            isDirectory: plan.isDirectory, targetVolume: VolumeInfo.of(path: plan.originalPath)
        )
    }
}

extension RetargetOperation {
    /// 관리자 단계에서 링크를 바꾼 뒤, 사용자 권한으로 새 대상으로 이어지는지 확인한다.
    public static func verifyRepointed(_ plan: RepointPlan) throws {
        try Transfer.verifyLink(plan.linkPath, target: plan.newTarget, isDirectory: plan.isDirectory)
    }
}
