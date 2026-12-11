import Foundation

public enum IssueSeverity: String, Codable, Sendable {
    /// 진행할 수 없음
    case block
    /// 확인 후 진행 가능
    case warning
}

public struct PreflightIssue: Codable, Sendable, Hashable, Identifiable {
    public var severity: IssueSeverity
    public var code: String
    public var message: String
    public var id: String { code + "|" + message }

    public init(severity: IssueSeverity, code: String, message: String) {
        self.severity = severity
        self.code = code
        self.message = message
    }

    static func block(_ code: String, _ message: String) -> PreflightIssue {
        PreflightIssue(severity: .block, code: code, message: message)
    }

    static func warn(_ code: String, _ message: String) -> PreflightIssue {
        PreflightIssue(severity: .warning, code: code, message: message)
    }
}

extension Array where Element == PreflightIssue {
    public var hasBlocker: Bool { contains { $0.severity == .block } }
    public var blockers: [PreflightIssue] { filter { $0.severity == .block } }
    public var warnings: [PreflightIssue] { filter { $0.severity == .warning } }

    mutating func appendUnique(_ issue: PreflightIssue) {
        if !contains(issue) { append(issue) }
    }

    mutating func appendUnique(contentsOf issues: [PreflightIssue]) {
        for issue in issues { appendUnique(issue) }
    }
}

/// 옮기거나 링크를 둘 수 없는/조심해야 하는 위치 규칙.
public struct PathPolicy: Codable, Sendable {
    public struct Caution: Codable, Sendable {
        public var path: String
        public var message: String
    }

    public var homeDirectory: String
    /// 그 자체와 안쪽 모두 막음
    public var protectedTrees: [String]
    /// 그 자체만 막음 (안쪽 항목은 허용)
    public var protectedExact: [String]
    /// 안쪽 항목에 경고
    public var cautionTrees: [Caution]

    static let appExtensions: Set<String> = ["app"]
    static let pluginExtensions: Set<String> = ["component", "vst", "vst3", "aaxplugin", "clap", "plugin", "au"]
    static let libraryExtensions: Set<String> = ["photoslibrary", "musiclibrary", "tvlibrary", "aplibrary", "migratedphotolibrary"]
    /// LaunchServices가 패키지로 모르더라도 번들로 취급할 확장자
    static let bundleExtensions: Set<String> = appExtensions.union(pluginExtensions).union(libraryExtensions)
        .union(["framework", "bundle", "kext", "appex", "xpc", "dext", "systemextension", "logicx", "band", "fcpbundle"])

    public static func standard(home: String = Paths.userHome) -> PathPolicy {
        let h = home
        return PathPolicy(
            homeDirectory: h,
            protectedTrees: [
                "/System", "/usr", "/bin", "/sbin", "/private", "/etc", "/var", "/tmp", "/dev", "/cores",
                "/Library/Apple", "/Library/Extensions", "/Library/LaunchAgents", "/Library/LaunchDaemons",
                "/Library/PrivilegedHelperTools", "/Library/Keychains", "/Library/Security",
                "/Library/SystemExtensions", "/Library/StagedExtensions",
                "\(h)/Library/Keychains", "\(h)/Library/LaunchAgents", "\(h)/.Trash",
                "\(h)/Library/Application Support/\(RegistryStore.appFolderName)",
            ],
            protectedExact: [
                "/", "/Applications", "/Library", "/Users", "/Volumes", "/opt", "/Users/Shared",
                "/Library/Application Support", "/Library/Audio", "/Library/Frameworks", "/Library/Preferences",
                h, "\(h)/Library", "\(h)/Desktop", "\(h)/Documents", "\(h)/Downloads", "\(h)/Movies",
                "\(h)/Music", "\(h)/Pictures", "\(h)/Public", "\(h)/Applications",
                "\(h)/Library/Application Support", "\(h)/Library/Preferences", "\(h)/Library/Caches",
                "\(h)/Library/Containers", "\(h)/Library/Group Containers",
                "\(h)/Library/Mobile Documents", "\(h)/Library/CloudStorage", "\(h)/Library/Audio",
            ],
            cautionTrees: [
                Caution(path: "\(h)/Library/Mobile Documents",
                        message: "iCloud Drive 안의 항목입니다. 옮기면 iCloud 동기화가 끊기거나 링크가 동기화되지 않을 수 있습니다."),
                Caution(path: "\(h)/Library/CloudStorage",
                        message: "클라우드 동기화 폴더(Dropbox, Google Drive 등) 안의 항목입니다. 동기화가 꼬일 수 있습니다."),
                Caution(path: "\(h)/Library/Containers",
                        message: "샌드박스 앱의 컨테이너 안입니다. 앱이 외장 디스크 경로를 따라가지 못할 수 있습니다."),
                Caution(path: "\(h)/Library/Group Containers",
                        message: "샌드박스 앱의 공유 컨테이너 안입니다. 앱이 외장 디스크 경로를 따라가지 못할 수 있습니다."),
                Caution(path: "/opt/homebrew",
                        message: "Homebrew 폴더 안입니다. brew 업데이트가 링크를 덮어쓰거나 깨뜨릴 수 있습니다."),
            ]
        )
    }

