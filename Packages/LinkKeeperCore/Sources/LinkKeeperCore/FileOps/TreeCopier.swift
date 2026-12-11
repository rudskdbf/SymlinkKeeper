import CryptoKit
import Darwin
import Foundation

private final class CopyContext {
    let reporter: ProgressReporter
    let cancel: CancellationToken?
    let base: Int64

    init(reporter: ProgressReporter, cancel: CancellationToken?, base: Int64) {
        self.reporter = reporter
        self.cancel = cancel
        self.base = base
    }
}

private let copyCallback: copyfile_callback_t = { what, stage, state, _, _, context in
    guard let context else { return COPYFILE_CONTINUE }
    let ctx = Unmanaged<CopyContext>.fromOpaque(context).takeUnretainedValue()
    if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
        var copied: off_t = 0
        copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
        ctx.reporter.update(bytesDone: ctx.base + Int64(copied))
        if ctx.cancel?.isCancelled == true { return COPYFILE_QUIT }
    }
    return COPYFILE_CONTINUE
}

enum TreeCopier {
    /// manifest 순서대로 dst 아래에 복사한다. 권한·확장 속성·날짜·내부 링크를 보존한다.
    /// rootCreated는 dst 최상위를 실제로 만들었을 때 true가 된다 (실패 시 정리 여부 판단용).
    static func copy(_ manifest: Manifest, to dst: String, reporter: ProgressReporter,
                     cancel: CancellationToken?, faults: FaultInjector?, rootCreated: inout Bool) throws {
        let src = manifest.rootPath
        reporter.begin(.copying, bytesTotal: manifest.totalBytes, itemsTotal: manifest.itemCount)
        var bytesDone: Int64 = 0
        var filesCopied = 0
        var itemsDone = 0
        var directories: [(String, String)] = []

        for entry in manifest.entries {
            try cancel.check()
            let isRoot = entry.relPath.isEmpty
            let s = isRoot ? src : src + "/" + entry.relPath
            let d = isRoot ? dst : dst + "/" + entry.relPath
            if isRoot {
                guard !Paths.existsNoFollow(d) else {
                    throw LKError.invalidState("복사할 자리에 이미 항목이 있습니다: \(d)")
                }
                rootCreated = true
            }
            reporter.update(currentPath: entry.relPath.isEmpty ? Paths.name(src) : entry.relPath)

            switch entry.type {
            case .directory:
                if mkdir(d, 0o700) != 0 { throw posixError("폴더 만들기", d) }
                directories.append((s, d))
            case .symlink:
                if copyfile(s, d, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL)) != 0 {
                    throw posixError("링크 복사", s)
                }
            case .file:
                try faults.hit(.copyFile(filesCopied))
                try copyFile(s, d, base: bytesDone, reporter: reporter, cancel: cancel)
                bytesDone += entry.size
                filesCopied += 1
            case .other:
                throw LKError.unsupported("복사할 수 없는 특수 파일입니다: \(s)")
            }
            itemsDone += 1
            reporter.update(bytesDone: bytesDone, itemsDone: itemsDone)
        }

