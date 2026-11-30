import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

private enum Action: Sendable {
    case refresh, verify, restart, repair, removeBackground, startSyncForLogin, restoreControls
    case save(controls: SyncControls?, opensAtLogin: Bool?, preferences: SyncPreferences? = nil)
    case testDirectory(DirectoryDraft), applyDirectory(DirectoryTest), recoverDirectory(DirectoryRecoveryChoice)

    var editsDirectory: Bool {
        switch self {
        case .testDirectory, .applyDirectory, .recoverDirectory: true
        default: false
        }
    }
}

private func isLoginItemRegistered(_ status: SMAppService.Status) -> Bool {
    status == .enabled || status == .requiresApproval
}

@MainActor
private final class SyncModel: ObservableObject {
    @Published private(set) var status: SyncStatus?
    @Published private(set) var working = false
    @Published private(set) var message: String?
    @Published private(set) var hasError = false
    @Published private(set) var directoryTest: DirectoryTest?
    @Published private(set) var directoryMessage: String?
    @Published private(set) var directoryError = false
    @Published private(set) var loginItemStatus = SMAppService.mainApp.status
    private let service = SyncService()
    private var statusPoll: Task<Void, Never>?
    private var lastProbe: ContinuousClock.Instant?
    private var lastProbedHealth: SyncHealth?
    private var quitReply: (() -> Void)?

    var opensAtLogin: Bool { isLoginItemRegistered(loginItemStatus) }

    func refreshLoginItemStatus() {
        let status = SMAppService.mainApp.status
        if status != loginItemStatus { loginItemStatus = status }
    }

    func pollStatus(health: SyncHealth? = nil, force: Bool = true) {
        guard !working, statusPoll == nil else { return }
        let now = ContinuousClock.now
        let probeAge = lastProbe?.duration(to: now)
        if !force, let age = probeAge, age < .seconds(45),
           var current = status, current.running, current.health != nil,
           let previous = lastProbedHealth, let health, health.observerExpired != true,
           (health.handoff == true) == current.handoff,
           (health.workerPID == current.servicePID || (health.standby == true && current.workerMode == "standby")),
           health.configurationRevision == previous.configurationRevision,
           health.actualHome == previous.actualHome, health.codexHome == previous.codexHome,
           health.pending?.projects == previous.pending?.projects,
           health.lastChangeAt == previous.lastChangeAt {
            current.health = health
            current.healthExpired = false
            if status?.hasSamePanelContent(as: current) != true { status = current }
            return
        }
        if !force, health == nil, status?.health == nil, let age = probeAge, age < .seconds(12) { return }
        lastProbe = now
        let service = self.service
        statusPoll = Task { [weak self] in
            let next = await Task.detached(priority: .utility) { try? service.status() }.value
            guard let self, !Task.isCancelled else { return }
            self.statusPoll = nil
            self.lastProbedHealth = next?.health
            if let next, self.status?.hasSamePanelContent(as: next) != true {
                self.status = next
            }
            self.refreshLoginItemStatus()
        }
    }

    func stopPolling() {
        statusPoll?.cancel()
        statusPoll = nil
    }

    func run(_ action: Action) {
        guard !working else { return }
        stopPolling()
        working = true
        if action.editsDirectory {
            directoryTest = nil
            directoryMessage = nil
            directoryError = false
        } else if case .refresh = action {} else {
            message = nil
            hasError = false
        }
        Task {
            let service = self.service
            let (status, message, failed, test) = await Task.detached(priority: .userInitiated) { () -> (SyncStatus?, String?, Bool, DirectoryTest?) in
                do {
                    var result: String?
                    switch action {
                    case .refresh: break
                    case .verify:
                        try service.verifyEngine()
                        result = "同步组件校验通过。"
                    case .restart:
                        try service.restart()
                        result = "后台服务已就绪。"
                    case .repair:
                        try service.repair()
                        result = "同步组件已就绪。"
                    case .removeBackground:
                        try service.removeBackground()
                        let item = SMAppService.mainApp
                        if isLoginItemRegistered(item.status) { try await item.unregister() }
                        result = "同步后台与登录项已移除。"
                    case .startSyncForLogin:
                        try service.startSyncForLogin()
                        result = "本次登录的同步已开启。"
                    case .restoreControls:
                        result = try service.restoreControls()
                            ? "已恢复上次校验通过的设置。"
                            : "已保存暂停的同步设置。请在同步设置中确认后继续。"
                    case .testDirectory(let draft):
                        let test = try service.testDirectory(draft)
                        return (try? service.status(), nil, false, test)
                    case .applyDirectory(let test):
                        return (try service.applyDirectory(test), "目录配置已应用。", false, nil)
                    case .recoverDirectory(let choice):
                        try service.recoverDirectory(choice: choice)
                        result = "已恢复上次目录配置。"
                    case .save(let controls, let opensAtLogin, let preferences):
                        if let controls {
                            try service.saveControls(controls)
                            result = "同步设置已保存。"
                        }
                        if let opensAtLogin {
                            let loginItem = SMAppService.mainApp
                            if opensAtLogin != isLoginItemRegistered(loginItem.status) {
                                do {
                                    if opensAtLogin { try loginItem.register() }
                                    else { try await loginItem.unregister() }
                                } catch {
                                    let saved = controls == nil ? "" : "同步设置已保存。"
                                    throw SyncError(saved + "登录启动设置保存失败。\(error.localizedDescription)")
                                }
                            }
                            result = loginItem.status == .requiresApproval
                                ? "请在系统设置的「登录项与扩展」中允许登录时打开。"
                                : "登录启动设置已保存。"
                        }
                        if let preferences {
                            var notify = preferences.notifyOnFailure
                            if notify, ((try? service.preferences().notifyOnFailure) ?? false) == false {
                                notify = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
                            }
                            try service.savePreferences(syncAtLogin: preferences.syncAtLogin, notifyOnFailure: notify)
                            result = preferences.notifyOnFailure && !notify ? "同步设置已保存。系统尚未授权同步提醒。" : "同步设置已保存。"
                        }
                    }
                    return (try service.status(), result, false, nil)
                } catch {
                    return (try? service.status(), error.localizedDescription, true, nil)
                }
            }.value
            self.status = status
            self.lastProbe = ContinuousClock.now
            self.lastProbedHealth = status?.health
            self.refreshLoginItemStatus()
            if action.editsDirectory {
                self.directoryTest = test
                self.directoryMessage = message
                self.directoryError = failed
            } else if let message {
                self.message = message
                self.hasError = failed
            }
            self.working = false
            self.quitReply?()
            self.quitReply = nil
        }
    }

