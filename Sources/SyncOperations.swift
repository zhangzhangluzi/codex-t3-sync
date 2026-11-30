import Darwin
import Foundation
import Security
import SQLite3

struct SyncPreferences: Codable, Equatable, Sendable {
    var syncAtLogin = true
    var notifyOnFailure = false
    var showInDock = true
    var showInMenuBar = true
    var startedSession: String?

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        syncAtLogin = try values.decodeIfPresent(Bool.self, forKey: .syncAtLogin) ?? true
        notifyOnFailure = try values.decodeIfPresent(Bool.self, forKey: .notifyOnFailure) ?? false
        showInDock = try values.decodeIfPresent(Bool.self, forKey: .showInDock) ?? true
        showInMenuBar = try values.decodeIfPresent(Bool.self, forKey: .showInMenuBar) ?? true
        startedSession = try values.decodeIfPresent(String.self, forKey: .startedSession)
    }
}

func syncLoginSession() -> String? {
    var identifier: SecuritySessionId = 0
    var attributes = SessionAttributeBits()
    guard SessionGetInfo(callerSecuritySession, &identifier, &attributes) == errSecSuccess else { return nil }
    var boot = timeval()
    var size = MemoryLayout<timeval>.size
    guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else { return nil }
    return "\(boot.tv_sec)-\(identifier)"
}

struct WorkerStartupFailure: Codable, Equatable, Sendable {
    let message: String
    let occurredAt: Int64
    /// Set by the worker for temporary failures (busy instance lock, validator timeout); the supervisor retries these.
    var transient: Bool? = nil

    var isRetrying: Bool { transient == true }
}

struct DirectoryRecoveryConflict: Equatable, Encodable, Sendable {
    let originalHome: String?
    let currentHome: String?
}

enum DirectoryRecoveryChoice: String, Sendable {
    case automatic, restoreHome, keepCurrentHome
}

struct SyncReview: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String
    let title: String?
    let occurredAt: Int64
    let result: String?
    let requestId: String?
    var nativeId: String? = nil

    var direction: String {
        kind == "missingNative" || kind == "t3Deletion" || kind == "projectFolder" || isThreadLocked ? "T3 → Codex" : "Codex → T3"
    }
    /// A paired chat that cannot continue in its original Codex conversation until it is force-unlocked.
    var isThreadLocked: Bool { kind == "threadLocked" }
    var historyDestination: String? {
        switch kind {
        case "missingNative": "Codex"
        case "missingT3": "T3"
        default: nil
        }
    }
    var label: String {
        switch kind {
        case "t3Deletion": "T3 有一条旧删除待核对"
        case "missingNative": "Codex 找不到原会话"
        case "missingT3": "T3 找不到原会话"
        case "deletionGap": "删除监听记录有断档"
        case "directoryConflict": "另一个目录已使用此会话 ID"
        case "archiveConflict": "两端归档状态不同，需核对后继续"
        case "projectFolder": "项目文件夹暂不可访问"
        case "threadLocked": "原 Codex 会话续接不上，需要强制解除"
        default: "同步状态待核对"
        }
    }

    var resultLabel: String? { result.map(syncResultLabel) }
}

struct CodexLockHolder: Equatable, Sendable {
    let pid: Int32
    let name: String
}

enum SyncReviewAction: String, Codable, Sendable {
    case checkProject, repairProject, keepProject, retryTranscript, restoreHistory, forceContinue
    case recheckInboundImage, repairInboundImage

    var isInboundImage: Bool { self == .recheckInboundImage || self == .repairInboundImage }

    var isProjectAssignment: Bool {
        switch self {
        case .checkProject, .repairProject, .keepProject: true
        default: false
        }
    }
}

struct SyncReviewRequest: Encodable, Sendable {
    let version = 1
    let id: String
    let itemId: String
    let action: SyncReviewAction
    let codexHome: String
    let providerInstanceId: String
    let configurationRevision: String?
    let evidence: String?
    var imageTarget: String? = nil
    var restoreImageMessage: Bool? = nil
    var imageDigest: String? = nil
}

struct SyncAssignmentAudit: Codable, Equatable, Sendable {
    let checked: Int
    let nativeMatched: Int
    let desktopMatched: Int
    let checkedAt: Int64
}

