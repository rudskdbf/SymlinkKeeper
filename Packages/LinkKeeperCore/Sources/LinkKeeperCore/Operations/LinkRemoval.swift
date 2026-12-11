import Darwin
import Foundation

/// 링크만 지우기(원본은 그대로)와 작업 중 남은 임시 항목 정리.
public enum LinkRemoval {
    /// 지금 사용자 권한으로 링크를 지울 수 없으면 true.
    public static func needsPrivilege(linkPath: String) -> Bool {
        !Paths.isRoot && !Paths.isWritableDirectory(Paths.parent(linkPath))
    }

    /// 심볼릭 링크이고 기록한 대상을 가리킬 때만 링크 자체를 지운다. 원본은 건드리지 않는다.
    public static func remove(linkPath: String, expectedTarget: String) throws {
        guard Paths.isSymlink(linkPath) else {
            throw LKError.invalidState("심볼릭 링크가 아니라서 지우지 않았습니다: \(linkPath)")
        }
        guard let actual = SymlinkOps.resolvedDestination(of: linkPath), Paths.isSame(actual, expectedTarget) else {
            throw LKError.invalidState("링크가 기록과 다른 곳을 가리켜서 지우지 않았습니다: \(linkPath)")
        }
        if unlink(linkPath) != 0 { throw posixError("링크 삭제", linkPath) }
    }

    /// 이름에 ".lk-" 표시가 있는 임시 항목(치워둔 원본, 임시 복사본 등)만 지운다.
    public static func removeLeftover(_ path: String) throws {
        guard Paths.name(path).contains(".lk-") else {
            throw LKError.invalidState("작업 중 생긴 임시 항목만 정리할 수 있습니다: \(path)")
        }
        try TreeRemover.remove(path)
    }

    public static func isLeftover(_ path: String) -> Bool {
        Paths.name(path).contains(".lk-")
    }
}