    func finishBeforeQuitting(_ reply: @escaping () -> Void) -> Bool {
        guard working else { return false }
        quitReply = reply
        return true
    }

    func openLog() {
        if !NSWorkspace.shared.open(service.log) {
            message = "当前还没有可打开的服务日志。"
            hasError = true
        }
    }

    func exportSettings() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Codex T3 Sync 设置.json"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            try service.exportSettings(to: file, opensAtLogin: opensAtLogin)
            message = "同步设置已导出。"
            hasError = false
        } catch {
            message = error.localizedDescription
            hasError = true
        }
    }
}

private extension SyncStatus {
    func hasSamePanelContent(as other: SyncStatus) -> Bool {
        guard configured == other.configured, t3Compatible == other.t3Compatible,
              expectedT3Build == other.expectedT3Build, enginePresent == other.enginePresent,
              runtimeUpdateAvailable == other.runtimeUpdateAvailable, canInstallRuntime == other.canInstallRuntime,
              running == other.running, servicePID == other.servicePID, workerMode == other.workerMode,
              handoff == other.handoff, observerExpired == other.observerExpired,
              pairedProjects == other.pairedProjects, controls == other.controls,
              controlsNeedRecovery == other.controlsNeedRecovery,
              supportsProjects == other.supportsProjects, healthExpired == other.healthExpired,
              directory == other.directory && preferences == other.preferences && startupFailure == other.startupFailure &&
              backgroundRegistered == other.backgroundRegistered else { return false }

        switch (health, other.health) {
        case (nil, nil):
            return true
        case let (left?, right?):
            return left.phase == right.phase
                && left.actualHome == right.actualHome && left.codexHome == right.codexHome
                && left.pairedChats == right.pairedChats && left.waitingDeletes == right.waitingDeletes
                && left.pending == right.pending && left.issues == right.issues && left.lastChangeKind == right.lastChangeKind
                && left.reviewCount == right.reviewCount
                && timestamp(left.lastCheckAt) == timestamp(right.lastCheckAt)
                && timestamp(left.lastChangeAt) == timestamp(right.lastChangeAt)
        default:
            return false
        }
    }
}

private struct SyncView: View {
    @ObservedObject var model: SyncModel
    @State private var showSettings = false
    @State private var offeredSetup = false
    @State private var showOperations = false
    @State private var operationsSection = "review"
    @State private var removeBackground = false
    private var status: SyncStatus? { model.status }
    private var needsControlRecovery: Bool {
        status?.controlsNeedRecovery == true || status?.health?.issues.contains(where: { $0.code == "invalidSettings" }) == true
    }