    public func isProtectedExact(_ path: String) -> Bool {
        protectedExact.contains { Paths.isSame($0, path) }
    }

    func protectedTree(containing path: String) -> String? {
        protectedTrees.first { Paths.isSameOrAncestor($0, of: path) }
    }

    /// 옮기거나(원본) 되돌릴 항목에 대한 검사.
    func sourceIssues(_ path: String) -> [PreflightIssue] {
        var issues: [PreflightIssue] = []
        if isProtectedExact(path) {
            issues.append(.block("protected", "macOS나 사용자 기본 폴더라서 통째로 옮길 수 없습니다: \(path)"))
        }
        if let tree = protectedTree(containing: path) {
            issues.append(.block("system", "시스템 보호 영역(\(tree)) 안의 항목은 옮길 수 없습니다."))
        }
        if VolumeInfo.mountPoint(of: path) == path {
            issues.append(.block("volumeRoot", "디스크(볼륨) 전체는 옮길 수 없습니다: \(path)"))
        }
        if let bundle = Self.enclosingBundle(of: path) {
            issues.append(.block("insideBundle", "앱/플러그인 번들(\(Paths.name(bundle))) 내부 항목은 옮길 수 없습니다. 번들 전체를 선택하세요."))
        }
        let ext = (path as NSString).pathExtension.lowercased()
        if Self.appExtensions.contains(ext) {
            issues.append(.warn("app", "앱을 옮기면 자동 업데이트나 일부 기능이 동작하지 않을 수 있습니다."))
        } else if Self.pluginExtensions.contains(ext) {
            issues.append(.warn("plugin", "일부 DAW나 플러그인 검사기는 링크된 플러그인을 인식하지 못할 수 있습니다. 옮긴 뒤 DAW에서 확인하세요."))
        } else if Self.libraryExtensions.contains(ext) {
            issues.append(.warn("library", "사진·음악 보관함은 해당 앱의 설정에서 위치를 바꾸는 방법을 권장합니다."))
        }
        for caution in cautionTrees where Paths.isSameOrAncestor(caution.path, of: path) {
            issues.append(.warn("caution", caution.message))
        }
        if Paths.isSameOrAncestor("/Applications", of: path) && !Self.appExtensions.contains(ext) {
            issues.append(.warn("applications", "/Applications 안의 항목입니다. 앱 업데이트 시 링크가 덮어써질 수 있습니다."))
        }
        return issues
    }

    /// 옮겨갈 폴더나 링크를 둘 폴더에 대한 검사.
    func destinationIssues(_ directory: String, purpose: String) -> [PreflightIssue] {
        var issues: [PreflightIssue] = []
        if let tree = protectedTree(containing: directory) {
            issues.append(.block("destSystem", "시스템 보호 영역(\(tree)) 안에는 \(purpose) 수 없습니다."))
        }
        if let bundle = Self.enclosingBundle(of: Paths.join(directory, "x")) {
            issues.append(.block("destInsideBundle", "앱/플러그인 번들(\(Paths.name(bundle))) 안에는 \(purpose) 수 없습니다."))
        }
        for caution in cautionTrees.prefix(2) where Paths.isSameOrAncestor(caution.path, of: directory) {
            issues.append(.warn("destCaution", caution.message))
        }
        return issues
    }

    /// path를 감싸는 가장 바깥의 패키지(번들) 폴더. path 자신은 제외.
    static func enclosingBundle(of path: String) -> String? {
        var found: String?
        var current = Paths.parent(path)
        while current != "/" && !current.isEmpty {
            let ext = (current as NSString).pathExtension.lowercased()
            var isPackage = bundleExtensions.contains(ext)
            if !isPackage, !ext.isEmpty {
                let values = try? URL(fileURLWithPath: current).resourceValues(forKeys: [.isPackageKey])
                isPackage = values?.isPackage ?? false
            }
            if isPackage { found = current }
            current = Paths.parent(current)
        }
        return found
    }
}
