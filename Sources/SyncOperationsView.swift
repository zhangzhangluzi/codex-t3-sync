import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct SyncOperationsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var details: SyncOperationDetails?
    @State private var section: String
    @State private var category = "all"
    @State private var direction = "all"
    @State private var selectedImage: SyncInboundImageTask?
    @State private var selectedHistory: SyncReview?
    /// Codex programs found holding the conversation when 强制解除 was clicked.
    @State private var lockHolders: [CodexLockHolder] = []
    @State private var submitting = Set<String>()
    @State private var requested = [String: String]()
    @State private var feedback: String?
    @State private var feedbackError = false
    /// Read failures from refresh; cleared by the next successful read, unlike action feedback.
    @State private var loadError: String?
    @State private var submissions = [String: Task<Void, Never>]()
    private let service = SyncService()

    init(startingSection: String = "review") {
        _section = State(initialValue: startingSection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("同步记录", selection: $section) {
                Text("待核对 \((details?.reviews.count ?? 0) + (details?.assignments.filter(\.needsReview).count ?? 0))").tag("review")
                Text("项目归属 \(details?.assignments.count ?? 0)").tag("assignments")
                Text("对话同步 \(details?.transcriptQueue.count ?? 0)").tag("transcripts")
                Text("旧截图 \(details?.inboundImages.count ?? 0)").tag("images")
                Text("最近同步").tag("activity")
            }.pickerStyle(.segmented).labelsHidden()
            if let details {
                Text((details.home as NSString).abbreviatingWithTildeInPath)
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if section == "activity" { filters }
                if section == "assignments", let audit = details.assignmentAudit {
                    Text("最近巡检 \(date(audit.checkedAt)) · 核对 \(audit.checked) 条 · 识别旧归属 \(audit.desktopMatched) 条")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if section == "review" {
                            let pending = details.assignments.filter(\.needsReview)
                            if details.reviews.isEmpty && pending.isEmpty { empty("没有待核对的记录") }
                            ForEach(details.reviews) { item in review(item, details: details) }
                            ForEach(pending) { item in assignment(item, details: details) }
                        } else if section == "assignments" {
                            if details.assignments.isEmpty { empty("没有待处理的项目归属") }
                            ForEach(details.assignments) { item in assignment(item, details: details) }
                        } else if section == "transcripts" {
                            if details.transcriptQueue.isEmpty { empty("没有待同步的其他模型对话") }
                            ForEach(details.transcriptQueue) { item in transcript(item, details: details) }
                        } else if section == "images" {
                            if details.inboundImages.isEmpty { empty("没有待处理的截图") }
                            ForEach(details.inboundImages) { item in imageTask(item, details: details) }
                        } else {
                            let entries = details.activity.filter { entry in
                                (category == "all" || entry.kind == category) && (direction == "all" || entry.direction == direction)
                            }
                            if entries.isEmpty { empty("没有匹配的同步记录") }
                            ForEach(entries) { entry in activity(entry) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 325)
            } else {
                empty(loadError == nil ? "正在读取同步记录" : "暂时无法读取同步记录")
                    .frame(height: 325)
            }
            if let feedback {
                Text(feedback).font(.callout).foregroundStyle(feedbackError ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let loadError {
                Text(loadError).font(.callout).foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("刷新") { Task { await refresh() } }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 570)
        .onDisappear {
            submissions.values.forEach { $0.cancel() }
            submissions.removeAll()
        }
        .alert(item: $selectedHistory) { item in
            item.isThreadLocked ? Alert(
                title: Text("强制解除「\(item.title ?? "此对话")」？"),
                message: Text(forceContinueMessage),
                primaryButton: .destructive(Text("强制解除")) {
                    if let details {
                        let service = self.service
                        submit(item.id) { try service.forceContinue(item, home: details.home, revision: details.revision) }
                    }
                },
                secondaryButton: .cancel(Text("取消"))
            ) : Alert(
                title: Text("回补到 \(item.historyDestination ?? "另一端")？"),
                message: Text("沿用「\(item.title ?? "此会话")」的原配对，并按现存会话的归档状态恢复。"),
                primaryButton: .default(Text("回补")) {
                    if let details {
                        let service = self.service
                        submit(item.id) { try service.requestHistoryRestore(item, home: details.home, revision: details.revision) }
                    }
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
        .task {
            var observedHealth: Int64?
            while !Task.isCancelled {
                let service = self.service
                let heartbeat = await blocking(.utility) { service.menuHealth()?.updatedAt }
                let awaitingAssignment = details?.assignments.contains { item in
                    requested[item.id].map { $0 != item.requestId } ?? false
                } ?? false
                let awaitingImage = details?.inboundImages.contains { item in
                    requested[item.id].map { $0 != item.requestId } ?? false
                } ?? false
                let awaitingHistory = details?.reviews.contains { item in
                    requested[item.id].map { $0 != item.requestId } ?? false
                } ?? false
                if details == nil || heartbeat == nil || heartbeat != observedHealth || awaitingAssignment || awaitingImage || awaitingHistory {
                    await refresh()
                    observedHealth = heartbeat
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .sheet(item: $selectedImage) { item in
            if let details {
                InboundImageReviewSheet(item: item) { source, target, restore in
                    selectedImage = nil
                    submitImage(item, details: details, source: source, target: target, restore: restore)
                }
            }
        }
    }

    private var filters: some View {
        HStack {
            Picker("类型", selection: $category) {
                Text("全部").tag("all")
                Text("消息").tag("messages")
                Text("项目").tag("project")
                Text("项目归属").tag("assignment")
                Text("T3 对话同步").tag("transcript")
                Text("截图补传").tag("images")
                Text("核对").tag("review")
            }
            Picker("方向", selection: $direction) {
                Text("全部").tag("all")
                Text("Codex → T3").tag("toT3")
                Text("T3 → Codex").tag("toCodex")
                Text("同步检查").tag("check")
            }
        }
    }

    private func imageTask(_ item: SyncInboundImageTask, details: SyncOperationDetails) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).font(.headline).lineLimit(2)
            Text("\(date(item.at)) · 消息内第 \(item.imageNumber ?? item.index + 1) 张图")
                .font(.caption).foregroundStyle(.secondary)
            Text(item.reasonLabel + (item.sourceReason != nil && !item.targetKnown && item.reason != "imageSourceChanged"
                                     ? " · 待确认原消息" : ""))
                .font(.callout).foregroundStyle(item.state == "review" ? Color.orange : Color.secondary)
            if let reason = item.sourceReasonLabel { Text(reason).font(.caption).foregroundStyle(.secondary) }
            if let result = item.resultLabel { Text(result).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("查看与修复") { selectedImage = item }
                Button("重新核对") { submitImage(item, details: details, recheck: true) }
            }
            .disabled(submitting.contains(item.id) || (requested[item.id] != nil && requested[item.id] != item.requestId))
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func empty(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
    }

    private func transcript(_ item: SyncTranscriptQueueItem, details: SyncOperationDetails) -> some View {
        let service = self.service
        let messages = item.messages.map { "\($0) 条消息" } ?? "消息待核对"
        let screenshots = item.screenshots.map { "\($0) 张截图" } ?? "截图待核对"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.title).font(.headline).lineLimit(1)
                Spacer()
                Button("重新检查") {
                    submit(item.id) { try service.retryTranscript(item, home: details.home, revision: details.revision) }
                }.disabled(submitting.contains(item.id))
            }
            Text("\(messages) · \(screenshots)").monospacedDigit()
            Text(item.reasonLabel).foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    private var forceContinueMessage: String {
        let skipped = "之前没送达 Codex 的几条消息不再补发，T3 里仍保留它们。之后的消息继续写入原 Codex 会话。"
        guard !lockHolders.isEmpty else { return skipped }
        let names = Array(Set(lockHolders.map(\.name))).sorted().joined(separator: "、")
        return "\(names)正在占用这条会话，会被强制关闭；如果它正在回复，这一轮会中断。\n\n" + skipped
    }

    private func confirmForceContinue(_ item: SyncReview) {
        let service = self.service
        Task {
            let holders = await blocking(.userInitiated) { (try? service.codexLockHolders(item)) ?? [] }
            lockHolders = holders
            selectedHistory = item
        }
    }

    private func review(_ item: SyncReview, details: SyncOperationDetails) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title ?? item.label).font(.headline).lineLimit(2)
            Text([item.direction, date(item.occurredAt), item.title == nil ? nil : item.label]
                .compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary).font(.callout)
            if item.isThreadLocked {
                let awaiting = requested[item.id].map { $0 != item.requestId } ?? false
                if awaiting {
                    Text("后台正在解除").font(.callout).foregroundStyle(.secondary)
                } else if let result = item.resultLabel {
                    Text(result).font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("T3 续接原 Codex 会话时失败了。强制解除后，会回到原会话继续。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Button("强制解除…") { confirmForceContinue(item) }
                    .disabled(submitting.contains(item.id) || awaiting)
            } else if let destination = item.historyDestination {
                let awaiting = requested[item.id].map { $0 != item.requestId } ?? false
                if awaiting || item.result == "historyRestoreIndexing" {
                    Text("后台正在回补").font(.callout).foregroundStyle(.secondary)
                } else if let result = item.resultLabel {
                    Text(result).font(.callout).foregroundStyle(.secondary)
                }
                Button("补回到 \(destination)…") { selectedHistory = item }
                    .disabled(submitting.contains(item.id) || awaiting || item.result == "historyRestoreIndexing")
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func activity(_ entry: SyncActivity) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.title ?? entry.label).font(.headline).lineLimit(2)
            Text([entry.label, entry.directionLabel, date(entry.occurredAt), entry.resultLabel].joined(separator: " · "))
                .font(.callout).foregroundStyle(.secondary)
            Divider()
        }
    }

    private func assignment(_ item: SyncProjectAssignment, details: SyncOperationDetails) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).font(.headline).lineLimit(2)
            Text("\(item.projectTitle) · \((item.workspaceRoot as NSString).abbreviatingWithTildeInPath)")
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            Text(item.reasonLabel).font(.callout).foregroundStyle(item.needsReview ? Color.orange : Color.secondary)
            Text("检查于 \(date(item.checkedAt))" + (item.retryAt.map { " · 下次重试 \(date($0))" } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
            if let id = requested[item.id], id != item.requestId {
                Text("后台正在核对").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("重新检查") { submit(item, action: .checkProject, details: details) }
                if item.repairable { Button("修复这一条") { submit(item, action: .repairProject, details: details) } }
                if item.needsReview { Button("保留当前归属") { submit(item, action: .keepProject, details: details) } }
            }
            .disabled(submitting.contains(item.id) || (requested[item.id] != nil && requested[item.id] != item.requestId))
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func date(_ timestamp: Int64) -> String {
        Date(timeIntervalSince1970: Double(timestamp) / 1000).formatted(date: .abbreviated, time: .shortened)
    }

    private func refresh() async {
        let service = self.service
        do {
            let next = try await blocking(.utility) { try service.operations() }
            guard !Task.isCancelled else { return }
            loadError = nil
            guard details != next else { return }
            if details?.home != next.home || details?.revision != next.revision { requested.removeAll() }
            details = next
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func submit(_ item: SyncProjectAssignment, action: SyncReviewAction, details: SyncOperationDetails) {
        let service = self.service
        submit(item.id) { try service.requestAssignment(item, action: action, home: details.home, revision: details.revision) }
    }

    private func submitImage(_ item: SyncInboundImageTask, details: SyncOperationDetails, source: URL? = nil,
                             target: String? = nil, restore: Bool = false, recheck: Bool = false) {
        let service = self.service
        submit(item.id) {
            try service.requestInboundImage(item, home: details.home, revision: details.revision,
                                            source: source, target: target, restore: restore, recheck: recheck)
        }
    }

    private func submit(_ itemId: String, operation: @escaping @Sendable () throws -> String) {
        submitting.insert(itemId)
        // The request itself always finishes; once the sheet closes the task only skips its UI updates.
        submissions[itemId] = Task {
            defer {
                submitting.remove(itemId)
                submissions[itemId] = nil
            }
            do {
                let id = try await blocking(.userInitiated, operation)
                guard !Task.isCancelled else { return }
                requested[itemId] = id
                feedback = nil
                await refresh()
            } catch {
                guard !Task.isCancelled else { return }
                feedbackError = true
                feedback = error.localizedDescription
            }
        }
    }
}

private struct InboundImageReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var preview: NSImage?
    @State private var previewError: String?
    @State private var target: String?
    @State private var confirmRestore = false
    let item: SyncInboundImageTask
    let apply: (URL?, String?, Bool) -> Void

    private func date(_ timestamp: Int64) -> String {
        Date(timeIntervalSince1970: Double(timestamp) / 1000).formatted(date: .abbreviated, time: .standard)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(item.title).font(.headline)
            HStack(alignment: .top, spacing: 16) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Codex 原消息").font(.headline)
                        Text(date(item.at)).font(.caption).foregroundStyle(.secondary)
                        Text(item.text.isEmpty ? "这条消息只有截图" : item.text).textSelection(.enabled)
                        if let preview {
                            Image(nsImage: preview).resizable().scaledToFit().frame(maxHeight: 150)
                        } else if let previewError {
                            Text(previewError).foregroundStyle(.orange)
                        } else if item.digest == nil {
                            Text("缺少可用的原图").foregroundStyle(.secondary)
                        }
                        if let sourceName = item.sourceName {
                            Text(sourceName).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("T3 候选消息").font(.headline)
                        if item.candidates.isEmpty { Text("当前没有可选消息").foregroundStyle(.secondary) }
                        ForEach(item.candidates) { candidate in
                            Button {
                                target = candidate.id
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: target == candidate.id ? "largecircle.fill.circle" : "circle")
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(date(candidate.at)).font(.caption).foregroundStyle(.secondary)
                                        Text(candidate.text.isEmpty ? "截图消息" : candidate.text)
                                            .lineLimit(target == candidate.id ? nil : 4)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding(5)
                                .background(target == candidate.id ? Color.accentColor.opacity(0.13) : .clear,
                                            in: RoundedRectangle(cornerRadius: 5))
                            }.buttonStyle(.plain)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.frame(height: 300)
            HStack {
                if item.digest == nil {
                    Button("选择原图…") { chooseImage() }.disabled(item.evidence.isEmpty)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if item.restoreAllowed {
                    Button("恢复原消息…") { confirmRestore = true }.disabled(preview == nil)
                }
                Button("补到选中的消息") { apply(nil, target, false) }
                    .disabled(target == nil || preview == nil)
            }
        }
        .padding(20).frame(width: 690)
        .task {
            do {
                let item = self.item
                let data = try await blocking(.utility) { try SyncService().inboundImagePreview(item) }
                preview = data.flatMap { NSImage(data: $0) }
                if item.digest != nil && preview == nil { previewError = "暂时无法显示原图，请重新核对。" }
            } catch { previewError = error.localizedDescription }
        }
        .alert("恢复带截图的原消息？", isPresented: $confirmRestore) {
            Button("恢复到原会话") { apply(nil, nil, true) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("把显示的 Codex 原消息及截图补入同一条 T3 会话的历史位置。")
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.prompt = "选取原图"
        if panel.runModal() == .OK, let file = panel.url { apply(file, nil, false) }
    }
}