        // 폴더 속성(권한·날짜·확장 속성)은 안쪽을 다 채운 뒤에 깊은 것부터 적용
        for (s, d) in directories.reversed() {
            if copyfile(s, d, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_STAT)) != 0 {
                throw posixError("폴더 속성 복사", d)
            }
        }
    }

    /// 이보다 작은 빈 구간은 그냥 0으로 채워 복사한다 (빈 구간이 잘게 흩어진 파일에서 느려지지 않게)
    static let minimumHole: Int64 = 1 << 20
    static let chunkSize = 8 << 20

    /// 일반 파일 한 개를 복사한다. 내용은 8MB씩 직접 읽고 쓰고, 1MB 이상 비어 있는 구간은 비워 둔다(sparse 유지).
    /// 권한·날짜·확장 속성은 내용을 다 쓴 뒤 copyfile로 옮긴다.
    /// (copyfile의 DATA_SPARSE는 빈 구간이 잘게 흩어진 VM 디스크에서 lseek만 반복하며 매우 느려진다)
    static func copyFile(_ src: String, _ dst: String, base: Int64,
                         reporter: ProgressReporter, cancel: CancellationToken?) throws {
        guard let st = Paths.lstatInfo(src) else { throw posixError("파일 정보 읽기", src) }
        // APFS 압축 파일은 copyfile이 압축된 그대로 옮기므로 맡긴다
        if st.st_flags & UInt32(UF_COMPRESSED) != 0 {
            try copyWithCopyfile(src, dst, base: base, reporter: reporter, cancel: cancel)
            return
        }

        let input = open(src, O_RDONLY | O_NOFOLLOW)
        guard input >= 0 else { throw posixError("파일 열기", src) }
        defer { close(input) }
        let output = open(dst, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw posixError("파일 만들기", dst) }
        var outputOpen = true
        defer { if outputOpen { close(output) } }
        _ = fcntl(input, F_NOCACHE, 1)
        _ = fcntl(output, F_NOCACHE, 1)

        let size = Int64(st.st_size)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16384)
        defer { buffer.deallocate() }
        // 실제 사용량이 겉보기보다 1MB 넘게 작을 때만 빈 구간을 찾는다
        let sparse = Int64(st.st_blocks) * 512 + minimumHole < size

        var position: Int64 = 0
        regions: while position < size {
            try cancel.check()
            var start = position
            var end = size
            if sparse {
                let data = Int64(lseek(input, off_t(position), SEEK_DATA))
                if data < 0 {
                    if errno == ENXIO { break regions }   // 남은 부분은 전부 빈 구간
                    throw posixError("파일 구간 찾기", src)
                }
                start = data
                let hole = Int64(lseek(input, off_t(start), SEEK_HOLE))
                end = hole < 0 ? size : hole
                // 작은 빈 구간은 건너뛰지 않고 이어서 한 번에 복사
                while end < size {
                    let next = Int64(lseek(input, off_t(end), SEEK_DATA))
                    if next < 0 || next - end >= minimumHole { break }
                    let nextHole = Int64(lseek(input, off_t(next), SEEK_HOLE))
                    end = nextHole < 0 ? size : nextHole
                }
            }

            var offset = start
            while offset < end {
                try cancel.check()
                let want = Int(min(Int64(chunkSize), end - offset))
                let got = pread(input, buffer, want, off_t(offset))
                if got < 0 {
                    if errno == EINTR { continue }
                    throw posixError("파일 읽기", src)
                }
                if got == 0 { break regions }   // 복사 중 파일이 줄어듦 → 검증에서 잡힌다
                var written = 0
                while written < got {
                    let count = pwrite(output, buffer + written, got - written, off_t(offset) + off_t(written))
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw posixError("파일 쓰기", dst)
                    }
                    written += count
                }
                offset += Int64(got)
                reporter.update(bytesDone: base + offset)
            }
            position = end
        }

        // 끝부분이 빈 구간이면 크기만 맞춘다 (디스크 공간은 차지하지 않음)
        if ftruncate(output, off_t(size)) != 0 { throw posixError("파일 크기 맞추기", dst) }
        outputOpen = false
        if close(output) != 0 { throw posixError("파일 닫기", dst) }
        if copyfile(src, dst, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_STAT | COPYFILE_NOFOLLOW)) != 0 {
            throw posixError("파일 속성 복사", dst)
        }
        reporter.update(bytesDone: base + size)
    }

    private static func copyWithCopyfile(_ src: String, _ dst: String, base: Int64,
                                         reporter: ProgressReporter, cancel: CancellationToken?) throws {
        guard let state = copyfile_state_alloc() else { throw posixError("복사 준비", src) }
        defer { copyfile_state_free(state) }
        let context = CopyContext(reporter: reporter, cancel: cancel, base: base)
        let result: Int32 = withExtendedLifetime(context) {
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(copyCallback, to: UnsafeRawPointer.self))
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(context).toOpaque())
            return copyfile(src, dst, state, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW))
        }
        if result != 0 {
            let code = errno
            if code == ECANCELED || cancel?.isCancelled == true { throw LKError.cancelled }
            throw posixError("파일 복사", src, code: code)
        }
    }
}

enum Verifier {
    /// 복사본을 다시 훑어서 원본 목록과 비교한다. hash가 true면 파일 내용(SHA-256)까지 비교.
    @discardableResult
    static func verify(original: Manifest, copyRoot: String, hash: Bool,
                       reporter: ProgressReporter, cancel: CancellationToken?) throws -> Manifest {
        reporter.begin(.verifying, itemsTotal: original.itemCount)
        let copy = try TreeScanner.scan(copyRoot, cancel: cancel) { reporter.update(itemsDone: $0) }
        if let problem = copy.errors.first ?? copy.unreadablePaths.first {
            throw LKError.verificationFailed("복사본을 읽을 수 없습니다: \(problem)")
        }
        if let difference = original.difference(to: copy, copyCheck: true) {
            throw LKError.verificationFailed(difference)
        }
        guard hash else { return copy }

        reporter.begin(.verifying, bytesTotal: original.totalBytes * 2)
        var done: Int64 = 0
        for entry in original.entries where entry.type == .file {
            try cancel.check()
            let a = entry.relPath.isEmpty ? original.rootPath : original.rootPath + "/" + entry.relPath
            let b = entry.relPath.isEmpty ? copyRoot : copyRoot + "/" + entry.relPath
            reporter.update(currentPath: entry.relPath)
            let ha = try sha256(a, cancel: cancel) { done += $0; reporter.update(bytesDone: done) }
            let hb = try sha256(b, cancel: cancel) { done += $0; reporter.update(bytesDone: done) }
            if ha != hb {
                throw LKError.verificationFailed("내용이 다름: \(entry.relPath.isEmpty ? "(최상위 항목)" : entry.relPath)")
            }
        }
        return copy
    }

    static func sha256(_ path: String, cancel: CancellationToken?, onBytes: (Int64) -> Void) throws -> Data {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw posixError("파일 읽기", path) }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try cancel.check()
            let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            onBytes(Int64(chunk.count))
        }
        return Data(hasher.finalize())
    }
}