    private var statusLabel: String {
        guard let status else { return model.working ? "正在检查服务" : "无法读取服务状态" }
        if status.directory.interrupted { return "目录配置等待恢复" }
        if !status.configured { return "请配置 Codex 会话目录" }
        if needsControlRecovery { return "同步设置需要恢复" }
        if status.runtimeUpdateAvailable && status.canInstallRuntime { return "同步组件可以更新" }
        if status.startupFailure != nil { return "后台启动校验未通过" }
        if !status.t3Compatible { return "T3 版本不匹配" }
        if !status.enginePresent { return "同步组件缺失" }
        if status.observerExpired { return "监听检查超时" }
        if status.handoff { return "等待后台交接" }
        guard status.running else { return status.servicePID == nil ? "后台服务已停止" : "后台服务暂未响应" }
        if status.healthExpired { return "同步检查超时" }
        guard let health = status.health else { return "后台运行中 · 等待同步检查" }
        if health.issues.contains(where: { $0.code == "waitingLoginStart" }) { return "等待手动开始同步" }
        if health.phase == "paused" { return "同步已暂停" }
        if health.onlyInboundImageReviews { return "同步正常 · 截图待核对" }
        if health.phase == "attention" {
            return health.issues.contains { !$0.isWaiting } ? "同步需要处理" : "等待同步"
        }
        if status.workerMode == "standby" { return "空闲待机" }
        return health.phase == "ready" ? "同步正常" : "正在检查同步"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                dashboard
                    .padding(22)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            controls
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
        }
        .onAppear {
            if model.status == nil { model.run(.refresh) }
            else { model.pollStatus() }
        }
        .onReceive(model.$status) { status in
            guard !offeredSetup, let status, !status.configured || status.directory.interrupted else { return }
            offeredSetup = true
            showSettings = true
        }
        .sheet(isPresented: $showSettings) {
            SyncSettingsSheet(model: model).onAppear { model.pollStatus() }
        }
        .sheet(isPresented: $showOperations) { SyncOperationsView(startingSection: operationsSection) }
        .alert("移除同步后台？", isPresented: $removeBackground) {
            Button("移除后台和登录项", role: .destructive) { model.run(.removeBackground) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本机同步将停止。会话、项目和配置会保留，可从面板重新启用后台。")
        }
    }

