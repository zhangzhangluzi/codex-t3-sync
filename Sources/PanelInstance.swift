import AppKit
import Darwin

enum PanelInstance {
    static let reopenNotification = Notification.Name("com.toptopi.codex-t3-sync.open-panel")
    static let user = String(getuid())

    static func acquire() throws -> FileHandle? {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Codex T3 Sync", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent(".panel-instance.lock").path
        let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw SyncError("无法读取面板的运行状态。") }

        let lock = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return lock }
        let lockError = errno
        try lock.close()
        if lockError == EWOULDBLOCK { return nil }
        throw SyncError("无法锁定面板的运行状态。")
    }

    static func reopenExisting() {
        DistributedNotificationCenter.default().postNotificationName(
            reopenNotification, object: user, userInfo: nil, deliverImmediately: true)
    }

    /// Older builds this build should replace. Versions are read from each bundle on disk, so a copy that was
    /// replaced in place reports the new version and is treated as the same build.
    @MainActor
    static func olderPanels() -> [NSRunningApplication] {
        guard let identifier = Bundle.main.bundleIdentifier else { return [] }
        let version = SyncService.version
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { app in
            guard app.processIdentifier != getpid(), !app.isTerminated,
                  let url = app.bundleURL,
                  let otherVersion = Bundle(url: url)?.infoDictionary?["CFBundleShortVersionString"] as? String else {
                return false
            }
            return otherVersion.compare(version, options: .numeric) == .orderedAscending
        }
    }

    /// Takes the panel lock, asking any older build to quit first so the newest build keeps running.
    /// The older build quits through its normal path, which waits for an action in progress, so this
    /// waits for as long as an older build is still running rather than giving up while it is quitting.
    /// Returns `nil` when a same or newer build holds the lock; that build should be reopened instead.
    @MainActor
    static func takeOver() throws -> FileHandle? {
        let older = olderPanels()
        older.forEach { _ = $0.terminate() }
        if let lock = try acquire() { return lock }
        // Only an older build is asked to step aside. Same or newer builds keep the lock, so two
        // builds launched together can never quit each other.
        var quitting = older.map(\.processIdentifier)
        while !quitting.isEmpty {
            Thread.sleep(forTimeInterval: 0.25)
            if let lock = try acquire() { return lock }
            quitting = quitting.filter { Darwin.kill($0, 0) == 0 || errno == EPERM }
        }
        return try acquire()
    }
}
