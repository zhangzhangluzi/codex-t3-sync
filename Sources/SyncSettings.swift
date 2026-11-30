import Foundation

struct SyncControls: Codable, Equatable, Sendable {
    var version = 1
    var paused: Bool
    var archiveToT3: Bool
    var archiveToCodex: Bool
    var deleteToT3: Bool
    var deleteToCodex: Bool
    var deleteImportedSource: Bool?
    var deleteImportedAfter: String?
    var projectAdd: Bool
    var projectRemove: Bool
    var nativeProjectAdd: Bool?
    var nativeProjectRemove: Bool?
    var autoTrust: Bool
    var projectRoot: String?
    var trustRoot: String?
    var codexDeleteAfter: String?
    var codexDeletionEpoch: String?
    var t3DeleteAfter: Int
    var projectAddAfter: Int
    var projectRemoveAfter: Int
    var retainedProjects: [Int]?

    init(configuration: SyncConfiguration) {
        paused = false
        archiveToT3 = configuration.syncArchiveState == true
        archiveToCodex = archiveToT3 && configuration.syncArchiveBackToCodex == true
        deleteToT3 = configuration.deleteFromEventId != nil
        deleteToCodex = configuration.syncDeleteBackToCodex == true
        deleteImportedSource = nil
        deleteImportedAfter = nil
        projectAdd = configuration.projectSyncFromSequence != nil
        projectRemove = configuration.projectRemovalSyncFromSequence != nil
        nativeProjectAdd = nil
        nativeProjectRemove = nil
        autoTrust = configuration.trustNewT3ProjectsRoot != nil
        projectRoot = configuration.t3NewProjectsRoot
        trustRoot = configuration.trustNewT3ProjectsRoot
        codexDeleteAfter = configuration.deleteFromEventId
        codexDeletionEpoch = nil
        t3DeleteAfter = 0
        projectAddAfter = configuration.projectSyncFromSequence ?? 0
        projectRemoveAfter = configuration.projectRemovalSyncFromSequence ?? 0
        retainedProjects = nil
    }
}

struct SyncIssue: Codable, Equatable, Identifiable, Sendable {
    let feature: String
    let code: String
    let count: Int
    var id: String { feature + ":" + code }

    var isWaiting: Bool {
        switch code {
        case "writerBusy", "threadBusy", "waitingCodexQuit", "waitingProjectRegistration",
             "projectChatWaitingForRegistration", "projectChatBusy", "projectChatPaused", "projectChatAwaitingFirstMessage",
             "transcriptBusy", "transcriptPaused", "transcriptWriterBusy", "transcriptWaitingScreenshot",
             "transcriptChecking", "transcriptWaitingForCodexList", "transcriptChanged", "inboundImagesPending", "checkingInboundImages", "waitingCodexIndex",
             "waitingNativeIndex", "checkingDeletionHistory",
             "waitingArchiveState", "waitingMigration", "pausedPending", "waitingLoginStart":
            true
        default:
            false
        }
    }

