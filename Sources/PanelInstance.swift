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

    @MainActor
    static func activateOlderPanel() -> Bool {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }
        let version = SyncService.version
        let old = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first { app in
            guard app.processIdentifier != getpid(),
                  let url = app.bundleURL,
                  let otherVersion = Bundle(url: url)?.infoDictionary?["CFBundleShortVersionString"] as? String else {
                return false
            }
            return otherVersion.compare(version, options: .numeric) == .orderedAscending
        }
        guard let old else { return false }
        if let url = old.bundleURL {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        return true
    }
}
