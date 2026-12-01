import AppKit
import CryptoKit
import Darwin
import Foundation
import SQLite3

struct SyncConfiguration: Decodable {
    let codexBinary: String
    let codexHome: String
    let providerInstanceId: String
    let enabledAt: Double
    let deleteFromEventId: String?
    let syncArchiveState: Bool?
    let syncArchiveBackToCodex: Bool?
    let syncDeleteBackToCodex: Bool?
    let projectSyncFromSequence: Int?
    let projectRemovalSyncFromSequence: Int?
    let codexDesktopApplication: String?
    let t3NewProjectsRoot: String?
    let trustNewT3ProjectsRoot: String?
    let directoryMode: DirectoryMode?
    let directoryIdentity: String?
    let configurationRevision: String?
    let profileId: String?
    let t3Application: String?
    let codexLocation: String?
}

struct EngineManifest: Codable, Equatable {
    let t3Build: String
    let archiveSHA256: String
    let supportsCustomProjectSync: Bool?
    let shareT3Client: Bool?
    let supervisedSync: Bool?
    let managedLog: Bool?
    let verifiedControls: Bool?
    let files: [String: String]
    let nativeHelperSHA256: String?
    let watcherSHA256: String?

    var helperFilename: String {
        nativeHelperSHA256 == nil ? "codex-sync-file-events" : "codex-sync-native"
    }

    var helperDigest: String? {
        nativeHelperSHA256 ?? watcherSHA256
    }
}

struct WorkerValidation: Encodable {
    let loginSession: String?
    let clientArchivePath: String?
    let clientArchiveSHA256: String?
}

private struct WorkerProcess: Decodable {
    enum Mode: String, Decodable {
        case offline, online, standby
    }

    let supervisorPID: Int32
    let workerPID: Int32?
    let mode: Mode
    let lastWorkerPID: Int32?
    let observerCheckedAt: Int64?
    let handoff: Bool?

    var healthPID: Int32? { mode == .standby ? lastWorkerPID : workerPID }
    var observerExpired: Bool { observerExpired(at: Date().timeIntervalSince1970) }

    /// A check stamped in the future (clock change, corrupt file) is treated as expired, like a stale one.
    func observerExpired(at now: TimeInterval) -> Bool {
        guard mode == .standby else { return false }
        guard let observed = observerCheckedAt else { return true }
        return !(0...30).contains(now - Double(observed) / 1000)
    }
}

private struct ControlAuthority: Codable {
    let version: Int
    let revision: Int
    let codexHome: String
    let providerInstanceId: String
    let configurationRevision: String?
    let directoryIdentity: String?
    let digest: String
    let contents: Data
    let copyObserveAfter: String
}

struct SyncStatus: Encodable, Sendable {
    let configured: Bool
    let enginePresent: Bool
    let runtimeUpdateAvailable: Bool
    let canInstallRuntime: Bool
    let t3Compatible: Bool
    let t3Build: String?
    let expectedT3Build: String
    let servicePID: Int32?
    let workerMode: String?
    let handoff: Bool
    let observerExpired: Bool
    let reachable: Bool
    let pairedProjects: Int?
    let projectAdd: Bool
    var health: SyncHealth?
    var healthExpired: Bool
    let controls: SyncControls?
    let controlsNeedRecovery: Bool
    let supportsProjects: Bool
    let directory: DirectoryContext
    let preferences: SyncPreferences
    let startupFailure: WorkerStartupFailure?
    let backgroundRegistered: Bool

    var running: Bool { reachable && (servicePID != nil || workerMode == "standby") }
}

struct SyncError: LocalizedError {
    let errorDescription: String?

    init(_ description: String) {
        errorDescription = description
    }
}

struct SyncService: Sendable {
    static let label = "com.toptopi.codex-t3-sync"
    static let installedT3 = URL(fileURLWithPath: "/Applications/T3 Code (Beta).app")
    static let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    private static let runtimeFiles = ["apply-sync.py", "codex-sync-source.mjs", "codex-sync-integration.fragment",
                                       "runtime", "runtime-manifest.json"]