    var label: String {
        switch code {
        case "homeMismatch": "普通 Codex 使用的会话目录已变化"
        case "directoryUnavailable": "绑定的 Codex 会话目录已更换或无法访问"
        case "directoryConversationConflict": "这个会话 ID 已被另一份目录使用，待核对"
        case "foreignRollout": "检测到会话文件位于绑定目录之外"
        case "inactiveDeletionReview": "有删除记录待核对"
        case "waitingLoginStart": "等待本次登录手动开始同步"
        case "providerUnavailable": "普通 Codex 连接未启用或不可用"
        case "nativeReadFailed": "暂时无法完成 Codex 会话检查"
        case "invalidSettings": "同步设置需要恢复，已暂停写入"
        case "inboundImagesPending": "等待补传 Codex 截图到 T3"
        case "inboundImageReview": "旧截图需处理"
        case "checkingInboundImages": "正在补查历史截图"
        case "waitingCodexIndex": "等待 Codex 索引或原会话历史"
        case "writerBusy": "\(featureName)等待 Codex 结束写入"
        case "threadBusy": "对话消息等待 T3 完成当前回复"
        case "missingConversationFolder": "对话的工作文件夹暂不可访问"
        case "waitingCodexQuit": "项目移除等待 Codex 退出"
        case "waitingProjectRegistration": "新项目等待 Codex 添加或确认信任"
        case "waitingProjectRemoval": "项目移除等待重试"
        case "projectFolderConflict": "同一文件夹对应多个 Codex 项目，需先核对"
        case "projectRegistrationChanged": "Codex 项目的绑定已变化，需先核对"
        case "projectChatWaitingForRegistration": "对话等待 Codex 完成项目登记"
        case "projectChatFolderMismatch": "对话的工作文件夹与配对项目不匹配"
        case "projectChatBusy": "对话等待当前回复完成后归入 Codex 项目"
        case "projectChatFailed": "对话归入 Codex 项目失败，等待重试"
        case "projectChatRetriesExhausted": "归属同步失败，可单条修复"
        case "projectChatPaused": "同步暂停，归属等待恢复"
        case "projectChatAwaitingFirstMessage": "等待首条消息写入 Codex"
        case "projectChatFirstMessageMissing": "暂时查不到已落盘的原会话"
        case "projectChatCatalogUnavailable": "暂时无法读取 Codex 项目列表"
        case "projectChatMissing": "原会话还未归入配对项目"
        case "projectChatVerified", "projectChatDesktopVerified": "已核对项目归属"
        case "projectChatKept": "已保留当前归属"
        case "transcriptBusy": "T3 对话等待当前回复完成后导入"
        case "transcriptPaused": "同步暂停，等待导入 T3 对话"
        case "transcriptFailed": "T3 对话导入失败，等待重试"
        case "transcriptUnconfirmed": "未能确认之前的导入结果，需核对原对话"
        case "transcriptAttachmentsMissing": "部分 T3 原附件已无法读取"
        case "transcriptWaitingScreenshot": "等待 T3 截图可读取后补传"
        case "transcriptChecking": "等待核对 T3 对话"
        case "transcriptWaitingForCodexList": "对话已写入，等待 Codex 列表确认"
        case "transcriptChanged": "会话正在更新，等待重新检查"
        case "transcriptReadback": "Codex 回读尚未通过，等待重新核对"
        case "transcriptWriterBusy": "等待 Codex 释放这条会话的写入锁"
        case "transcriptTargetMissing": "暂时查不到原导入会话，待核对"
        case "transcriptHistoryChanged": "T3 消息和已导入的历史无法对应，待核对"
        case "transcriptFormatUnsupported": "当前 Codex 历史格式无法安全追加"
        case "bindingChanged": "配对已变化，请重新检查"
        case "missingProjectFolder": "项目文件夹暂不可访问"
        case "waitingNativeIndex": "删除等待 Codex 确认会话状态"
        case "unmatchedChat": "已配对会话需要核对"
        case "checkingDeletionHistory": "正在检查删除记录"
        case "deletionEventGap": "删除监听记录有断档，相关会话待核对"
        case "deletionWatcher": "删除监听等待重试"
        case "deletionCheckpoint": "保存删除同步进度失败，等待重试"
        case "archiveCheckpoint": "归档检查点需要检查"
        case "archiveNeedsReview": "两端归档状态需要核对"
        case "waitingArchiveState": "等待 Codex 确认归档状态"
        case "waitingMigration": "已有对话配对等待验证"
        case "pausedPending": "\(featureName)等待恢复同步"
        default: "\(featureName)同步失败，等待重试"
        }
    }

    private var featureName: String {
        switch feature {
        case "archive": "归档或恢复"
        case "delete": "永久删除"
        case "project": "项目变更"
        case "assignment": "项目归属"
        case "transcript": "其他提供方对话同步"
        case "messages": "对话消息"
        default: "同步"
        }
    }
}

struct SyncPending: Codable, Equatable, Sendable {
    let messages: Int?
    let messageChats: Int?
    let archives: Int?
    let deletions: Int?
    let projects: Int?
    let assignments: Int?
    let transcripts: Int?
    let transcriptMessages: Int?
    let transcriptScreenshots: Int?
    let inboundScreenshots: Int?
    let inboundImageReviews: Int?

    var total: Int? {
        guard let messages, let archives, let deletions, let projects, let assignments else { return nil }
        return messages + archives + deletions + projects + assignments + (transcripts ?? 0) + (inboundScreenshots ?? 0)
    }
}

struct SyncHealth: Codable, Sendable {
    let version: Int
    let workerPID: Int32
    let updatedAt: Int64
    let phase: String
    let providerInstanceId: String
    let configurationRevision: String?
    let codexHome: String
    let actualHome: String?
    let pairedChats: Int
    let waitingDeletes: Int
    let pending: SyncPending?
    let lastCheckAt: Int64?
    let lastFullScanAt: Int64?
    let reviewCount: Int?
    let assignmentAudit: SyncAssignmentAudit?
    let transcriptQueue: [SyncTranscriptQueueItem]?
    let lastChangeAt: Int64?
    let lastChangeKind: String?
    let issues: [SyncIssue]
    var standby: Bool?
    var observerExpired: Bool?
    var handoff: Bool?

    var onlyInboundImageReviews: Bool {
        (pending?.inboundImageReviews ?? 0) > 0 && pending?.total == 0 && (reviewCount ?? 0) == 0 &&
            issues.allSatisfy { $0.code == "inboundImageReview" }
    }

    var lastChangeLabel: String {
        switch lastChangeKind {
        case "messages": "对话消息"
        case "images": "截图补传"
        case "archive": "归档或恢复"
        case "delete": "永久删除"
        case "project": "项目变更"
        case "assignment": "项目归属"
        case "transcript": "T3 对话同步"
        default: "同步变更"
        }
    }
}
