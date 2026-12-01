import CryptoKit
import Darwin
import Foundation
import SQLite3

enum DirectoryMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic, manual

    var id: Self { self }
    var label: String { self == .automatic ? "自动检测" : "手动指定" }
}

struct DirectoryDraft: Codable, Hashable, Sendable {
    var mode: DirectoryMode = .automatic
    var manualPath = ""
    var t3Location = ""
    var codexLocation = ""
}

struct DirectoryContext: Encodable, Equatable, Sendable {
    let draft: DirectoryDraft
    let detectedHome: String?
    let boundHome: String?
    let knownHomes: [String]
    let interrupted: Bool
    let recoveryConflict: DirectoryRecoveryConflict?
}

struct DirectoryTest: Codable, Equatable, Sendable {
    enum Change: String, Codable, Sendable {
        case first, same, new, restore

        var label: String {
            switch self {
            case .first: "首次配置"
            case .same: "沿用原配对"
            case .new: "建立独立配对"
            case .restore: "恢复原配对"
            }
        }
    }

    let draft: DirectoryDraft
    let directory: String
    let identity: String
    let sessions: Int
    let detectedHome: String?
    let boundHome: String?
    let t3Application: String
    let codexLocation: String
    let codexBinary: String
    let change: Change
    let updatesT3: Bool
}

struct DirectoryRecovery: Codable {
    let configuration: Data?
    let controls: Data?
    let controlAuthority: Data?
    let profileId: String?
    let launchAgent: Data?
    let wasLoaded: Bool
    let t3Settings: Data?
    let proposedT3Settings: Data?
}

struct DirectoryIdentity {
    let legacy: String
    let value: String

    init(path: String, attributes: stat) {
        legacy = "\(UInt32(bitPattern: attributes.st_dev)):\(attributes.st_ino)"
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let birth = attributes.st_birthtimespec
        if birth.tv_sec > 0, let rawUUID = try? folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
           rawUUID != "00000000-0000-0000-0000-000000000000", let uuid = UUID(uuidString: rawUUID) {
            value = "v2:\(uuid.uuidString.lowercased()):\(attributes.st_ino):\(birth.tv_sec):\(birth.tv_nsec)"
        } else {
            value = legacy
        }
    }

    init?(canonicalPath path: String) {
        var attributes = stat()
        guard LocalCodexDirectory.canonical(path) == path, lstat(path, &attributes) == 0,
              (attributes.st_mode & S_IFMT) == S_IFDIR else { return nil }
        self.init(path: path, attributes: attributes)
    }
}

struct LocalCodexDirectory {
    let path: String
    let identity: String
    let legacyIdentity: String
    let sessions: Int

    init(path: String) throws {
        let fs = FileManager.default
        guard let canonical = Self.canonical(path) else {
            throw SyncError("会话目录不存在或无法访问。")
        }
        var attributes = stat()
        guard lstat(canonical, &attributes) == 0, (attributes.st_mode & S_IFMT) == S_IFDIR,
              fs.isReadableFile(atPath: canonical), fs.isWritableFile(atPath: canonical),
              access(canonical, R_OK | W_OK | X_OK) == 0 else {
            throw SyncError("需要对这份 Codex 会话目录拥有读取和写入权限。")
        }
        let folder = URL(fileURLWithPath: canonical, isDirectory: true)
        let indexes = try fs.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.range(of: #"^state_\d+\.sqlite$"#, options: .regularExpression) != nil }
            .sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
        let sessionFolders = ["sessions", "archived_sessions"].map { folder.appendingPathComponent($0, isDirectory: true) }
        for directory in sessionFolders where fs.fileExists(atPath: directory.path) {
            guard Self.canonical(directory.path) == directory.path, fs.isReadableFile(atPath: directory.path) else {
                throw SyncError("会话文件夹需要位于所选 Codex 目录内，并且可以读取。")
            }
        }
        if let index = indexes.first {
            guard Self.canonical(index.path) == index.path else {
                throw SyncError("Codex 会话索引指向所选目录之外。")
            }
            do {
                sessions = try localCount(in: index, sql: "SELECT count(*) FROM threads")
            } catch {
                throw SyncError("暂时无法读取这个目录的 Codex 会话索引。")
            }
        } else {
            var count = 0
            for directory in sessionFolders where fs.fileExists(atPath: directory.path) {
                guard let files = fs.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                                options: [.skipsHiddenFiles]) else {
                    throw SyncError("暂时无法读取这个目录的 Codex 会话文件。")
                }
                for case let file as URL in files {
                    if file.lastPathComponent.hasPrefix("rollout-"), file.pathExtension == "jsonl",
                       try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { count += 1 }
                }
            }
            guard count > 0 || sessionFolders.contains(where: { Self.isFolder($0.path) }) ||
                fs.fileExists(atPath: folder.appendingPathComponent("config.toml").path) else {
                throw SyncError("请选择 Codex 会话数据目录。新目录需要先在 Codex 中使用一次。")
            }
            sessions = count
        }
        self.path = canonical
        let binding = DirectoryIdentity(path: canonical, attributes: attributes)
        identity = binding.value
        legacyIdentity = binding.legacy
    }

    static func expand(_ raw: String, at home: URL) -> String {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path == "~" { return home.path }
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))).path }
        return path
    }

    static func canonical(_ path: String) -> String? {
        guard path.hasPrefix("/"), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func isFolder(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    static func key(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// SQLite's `SQLITE_TRANSIENT` macro (`(sqlite3_destructor_type)-1`) is not imported into Swift;
/// it tells SQLite to copy bound text before `sqlite3_bind_text` returns.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Opens one read-only connection for a batch of queries.
func withLocalDatabase<Result>(_ url: URL, _ body: (OpaquePointer) throws -> Result) throws -> Result {
    var database: OpaquePointer?
    let opened = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil)
    defer { sqlite3_close(database) }
    guard opened == SQLITE_OK, let database else { throw SyncError("暂时读不到本地数据库。") }
    sqlite3_busy_timeout(database, 500)
    return try body(database)
}

func localRows<Value>(in url: URL, sql: String, arguments: [String] = [],
                      of transform: (OpaquePointer) -> Value) throws -> [Value] {
    try withLocalDatabase(url) { try localRows(database: $0, sql: sql, arguments: arguments, of: transform) }
}

func localRows<Value>(database: OpaquePointer, sql: String, arguments: [String] = [],
                      of transform: (OpaquePointer) -> Value) throws -> [Value] {
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
        throw SyncError("暂时读不到本地数据库记录。\n\(String(cString: sqlite3_errmsg(database)))")
    }
    for (index, argument) in arguments.enumerated() {
        guard sqlite3_bind_text(statement, Int32(index + 1), argument, -1, sqliteTransient) == SQLITE_OK else {
            throw SyncError("无法核对本地配对记录。")
        }
    }
    guard let statement else { throw SyncError("暂时读不到本地数据库记录。") }
    var rows: [Value] = []
    while true {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: rows.append(transform(statement))
        case SQLITE_DONE: return rows
        default: throw SyncError("暂时读不到本地数据库记录。\n\(String(cString: sqlite3_errmsg(database)))")
        }
    }
}

func localCount(in url: URL, sql: String, argument: String? = nil) throws -> Int {
    guard let count = try localRows(in: url, sql: sql, arguments: argument.map { [$0] } ?? [],
                                    of: { Int(sqlite3_column_int64($0, 0)) }).first else {
        throw SyncError("暂时读不到本地数据库记录。")
    }
    return count
}