    let home: URL
    let payload: URL
    let serviceLabel: String
    let port: UInt16

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         payload: URL = Bundle.main.resourceURL!.appendingPathComponent("SyncEngine", isDirectory: true),
         serviceLabel: String = Self.label, port: UInt16 = 3773) {
        self.home = home
        self.payload = payload
        self.serviceLabel = serviceLabel
        self.port = port
    }

    private var support: URL { home.appendingPathComponent("Library/Application Support/Codex T3 Sync") }
    private var base: URL { home.appendingPathComponent(".t3") }
    private var configuration: URL { support.appendingPathComponent("sync.json") }
    private var directoryChange: URL { support.appendingPathComponent("sync.json.directory-change") }
    private var preferencesFile: URL { support.appendingPathComponent("application-preferences.json") }
    private var startupFailureFile: URL { support.appendingPathComponent("worker-startup.json") }
    private var workerProcessFile: URL { support.appendingPathComponent("worker-process.json") }
    private var runtimeManifest: URL { support.appendingPathComponent("runtime-manifest.json") }
    private var connections: URL { support.appendingPathComponent("connections", isDirectory: true) }
    private var inboundImages: URL { support.appendingPathComponent("inbound-images", isDirectory: true) }
    private var providerSettings: URL { base.appendingPathComponent("userdata/settings.json") }
    private func controlsFile(for scope: String?) -> URL {
        guard let scope else { return support.appendingPathComponent("sync.json.controls") }
        return connections.appendingPathComponent(scope).appendingPathComponent("state.controls")
    }
    private func controlAuthorityFile(for scope: String?) -> URL {
        controlsFile(for: scope).appendingPathExtension("verified")
    }
    private var controlMigration: URL { support.appendingPathComponent("controls-verification") }
    private var healthFile: URL { support.appendingPathComponent("sync.json.health") }
    private var stateDB: URL { base.appendingPathComponent("userdata/statev2.sqlite") }
    private var launchAgent: URL {
        home.appendingPathComponent("Library/LaunchAgents/\(serviceLabel).plist")
    }
    private var domain: String { "gui/\(getuid())" }
    private var job: String { "\(domain)/\(serviceLabel)" }
    var log: URL { support.appendingPathComponent("server-startup.log") }
    private var fs: FileManager { .default }

    private func savedConfiguration() throws -> SyncConfiguration {
        try JSONDecoder().decode(SyncConfiguration.self, from: Data(contentsOf: configuration))
    }

    private func settings() throws -> SyncConfiguration {
        let value = try savedConfiguration()
        guard value.codexHome.hasPrefix("/"), value.codexBinary.hasPrefix("/"),
              value.profileId.map({ $0 == LocalCodexDirectory.key(value.codexHome) }) ?? true,
              fs.isExecutableFile(atPath: value.codexBinary), !value.providerInstanceId.isEmpty else {
            throw SyncError("同步配置里的 Codex 位置不可用。")
        }
        return value
    }

    private func manifest() throws -> EngineManifest {
        try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: payload.appendingPathComponent("manifest.json")))
    }

    private func engineManifest(at directory: URL) throws -> EngineManifest {
        guard let data = try optionalData(at: directory.appendingPathComponent("runtime-manifest.json")) else { return try manifest() }
        let selected = try JSONDecoder().decode(EngineManifest.self, from: data)
        let moduleRoot = "runtime/apps/server/dist/"
        let expectedModules = ["runtimeLayer-", "WorkflowStore-", "server-"] + (selected.supervisedSync == true ? ["binCli-"] : [])
        guard expectedModules.allSatisfy({ prefix in
            selected.files.keys.contains(where: { $0.hasPrefix(moduleRoot + prefix) && $0.hasSuffix(".mjs") })
        }),
              selected.files.keys.contains(moduleRoot + "codex-sync-source.mjs"),
              selected.files.keys.allSatisfy({ !$0.hasPrefix("/") && !$0.split(separator: "/").contains("..") }) else {
            throw SyncError("同步组件清单不完整。")
        }
        return selected
    }

    func status() throws -> SyncStatus {
        let saved = try? savedConfiguration()
        let config = try? settings()
        let packaged = try manifest()
        let installedEngine = fs.fileExists(atPath: runtimeManifest.path) ? try? engineManifest(at: support) : nil
        let engine = installedEngine ?? packaged
        let enginePresent = engine.files.keys.allSatisfy { fs.fileExists(atPath: support.appendingPathComponent($0).path) }
            && fs.isExecutableFile(atPath: support.appendingPathComponent(engine.helperFilename).path)
            && fs.fileExists(atPath: support.appendingPathComponent("runtime/apps/server/dist/bin.mjs").path)
        let backgroundRegistered = fs.fileExists(atPath: launchAgent.path)
        let agent = (try? optionalData(at: launchAgent)).flatMap {
            (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any]
        }
        let launchArguments = agent?["ProgramArguments"] as? [String]
        let application = try? resolveT3(saved?.t3Application ?? "")
        let expectedLaunch = application.flatMap { try? guardedWorkerArguments($0, engine: engine) }
        let installedBuild = application.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleVersion"] as? String }
        let jobPID = self.jobPID()
        let process = workerProcess(for: jobPID)
        let pid = engine.supervisedSync == true ? process?.workerPID : jobPID
        let standby = process?.mode == .standby
        let controls = config.flatMap { try? readControls(configuration: $0) }
        var snapshot = config.flatMap { workerHealth(config: $0, pid: standby ? process?.healthPID : pid) }
        snapshot?.standby = standby
        let now = Date().timeIntervalSince1970
        let processObserverExpired = process?.observerExpired(at: now)
        snapshot?.observerExpired = processObserverExpired
        snapshot?.handoff = process?.handoff
        let observerExpired = processObserverExpired == true
        let reachable = standby || process?.mode == .offline ? snapshot != nil && !observerExpired : pid != nil && localServerResponds()
        let healthExpired = observerExpired || (!standby && (snapshot.map {
            let age = now - Double($0.updatedAt) / 1000
            return !(0...35).contains(age)
        } ?? false))
        return SyncStatus(
            configured: config != nil,
            enginePresent: enginePresent,
            runtimeUpdateAvailable: config != nil && (installedEngine != packaged || !enginePresent ||
                (backgroundRegistered && launchArguments != expectedLaunch)),
            canInstallRuntime: installedBuild == packaged.t3Build,
            t3Compatible: installedBuild == engine.t3Build,
            t3Build: installedBuild,
            expectedT3Build: engine.t3Build,
            servicePID: pid,
            workerMode: process?.mode.rawValue,
            handoff: process?.handoff == true,
            observerExpired: observerExpired,
            reachable: reachable,
            pairedProjects: try? localCount(in: stateDB, sql: """
                SELECT count(*) FROM codex_sync_project_bindings AS binding
                JOIN projection_projects AS project ON project.project_id = binding.t3_project_id
                WHERE binding.codex_home = ? AND binding.codex_project_id IS NOT NULL AND project.deleted_at IS NULL
                """, argument: config?.codexHome),
            projectAdd: controls?.projectAdd == true,
            health: observerExpired || (reachable && !healthExpired) ? snapshot : nil,
            healthExpired: healthExpired,
            controls: controls,
            controlsNeedRecovery: config != nil && controls == nil,
            supportsProjects: config != nil && (config?.codexDesktopApplication != nil || engine.supportsCustomProjectSync == true),
            directory: directoryContext(saved: saved, detected: snapshot?.actualHome),
            preferences: (try? preferences()) ?? SyncPreferences(),
            startupFailure: reachable ? nil : startupFailureSnapshot(),
            backgroundRegistered: backgroundRegistered
        )
    }

    private func workerProcess(for job: Int32?) -> WorkerProcess? {
        guard let job, let data = try? Data(contentsOf: workerProcessFile),
              let process = try? JSONDecoder().decode(WorkerProcess.self, from: data),
              process.supervisorPID == job, job > 0, Darwin.kill(job, 0) == 0 else { return nil }
        if let pid = process.workerPID, pid <= 0 || Darwin.kill(pid, 0) != 0 { return nil }
        return process
    }

    private func availableWorkerHealth(for config: SyncConfiguration, job: Int32) -> SyncHealth? {
        if let process = workerProcess(for: job) {
            guard !process.observerExpired, process.mode != .online || localServerResponds() else { return nil }
            return workerHealth(config: config, pid: process.healthPID)
        }
        guard localServerResponds() else { return nil }
        return workerHealth(config: config, pid: job)
    }

    private func workerHealth(config: SyncConfiguration, pid: Int32?) -> SyncHealth? {
        guard let pid,
              let contents = try? Data(contentsOf: healthFile),
              let health = try? JSONDecoder().decode(SyncHealth.self, from: contents),
              health.version == 1, health.workerPID == pid,
              health.codexHome == config.codexHome, health.providerInstanceId == config.providerInstanceId,
              health.configurationRevision == config.configurationRevision else { return nil }
        return health
    }

    private func controlsDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Hashes a file in 1 MB chunks so large bundles never sit in memory at once.
    private func fileDigest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func readControlAuthority(configuration: SyncConfiguration) throws -> ControlAuthority {
        let path = controlAuthorityFile(for: configuration.profileId)
        let value = try JSONDecoder().decode(ControlAuthority.self, from: Data(contentsOf: path))
        guard value.version == 1, (1...9_007_199_254_740_990).contains(value.revision),
              value.codexHome == configuration.codexHome, value.providerInstanceId == configuration.providerInstanceId,
              value.configurationRevision == configuration.configurationRevision,
              value.directoryIdentity == configuration.directoryIdentity,
              value.copyObserveAfter.range(of: #"^[1-9]\d{0,19}$"#, options: .regularExpression) != nil,
              value.digest == controlsDigest(value.contents) else {
            throw SyncError("用来恢复的同步设置无法确认。")
        }
        return value
    }

    private func readControls(configuration: SyncConfiguration) throws -> SyncControls {
        let file = controlsFile(for: configuration.profileId)
        let authority = try readControlAuthority(configuration: configuration)
        let data = try Data(contentsOf: file)
        guard data == authority.contents else { throw SyncError("同步设置需要恢复，已暂停写入。") }
        return try decodeControls(data, configuration: configuration)
    }

    private func decodeControls(_ data: Data, configuration: SyncConfiguration) throws -> SyncControls {
        var value = try JSONDecoder().decode(SyncControls.self, from: data)
        guard value.version == 1 else { throw SyncError("同步设置版本需要检查。") }
        if configuration.codexDesktopApplication == nil {
            value.projectAdd = value.nativeProjectAdd ?? value.projectAdd
        }
        value.nativeProjectAdd = nil
        return value
    }

    private func writeControls(_ data: Data, configuration: SyncConfiguration) throws {
        let scope = configuration.profileId
        let previous = try? JSONDecoder().decode(ControlAuthority.self,
            from: Data(contentsOf: controlAuthorityFile(for: scope)))
        let matching = previous.flatMap { value in
            value.version == 1 && (1...9_007_199_254_740_989).contains(value.revision) &&
                value.digest == controlsDigest(value.contents) &&
                value.codexHome == configuration.codexHome && value.providerInstanceId == configuration.providerInstanceId &&
                value.copyObserveAfter.range(of: #"^[1-9]\d{0,19}$"#, options: .regularExpression) != nil ? value : nil
        }
        let observation = matching?.copyObserveAfter ?? "1"
        let authority = ControlAuthority(version: 1, revision: (matching?.revision ?? 0) + 1, codexHome: configuration.codexHome,
            providerInstanceId: configuration.providerInstanceId, configurationRevision: configuration.configurationRevision,
            directoryIdentity: configuration.directoryIdentity, digest: controlsDigest(data), contents: data,
            copyObserveAfter: observation)
        try put(encode(authority), at: controlAuthorityFile(for: scope))
        try put(data, at: controlsFile(for: scope))
    }

    private func migrateVerifiedControls() throws {
        guard !fs.fileExists(atPath: controlMigration.path),
              let previous = try? engineManifest(at: support), previous.verifiedControls != true else { return }
        var profiles = [try savedConfiguration()]
        for folder in (try? fs.contentsOfDirectory(at: connections, includingPropertiesForKeys: nil)) ?? [] {
            let url = folder.appendingPathComponent("configuration.json")
            if let data = try? Data(contentsOf: url), let config = try? JSONDecoder().decode(SyncConfiguration.self, from: data),
               folder.lastPathComponent == LocalCodexDirectory.key(config.codexHome),
               config.profileId == nil || config.profileId == folder.lastPathComponent {
                profiles.append(config)
            }
        }
        var migrated = Set<String>()
        for config in profiles where migrated.insert(config.profileId ?? "").inserted {
            let authority = controlAuthorityFile(for: config.profileId)
            if fs.fileExists(atPath: authority.path) { continue }
            if let data = try optionalData(at: controlsFile(for: config.profileId)),
               (try? decodeControls(data, configuration: config)) != nil {
                try writeControls(data, configuration: config)
            }
        }
        try put(Data([1]), at: controlMigration)
    }

    func restoreControls() throws -> Bool {
        try withServiceLock {
            let config = try settings()
            guard !fs.fileExists(atPath: directoryChange.path) else { throw SyncError("请先恢复上次目录配置。") }
            if let authority = try? readControlAuthority(configuration: config),
               (try? decodeControls(authority.contents, configuration: config)) != nil {
                try put(authority.contents, at: controlsFile(for: config.profileId))
                return true
            }
            var safe = SyncControls(configuration: config)
            safe.paused = true
            safe.projectAdd = false
            try writeControls(encodeControls(safe, configuration: config), configuration: config)
            return false
        }
    }

    private func encodeControls(_ controls: SyncControls, configuration: SyncConfiguration) throws -> Data {
        var stored = controls
        if configuration.codexDesktopApplication == nil {
            stored.nativeProjectAdd = controls.projectAdd
            stored.projectAdd = false
        }
        var value = try object(encode(stored))
        // Older releases can still open the same settings with the retired actions disabled.
        for key in ["archiveToT3", "archiveToCodex", "deleteToT3", "deleteToCodex",
                    "deleteImportedSource", "projectRemove", "nativeProjectRemove", "autoTrust"] {
            value[key] = false
        }
        value["t3DeleteAfter"] = 0
        value["projectRemoveAfter"] = 0
        return try json(value)
    }

    func saveControls(_ draft: SyncControls) throws {
        try withServiceLock {
            let config = try settings()
            guard !fs.fileExists(atPath: directoryChange.path) else { throw SyncError("请先恢复上次目录配置。") }
            let previous = try readControls(configuration: config)
            var next = draft
            next.version = previous.version
            next.projectAddAfter = previous.projectAddAfter
            next.retainedProjects = previous.retainedProjects
            next.conversationSyncFrom = previous.conversationSyncFrom
            next.newProjectTrust = previous.newProjectTrust
            if next.projectRoot != previous.projectRoot, let folder = next.projectRoot {
                next.projectRoot = try canonicalProjectRoot(folder)
            }
            if next.projectAdd && !previous.projectAdd {
                next.projectAddAfter = try count("SELECT coalesce(max(sequence), 0) FROM orchestration_events")
            }
            try writeControls(encodeControls(next, configuration: config), configuration: config)
        }
    }

    func configureProjectSync(root: String) throws {
        try withServiceLock {
            let config = try settings()
            guard !fs.fileExists(atPath: directoryChange.path) else { throw SyncError("请先恢复上次目录配置。") }
            guard try loadedJobInfo() == nil else { throw SyncError("请先停用后台，再设置新对话的开始时间。") }
            var controls = try readControls(configuration: config)
            controls.projectRoot = try canonicalProjectRoot(root)
            if controls.conversationSyncFrom == nil {
                controls.conversationSyncFrom = Int64(Date().timeIntervalSince1970) * 1000
                controls.projectAddAfter = try count("SELECT coalesce(max(sequence), 0) FROM orchestration_events")
                controls.retainedProjects = nil
            }
            controls.projectAdd = true
            controls.paused = false
            try writeControls(encodeControls(controls, configuration: config), configuration: config)
        }
    }

    func enableNewT3ProjectTrust(in path: String) throws {
        try withServiceLock {
            let config = try settings()
            guard !fs.fileExists(atPath: directoryChange.path) else { throw SyncError("请先恢复上次目录配置。") }
            var controls = try readControls(configuration: config)
            let root = try canonicalProjectRoot(path)
            guard root == controls.projectRoot else { throw SyncError("请选择当前设定的 T3 新项目文件夹。") }
            guard let binding = DirectoryIdentity(canonicalPath: root) else {
                throw SyncError("无法核对 T3 新项目文件夹。")
            }
            if let trust = controls.newProjectTrust, trust.root == root,
               trust.rootIdentity == binding.value || trust.rootIdentity == binding.legacy {
                guard trust.rootIdentity != binding.value else { return }
                controls.newProjectTrust = NewProjectTrust(root: root, rootIdentity: binding.value, afterSequence: trust.afterSequence)
                try writeControls(encodeControls(controls, configuration: config), configuration: config)
                return
            }
            let latestSequence = try count("SELECT coalesce(max(sequence), 0) FROM orchestration_events")
            controls.newProjectTrust = NewProjectTrust(root: root, rootIdentity: binding.value, afterSequence: latestSequence)
            try writeControls(encodeControls(controls, configuration: config), configuration: config)
        }
    }

    private func canonicalProjectRoot(_ path: String) throws -> String {
        let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var directory: ObjCBool = false
        guard path.hasPrefix("/"), fs.fileExists(atPath: canonical.path, isDirectory: &directory), directory.boolValue,
              fs.isWritableFile(atPath: canonical.path) else {
            throw SyncError("请选择一个可写的本地项目文件夹。")
        }
        return canonical.path
    }

    func preferences() throws -> SyncPreferences {
        guard let data = try optionalData(at: preferencesFile) else { return SyncPreferences() }
        return try JSONDecoder().decode(SyncPreferences.self, from: data)
    }

    func savePreferences(_ preferences: SyncPreferences) throws {
        try withServiceLock {
            let current = try self.preferences()
            var next = preferences
            next.startedSession = current.startedSession
            if current.syncAtLogin && !next.syncAtLogin {
                // Changing the preference affects the next login. This session continues.
                next.startedSession = syncLoginSession()
            }
            try put(encode(next), at: preferencesFile)
        }
    }

    func startSyncForLogin() throws {
        try withServiceLock {
            guard let session = syncLoginSession() else { throw SyncError("无法识别当前 macOS 登录会话。") }
            var current = try preferences()
            current.startedSession = session
            try put(encode(current), at: preferencesFile)
        }
    }

    func startupFailureSnapshot() -> WorkerStartupFailure? {
        guard let data = try? Data(contentsOf: startupFailureFile) else { return nil }
        return try? JSONDecoder().decode(WorkerStartupFailure.self, from: data)
    }

    func menuHealth() -> SyncHealth? {
        guard let data = try? Data(contentsOf: healthFile),
              var health = try? JSONDecoder().decode(SyncHealth.self, from: data) else { return nil }
        let process = (try? Data(contentsOf: workerProcessFile)).flatMap {
            try? JSONDecoder().decode(WorkerProcess.self, from: $0)
        }
        let now = Date().timeIntervalSince1970
        if let process, process.mode == .standby, process.lastWorkerPID == health.workerPID,
           process.supervisorPID > 0, Darwin.kill(process.supervisorPID, 0) == 0,
           let config = try? savedConfiguration(), config.codexHome == health.codexHome,
           config.configurationRevision == health.configurationRevision {
            health.standby = true
            health.observerExpired = process.observerExpired(at: now)
        } else if !(0...35).contains(now - Double(health.updatedAt) / 1000) ||
                    Darwin.kill(health.workerPID, 0) != 0 {
            return nil
        }
        if process?.workerPID == health.workerPID { health.handoff = process?.handoff }
        return health
    }

    func operations() throws -> SyncOperationDetails {
        let config = try settings()
        let arguments = [config.codexHome, config.providerInstanceId]
        let job = jobPID()
        let health = workerHealth(config: config, pid: workerProcess(for: job)?.healthPID ?? job)
        return try withLocalDatabase(stateDB) { database in
            let reviews = try localRows(database: database, sql: """
                SELECT id, kind, title, created_at, result, request_id, native_id FROM codex_sync_reviews
                WHERE codex_home = ?1 AND provider_instance_id = ?2 AND state = 'open'
                    AND kind IN ('directoryConflict', 'missingNative', 'missingT3', 'threadLocked') ORDER BY created_at, id
                """, arguments: arguments) {
                    SyncReview(id: sqliteString($0, 0) ?? "", kind: sqliteString($0, 1) ?? "",
                               title: sqliteString($0, 2), occurredAt: sqlite3_column_int64($0, 3),
                               result: sqliteString($0, 4), requestId: sqliteString($0, 5), nativeId: sqliteString($0, 6))
                }
            let activity = try localRows(database: database, sql: """
                SELECT id, kind, direction, title, occurred_at, result FROM codex_sync_activity
                WHERE codex_home = ?1 AND provider_instance_id = ?2 AND kind <> 'archive' AND NOT (kind = 'delete' AND direction = 'check') ORDER BY id DESC LIMIT 200
                """, arguments: arguments) {
                    SyncActivity(id: sqlite3_column_int64($0, 0), kind: sqliteString($0, 1) ?? "",
                                 direction: sqliteString($0, 2) ?? "", title: sqliteString($0, 3),
                                 occurredAt: sqlite3_column_int64($0, 4), result: sqliteString($0, 5) ?? "")
                }
            let hasAssignments = try localRows(database: database, sql: """
                SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'codex_sync_project_assignments'
                """) { sqlite3_column_int($0, 0) == 1 }.first == true
            let assignments = hasAssignments ? try localRows(database: database, sql: """
                SELECT id, title, project_title, workspace_root, state, reason, checked_at, retry_after,
                    repairable, evidence, request_id FROM codex_sync_project_assignments
                WHERE codex_home = ?1 AND provider_instance_id = ?2 AND state IN ('waiting', 'review')
                ORDER BY state = 'review' DESC, checked_at DESC, id
                """, arguments: arguments) {
                    SyncProjectAssignment(id: sqliteString($0, 0) ?? "", title: sqliteString($0, 1) ?? "对话",
                        projectTitle: sqliteString($0, 2) ?? "项目", workspaceRoot: sqliteString($0, 3) ?? "",
                        state: sqliteString($0, 4) ?? "review", reason: sqliteString($0, 5) ?? "",
                        checkedAt: sqlite3_column_int64($0, 6),
                        retryAt: sqlite3_column_type($0, 7) == SQLITE_NULL ? nil : sqlite3_column_int64($0, 7),
                        repairable: sqlite3_column_int($0, 8) != 0, evidence: sqliteString($0, 9) ?? "",
                        requestId: sqliteString($0, 10))
                } : []
            let hasImages = try localRows(database: database, sql: """
                SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'codex_sync_inbound_attachments'
                """) { sqlite3_column_int($0, 0) == 1 }.first == true
            let records = hasImages ? try localRows(database: database, sql: """
                SELECT payload_json FROM codex_sync_inbound_attachments
                WHERE codex_home = ?1 AND provider_instance_id = ?2 AND state IN ('review', 'queued')
                ORDER BY thread_id, json_extract(payload_json, '$.at'), json_extract(payload_json, '$.index'), id
                """, arguments: arguments) { sqliteString($0, 0) ?? "" } : []
            // One malformed row from the engine must not hide every other record in the sheet.
            let images = records.compactMap { try? JSONDecoder().decode(SyncInboundImageTask.self, from: Data($0.utf8)) }
            return SyncOperationDetails(home: config.codexHome, revision: config.configurationRevision, reviews: reviews,
                                        activity: activity, assignments: assignments, assignmentAudit: health?.assignmentAudit,
                                        transcriptQueue: health?.transcriptQueue ?? [], inboundImages: images)
        }
    }

    func requestAssignment(_ item: SyncProjectAssignment, action: SyncReviewAction, home: String, revision: String?) throws -> String {
        guard action.isProjectAssignment, action != .repairProject || item.repairable,
              item.evidence.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil else {
            throw SyncError("请先重新检查这条归属记录。")
        }
        return try enqueueReview(item.id, action: action, evidence: item.evidence, home: home, revision: revision)
    }

    func retryTranscript(_ item: SyncTranscriptQueueItem, home: String, revision: String?) throws -> String {
        guard menuHealth()?.transcriptQueue?.contains(where: { $0.id == item.id }) == true else {
            throw SyncError("这条对话的同步状态已变化，请重新查看。")
        }
        return try enqueueReview(item.id, action: .retryTranscript, evidence: nil, home: home, revision: revision)
    }

    func requestHistoryRestore(_ item: SyncReview, home: String, revision: String?) throws -> String {
        guard item.historyDestination != nil else { throw SyncError("这条会话无法回补。") }
        let current = try operations()
        guard current.home == home, current.revision == revision,
              current.reviews.contains(where: { $0.id == item.id && $0.kind == item.kind && $0.occurredAt == item.occurredAt })
        else { throw SyncError("这条会话的状态已变化，请刷新后再试。") }
        return try enqueueReview(item.id, action: .restoreHistory, evidence: String(item.occurredAt), home: home, revision: revision)
    }

    /// Codex programs outside this sync service that hold the writer lock of a paired conversation.
    func codexLockHolders(_ item: SyncReview) throws -> [CodexLockHolder] {
        guard item.isThreadLocked, let native = item.nativeId,
              native.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#, options: .regularExpression) != nil
        else { return [] }
        let config = try settings()
        let lock = URL(fileURLWithPath: config.codexHome).appendingPathComponent("thread-writer-locks/\(native).lock")
        guard fs.fileExists(atPath: lock.path) else { return [] }
        let opened = try command("/usr/sbin/lsof", ["-w", "-t", lock.path], timeout: 4)
        guard opened.status == 0 || opened.status == 1 else { throw SyncError("暂时无法确认是谁占用了这条 Codex 会话。") }
        let holders = Set(opened.output.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) })
        guard !holders.isEmpty else { return [] }
        let table = try command("/bin/ps", ["-axo", "pid=,ppid=,command="], timeout: 4)
        var parent: [Int32: Int32] = [:]
        var commandLine: [Int32: String] = [:]
        for line in table.output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = Int32(fields[0]), let ppid = Int32(fields[1]) else { continue }
            parent[pid] = ppid
            commandLine[pid] = String(fields[2])
        }
        // T3 and the sync reader run under this service's launchd job; they are the intended writers.
        // Without the job PID they cannot be told apart from other Codex programs, so nothing is ended.
        guard let job = jobPID() else { throw SyncError("同步后台没有运行，暂时不能强制解除。") }
        func ownedBySync(_ pid: Int32) -> Bool {
            var current = pid
            for _ in 0..<64 {
                if current == job { return true }
                guard let next = parent[current], next > 1, next != current else { return false }
                current = next
            }
            return false
        }
        return holders.filter { $0 > 1 && $0 != getpid() && !ownedBySync($0) }.sorted().map { pid in
            let line = commandLine[pid] ?? ""
            let name: String
            if line.contains("/ChatGPT.app/") || line.contains("/Codex.app/") { name = "Codex 桌面版" }
            else if line.range(of: #"(^|/)codex( |$)"#, options: .regularExpression) != nil { name = "Codex 命令行" }
            else if line.contains("Code Helper") || line.contains("Cursor") || line.contains("Windsurf") { name = "编辑器里的 Codex 插件" }
            else { name = URL(fileURLWithPath: String(line.split(separator: " ").first ?? "")).lastPathComponent }
            return CodexLockHolder(pid: pid, name: name.isEmpty ? "Codex" : name)
        }
    }

    /// Ends the Codex programs holding the conversation, then asks the engine to continue in the original conversation.
    func forceContinue(_ item: SyncReview, home: String, revision: String?) throws -> String {
        guard item.isThreadLocked else { throw SyncError("这条记录不能强制解除。") }
        let current = try operations()
        guard current.home == home, current.revision == revision,
              current.reviews.contains(where: { $0.id == item.id && $0.kind == item.kind && $0.occurredAt == item.occurredAt })
        else { throw SyncError("这条对话的状态已变化，请刷新后再试。") }
        let holders = try codexLockHolders(item)
        if !holders.isEmpty {
            holders.forEach { _ = Darwin.kill($0.pid, SIGTERM) }
            let deadline = Date().addingTimeInterval(4)
            var remaining = holders
            while !remaining.isEmpty && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.2)
                remaining = remaining.filter { Darwin.kill($0.pid, 0) == 0 }
            }
            remaining.forEach { _ = Darwin.kill($0.pid, SIGKILL) }
            Thread.sleep(forTimeInterval: 0.3)
            if let still = try codexLockHolders(item).first {
                throw SyncError("\(still.name) 仍占用这条会话。请在 \(still.name) 里关闭这条对话后再试。")
            }
        }
        return try enqueueReview(item.id, action: .forceContinue, evidence: String(item.occurredAt), home: home, revision: revision)
    }

    func inboundImagePreview(_ item: SyncInboundImageTask) throws -> Data? {
        guard item.id.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil, let digest = item.digest else { return nil }
        let file = inboundImages.appendingPathComponent(item.id + ".image")
        let data = try readImageFile(file, limit: 10 * 1024 * 1024 + 256)
        guard let end = data.firstIndex(of: 10), end < 240 else { throw SyncError("原图校验记录已变化，请重新核对。") }
        struct ImageHeader: Decodable {
            let version: Int
            let proof: String
            let digest: String
        }
        let header = try JSONDecoder().decode(ImageHeader.self, from: data.prefix(upTo: end))
        let bytes = Data(data.suffix(from: end + 1))
        guard header.version == 1, header.proof == item.proof, header.digest == digest, controlsDigest(bytes) == digest else {
            throw SyncError("原图校验未通过，请重新核对。")
        }
        return bytes
    }

    func requestInboundImage(_ item: SyncInboundImageTask, home: String, revision: String?, source: URL? = nil,
                             target: String? = nil, restore: Bool = false, recheck: Bool = false) throws -> String {
        guard recheck || item.evidence.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil else {
            throw SyncError("请先重新核对截图对应的消息。")
        }
        guard !restore || target == nil, !restore || item.restoreAllowed,
              target == nil || item.candidates.contains(where: { $0.id == target }),
              recheck || source != nil || restore || target != nil else {
            throw SyncError("请选择要处理的原图或消息。")
        }
        let bytes = try source.map { try readImageFile($0, limit: 10 * 1024 * 1024) }
        return try enqueueReview(item.id, action: recheck ? .recheckInboundImage : .repairInboundImage,
                                 evidence: item.evidence, home: home, revision: revision,
                                 imageTarget: target, restoreImageMessage: restore ? true : nil, imageBytes: bytes)
    }

    private func readImageFile(_ url: URL, limit: Int) throws -> Data {
        // Check the descriptor that is actually read, so a swapped-in symlink or FIFO is never followed.
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw SyncError(errno == ELOOP ? "请选择大小在允许范围内的图片文件。" : "无法读取这张图片文件。")
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= Int64(limit) else {
            throw SyncError("请选择大小在允许范围内的图片文件。")
        }
        let length = Int(info.st_size)
        guard let data = try file.read(upToCount: limit + 1), data.count == length else {
            throw SyncError("读取时原图发生变化，请重新选择。")
        }
        return data
    }

    private func enqueueReview(_ itemId: String, action: SyncReviewAction, evidence: String?, home: String, revision: String?,
                               imageTarget: String? = nil, restoreImageMessage: Bool? = nil, imageBytes: Data? = nil) throws -> String {
        try withServiceLock {
            let config = try settings()
            guard config.codexHome == home, config.configurationRevision == revision,
                  itemId.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil,
                  !fs.fileExists(atPath: directoryChange.path),
                  let current = menuHealth(), current.observerExpired != true, current.codexHome == home,
                  current.actualHome == home, current.configurationRevision == revision, current.lastCheckAt != nil else {
                throw SyncError("请先恢复并核对当前目录，再处理这条记录。")
            }
            let id = UUID().uuidString.lowercased()
            var request = SyncReviewRequest(id: id, itemId: itemId, action: action, codexHome: home,
                                            providerInstanceId: config.providerInstanceId, configurationRevision: revision,
                                            evidence: evidence)
            request.imageTarget = imageTarget
            request.restoreImageMessage = restoreImageMessage
            request.imageDigest = imageBytes.map(controlsDigest)
            let image = inboundImages.appendingPathComponent(id + ".incoming")
            do {
                if let imageBytes { try put(imageBytes, at: image) }
                try put(encode(request), at: support.appendingPathComponent("review-requests/\(id).json"))
            } catch {
                if imageBytes != nil { try? put(nil, at: image) }
                throw error
            }
            return id
        }
    }

    func exportSettings(to file: URL, opensAtLogin: Bool? = nil) throws {
        let config = try settings()
        let settings = SyncPortableSettings(controls: try readControls(configuration: config), preferences: try preferences(),
                                           opensAtLogin: opensAtLogin)
        try encode(settings).write(to: file, options: [.atomic])
    }

    private func projectWork(config: SyncConfiguration, controls: SyncControls) throws -> [Int] {
        guard controls.projectAdd else { return [] }
        let retained = String(decoding: try encode(controls.retainedProjects ?? []), as: UTF8.self)
        return try localRows(in: stateDB, sql: """
            SELECT DISTINCT event.sequence FROM orchestration_events AS event
            JOIN projection_projects AS project ON project.project_id = event.stream_id
            LEFT JOIN codex_sync_project_bindings AS binding ON binding.t3_project_id = project.project_id AND binding.codex_home = ?1
            WHERE event.aggregate_kind = 'project' AND event.actor_kind = 'client'
                AND (event.sequence > ?3 OR event.sequence IN (SELECT value FROM json_each(?2)))
                AND event.event_type = 'project.created' AND project.deleted_at IS NULL AND binding.codex_project_id IS NULL
                AND event.command_id NOT LIKE 'codex-sync:project:%' AND event.command_id NOT LIKE 'scratch-project:%'
            ORDER BY event.sequence
            """, arguments: [config.codexHome, retained, String(controls.projectAddAfter)]) {
                Int(sqlite3_column_int64($0, 0))
            }
    }

    func verifyEngine(at directory: URL? = nil) throws {
        let target = directory ?? support
        let engine = try engineManifest(at: target)
        for (path, expectedHash) in engine.files {
            let actual = try fileDigest(target.appendingPathComponent(path))
            guard actual == expectedHash else { throw SyncError("同步组件校验失败。\((path as NSString).lastPathComponent)") }
        }
        let helper = target.appendingPathComponent(engine.helperFilename)
        guard let expected = engine.helperDigest, fs.isExecutableFile(atPath: helper.path),
              try fileDigest(helper) == expected else {
            throw SyncError("同步组件校验失败。")
        }
    }

    func restart() throws {
        try withServiceLock { try restartService() }
    }

    func resumeInstalledBackground() throws {
        guard fs.fileExists(atPath: launchAgent.path) else { return }
        try withServiceLock {
            guard fs.fileExists(atPath: launchAgent.path), try loadedJobInfo() == nil else { return }
            try restartService()
        }
    }

    private func restartService() throws {
        let config = try settings()
        guard !fs.fileExists(atPath: directoryChange.path) else { throw SyncError("请先恢复上次目录配置。") }
        let application = try resolveT3(config.t3Application ?? "")
        try verifyT3Bundle(application, expected: engineManifest(at: support))
        try verifyEngine()
        let previous = jobPID()
        if let previous {
            try requireIdleT3()
            guard jobPID() == previous else { throw SyncError("服务状态刚刚发生变化。请刷新状态。") }
        }
        let loaded = try loadedJobInfo() != nil
        if !loaded, localServerResponds() { throw SyncError("本机 \(port) 端口已经有一个服务在运行。") }
        let originalAgent = try optionalData(at: launchAgent)
        let rewrote = try ensureLaunchAgent(for: application, engine: engineManifest(at: support))
        do {
            if loaded { try unloadJob() }
            try bootstrapJob()
            try waitForServer(after: previous)
        } catch let failure {
            // An unchanged definition has nothing to roll back; a rewritten one goes back to the previous state.
            guard rewrote else { throw failure }
            do {
                if try loadedJobInfo() != nil { try unloadJob() }
                try put(originalAgent, at: launchAgent)
                if loaded, originalAgent != nil {
                    try bootstrapJob()
                    try waitForServer(after: nil)
                }
            } catch {
                throw SyncError("后台服务没有启动，恢复原来的后台也没有完成。可以打开日志查看。\n\(failure.localizedDescription)")
            }
            throw failure
        }
    }

    func repair() throws {
        try withServiceLock { try repairEngine() }
    }

    private func repairEngine() throws {
        let config = try settings()
        guard !fs.fileExists(atPath: directoryChange.path) else { throw SyncError("请先恢复上次目录配置。") }
        let application = try resolveT3(config.t3Application ?? "")
        try requireCompatibleT3(application)
        // Updating the sync component takes priority over chats that are still running in T3:
        // they are interrupted when the background restarts, and T3 marks them as interrupted.
        let stage = support.appendingPathComponent(".repair-\(UUID().uuidString)")
        let prepared = stage.appendingPathComponent("prepared")
        try fs.createDirectory(at: prepared, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer {
            if !fs.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) {
                try? fs.removeItem(at: stage)
            }
        }
        try prepareEngine(at: prepared, application: application)
        try swapRuntime(from: prepared, stage: stage, application: application)
    }

    private func stableBindingUpdate(launchAgent: Data?, wasLoaded: Bool) throws
        -> (configuration: Data, controls: Data, recovery: DirectoryRecovery)? {
        let config = try savedConfiguration()
        guard let current = try optionalData(at: configuration), let savedIdentity = config.directoryIdentity,
              let directory = DirectoryIdentity(canonicalPath: config.codexHome),
              savedIdentity == directory.legacy || savedIdentity == directory.value,
              let controls = try? readControls(configuration: config) else { return nil }
        var updated = try object(current)
        updated["directoryIdentity"] = directory.value
        var policy = try object(try optionalData(at: controlsFile(for: config.profileId)))
        let trustUpdate: Bool
        if let trust = controls.newProjectTrust, controls.projectRoot == trust.root,
           let root = DirectoryIdentity(canonicalPath: trust.root), trust.rootIdentity == root.legacy,
           root.value != root.legacy, var saved = policy["newProjectTrust"] as? [String: Any] {
            saved["rootIdentity"] = root.value
            policy["newProjectTrust"] = saved
            trustUpdate = true
        } else {
            trustUpdate = false
        }
        guard savedIdentity != directory.value || trustUpdate else { return nil }
        let recovery = DirectoryRecovery(configuration: current, controls: try optionalData(at: controlsFile(for: config.profileId)),
            controlAuthority: try optionalData(at: controlAuthorityFile(for: config.profileId)), profileId: config.profileId,
            launchAgent: launchAgent, wasLoaded: wasLoaded, t3Settings: nil, proposedT3Settings: nil)
        return (try json(updated), try json(policy), recovery)
    }

    private func swapRuntime(from prepared: URL, stage: URL, application: URL) throws {
        let backup = stage.appendingPathComponent("previous")
        try fs.createDirectory(at: backup, withIntermediateDirectories: false)
        let originalAgent = try optionalData(at: launchAgent)
        if let originalAgent, !ownsLaunchAgent(originalAgent) { throw SyncError("此 Mac 的后台服务启动配置已改动。") }
        let wasLoaded = try loadedJobInfo() != nil
        if wasLoaded {
            try unloadJob()
        } else if localServerResponds() {
            throw SyncError("本机 3773 端口已经有一个服务在运行。")
        }

        var movedToBackup: [String] = []
        var installed: [String] = []
        var bindingRecovery: DirectoryRecovery?
        do {
            let engine = try engineManifest(at: prepared)
            if engine.verifiedControls == true { try migrateVerifiedControls() }
            try ensureLaunchAgent(for: application, engine: engine)
            for name in runtimeFiles(for: engine) {
                let target = support.appendingPathComponent(name)
                if fs.fileExists(atPath: target.path) {
                    try fs.moveItem(at: target, to: backup.appendingPathComponent(name))
                    movedToBackup.append(name)
                }
                try fs.moveItem(at: prepared.appendingPathComponent(name), to: target)
                installed.append(name)
            }
            if let binding = try stableBindingUpdate(launchAgent: originalAgent, wasLoaded: wasLoaded) {
                try put(encode(binding.recovery), at: directoryChange)
                bindingRecovery = binding.recovery
                try put(binding.configuration, at: configuration)
                try writeControls(binding.controls, configuration: savedConfiguration())
                try put(nil, at: directoryChange)
            }
            try bootstrapJob()
            try waitForServer(after: nil)
        } catch let failure {
            do {
                if try loadedJobInfo() != nil { try unloadJob() }
                for name in installed.reversed() { try fs.removeItem(at: support.appendingPathComponent(name)) }
                for name in movedToBackup.reversed() {
                    try fs.moveItem(at: backup.appendingPathComponent(name), to: support.appendingPathComponent(name))
                }
                if let recovery = bindingRecovery {
                    try put(recovery.configuration, at: configuration)
                    try put(recovery.controlAuthority, at: controlAuthorityFile(for: recovery.profileId))
                    try put(recovery.controls, at: controlsFile(for: recovery.profileId))
                    try put(nil, at: directoryChange)
                }
                try put(originalAgent, at: launchAgent)
                if wasLoaded {
                    try bootstrapJob()
                    try waitForServer(after: nil)
                }
            } catch {
                try? Data().write(to: stage.appendingPathComponent("keep-for-recovery"))
                throw SyncError("同步组件恢复失败。备份在 \(backup.path)。\n\(error.localizedDescription)")
            }
            throw failure
        }
    }

    private func requireCompatibleT3(_ application: URL) throws {
        let expected = try manifest().t3Build
        guard Bundle(url: application)?.infoDictionary?["CFBundleVersion"] as? String == expected else {
            throw SyncError("当前同步组件适配 T3 Code \(expected)。")
        }
    }

    private func prepareEngine(at directory: URL, application: URL) throws {
        guard let electron = Bundle(url: application)?.executablePath else { throw SyncError("找不到 T3 可执行程序。") }
        let result = try command(electron, [payload.appendingPathComponent("prepare-engine.mjs").path, directory.path, application.path],
                                 timeout: 90, environment: ["ELECTRON_RUN_AS_NODE": "1"])
        guard result.status == 0 else {
            throw SyncError("同步组件准备失败。请检查 T3 版本。\n\(result.lastLine)")
        }
        try verifyEngine(at: directory)
    }

    private func archiveForT3Build(_ application: URL, expected: EngineManifest) throws -> URL {
        let found = Bundle(url: application)?.infoDictionary?["CFBundleVersion"] as? String
        guard found == expected.t3Build else {
            throw SyncError("同步组件适配 T3 \(expected.t3Build)，当前版本为 \(found ?? "未知")。")
        }
        return application.appendingPathComponent("Contents/Resources/app.asar")
    }

    private func verifyT3Bundle(_ application: URL, expected: EngineManifest) throws {
        let archive = try Data(contentsOf: archiveForT3Build(application, expected: expected), options: .mappedIfSafe)
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard digest == expected.archiveSHA256 else { throw SyncError("所选 T3 构建与同步组件不匹配。") }
    }

    static func validateWorkerRequest(_ arguments: [String]) throws -> WorkerValidation {
        guard arguments.count > 6, let port = UInt16(arguments[3]), port > 0 else {
            throw SyncError("后台启动参数不完整。")
        }
        let service = SyncService(home: URL(fileURLWithPath: arguments[1], isDirectory: true),
                                  payload: URL(fileURLWithPath: arguments[4], isDirectory: true),
                                  serviceLabel: arguments[2], port: port)
        let config = try service.settings()
        let application = try service.resolveT3(config.t3Application ?? "")
        let engine = try service.engineManifest(at: service.support)
        let tail = Array(arguments.dropFirst(6))
        let offline = engine.supervisedSync == true && tail == service.offlineWorkerArguments
        guard offline || tail == service.legacyWorkerArguments,
              let electron = Bundle(url: application)?.executablePath,
              let path = LocalCodexDirectory.canonical(electron),
              path == LocalCodexDirectory.canonical(arguments[5]) else {
            throw SyncError("后台启动参数与已校验的 T3 配置不一致。")
        }
        let archive: String?
        if offline {
            _ = try service.archiveForT3Build(application, expected: engine)
            archive = nil
        } else if engine.shareT3Client == true {
            // The preload hashes the same open descriptor it will use to serve assets.
            archive = try service.archiveForT3Build(application, expected: engine).path
        } else {
            try service.verifyT3Bundle(application, expected: engine)
            archive = nil
        }
        try service.verifyEngine()
        // Both new workers acquire T3's exclusive native ownership lock.
        if engine.supervisedSync != true { try service.requireAvailableT3() }
        return WorkerValidation(loginSession: syncLoginSession(), clientArchivePath: archive,
                                clientArchiveSHA256: archive == nil ? nil : engine.archiveSHA256)
    }

    func stopBackground() throws {
        try withServiceLock { try stopLoadedBackground() }
    }

    private func stopLoadedBackground() throws {
        if let data = try optionalData(at: launchAgent), !ownsLaunchAgent(data) {
            throw SyncError("后台启动配置已改动，需要先核对。")
        }
        guard let info = try loadedJobInfo() else { return }
        if pid(in: info) != nil { try requireIdleT3() }
        try unloadJob()
    }

    func removeBackground() throws {
        try withServiceLock {
            try stopLoadedBackground()
            try put(nil, at: launchAgent)
            try put(nil, at: startupFailureFile)
            try put(nil, at: healthFile)
        }
    }

    private func resolveT3(_ input: String) throws -> URL {
        let path = LocalCodexDirectory.expand(input, at: home)
        let names = ["T3 Code (Beta).app", "T3 Code.app"]
        let defaults = [home.appendingPathComponent("Applications"), Self.installedT3.deletingLastPathComponent()]
            .flatMap { directory in names.map { directory.appendingPathComponent($0) } }
        let candidates = path.isEmpty
            ? defaults + [NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.t3tools.t3code")].compactMap { $0 }
            : [URL(fileURLWithPath: path, isDirectory: true)]
        for candidate in candidates {
            guard let path = LocalCodexDirectory.canonical(candidate.path),
                  let bundle = Bundle(path: path), bundle.bundleIdentifier == "com.t3tools.t3code",
                  let binary = bundle.executablePath, fs.isExecutableFile(atPath: binary) else { continue }
            return bundle.bundleURL
        }
        throw SyncError("找不到 T3 Code。请在「应用位置」选择这台 Mac 上安装的 T3 Code。")
    }

    private func resolveCodex(_ input: String, saved: SyncConfiguration?) throws -> (location: String, binary: String, desktop: String?) {
        let path = LocalCodexDirectory.expand(input, at: home)
        let suffixes = ["Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                        "Contents/Resources/bin/codex", "Contents/Resources/codex", "Contents/MacOS/codex"]
        let apps = ["ChatGPT.app", "Codex.app"].flatMap { name in
            [home.appendingPathComponent("Applications").appendingPathComponent(name).path, "/Applications/" + name]
        }
        let candidates = path.isEmpty
            ? [saved?.codexLocation, saved?.codexDesktopApplication,
               NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")?.path].compactMap { $0 }
                + apps + [saved?.codexBinary, home.appendingPathComponent(".local/bin/codex").path,
                          "/opt/homebrew/bin/codex", "/usr/local/bin/codex"].compactMap { $0 }
            : [path]
        for candidate in candidates {
            guard let resolved = LocalCodexDirectory.canonical(candidate) else { continue }
            let url = URL(fileURLWithPath: resolved)
            if url.pathExtension == "app", Bundle(url: url)?.bundleIdentifier?.hasPrefix("com.openai.") == true {
                if let binary = suffixes.map({ url.appendingPathComponent($0).path }).first(where: fs.isExecutableFile(atPath:)) {
                    return (resolved, binary, resolved)
                }
            } else if url.lastPathComponent == "codex", !LocalCodexDirectory.isFolder(resolved), fs.isExecutableFile(atPath: resolved) {
                return (resolved, resolved, nil)
            }
        }
        throw SyncError("找不到 Codex。请在「应用位置」选择安装的 Codex 应用或 codex 可执行文件。")
    }

    private func object(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SyncError("本机配置格式无法读取。")
        }
        return object
    }

    private func optionalData(at file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func put(_ data: Data?, at url: URL) throws {
        if let data {
            try fs.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: [.atomic])
            try fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } else if fs.fileExists(atPath: url.path) {
            try fs.removeItem(at: url)
        }
    }

    /// Writes a file that belongs to T3: keeps its permissions and writes through a symlink instead of replacing it.
    private func putT3File(_ data: Data?, at url: URL) throws {
        guard let data else { return try put(nil, at: url) }
        var link = stat()
        var target = url
        if lstat(url.path, &link) == 0, (link.st_mode & S_IFMT) == S_IFLNK {
            guard let resolved = LocalCodexDirectory.canonical(url.path) else {
                throw SyncError("T3 的连接设置文件指向的位置不可用。")
            }
            target = URL(fileURLWithPath: resolved)
        }
        var info = stat()
        // `target` is already resolved, so lstat describes the real file.
        let exists = lstat(target.path, &info) == 0
        if exists, (info.st_mode & S_IFMT) != S_IFREG { throw SyncError("T3 的连接设置文件格式无法读取。") }
        if !exists { try fs.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true) }
        try data.write(to: target, options: [.atomic])
        try fs.setAttributes([.posixPermissions: exists ? Int(info.st_mode & 0o7777) : 0o600], ofItemAtPath: target.path)
    }

    private func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func json(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    private var defaultCodexHome: String {
        let path = home.appendingPathComponent(".codex").path
        return LocalCodexDirectory.canonical(path) ?? path
    }

    private func profileFile(home path: String) -> URL {
        connections.appendingPathComponent(LocalCodexDirectory.key(path)).appendingPathComponent("configuration.json")
    }

    private func readProfile(home path: String) throws -> Data? {
        guard let data = try optionalData(at: profileFile(home: path)) else { return nil }
        let config = try JSONDecoder().decode(SyncConfiguration.self, from: data)
        guard config.codexHome == path, config.profileId == nil || config.profileId == LocalCodexDirectory.key(path) else {
            throw SyncError("这个目录原来的配对配置无法核对。")
        }
        return data
    }

    private func detectedHome(in instance: [String: Any]?) -> String? {
        guard let instance else { return defaultCodexHome }
        guard instance["driver"] as? String == "codex", instance["enabled"] as? Bool != false else { return nil }
        let config = instance["config"] as? [String: Any] ?? [:]
        guard config["enabled"] as? Bool != false else { return nil }
        let path = LocalCodexDirectory.expand(config["homePath"] as? String ?? "", at: home)
        if path.isEmpty { return config["setupMode"] as? String == "managed" ? defaultCodexHome : nil }
        return LocalCodexDirectory.canonical(path) ?? path
    }

    private func directoryContext(saved: SyncConfiguration?, detected: String?) -> DirectoryContext {
        let records = (try? fs.contentsOfDirectory(at: connections, includingPropertiesForKeys: nil)) ?? []
        var homes = Set(records.compactMap { folder -> String? in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("configuration.json")),
                  let config = try? JSONDecoder().decode(SyncConfiguration.self, from: data),
                  LocalCodexDirectory.key(config.codexHome) == folder.lastPathComponent else { return nil }
            return config.codexHome
        })
        if let path = saved?.codexHome { homes.insert(path) }
        let diskSettings = try? object(try optionalData(at: providerSettings))
        let provider = (diskSettings?["providerInstances"] as? [String: Any])?[saved?.providerInstanceId ?? "codex"] as? [String: Any]
        let interrupted = fs.fileExists(atPath: directoryChange.path)
        let conflict: DirectoryRecoveryConflict? = interrupted ? recoveryConflict() : nil
        return DirectoryContext(
            draft: DirectoryDraft(mode: saved?.directoryMode ?? .automatic, manualPath: saved?.codexHome ?? "",
                                  t3Location: saved?.t3Application ?? "", codexLocation: saved?.codexLocation ?? ""),
            detectedHome: detected ?? (diskSettings == nil ? nil : detectedHome(in: provider)),
            boundHome: saved?.codexHome, knownHomes: homes.sorted(),
            interrupted: interrupted, recoveryConflict: conflict
        )
    }

    func testDirectory(_ draft: DirectoryDraft) throws -> DirectoryTest {
        try directoryPlan(draft).test
    }

    private func directoryPlan(_ draft: DirectoryDraft) throws -> (test: DirectoryTest, current: Data?, profile: Data?, settings: Data?, proposedSettings: Data?, desktop: String?) {
        let current = try optionalData(at: configuration)
        let active = current.flatMap { try? JSONDecoder().decode(SyncConfiguration.self, from: $0) }
        let application = try resolveT3(draft.t3Location.isEmpty ? active?.t3Application ?? "" : draft.t3Location)
        try requireCompatibleT3(application)
        let codex = try resolveCodex(draft.codexLocation, saved: active)
        let settings = try optionalData(at: providerSettings)
        var document = try object(settings)
        if let instances = document["providerInstances"], !(instances is [String: Any]) {
            throw SyncError("T3 的普通 Codex 连接配置无法读取。")
        }
        var instances = document["providerInstances"] as? [String: Any] ?? [:]
        let providerId = active?.providerInstanceId ?? "codex"
        var instance = instances[providerId] as? [String: Any]
        var config = instance?["config"] as? [String: Any] ?? [:]
        let detected = detectedHome(in: instance)
        if let instance, (instance["driver"] as? String != "codex" || instance["enabled"] as? Bool == false || config["enabled"] as? Bool == false) {
            throw SyncError("请先在 T3 设置 → 智能体提供方中启用原来的普通 Codex 连接。")
        }
        let requested = draft.mode == .manual ? LocalCodexDirectory.expand(draft.manualPath, at: home) : detected
        guard let requested, !requested.isEmpty else { throw SyncError("请手动指定 Codex 会话目录。") }
        let target = try LocalCodexDirectory(path: requested)
        let same = active?.codexHome == target.path
        let stored = same ? current : try readProfile(home: target.path)
        let saved = try stored.map { try JSONDecoder().decode(SyncConfiguration.self, from: $0) }
        if let identity = saved?.directoryIdentity, identity != target.identity && identity != target.legacyIdentity {
            throw SyncError("这个路径现在指向另一份目录。请恢复原目录，或用另一个路径配置这份目录。")
        }
        let change: DirectoryTest.Change = same ? .same : (saved != nil ? .restore : (active == nil ? .first : .new))
        let detectChanged = detected != target.path
        if detectChanged, !(config["shadowHomePath"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw SyncError("这条普通 Codex 连接配置了独立账号目录。请在 T3 的连接设置更新 CODEX_HOME path，再回来测试。")
        }
        let writeSettings = instance == nil || detectChanged
        if writeSettings {
            if instance == nil {
                instance = ["driver": "codex", "enabled": true]
                config["setupMode"] = "existing"
                config["binaryPath"] = codex.binary
            }
            config["homePath"] = target.path
            instance?["config"] = config
            instances[providerId] = instance
            document["providerInstances"] = instances
        }
        return (DirectoryTest(draft: draft, directory: target.path, identity: target.identity, sessions: target.sessions,
                              detectedHome: detected, boundHome: active?.codexHome, t3Application: application.path,
                              codexLocation: codex.location, codexBinary: codex.binary, change: change, updatesT3: writeSettings),
                current, stored, settings, writeSettings ? try json(document) : nil, codex.desktop)
    }

    func applyDirectory(_ tested: DirectoryTest) throws -> SyncStatus {
        try withServiceLock {
            guard !fs.fileExists(atPath: directoryChange.path) else { throw SyncError("请先恢复上次目录配置。") }
            let plan = try directoryPlan(tested.draft)
            let test = plan.test
            guard test.directory == tested.directory, test.identity == tested.identity, test.change == tested.change,
                  test.detectedHome == tested.detectedHome, test.boundHome == tested.boundHome,
                  test.t3Application == tested.t3Application, test.codexBinary == tested.codexBinary,
                  test.updatesT3 == tested.updatesT3 else { throw SyncError("目录或连接刚刚发生变化。请重新测试。") }
            let application = URL(fileURLWithPath: test.t3Application, isDirectory: true)
            let engine = try manifest()
            try verifyT3Bundle(application, expected: engine)
            let loaded = try loadedJobInfo() != nil
            if jobPID() != nil { try requireIdleT3() }
            if !loaded { try requireAvailableT3() }
            if (try? verifyEngine()) == nil {
                guard !loaded else { throw SyncError("请先重装同步组件，再应用会话目录。") }
                try installInitialEngine(application)
            }

            var value = try object(plan.profile)
            let priorControl: SyncControls? = try plan.profile.map {
                try readControls(configuration: JSONDecoder().decode(SyncConfiguration.self, from: $0))
            }
            let priorActive = plan.current.flatMap { try? JSONDecoder().decode(SyncConfiguration.self, from: $0) }
            let isNewProfile = plan.profile == nil
            let revision = UUID().uuidString
            if isNewProfile {
                value["providerInstanceId"] = priorActive?.providerInstanceId ?? "codex"
                value["enabledAt"] = Date().timeIntervalSince1970 * 1000
                value["profileId"] = LocalCodexDirectory.key(test.directory)
                value["adoptExistingThreads"] = test.change == .first && test.detectedHome == test.directory
                if let root = try priorActive.flatMap({ try readControls(configuration: $0).projectRoot }) {
                    value["t3NewProjectsRoot"] = root
                }
            }
            value["codexHome"] = test.directory
            value["codexBinary"] = test.codexBinary
            value["configurationRevision"] = revision
            value["directoryIdentity"] = test.identity
            value["directoryMode"] = tested.draft.mode.rawValue
            value["t3Application"] = test.t3Application
            value["codexLocation"] = test.codexLocation
            if test.directory == defaultCodexHome, let desktop = plan.desktop,
               isNewProfile || value["codexDesktopApplication"] != nil {
                value["codexDesktopApplication"] = desktop
            }
            let target = controlsFile(for: value["profileId"] as? String)
            let recovery = DirectoryRecovery(configuration: plan.current, controls: try optionalData(at: target),
                controlAuthority: try optionalData(at: controlAuthorityFile(for: value["profileId"] as? String)),
                profileId: value["profileId"] as? String, launchAgent: try optionalData(at: launchAgent), wasLoaded: loaded,
                t3Settings: plan.settings, proposedT3Settings: plan.proposedSettings)
            if let agent = recovery.launchAgent, !ownsLaunchAgent(agent) {
                throw SyncError("此 Mac 的后台服务启动配置已改动。")
            }
            try put(encode(recovery), at: directoryChange)
            if jobPID() != nil {
                do { try requireIdleT3() }
                catch {
                    try put(nil, at: directoryChange)
                    throw error
                }
            }
            do {
                // Once the change record exists the old worker stops issuing new sync receipts.
                let needsSequence = test.change == .restore || isNewProfile
                let sequence = needsSequence && fs.fileExists(atPath: stateDB.path)
                    ? try count("SELECT coalesce(max(sequence), 0) FROM orchestration_events") : 0
                let retained: [Int]
                if let previous = priorActive, previous.codexHome != test.directory, fs.fileExists(atPath: stateDB.path) {
                    retained = try projectWork(config: previous, controls: readControls(configuration: previous))
                } else {
                    retained = []
                }
                if loaded { try unloadJob() }
                try requireAvailableT3()
                guard try optionalData(at: providerSettings) == plan.settings else {
                    throw SyncError("T3 的连接设置刚发生变化。请重新测试。")
                }
                if isNewProfile, value["codexDesktopApplication"] != nil {
                    value["projectSyncFromSequence"] = sequence
                }
                let draftConfig = try JSONDecoder().decode(SyncConfiguration.self, from: json(value))
                var controls = priorControl ?? SyncControls(configuration: draftConfig)
                if test.change == .restore {
                    controls.projectAddAfter = sequence
                    controls.retainedProjects = value.removeValue(forKey: "retainedProjectEvents") as? [Int]
                }
                if isNewProfile && draftConfig.codexDesktopApplication == nil {
                    controls.projectAdd = true
                    controls.projectAddAfter = sequence
                }
                if let previous = priorActive, let data = plan.current, previous.codexHome != test.directory {
                    var old = try object(data)
                    old["retainedProjectEvents"] = retained
                    if old["directoryIdentity"] == nil, let directory = try? LocalCodexDirectory(path: previous.codexHome) {
                        old["directoryIdentity"] = directory.identity
                    }
                    try put(json(old), at: profileFile(home: previous.codexHome))
                }
                if let next = plan.proposedSettings { try putT3File(next, at: providerSettings) }
                try writeControls(encodeControls(controls, configuration: draftConfig), configuration: draftConfig)
                let config = try json(value)
                try put(config, at: configuration)
                try ensureLaunchAgent(for: application, engine: engineManifest(at: support))
                try bootstrapJob()
                try waitForDirectoryVerification(configuration: JSONDecoder().decode(SyncConfiguration.self, from: config))
                try put(nil, at: directoryChange)
            } catch let failure {
                do { try recoverDirectoryLocked(recovery) }
                catch { throw SyncError("目录切换没有完成。请在同步设置点击「恢复上次配置」。\n\(error.localizedDescription)") }
                throw failure
            }
            return try status()
        }
    }

    func recoverDirectory(choice: DirectoryRecoveryChoice = .automatic) throws {
        try withServiceLock {
            guard let data = try optionalData(at: directoryChange) else { return }
            let recovery = try JSONDecoder().decode(DirectoryRecovery.self, from: data)
            // The job can still be running here (for example after a crash mid-change); never stop a live chat.
            if pid(in: try loadedJobInfo()) != nil { try requireIdleT3() }
            try recoverDirectoryLocked(recovery, choice: choice)
        }
    }

    private func recoveryProviderID(_ recovery: DirectoryRecovery) -> String {
        recovery.configuration.flatMap { try? JSONDecoder().decode(SyncConfiguration.self, from: $0) }?.providerInstanceId ?? "codex"
    }

    private func recoveryConflict() -> DirectoryRecoveryConflict? {
        guard let data = try? Data(contentsOf: directoryChange),
              let recovery = try? JSONDecoder().decode(DirectoryRecovery.self, from: data),
              let proposed = recovery.proposedT3Settings,
              let current = try? optionalData(at: providerSettings),
              (try? providerSettingsForRecovery(recovery, current: current, choice: .automatic)) == nil,
              current != proposed, current != recovery.t3Settings else { return nil }
        let id = recoveryProviderID(recovery)
        func home(_ data: Data?) -> String? {
            let instances = (try? object(data))?["providerInstances"] as? [String: Any]
            let instance = instances?[id] as? [String: Any]
            return (instance?["config"] as? [String: Any])?["homePath"] as? String
        }
        return DirectoryRecoveryConflict(originalHome: home(recovery.t3Settings), currentHome: home(current))
    }

    func providerSettingsForRecovery(_ recovery: DirectoryRecovery, current: Data?,
                                     choice: DirectoryRecoveryChoice) throws -> Data? {
        guard let proposed = recovery.proposedT3Settings, choice != .keepCurrentHome else { return current }
        if current == recovery.t3Settings { return current }
        if current == proposed { return recovery.t3Settings }
        let id = recoveryProviderID(recovery)
        let before = try object(recovery.t3Settings)
        let after = try object(proposed)
        var live = try object(current)
        let old = (before["providerInstances"] as? [String: Any])?[id] as? [String: Any]
        let applied = (after["providerInstances"] as? [String: Any])?[id] as? [String: Any]
        var instances = live["providerInstances"] as? [String: Any] ?? [:]
        guard var instance = instances[id] as? [String: Any] else {
            if old == nil { return current }
            throw SyncError("T3 的普通 Codex 连接已变化，请保留当前设置或重新配置连接。")
        }
        if old == nil {
            guard let applied, try json(instance) == json(applied) else {
                throw SyncError("新建的 Codex 连接已被修改，请确认保留当前设置。")
            }
            instances.removeValue(forKey: id)
        } else {
            guard instance["driver"] as? String == "codex" else {
                throw SyncError("T3 的普通 Codex 连接类型已变化，请确认保留当前设置。")
            }
            let originalHome = (old?["config"] as? [String: Any])?["homePath"] as? String
            let appliedHome = (applied?["config"] as? [String: Any])?["homePath"] as? String
            var config = instance["config"] as? [String: Any] ?? [:]
            let currentHome = config["homePath"] as? String
            guard currentHome != originalHome else { return current }
            guard currentHome == appliedHome || choice == .restoreHome else {
                throw SyncError("T3 的会话目录已再次修改，请选择保留当前路径或恢复原路径。")
            }
            config["homePath"] = originalHome
            instance["config"] = config
            instances[id] = instance
        }
        live["providerInstances"] = instances
        return try json(live)
    }

    private func recoverDirectoryLocked(_ recovery: DirectoryRecovery, choice: DirectoryRecoveryChoice = .automatic) throws {
        try validateRecovery(recovery)
        _ = try providerSettingsForRecovery(recovery, current: optionalData(at: providerSettings), choice: choice)
        if try loadedJobInfo() != nil { try unloadJob() }
        try requireAvailableT3()
        let current = try optionalData(at: providerSettings)
        let merged = try providerSettingsForRecovery(recovery, current: current, choice: choice)
        try put(recovery.configuration, at: configuration)
        try put(recovery.controlAuthority, at: controlAuthorityFile(for: recovery.profileId))
        try put(recovery.controls, at: controlsFile(for: recovery.profileId))
        if merged != current { try putT3File(merged, at: providerSettings) }
        // A launch definition this app does not own is never written back; the current one stays and is not started.
        let ownsAgent = recovery.launchAgent.map(ownsLaunchAgent) ?? true
        if ownsAgent { try put(recovery.launchAgent, at: launchAgent) }
        try put(nil, at: directoryChange)
        if recovery.wasLoaded && ownsAgent {
            do {
                try bootstrapJob()
                try waitForServer(after: nil)
            } catch {
                try put(encode(recovery), at: directoryChange)
                throw error
            }
        }
    }

    /// The change record sits in a folder the worker can also write, so every file it would restore is checked first.
    private func validateRecovery(_ recovery: DirectoryRecovery) throws {
        let invalid = SyncError("上次目录配置记录无法验证。")
        if let id = recovery.profileId, id.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) == nil { throw invalid }
        if let data = recovery.configuration {
            guard let config = try? JSONDecoder().decode(SyncConfiguration.self, from: data),
                  config.codexHome.hasPrefix("/"), config.codexBinary.hasPrefix("/"), !config.providerInstanceId.isEmpty,
                  config.profileId.map({ $0 == LocalCodexDirectory.key(config.codexHome) }) ?? true else { throw invalid }
        }
        if let data = recovery.controlAuthority {
            guard let authority = try? JSONDecoder().decode(ControlAuthority.self, from: data),
                  authority.version == 1, authority.digest == controlsDigest(authority.contents) else { throw invalid }
        }
        for data in [recovery.t3Settings, recovery.proposedT3Settings].compactMap({ $0 }) {
            guard (try? object(data)) != nil else { throw invalid }
        }
    }

    private func requireAvailableT3() throws {
        guard !localServerResponds() else { throw SyncError("T3 本机后台仍在运行。请退出正在占用本机环境的 T3 后台后再应用。") }
        let socket = Darwin.socket(AF_INET, Int32(SOCK_STREAM), 0)
        if socket >= 0 {
            defer { Darwin.close(socket) }
            var reuse: Int32 = 1
            setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound != 0 && errno == EADDRINUSE {
                throw SyncError("本机端口 \(port) 已被使用。请先退出占用该端口的服务。")
            }
        }
        if fs.fileExists(atPath: stateDB.path) {
            // Fail closed: a timeout or an unexpected answer counts as "still in use".
            let opened: CommandResult
            do { opened = try command("/usr/sbin/lsof", ["-w", "-t", stateDB.path], timeout: 4) }
            catch { throw SyncError("暂时无法确认 T3 的本地数据是否仍被占用。请稍后再试。") }
            switch opened.status {
            case 1 where opened.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                break
            case 0:
                throw SyncError("另一项服务正在使用 T3 的本地数据。请先退出该服务。")
            default:
                throw SyncError("暂时无法确认 T3 的本地数据是否仍被占用。请稍后再试。")
            }
        }
    }

    private func installInitialEngine(_ application: URL) throws {
        let stage = support.appendingPathComponent(".initial-engine-\(UUID().uuidString)")
        try fs.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: stage) }
        try prepareEngine(at: stage, application: application)
        for name in runtimeFiles(for: try engineManifest(at: stage)) {
            let source = stage.appendingPathComponent(name)
            let destination = support.appendingPathComponent(name)
            if fs.fileExists(atPath: destination.path) {
                _ = try fs.replaceItemAt(destination, withItemAt: source)
            } else {
                try fs.moveItem(at: source, to: destination)
            }
        }
        try verifyEngine()
    }

    private func runtimeFiles(for engine: EngineManifest) -> [String] {
        Self.runtimeFiles + [engine.helperFilename] + (engine.supervisedSync == true ? ["codex-sync-offline.fragment"] : [])
    }

    private func waitForDirectoryVerification(configuration: SyncConfiguration) throws {
        let deadline = SuspendingClock.now + .seconds(32)
        repeat {
            if let pid = jobPID(), let health = availableWorkerHealth(for: configuration, job: pid) {
                if health.phase == "verifyingDirectory", health.actualHome == configuration.codexHome { return }
                if health.phase == "attention", let issue = health.issues.first { throw SyncError(issue.label) }
            }
            if let error = startupFailureSnapshot(), !error.isRetrying { throw SyncError(error.message) }
            Thread.sleep(forTimeInterval: 0.4)
        } while SuspendingClock.now < deadline
        throw SyncError("T3 后台未能验证这个会话目录。可以打开日志查看。")
    }

    private func withServiceLock<Result>(_ action: () throws -> Result) throws -> Result {
        try fs.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = support.appendingPathComponent(".service-operation.lock")
        let descriptor = Darwin.open(lock.path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw SyncError("无法访问同步服务的本地目录。") }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw SyncError("同步服务正在处理另一项操作。")
        }
        return try action()
    }

    private var legacyWorkerArguments: [String] {
        [support.appendingPathComponent("runtime/apps/server/dist/bin.mjs").path,
         "serve", "--base-dir", base.path, "--host", "127.0.0.1", "--port", String(port),
         "--no-browser", "--log-level", "warn"]
    }

    private var offlineWorkerArguments: [String] {
        [support.appendingPathComponent("runtime/apps/server/dist/bin.mjs").path,
         "codex-sync-offline", "--base-dir", base.path, "--log-level", "warn"]
    }

    private func ownsLaunchAgent(_ data: Data) -> Bool {
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              plist["Label"] as? String == serviceLabel, let arguments = plist["ProgramArguments"] as? [String],
              arguments.first?.hasPrefix("/") == true else { return false }
        let tail = Array(arguments.dropFirst())
        if tail == ["--run-worker", home.path, serviceLabel, String(port), payload.path] { return true }
        if tail.count == 5, Array(tail.prefix(4)) == ["--run-worker", home.path, serviceLabel, String(port)] {
            return tail[4].hasSuffix("/Contents/Resources/SyncEngine")
        }
        let environment = plist["EnvironmentVariables"] as? [String: String]
        guard environment?["CODEX_T3_SYNC_CONFIG"] == configuration.path, environment?["ELECTRON_RUN_AS_NODE"] == "1" else { return false }
        if tail.count == 1, tail[0].hasSuffix("/SyncEngine/sync-supervisor.mjs") { return true }
        if tail == legacyWorkerArguments { return true }
        guard tail.count == legacyWorkerArguments.count + 2, tail[0] == "--import",
              let preload = URL(string: tail[1]), preload.isFileURL,
              preload.path.hasSuffix("/SyncEngine/launch-worker.mjs") else { return false }
        return Array(tail.dropFirst(2)) == legacyWorkerArguments
    }

    private func guardedWorkerArguments(_ application: URL, engine: EngineManifest) throws -> [String] {
        guard let electron = Bundle(url: application)?.executablePath else { throw SyncError("找不到 T3 可执行程序。") }
        if engine.supervisedSync == true {
            return [electron, payload.appendingPathComponent("sync-supervisor.mjs").path]
        }
        let preload = payload.appendingPathComponent("launch-worker.mjs")
        return [electron, "--import", preload.absoluteString] + legacyWorkerArguments
    }

    @discardableResult
    private func ensureLaunchAgent(for application: URL, engine: EngineManifest) throws -> Bool {
        guard let validator = Bundle.main.executablePath else { throw SyncError("找不到同步程序。") }
        let arguments = try guardedWorkerArguments(application, engine: engine)
        let invocation = [validator, home.path, serviceLabel, String(port), payload.path]
        let environment = ["ELECTRON_RUN_AS_NODE": "1", "CODEX_T3_SYNC_CONFIG": configuration.path,
                           "CODEX_T3_SYNC_GUARD": String(decoding: try encode(invocation), as: UTF8.self)]
        let output = engine.managedLog == true ? "/dev/null" : log.path
        if fs.fileExists(atPath: launchAgent.path) {
            let data = try Data(contentsOf: launchAgent)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            guard ownsLaunchAgent(data) else {
                throw SyncError("此 Mac 的后台服务启动配置已改动。")
            }
            if plist?["ProgramArguments"] as? [String] == arguments,
               plist?["EnvironmentVariables"] as? [String: String] == environment,
               plist?["StandardErrorPath"] as? String == output,
               plist?["StandardOutPath"] as? String == output { return false }
        }
        try fs.createDirectory(at: launchAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
        let definition: [String: Any] = [
            "Label": serviceLabel, "ProgramArguments": arguments,
            "EnvironmentVariables": environment,
            "KeepAlive": ["SuccessfulExit": false], "RunAtLoad": true, "ThrottleInterval": 8,
            "WorkingDirectory": home.path, "StandardErrorPath": output, "StandardOutPath": output
        ]
        try put(PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0), at: launchAgent)
        return true
    }

    private func requireIdleT3() throws {
        if let worker = workerProcess(for: jobPID()),
           worker.workerPID == nil || startupFailureSnapshot() != nil { return }
        let busy = try count("""
            SELECT EXISTS(SELECT 1 FROM orchestration_v2_projection_runs
                          WHERE status IN ('queued', 'preparing', 'starting', 'running', 'waiting'))
                OR EXISTS(SELECT 1 FROM provider_session_runtime WHERE status != 'stopped')
                OR EXISTS(SELECT 1 FROM orchestration_v2_projection_provider_threads
                          WHERE json_array_length(payload_json, '$.pendingBackgroundTasks') > 0)
            """)
        guard busy == 0 else { throw SyncError("T3 里还有聊天正在执行。等这轮结束后再操作。") }
    }

    private func count(_ sql: String) throws -> Int {
        try localCount(in: stateDB, sql: sql)
    }

    /// Best-effort probe for status display; a launchctl timeout reads as "not loaded".
    private func jobInfo() -> String? {
        try? loadedJobInfo()
    }

    /// `nil` only when launchctl answered that the job is not loaded. A timeout or launch failure throws,
    /// so destructive steps never act on an unknown job state.
    private func loadedJobInfo() throws -> String? {
        let result: CommandResult
        do { result = try command("/bin/launchctl", ["print", job]) }
        catch { throw SyncError("暂时无法读取后台服务状态。请稍后再试。") }
        return result.status == 0 ? result.output : nil
    }

    private func jobPID() -> Int32? {
        pid(in: jobInfo())
    }

    private func pid(in info: String?) -> Int32? {
        info?.split(whereSeparator: \.isNewline).lazy.compactMap { line -> Int32? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("pid = ") else { return nil }
            return Int32(trimmed.dropFirst(6))
        }.first
    }

    private func launchctl(_ args: [String]) throws {
        let result = try command("/bin/launchctl", args)
        guard result.status == 0 else { throw SyncError("后台服务操作失败。\(result.lastLine)") }
    }

    private func unloadJob() throws {
        let previous = jobPID()
        let child = workerProcess(for: previous)?.workerPID
        try launchctl(["bootout", job])
        let deadline = SuspendingClock.now + .seconds(12)
        while try loadedJobInfo() != nil || [previous, child].compactMap({ $0 }).contains(where: { Darwin.kill($0, 0) == 0 }) {
            guard SuspendingClock.now < deadline else { throw SyncError("后台服务仍在退出。") }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    private func bootstrapJob() throws {
        try put(nil, at: startupFailureFile)
        let deadline = SuspendingClock.now + .seconds(12)
        repeat {
            do {
                try launchctl(["bootstrap", domain, launchAgent.path])
                return
            } catch {
                if jobInfo() != nil { return }
                guard SuspendingClock.now < deadline else { throw error }
                Thread.sleep(forTimeInterval: 0.3)
            }
        } while true
    }

    private func localServerResponds() -> Bool {
        let result = try? command("/usr/bin/curl", ["--silent", "--fail", "--noproxy", "127.0.0.1",
            "--max-time", "1", "--output", "/dev/null", "http://127.0.0.1:\(port)/api/auth/session"])
        return result?.status == 0
    }

    private func waitForServer(after previous: Int32?) throws {
        let config = try settings()
        let deadline = SuspendingClock.now + .seconds(30)
        repeat {
            if let pid = jobPID(), pid != previous, availableWorkerHealth(for: config, job: pid) != nil { return }
            if let error = startupFailureSnapshot(), !error.isRetrying { throw SyncError(error.message) }
            Thread.sleep(forTimeInterval: 0.4)
        } while SuspendingClock.now < deadline
        throw SyncError("同步服务没有在 30 秒内就绪。可以打开日志查看。")
    }
}

private struct CommandResult {
    let status: Int32
    let output: String

    var lastLine: String { output.split(whereSeparator: \.isNewline).last.map(String.init) ?? "" }
}

private func command(_ executable: String, _ args: [String], timeout: Double = 10,
                     environment: [String: String] = [:]) throws -> CommandResult {
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("codex-t3-sync-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
        throw SyncError("无法创建本地诊断文件。")
    }
    defer { try? FileManager.default.removeItem(at: output) }
    let handle = try FileHandle(forWritingTo: output)
    defer { try? handle.close() }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: executable)
    task.arguments = args
    if !environment.isEmpty { task.environment = ProcessInfo.processInfo.environment.merging(environment) { _, setting in setting } }
    task.standardOutput = handle
    task.standardError = handle
    let completed = DispatchSemaphore(value: 0)
    task.terminationHandler = { _ in completed.signal() }
    try task.run()
    guard completed.wait(timeout: .now() + timeout) == .success else {
        task.terminate()
        // Give SIGTERM a moment, then force it, and always reap so no zombie is left behind.
        if completed.wait(timeout: .now() + 2) != .success, task.isRunning {
            Darwin.kill(task.processIdentifier, SIGKILL)
            _ = completed.wait(timeout: .now() + 2)
        }
        throw SyncError("本地操作超时。")
    }
    return CommandResult(status: task.terminationStatus, output: try String(contentsOf: output, encoding: .utf8))
}

/// Runs blocking work (files, launchctl, sleep loops) on a GCD thread so it never occupies Swift's cooperative pool.
func blocking<T: Sendable>(_ qos: DispatchQoS.QoSClass = .userInitiated,
                           _ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: qos).async { continuation.resume(with: Result(catching: work)) }
    }
}

func blocking<T: Sendable>(_ qos: DispatchQoS.QoSClass = .userInitiated, _ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: qos).async { continuation.resume(returning: work()) }
    }
}