struct SyncProjectAssignment: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let projectTitle: String
    let workspaceRoot: String
    let state: String
    let reason: String
    let checkedAt: Int64
    let retryAt: Int64?
    let repairable: Bool
    let evidence: String
    let requestId: String?

    var needsReview: Bool { state == "review" }
    var reasonLabel: String { SyncIssue(feature: "assignment", code: reason, count: 1).label }
}

struct SyncActivity: Codable, Equatable, Identifiable, Sendable {
    let id: Int64
    let kind: String
    let direction: String
    let title: String?
    let occurredAt: Int64
    let result: String

    var label: String {
        switch kind {
        case "messages": "对话消息"
        case "images": "截图补传"
        case "archive": "归档或取消归档"
        case "delete": "永久删除"
        case "project": "项目变更"
        case "assignment": "项目归属"
        case "transcript": "T3 对话同步"
        case "history": "历史会话回补"
        case "forceContinue": "强制解除"
        case "review": "核对处理"
        default: "同步变更"
        }
    }
    var directionLabel: String {
        switch direction {
        case "toCodex": "T3 → Codex"
        case "toT3": "Codex → T3"
        default: "同步检查"
        }
    }
    var resultLabel: String {
        if result.hasPrefix("issue:") { return SyncIssue(feature: kind, code: String(result.dropFirst(6)), count: 1).label }
        if result == "importedCopyRemoved" { return "Codex 副本已删除" }
        if result == "archiveResolved" { return "已核对并应用归档状态" }
        if result == "mergedDuplicateTranscript" { return "已合并重复的 Codex 对话" }
        let fields = result.split(separator: ":")
        if fields.count == 3, fields[0] == "verifiedTranscript",
           let messages = Int(fields[1]), let screenshots = Int(fields[2]) {
            return "已从 Codex 核对 \(messages) 条消息 · \(screenshots) 张截图"
        }
        return syncResultLabel(result)
    }
}

struct SyncOperationDetails: Encodable, Equatable, Sendable {
    let home: String
    let revision: String?
    let reviews: [SyncReview]
    let activity: [SyncActivity]
    let assignments: [SyncProjectAssignment]
    let assignmentAudit: SyncAssignmentAudit?
    let transcriptQueue: [SyncTranscriptQueueItem]
    let inboundImages: [SyncInboundImageTask]
}

struct SyncInboundImageCandidate: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let at: Int64
    let text: String
}

struct SyncInboundImageTask: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let proof: String
    let title: String
    let text: String
    let at: Int64
    let index: Int
    let imageNumber: Int?
    let evidence: String
    let state: String
    let reason: String
    let sourceReason: String?
    let sourceName: String?
    let targetKnown: Bool
    let digest: String?
    let candidates: [SyncInboundImageCandidate]
    let restoreAllowed: Bool
    let result: String?
    let requestId: String?

    var reasonLabel: String { Self.label(for: reason) }
    var sourceReasonLabel: String? {
        guard let sourceReason, sourceReason != reason else { return nil }
        return Self.label(for: sourceReason)
    }

    private static func label(for reason: String) -> String {
        switch reason {
        case "imageMessageUnknown": "待确认原消息"
        case "missingImage": "未找到可恢复的图片"
        case "unreadableImage": "原图无法读取"
        case "unsupportedImage": "原图格式或大小不支持"
        case "corruptImage": "图片损坏，无法打开"
        case "imageHistoryConflict": "历史图片内容有冲突"
        case "imageDifferentBytes": "找到的副本与原图片不一致"
        case "imagePathChanged": "原路径里的文件已换过"
        case "imageTooLarge": "单张图片超出大小限制"
        case "imageSearching": "正在查找并验证原图"
        case "imageIO": "暂时无法读取或写入附件"
        case "imageReferenceMissing": "T3 原消息的附件引用缺失"
        case "imageDestinationMissing": "T3 附件文件缺失"
        case "imageDestinationDamaged": "T3 附件文件损坏"
        case "imageDestinationChanged": "T3 原附件需要重新核对"
        case "captureChanged": "保存的原图需要重新核对"
        case "imageThreadBusy": "等待当前回复完成"
        case "imageWriting": "待写入原消息"
        case "imageReadback": "等待回读"
        case "imageSourceChanged": "原消息已变化或暂不可读"
        case "imageRecoveredNeedsReview": "发现可读原图，待核对后补传"
        case "imageWriteNeedsReview": "写入多次失败，待重新核对"
        default: "等待原图写入"
        }
    }

    var resultLabel: String? { result.map(syncResultLabel) }
}

