import Foundation

/// ~/Library/Application Support/SymlinkKeeper/registry.json 에 링크 기록을 저장한다.
public final class RegistryStore: @unchecked Sendable {
    public static let appFolderName = "SymlinkKeeper"

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(appFolderName, isDirectory: true)
    }

    private struct FileFormat: Codable {
        var version: Int
        var records: [LinkRecord]
    }

    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent("registry.json") }
    public var backupURL: URL { directory.appendingPathComponent("registry.json.bak") }
    private let lock = NSLock()

    public init(directory: URL = RegistryStore.defaultDirectory) {
        self.directory = directory
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)
                .timeZone(separator: .omitted).dateSeparator(.dash).timeSeparator(.colon)))
        }
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)
                .timeZone(separator: .omitted).dateSeparator(.dash).timeSeparator(.colon)) {
                return date
            }
            if let date = try? Date(text, strategy: .iso8601) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "날짜 형식 오류: \(text)"))
        }
        return decoder
    }

    /// 파일이 없으면 빈 목록. 파일이 깨졌으면 오류를 던지고 절대 덮어쓰지 않는다.
    public func load() throws -> [LinkRecord] {
        try lock.withLock { try loadUnlocked() }
    }

    private func loadUnlocked() throws -> [LinkRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: fileURL)
            return try Self.decoder().decode(FileFormat.self, from: data).records
        } catch {
            throw LKError.registryCorrupted("\(fileURL.path): \(error.localizedDescription)")
        }
    }

    public func save(_ records: [LinkRecord]) throws {
        try lock.withLock { try saveUnlocked(records) }
    }

    private func saveUnlocked(_ records: [LinkRecord]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.encoder().encode(FileFormat(version: 1, records: records))
        if fm.fileExists(atPath: fileURL.path) {
            try? fm.removeItem(at: backupURL)
            try? fm.copyItem(at: fileURL, to: backupURL)
        }
        try data.write(to: fileURL, options: .atomic)
    }

    /// 읽고-고치고-쓰기를 한 번에 (같은 프로세스 안에서 경쟁 없이).
    @discardableResult
    public func modify(_ change: (inout [LinkRecord]) throws -> Void) throws -> [LinkRecord] {
        try lock.withLock {
            var records = try loadUnlocked()
            try change(&records)
            try saveUnlocked(records)
            return records
        }
    }

    public func upsert(_ record: LinkRecord) throws {
        try modify { records in
            if let index = records.firstIndex(where: { $0.id == record.id }) {
                records[index] = record
            } else {
                records.append(record)
            }
        }
    }

    public func remove(id: UUID) throws {
        try modify { $0.removeAll { $0.id == id } }
    }

    /// 깨진 기록 대신 백업에서 복원.
    public func restoreFromBackup() throws {
        try lock.withLock {
            let fm = FileManager.default
            guard fm.fileExists(atPath: backupURL.path) else {
                throw LKError.invalidState("백업 파일이 없습니다.")
            }
            let data = try Data(contentsOf: backupURL)
            _ = try Self.decoder().decode(FileFormat.self, from: data)
            try data.write(to: fileURL, options: .atomic)
        }
    }
}