    private var dashboard: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 13) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(statusLabel).font(.system(size: 19, weight: .semibold))
                    if let status {
                        let paired = status.health.map { "\($0.pairedChats) 条配对对话" }
                        let projects = status.pairedProjects.map { "\($0) 个配对项目" }
                        Text([paired, projects].compactMap { $0 }.joined(separator: " · "))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                ZStack {
                    if model.working {
                        ProgressView().controlSize(.small)
                    } else if let phase = status?.health?.phase {
                        let ready = phase == "ready" && status?.observerExpired != true && status?.handoff != true && !needsControlRecovery
                        let symbol = ready ? "checkmark.circle.fill" : (phase == "paused" ? "pause.circle.fill" : "exclamationmark.circle.fill")
                        Image(systemName: symbol).font(.title2)
                            .foregroundStyle(ready ? Color.green : Color.orange).accessibilityHidden(true)
                    }
                }
                .frame(width: 24, height: 24)
            }

            pendingCard(status?.health)

            HStack {
                Button("同步记录") {
                    operationsSection = "review"
                    showOperations = true
                }
                    .disabled(status?.configured != true)
                if let count = status?.health?.reviewCount, count > 0 {
                    Button("\(count) 项待核对") {
                        operationsSection = "review"
                        showOperations = true
                    }.foregroundStyle(.orange)
                }
                if let count = status?.health?.pending?.inboundImageReviews, count > 0 {
                    Button("\(count) 张截图待核对") {
                        operationsSection = "images"
                        showOperations = true
                    }.foregroundStyle(.orange)
                }
                Spacer()
                if needsControlRecovery {
                    Button("恢复同步设置") { model.run(.restoreControls) }.disabled(model.working)
                } else if status?.health?.issues.contains(where: { $0.code == "waitingLoginStart" }) == true {
                    Button("开始本次登录的同步") { model.run(.startSyncForLogin) }.disabled(model.working)
                }
            }

            if let health = status?.health {
                issueList("同步异常", health.issues.filter { !$0.isWaiting && $0.code != "inboundImageReview" },
                          icon: "exclamationmark.triangle", color: .red)
                issueList("等待中", health.issues.filter(\.isWaiting), icon: "clock", color: .secondary)
            }

            if let status, let health = status.health {
                VStack(spacing: 0) {
                    scope("server.rack", "本机后台", status.observerExpired ? "监听检查超时" :
                          status.handoff ? "等待交接" : status.workerMode == "standby" ? "空闲待机" :
                          status.workerMode == "offline" ? "独立同步 · 运行中" : "运行中")
                    Divider()
                    scope("folder", "普通 Codex 会话目录", shortPath(health.actualHome ?? health.codexHome))
                    if let actual = health.actualHome, actual != health.codexHome {
                        Divider()
                        scope("link", "配对目录", shortPath(health.codexHome))
                    }
                    Divider()
                    scope("clock", "最近检查", timestamp(health.lastCheckAt) ?? "等待完成")
                    Divider()
                    scope("arrow.left.arrow.right", "最近同步",
                          timestamp(health.lastChangeAt).map { $0 + " · " + health.lastChangeLabel } ?? "等待新变化")
                }
                .padding(.horizontal, 14)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 11))
            }

            if let status, !status.t3Compatible {
                Text("本版同步组件适配 T3 Code \(status.expectedT3Build)。").font(.callout).foregroundStyle(.secondary)
            }
            if let failure = status?.startupFailure {
                Text(failure.message).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if let message = model.message {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(model.hasError ? Color.red : Color.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button(status?.configured == false ? "配置同步" : "同步设置") { showSettings = true }
                .disabled(model.working || status == nil)
            Button("查看日志") { model.openLog() }
            Menu("组件") {
                Button("校验同步组件") { model.run(.verify) }
                Button(status?.runtimeUpdateAvailable == true ? "更新同步组件" : "重装同步组件") { model.run(.repair) }
                    .disabled(status?.configured != true || status?.canInstallRuntime != true || status?.directory.interrupted == true)
                Divider()
                Button("导出设置…") { model.exportSettings() }.disabled(status?.controls == nil)
                Button("移除同步后台…") { removeBackground = true }
                    .disabled(status?.backgroundRegistered != true)
            }
            .fixedSize().disabled(model.working)
            Spacer()
            Button("刷新") { model.run(.refresh) }.disabled(model.working)
            if status?.runtimeUpdateAvailable == true && status?.canInstallRuntime == true {
                Button("更新同步组件") { model.run(.repair) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.working || status?.directory.interrupted == true)
            } else {
                Button(status?.running == true ? "重启服务" : "启动服务") { model.run(.restart) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.working || status?.directory.interrupted == true || status?.configured != true ||
                              status?.t3Compatible != true || status?.enginePresent != true)
            }
        }
    }

    private func pendingCard(_ health: SyncHealth?) -> some View {
        let pending = health?.pending
        let messageValue = pending?.messages.map { count in
            if let chats = pending?.messageChats, chats > 0 {
                return "\(count) 条 · \(chats) 个对话"
            }
            return "\(count) 条"
        }
        let deletionValue = pending?.deletions.map { "\($0) 条" }
            ?? health.flatMap { $0.waitingDeletes > 0 ? "至少 \($0.waitingDeletes) 条" : nil }
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(health?.observerExpired == true ? "待同步 · 最后确认" : "待同步").font(.headline)
                Spacer()
                Text(pending?.total.map { "\($0) 项" } ?? "待核对")
                    .font(.headline).monospacedDigit()
            }
            Divider()
            Grid(horizontalSpacing: 22, verticalSpacing: 10) {
                GridRow {
                    pendingMetric("对话消息", messageValue)
                    pendingMetric("归档 / 取消归档", pending?.archives.map { "\($0) 条" })
                }
                GridRow {
                    pendingMetric("永久删除", deletionValue)
                    pendingMetric("项目变更", pending?.projects.map { "\($0) 项" })
                }
                GridRow {
                    pendingMetric("待归项目", pending?.assignments.map { "\($0) 条" })
                    pendingMetric("其他模型同步", pending?.transcripts.map { "\($0) 个对话" })
                }
                if pending?.transcriptMessages != nil || pending?.transcriptScreenshots != nil {
                    GridRow {
                        pendingMetric("待传消息", pending?.transcriptMessages.map { "\($0) 条" })
                        pendingMetric("待传截图到 Codex", pending?.transcriptScreenshots.map { "\($0) 张" })
                    }
                }
                if let amount = pending?.inboundScreenshots {
                    GridRow {
                        pendingMetric("待补传截图到 T3", "\(amount) 张")
                    }
                }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 11))
    }

    private func pendingMetric(_ title: String, _ value: String?) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer(minLength: 0)
            Text(value ?? "待核对").foregroundStyle(.secondary).monospacedDigit()
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func issueList(_ title: String, _ issues: [SyncIssue], icon: String, color: Color) -> some View {
        if !issues.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: icon).font(.callout.weight(.semibold)).foregroundStyle(color)
                ForEach(issues) { issue in
                    Text(issue.count == 1 ? issue.label : "\(issue.label)（\(issue.count)）")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func scope(_ icon: String, _ label: String, _ value: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .foregroundStyle(Color.accentColor)
                .frame(width: 19)
                .accessibilityHidden(true)
            Text(label)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}

private enum Direction: CaseIterable, Identifiable {
    case both, toT3, toCodex, off
    var id: Self { self }
    var title: String {
        switch self {
        case .both: "双向"
        case .toT3: "Codex → T3"
        case .toCodex: "T3 → Codex"
        case .off: "关闭"
        }
    }

    init(toT3: Bool, toCodex: Bool) {
        switch (toT3, toCodex) {
        case (true, true): self = .both
        case (true, false): self = .toT3
        case (false, true): self = .toCodex
        case (false, false): self = .off
        }
    }
}

private struct SyncSettingsSheet: View {
    enum Page: Hashable { case directory, options }

    @ObservedObject var model: SyncModel
    @State private var page: Page = .directory

    var body: some View {
        if let status = model.status {
            VStack(spacing: 0) {
                Picker("同步设置", selection: $page) {
                    Text("会话目录").tag(Page.directory)
                    if status.controls != nil && !status.directory.interrupted { Text("同步选项").tag(Page.options) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding([.top, .horizontal], 22)
                switch page {
                case .directory:
                    DirectoryPanel(model: model, draft: status.directory.draft)
                        .id(status.directory.draft)
                case .options:
                    if let controls = status.controls {
                        SettingsPanel(model: model, draft: controls, opensAtLogin: model.opensAtLogin,
                                      preferences: status.preferences)
                            .id(status.directory.boundHome)
                    }
                }
            }
            .frame(width: 570)
        }
    }
}

private struct DirectoryPanel: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: SyncModel
    @State var draft: DirectoryDraft
    @State private var showApplications = false
    @State private var confirmation: DirectoryTest?

    private var test: DirectoryTest? {
        guard let result = model.directoryTest, result.draft == draft else { return nil }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if let directory = model.status?.directory {
                GroupBox("Codex 会话目录") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("目录来源", selection: $draft.mode) {
                            ForEach(DirectoryMode.allCases) { Text($0.label).tag($0) }
                        }.pickerStyle(.segmented)
                        row("T3 当前使用", directory.detectedHome)
                        row("同步绑定", directory.boundHome)
                        if draft.mode == .manual {
                            HStack(spacing: 8) {
                                TextField("输入 Codex 会话目录", text: $draft.manualPath, prompt: Text("~/.codex"))
                                Button("选择文件夹…") {
                                    if let path = choose(.directory, from: draft.manualPath) { draft.manualPath = path }
                                }
                            }
                        }
                        if directory.knownHomes.count > 1 {
                            Menu("已配对的目录") {
                                ForEach(directory.knownHomes, id: \.self) { path in
                                    Button(shortPath(path)) {
                                        draft.mode = .manual
                                        draft.manualPath = path
                                    }
                                }
                            }
                        }
                    }.padding(.vertical, 4)
                }
                DisclosureGroup("应用位置", isExpanded: $showApplications) {
                    VStack(spacing: 9) {
                        location("T3 Code", value: $draft.t3Location, selection: .t3)
                        location("Codex", value: $draft.codexLocation, selection: .codex)
                    }.padding(.top, 9)
                }
                if directory.interrupted {
                    Label("上次目录配置在完成前中断。恢复后可以重新测试。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    if let conflict = directory.recoveryConflict {
                        row("恢复记录中的路径", conflict.originalHome ?? "~/.codex")
                        row("T3 目前的路径", conflict.currentHome ?? "~/.codex")
                    }
                } else if let test {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("\(test.change.label) · 检测到 \(test.sessions) 条会话", systemImage: "checkmark.circle")
                            .foregroundStyle(.green)
                        row("测试目录", test.directory)
                        if test.updatesT3 { Text("应用时会更新 T3 普通 Codex 的目录设置。").foregroundStyle(.secondary) }
                        if test.change == .new || test.change == .first {
                            Text("新配对默认关闭永久删除同步。").foregroundStyle(.secondary)
                        }
                    }.font(.callout)
                }
                if let message = model.directoryMessage {
                    Text(message).font(.callout).foregroundStyle(model.directoryError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                HStack {
                    if directory.interrupted {
                        if directory.recoveryConflict != nil {
                            Button("恢复原路径") { model.run(.recoverDirectory(.restoreHome)) }.buttonStyle(.borderedProminent)
                            Button("保留 T3 当前路径") { model.run(.recoverDirectory(.keepCurrentHome)) }
                        } else {
                            Button("恢复上次配置") { model.run(.recoverDirectory(.automatic)) }.buttonStyle(.borderedProminent)
                        }
                    } else {
                        Button("测试连接") { model.run(.testDirectory(draft)) }
                        if model.working { ProgressView().controlSize(.small) }
                    }
                    Spacer()
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    if !directory.interrupted {
                        Button("保存并应用") {
                            guard let test else { return }
                            if test.change == .new || test.change == .restore { confirmation = test }
                            else { model.run(.applyDirectory(test)) }
                        }.buttonStyle(.borderedProminent)
                            .disabled(test == nil)
                    }
                }
            }
        }
        .padding(22)
        .disabled(model.working)
        .alert(confirmation?.change.label ?? "切换目录",
               isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { test in
            Button("应用目录") { model.run(.applyDirectory(test)) }
            Button("取消", role: .cancel) {}
        } message: { test in
            Text("\(shortPath(test.directory))\n原目录的对话需要切回原目录后继续。")
        }
    }

    private enum Selection { case directory, t3, codex }

    private func row(_ title: String, _ path: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer()
            Text(path.map(shortPath) ?? "暂无").foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }.font(.callout)
    }

    private func location(_ name: String, value: Binding<String>, selection: Selection) -> some View {
        HStack {
            Text(name).frame(width: 74, alignment: .leading)
            TextField(name + " 位置", text: value, prompt: Text("自动查找")).labelsHidden()
            Button("选择…") {
                if let path = choose(selection, from: value.wrappedValue) { value.wrappedValue = path }
            }
            .accessibilityLabel("选择 " + name + " 位置")
        }
    }

    private func choose(_ selection: Selection, from path: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = selection != .directory
        panel.canChooseDirectories = selection == .directory
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = selection == .directory
        if selection == .t3 { panel.allowedContentTypes = [.applicationBundle] }
        if !path.isEmpty {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            panel.directoryURL = selection == .directory ? url : url.deletingLastPathComponent()
        } else if selection != .directory {
            panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

private struct SettingsPanel: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: SyncModel
    @State var draft: SyncControls
    @State var opensAtLogin: Bool
    @State var preferences: SyncPreferences
    @State private var importFeedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("应用") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("登录时打开同步面板", isOn: $opensAtLogin)
                    Toggle("登录后自动同步", isOn: $preferences.syncAtLogin)
                    Toggle("同步异常持续时提醒", isOn: $preferences.notifyOnFailure)
                    if opensAtLogin && model.loginItemStatus == .requiresApproval {
                        Button("打开系统登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Toggle("暂停自动同步", isOn: $draft.paused)
            if model.status?.controls?.paused == true, !draft.paused, let health = model.status?.health {
                let count = health.pending?.total
                Text(count.flatMap { $0 > 0 ? "已检测到 \($0) 项待处理变更。" : nil } ?? "恢复后会重新检查两边的变化。")
                    .font(.callout).foregroundStyle(.secondary)
            }

            GroupBox("对话") {
                VStack(alignment: .leading, spacing: 9) {
                    direction("归档和取消归档", toT3: \.archiveToT3, toCodex: \.archiveToCodex)
                    direction("永久删除", toT3: \.deleteToT3, toCodex: \.deleteToCodex)
                    Toggle("在 Codex 删除其他模型副本时，永久删除 T3 原对话", isOn: Binding(
                        get: { draft.deleteImportedSource == true }, set: { draft.deleteImportedSource = $0 }))
                    Text("重新开启删除同步后，完成下一轮检查时生效。")
                        .font(.callout).foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }

            GroupBox("项目") {
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("T3 新项目文件夹")
                            Text(draft.projectRoot.map(shortPath) ?? "T3 默认项目目录")
                                .foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer()
                        Button("选择文件夹…", action: chooseFolder)
                    }
                    Toggle("同步 T3 新建项目到 Codex", isOn: $draft.projectAdd)
                        .disabled(model.status?.supportsProjects != true)
                    Toggle("同步 T3 移除项目到 Codex", isOn: $draft.projectRemove)
                        .disabled(model.status?.supportsProjects != true)
                    Toggle("自动信任此目录下新建的项目", isOn: $draft.autoTrust)
                        .disabled(!draft.projectAdd || draft.projectRoot == nil)
                }.padding(.vertical, 4)
            }

            HStack {
                Button("导入设置…", action: importSettings).disabled(model.working)
                if let health = model.status?.health, let path = health.actualHome {
                    Text(shortPath(path)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存设置") {
                    model.run(.save(
                        controls: draft == model.status?.controls ? nil : draft,
                        opensAtLogin: opensAtLogin == model.opensAtLogin ? nil : opensAtLogin,
                        preferences: preferences == model.status?.preferences ? nil : preferences
                    ))
                    dismiss()
                }.keyboardShortcut(.defaultAction)
                    .disabled(model.working || (draft == model.status?.controls && opensAtLogin == model.opensAtLogin &&
                                               preferences == model.status?.preferences))
            }
            if let importFeedback { Text(importFeedback).font(.callout).foregroundStyle(.secondary) }
        }
        .padding(22).frame(width: 530)
    }

    private func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let settings = try JSONDecoder().decode(SyncPortableSettings.self, from: Data(contentsOf: file))
            guard settings.format == 1 else { throw SyncError("设置文件版本不受支持。") }
            draft.archiveToT3 = settings.archiveToT3
            draft.archiveToCodex = settings.archiveToCodex
            draft.deleteToT3 = settings.deleteToT3
            draft.deleteToCodex = settings.deleteToCodex
            if model.status?.supportsProjects == true {
                draft.projectAdd = settings.projectAdd
                draft.projectRemove = settings.projectRemove
            }
            if let syncAtLogin = settings.syncAtLogin { preferences.syncAtLogin = syncAtLogin }
            if let notify = settings.notifyOnFailure { preferences.notifyOnFailure = notify }
            if let opens = settings.opensAtLogin { opensAtLogin = opens }
            importFeedback = settings.projectFolderHint.map { "项目文件夹原名为「\($0)」。选好本机目录后保存这些选项。" }
                ?? "请核对上述同步方向，再保存设置。"
        } catch {
            importFeedback = error.localizedDescription
        }
    }

    private func direction(_ label: String, toT3: WritableKeyPath<SyncControls, Bool>,
                           toCodex: WritableKeyPath<SyncControls, Bool>) -> some View {
        HStack {
            Text(label)
            Spacer()
            Picker(label, selection: Binding(
                get: { Direction(toT3: draft[keyPath: toT3], toCodex: draft[keyPath: toCodex]) },
                set: { selected in
                    draft[keyPath: toT3] = selected == .both || selected == .toT3
                    draft[keyPath: toCodex] = selected == .both || selected == .toCodex
                }
            )) {
                ForEach(Direction.allCases) { value in Text(value.title).tag(value) }
            }.labelsHidden().frame(width: 136)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let directory = draft.projectRoot { panel.directoryURL = URL(fileURLWithPath: directory) }
        if panel.runModal() == .OK { draft.projectRoot = panel.url?.path }
    }
}

private func shortPath(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
}

private func timestamp(_ milliseconds: Int64?) -> String? {
    milliseconds.map {
        Date(timeIntervalSince1970: Double($0) / 1000).formatted(date: .abbreviated, time: .shortened)
    }
}

@MainActor
private final class WindowDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let model = SyncModel()
    private let name = "Codex T3 Sync"
    private var panel: NSWindow?
    private var statusItem: NSStatusItem?
    private var loginItem: NSMenuItem?
    private var loginApprovalItem: NSMenuItem?
    private var menuStatus: NSMenuItem?
    private var menuCheck: NSMenuItem?
    private var menuChange: NSMenuItem?
    private var menuIssues: NSMenuItem?
    private var menuTimer: Timer?
    private var failureKey: String?
    private var failureSince: Date?
    private let service = SyncService()

    func applicationDidFinishLaunching(_ notification: Notification) {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(reopenPanel(_:)), name: PanelInstance.reopenNotification,
            object: PanelInstance.user)
        installMainMenu()
        installStatusItem()
        showPanel()
    }

    @objc private func reopenPanel(_ notification: Notification) {
        showPanel()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.finishBeforeQuitting({ sender.reply(toApplicationShouldTerminate: true) }) {
            return .terminateLater
        }
        return .terminateNow
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        model.stopPolling()
        panel = nil
        NSApp.setActivationPolicy(.accessory)
    }

    @objc private func showPanel() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if panel == nil {
            let height = min(640, max(320, (NSScreen.main?.visibleFrame.height ?? 700) - 60))
            let contentSize = NSSize(width: 522, height: height)
            let controller = NSHostingController(rootView: SyncView(model: model))
            // The scroll view absorbs status changes. Letting the host resize the window here
            // can invalidate its safe area again during AppKit's constraint pass.
            controller.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: contentSize),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.contentViewController = controller
            window.title = name
            window.identifier = NSUserInterfaceItemIdentifier("sync")
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.setContentSize(contentSize)
            window.center()
            panel = window
        }
        if panel?.isMiniaturized == true { panel?.deminiaturize(nil) }
        if #available(macOS 14, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
        panel?.makeKeyAndOrderFront(nil)
        model.pollStatus()
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.toolTip = name
        item.button?.setAccessibilityLabel(name)
        let menu = NSMenu()
        menu.delegate = self
        menuStatus = menu.addItem(withTitle: "后台状态", action: nil, keyEquivalent: "")
        menuCheck = menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
        menuChange = menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
        menuIssues = menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "打开同步面板", action: #selector(showPanel), keyEquivalent: "").target = self
        menu.addItem(.separator())
        loginItem = menu.addItem(withTitle: "登录时打开同步面板", action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem?.target = self
        loginApprovalItem = menu.addItem(withTitle: "打开系统登录项设置", action: #selector(openLoginItemSettings), keyEquivalent: "")
        loginApprovalItem?.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        item.menu = menu
        statusItem = item
        refreshMenuStatus(service.menuHealth())
        let timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let health = self.service.menuHealth()
                self.refreshMenuStatus(health)
                if let panel = self.panel, panel.isVisible, !panel.isMiniaturized {
                    self.model.pollStatus(health: health, force: false)
                }
            }
        }
        timer.tolerance = 1
        menuTimer = timer
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuStatus(service.menuHealth())
        model.refreshLoginItemStatus()
        loginItem?.state = model.opensAtLogin ? .on : .off
        loginApprovalItem?.isHidden = model.loginItemStatus != .requiresApproval
    }

    private func refreshMenuStatus(_ health: SyncHealth?) {
        let failure = health == nil ? service.startupFailureSnapshot() : nil
        let exceptions = health?.issues.filter { !$0.isWaiting && $0.code != "inboundImageReview" } ?? []
        let review = health?.reviewCount ?? 0
        let images = health?.pending?.inboundImageReviews ?? 0
        let attention = failure != nil || health?.observerExpired == true || !exceptions.isEmpty || review > 0 || images > 0
        let title: String
        if let health {
            let pending = health.pending?.total.map { "\($0) 项待同步" } ?? "数量待核对"
            let state = health.observerExpired == true ? "监听检查超时" : health.handoff == true ? "等待后台交接" :
                health.phase == "paused" ? "同步暂停" :
                (health.phase == "ready" || health.onlyInboundImageReviews ? (health.standby == true ? "空闲待机" : "同步正常") :
                    (exceptions.isEmpty ? "等待同步" : "同步需核对"))
            let imageLabel = images > 0 ? " · \(images) 张截图待核对" : ""
            title = "\(state) · \(health.observerExpired == true ? "最后确认 " : "")\(pending) · \(review) 项待核对\(imageLabel)"
        } else {
            title = failure == nil ? "后台未就绪" : "后台启动校验未通过"
        }
        menuStatus?.title = title
        menuCheck?.title = "最近检查 " + (timestamp(health?.lastCheckAt) ?? "暂无")
        menuChange?.title = "最近同步 " + (timestamp(health?.lastChangeAt) ?? "暂无") + (health?.lastChangeAt == nil ? "" : " · " + (health?.lastChangeLabel ?? ""))
        let issueSummary = failure?.message ?? (health?.observerExpired == true ? "待机监听超过 30 秒未响应" : health?.issues.first?.label)
        menuIssues?.title = issueSummary ?? ""
        menuIssues?.isHidden = issueSummary == nil
        if statusItem?.button?.toolTip != title {
            let symbol = NSImage(systemSymbolName: attention ? "exclamationmark.circle" : "arrow.triangle.2.circlepath",
                                 accessibilityDescription: title)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
            symbol?.isTemplate = true
            statusItem?.button?.image = symbol
            statusItem?.button?.toolTip = title
            statusItem?.button?.setAccessibilityLabel(title)
        }
        let key = failure?.message ?? (health?.observerExpired == true ? "observerExpired" : nil) ?? (exceptions.isEmpty ? nil :
            (health?.codexHome ?? "") + exceptions.map(\.id).sorted().joined(separator: ","))
        maybeNotify(key)
    }

    private func maybeNotify(_ key: String?) {
        let defaults = UserDefaults.standard
        let notified = "lastNotifiedSyncFailure"
        if key != failureKey {
            failureKey = key
            failureSince = key == nil ? nil : Date()
        }
        guard let key else {
            if defaults.object(forKey: notified) != nil { defaults.removeObject(forKey: notified) }
            return
        }
        guard let failureSince, Date().timeIntervalSince(failureSince) >= 12,
              defaults.string(forKey: notified) != key,
              (try? service.preferences().notifyOnFailure) == true else { return }
        defaults.set(key, forKey: notified)
        let body = UNMutableNotificationContent()
        body.title = "Codex T3 Sync 需要处理"
        body.body = "打开同步面板查看异常原因和待核对记录。"
        body.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "sync-failure", content: body, trigger: nil))
    }

    @objc private func toggleLoginItem() {
        model.refreshLoginItemStatus()
        model.run(.save(controls: nil, opensAtLogin: !model.opensAtLogin))
    }

    @objc private func openLoginItemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appMenu = NSMenu(title: name)
        mainMenu.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = appMenu
        appMenu.addItem(withTitle: "关于 \(name)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "").target = NSApp
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp

        let editMenu = NSMenu(title: "编辑")
        mainMenu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = editMenu
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenu = NSMenu(title: "窗口")
        mainMenu.addItem(withTitle: "窗口", action: nil, keyEquivalent: "").submenu = windowMenu
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }
}

@main
enum Entry {
    @MainActor
    static func main() {
        let service = SyncService()
        do {
            switch Array(CommandLine.arguments.dropFirst()) {
            case let arguments where arguments.first == "--validate-worker":
                let data = try JSONEncoder().encode(SyncService.validateWorkerRequest(arguments))
                print(String(decoding: data, as: UTF8.self))
            case ["--status"]:
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(service.status())
                print(String(decoding: data, as: UTF8.self))
            case ["--verify-engine"]:
                try service.verifyEngine()
                print("同步组件校验通过")
            case ["--update-engine"]:
                try service.repair()
                print("同步组件已就绪")
            case let arguments where arguments.count == 2 && arguments[0] == "--verify-engine":
                try service.verifyEngine(at: URL(fileURLWithPath: arguments[1], isDirectory: true))
                print("同步组件校验通过")
            default:
                guard let lock = try PanelInstance.acquire() else {
                    PanelInstance.reopenExisting()
                    return
                }
                guard !PanelInstance.activateOlderPanel() else { return }
                let app = NSApplication.shared
                let delegate = WindowDelegate()
                app.delegate = delegate
                withExtendedLifetime((delegate, lock)) { app.run() }
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
