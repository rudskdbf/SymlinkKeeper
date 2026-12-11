import Foundation

public enum LinkHealth: Codable, Sendable, Hashable {
    case ok
    /// 대상 디스크가 연결되어 있지 않음
    case volumeDisconnected(volumeName: String)
    /// 같은 디스크가 다른 경로로 연결됨 (예: /Volumes/SSD 1)
    case volumeRemounted(suggestedPath: String)
    /// 같은 이름의 다른 디스크가 연결됨
    case differentVolume(volumeName: String)
    /// 디스크는 연결됐는데 대상이 진짜 없음
    case targetMissing
    /// 링크 자체가 없어짐
    case linkMissing
    /// 링크 자리에 일반 파일/폴더가 있음
    case notASymlink
    /// 링크가 기록과 다른 곳을 가리킴
    case pointsElsewhere(actual: String)

    public enum Category: String, Sendable, CaseIterable {
        case ok, disconnected, missing, problem
    }

    public var category: Category {
        switch self {
        case .ok: .ok
        case .volumeDisconnected, .volumeRemounted, .differentVolume: .disconnected
        case .targetMissing: .missing
        case .linkMissing, .notASymlink, .pointsElsewhere: .problem
        }
    }

    public var label: String {
        switch self {
        case .ok: "정상"
        case .volumeDisconnected(let name): "디스크 연결 안 됨 (\(name))"
        case .volumeRemounted: "디스크 경로 바뀜"
        case .differentVolume(let name): "다른 디스크가 연결됨 (\(name))"
        case .targetMissing: "원본 없음"
        case .linkMissing: "링크 없어짐"
        case .notASymlink: "링크가 아님"
        case .pointsElsewhere: "다른 곳을 가리킴"
        }
    }

    public var detail: String {
        switch self {
        case .ok: "링크가 실제 위치로 잘 이어집니다."
        case .volumeDisconnected(let name): "'\(name)' 디스크를 연결하면 다시 동작합니다."
        case .volumeRemounted(let path): "같은 디스크가 다른 경로로 연결되었습니다. '대상 변경'으로 \(path)을(를) 가리키게 바꿀 수 있습니다."
        case .differentVolume(let name): "'\(name)' 이름의 디스크가 연결되어 있지만 링크를 만들 때의 디스크와 다릅니다."
        case .targetMissing: "디스크는 연결되어 있지만 실제 위치에 항목이 없습니다. 지워졌거나 다른 곳으로 옮겨졌습니다."
        case .linkMissing: "링크 자리에 아무것도 없습니다. '링크 복구'로 다시 만들 수 있습니다."
        case .notASymlink: "링크 자리에 실제 파일이나 폴더가 있습니다. 업데이트 프로그램이 덮어썼거나, 디스크가 빠진 동안 프로그램이 새로 만들었을 수 있습니다. '링크 복구'로 고칠 수 있습니다."
        case .pointsElsewhere(let actual): "지금은 \(actual)을(를) 가리킵니다. '링크 복구'로 기록대로 되돌리거나 지금 경로를 받아들일 수 있습니다."
        }
    }
}

public enum LinkHealthChecker {
    public static func check(_ record: LinkRecord, mounted: MountedVolumes = .current()) -> LinkHealth {
        let link = record.linkPath
        guard let linkStat = Paths.lstatInfo(link) else { return .linkMissing }
        guard Paths.isSymlink(linkStat) else { return .notASymlink }
        let actual = SymlinkOps.resolvedDestination(of: link) ?? ""
        if !Paths.isSame(actual, record.targetPath) { return .pointsElsewhere(actual: actual) }
        if Paths.existsNoFollow(record.targetPath) { return .ok }

        guard let mountPath = expectedMountPath(for: record) else { return .targetMissing }
        let volumeName = record.targetVolume?.name ?? Paths.name(mountPath)

        if let current = mounted.volume(mountedAt: mountPath) {
            if let uuid = record.targetVolume?.uuid, let currentUUID = current.uuid, uuid != currentUUID {
                return .differentVolume(volumeName: current.displayName)
            }
            return .targetMissing
        }
        // 같은 디스크(UUID)가 다른 경로로 붙어 있는지
        if let uuid = record.targetVolume?.uuid, let moved = mounted.volume(withUUID: uuid) {
            let remainder = String(record.targetPath.dropFirst(mountPath.count))
            let suggestion = moved.mountPath + remainder
            if Paths.existsNoFollow(suggestion) { return .volumeRemounted(suggestedPath: suggestion) }
        }
        return .volumeDisconnected(volumeName: volumeName)
    }

    /// 대상이 있어야 할 볼륨의 마운트 경로. 내장 디스크(루트 볼륨)면 nil.
    static func expectedMountPath(for record: LinkRecord) -> String? {
        if let mount = record.targetVolume?.mountPath, mount != "/", mount != "/System/Volumes/Data",
           record.targetPath.hasPrefix(mount + "/") || record.targetPath == mount {
            return mount
        }
        let components = (record.targetPath as NSString).pathComponents
        if components.count >= 3 && components[1] == "Volumes" {
            return "/Volumes/" + components[2]
        }
        return nil
    }
}