struct SyncTranscriptQueueItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let reason: String
    let messages: Int?
    let screenshots: Int?

    var reasonLabel: String { SyncIssue(feature: "transcript", code: reason, count: 1).label }
}

func sqliteString(_ statement: OpaquePointer, _ index: Int32) -> String? {
    sqlite3_column_text(statement, index).map { String(cString: $0) }
}

private func syncResultLabel(_ code: String) -> String {
    switch code {
    case "applied": "已同步"
    case "forceContinueReady": "已强制解除，请回到 T3 重新发送"
    case "forceContinueBusy": "这条对话正在执行，结束后再解除"
    case "forceContinueChanged": "对话状态已变化，请刷新后再试"
    case "threadUnlocked": "已恢复续接原会话"
    case "historyRestored": "会话已回补"
    case "historyRestorePresent": "已找到对应会话"
    case "deletedInCodex": "已在 Codex 删除"
    case "deletedInT3": "已在 T3 删除"
    case "historyRestoreIndexing": "正在回补并核对会话"
    case "historyRestoreReadback": "回补后尚未能确认会话，请刷新核对"
    case "historyRestoreSourceChanged": "现存会话已变化，请刷新后再试"
    case "historyRestoreProjectChanged": "项目目录或配对已变化"
    case "historyRestoreConflict": "会话 ID 或配对信息需要核对"
    case "historyRestoreSourceIncomplete": "现存消息或附件不足以完整回补"
    case "historyRestorePaused": "请恢复同步后再回补"
    case "historyRestoreBusy": "会话仍在写入，稍后可以重试"
    case "historyRestoreWaitingCleanup": "等待 T3 完成原会话的附件清理"
    case "historyRestoredWithoutImages": "会话已恢复，读不到的截图已跳过"
    case "historyRestoreImageRetry": "截图暂时读不到，稍后自动重试"
    case "sourceRestored": "已找到原会话"
    case "folderRestored": "项目文件夹已可访问"
    case "kept": "已保留现有副本"
    case "rescanned": "已重新核对"
    case "alreadyDone": "已确认两边处理完成"
    case "deleted": "已同步永久删除"
    case "configurationChanged": "配置已变化，请重新确认"
    case "targetStillExists": "目标副本仍存在"
    case "sourceStillExists": "原会话仍存在，请重新核对"
    case "deletionUnavailable": "请检查删除方向和暂停状态"
    case "bindingChanged": "配对已变化，请重新核对"
    case "projectChatKept": "已保留当前归属"
    case "writerBusy": "等待 Codex 结束写入"
    case "needsDecision", "recheckRequired": "核对后仍需要处理"
    case "imageSaved": "已保存原图"
    case "imageRechecked": "已重新核对截图"
    case "imageRestored": "已恢复原消息和截图"
    case "imageAttached": "已补到原消息"
    case "imageFileRestored": "已补回原附件文件"
    case "imageReferenceRestored": "已恢复原消息的附件引用"
    case "imagePreviewChanged": "原消息或候选已变化，请重新查看"
    case "imageSourceChanged": "暂时无法核实 Codex 原消息"
    case "imageFileInvalid": "请提供可读取的原图"
    case "imagePaused": "同步暂停，恢复后可以重试"
    case "imageReadback": "附件回读未通过，等待重试"
    case "imageWriteNeedsReview": "附件多次写入或回读失败，请重新核对"
    default: "处理失败，可以重试"
    }
}

struct SyncPortableSettings: Codable, Sendable {
    let format: Int
    let projectAdd: Bool
    let projectFolderHint: String?
    let syncAtLogin: Bool?
    let notifyOnFailure: Bool?
    let showInDock: Bool?
    let showInMenuBar: Bool?
    let opensAtLogin: Bool?

    init(controls: SyncControls, preferences: SyncPreferences, opensAtLogin: Bool?) {
        format = 1
        projectAdd = controls.projectAdd
        projectFolderHint = controls.projectRoot.map { URL(fileURLWithPath: $0).lastPathComponent }
        syncAtLogin = preferences.syncAtLogin
        notifyOnFailure = preferences.notifyOnFailure
        showInDock = preferences.showInDock
        showInMenuBar = preferences.showInMenuBar
        self.opensAtLogin = opensAtLogin
    }
}
