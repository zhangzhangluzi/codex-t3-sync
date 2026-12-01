import Foundation

struct NewProjectTrust: Codable, Equatable, Sendable {
    let root: String
    let rootIdentity: String
    let afterSequence: Int
}

struct SyncControls: Codable, Equatable, Sendable {
    var version = 1
    var paused: Bool
    var projectAdd: Bool
    var nativeProjectAdd: Bool?
    var projectRoot: String?
    var projectAddAfter: Int
    var retainedProjects: [Int]?
    var conversationSyncFrom: Int64?
    var newProjectTrust: NewProjectTrust?

    init(configuration: SyncConfiguration) {
        paused = false
        projectAdd = configuration.projectSyncFromSequence != nil
        projectRoot = configuration.t3NewProjectsRoot
        projectAddAfter = configuration.projectSyncFromSequence ?? 0
    }
}

struct SyncIssue: Codable, Equatable, Identifiable, Sendable {
    let feature: String
    let code: String
    let count: Int
    var id: String { feature + ":" + code }

    var isWaiting: Bool {
        switch code {
        case "writerBusy", "threadBusy", "waitingProjectRegistration", "waitingProjectTrust",
             "projectChatWaitingForRegistration", "projectChatBusy", "projectChatPaused", "projectChatAwaitingFirstMessage",
             "transcriptBusy", "transcriptPaused", "transcriptWriterBusy", "transcriptWaitingScreenshot",
             "transcriptChecking", "transcriptWaitingForCodexList", "transcriptChanged", "inboundImagesPending", "checkingInboundImages", "waitingCodexIndex",
             "waitingMigration", "pausedPending", "waitingLoginStart", "historyChangesPending", "historyDeleteBusy", "codexSidebarCleanupRetry":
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
        case "waitingLoginStart": "等待本次登录手动开始同步"
        case "providerUnavailable": "普通 Codex 连接未启用或不可用"
        case "nativeReadFailed": "暂时无法完成 Codex 会话检查"
        case "invalidSettings": "同步设置需要恢复，已暂停写入"
        case "historyAuditUnavailable": "暂时无法核对两端的历史会话"
        case "historyChangesPending": "等待处理会话删除或回补"
        case "historyDeleteBusy": "等待 T3 结束当前回复后同步删除"
        case "codexDeleteRetry": "Codex 会话删除尚未确认，等待重试"
        case "codexSidebarCleanupRetry": "等待清理 Codex 侧栏的已删除会话"
        case "t3DeleteRetry": "T3 会话删除尚未确认，等待重试"
        case "inboundImagesPending": "等待补传 Codex 截图到 T3"
        case "inboundImageReview": "旧截图需处理"
        case "checkingInboundImages": "正在补查历史截图"
        case "waitingCodexIndex": "等待 Codex 索引或原会话历史"
        case "writerBusy": "\(featureName)等待 Codex 结束写入"
        case "threadBusy": "对话消息等待 T3 完成当前回复"
        case "missingConversationFolder": "对话的工作文件夹暂不可访问"
        case "waitingProjectRegistration": "等待核对刚登记的项目"
        case "waitingProjectTrust": "新项目的目录信任等待核对"
        case "projectFolderConflict": "同一文件夹对应多个项目，需先核对"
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
        case "unmatchedChat": "已配对会话需要核对"
        case "waitingMigration": "已有对话配对等待验证"
        case "pausedPending": "\(featureName)等待恢复同步"
        default: "\(featureName)同步失败，等待重试"
        }
    }

    private var featureName: String {
        switch feature {
        case "project": "项目对齐"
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
    let projects: Int?
    let assignments: Int?
    let transcripts: Int?
    let transcriptMessages: Int?
    let transcriptScreenshots: Int?
    let inboundScreenshots: Int?
    let inboundImageReviews: Int?
    let history: Int?

    var total: Int? {
        guard let messages, let projects, let assignments else { return nil }
        return messages + projects + assignments + (transcripts ?? 0) + (inboundScreenshots ?? 0) + (history ?? 0)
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
    let pending: SyncPending?
    let lastCheckAt: Int64?
    let lastFullScanAt: Int64?
    let reviewCount: Int?
    let historyReviewCount: Int?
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
        case "history": "历史会话回补"
        default: "同步变更"
        }
    }
}
