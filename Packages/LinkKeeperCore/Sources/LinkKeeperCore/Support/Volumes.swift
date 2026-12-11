import Darwin
import Foundation

public struct VolumeInfo: Codable, Sendable, Hashable {
    public var mountPath: String
    public var name: String?
    public var uuid: String?
    public var fileSystemType: String
    public var isInternal: Bool?

    public init(mountPath: String, name: String?, uuid: String?, fileSystemType: String, isInternal: Bool?) {
        self.mountPath = mountPath
        self.name = name
        self.uuid = uuid
        self.fileSystemType = fileSystemType
        self.isInternal = isInternal
    }

    public var displayName: String { name ?? mountPath }

    /// 심볼릭 링크·권한·확장 속성을 그대로 보존하는 형식인가.
    public var preservesMacMetadata: Bool { ["apfs", "hfs"].contains(fileSystemType) }

    /// 경로가 속한 볼륨. 경로가 없으면 존재하는 상위 폴더 기준.
    public static func of(path: String) -> VolumeInfo? {
        guard var st = statfsOfExistingAncestor(path) else { return nil }
        let mount = cString(&st.f_mntonname)
        let type = cString(&st.f_fstypename)
        return describe(mountPath: mount, fileSystemType: type)
    }

    public static func mountPoint(of path: String) -> String? {
        guard var st = statfsOfExistingAncestor(path) else { return nil }
        return cString(&st.f_mntonname)
    }

    /// 사용할 수 있는 공간 (내장 디스크는 정리 가능한 공간 포함).
    public static func availableBytes(at path: String) -> Int64 {
        guard let st = statfsOfExistingAncestor(path) else { return 0 }
        let basic = Int64(st.f_bavail) * Int64(st.f_bsize)
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage {
            return max(basic, important)
        }
        return basic
    }

    static func describe(mountPath: String, fileSystemType: String) -> VolumeInfo {
        let url = URL(fileURLWithPath: mountPath, isDirectory: true)
        let values = try? url.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey, .volumeIsInternalKey])
        return VolumeInfo(
            mountPath: mountPath,
            name: values?.volumeName,
            uuid: values?.volumeUUIDString,
            fileSystemType: fileSystemType,
            isInternal: values?.volumeIsInternal
        )
    }

    private static func statfsOfExistingAncestor(_ path: String) -> statfs? {
        var current = path
        var st = statfs()
        while statfs(current, &st) != 0 {
            if current == "/" || current.isEmpty { return nil }
            current = Paths.parent(current)
        }
        return st
    }
}

/// 지금 연결된 볼륨 목록.
public struct MountedVolumes: Sendable {
    public var volumes: [VolumeInfo]

    public init(volumes: [VolumeInfo]) {
        self.volumes = volumes
    }

    private static let networkTypes: Set<String> = ["smbfs", "nfs", "afpfs", "webdav", "ftp", "cifs"]
    private static let ignoredTypes: Set<String> = ["devfs", "autofs", "nullfs", "lifs"]

    public static func current() -> MountedVolumes {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return MountedVolumes(volumes: []) }
        var buffer = Array(repeating: statfs(), count: Int(count))
        let filled = buffer.withUnsafeMutableBufferPointer {
            getfsstat($0.baseAddress, Int32(MemoryLayout<statfs>.stride * Int(count)), MNT_NOWAIT)
        }
        var result: [VolumeInfo] = []
        for index in 0..<Int(max(filled, 0)) {
            var st = buffer[index]
            let mount = cString(&st.f_mntonname)
            let type = cString(&st.f_fstypename)
            if ignoredTypes.contains(type) { continue }
            if networkTypes.contains(type) {
                // 네트워크 볼륨은 정보 조회가 오래 걸릴 수 있어 경로만 기록
                result.append(VolumeInfo(mountPath: mount, name: Paths.name(mount), uuid: nil, fileSystemType: type, isInternal: false))
            } else {
                result.append(VolumeInfo.describe(mountPath: mount, fileSystemType: type))
            }
        }
        return MountedVolumes(volumes: result)
    }

    public func volume(mountedAt path: String) -> VolumeInfo? {
        volumes.first { $0.mountPath == path }
    }

    public func volume(withUUID uuid: String) -> VolumeInfo? {
        volumes.first { $0.uuid == uuid }
    }
}

func cString<T>(_ tuple: inout T) -> String {
    withUnsafeBytes(of: &tuple) { raw in
        String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
}
