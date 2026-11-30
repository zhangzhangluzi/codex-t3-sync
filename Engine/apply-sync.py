from pathlib import Path
import json
import re
import shutil
import struct
import sys

root = Path(__file__).resolve().parent
runtime = root / 'runtime/apps/server/dist'
archive = (Path(sys.argv[1]) if len(sys.argv) > 1 else Path('/Applications/T3 Code (Beta).app')) / 'Contents/Resources/app.asar'

def bundled_module(prefix, marker):
    with archive.open('rb') as bundled:
        header = struct.unpack('<4I', bundled.read(16))
        entry = json.loads(bundled.read(header[3]))
        for part in ('apps', 'server', 'dist'):
            entry = entry['files'][part]
        matches = []
        for name, item in entry['files'].items():
            if not name.startswith(prefix) or not name.endswith('.mjs'):
                continue
            bundled.seek(8 + header[1] + int(item['offset']))
            contents = bundled.read(item['size']).decode('utf-8')
            if marker in contents:
                matches.append((runtime / name, contents))
        if len(matches) != 1:
            raise ValueError(f'T3 server layout changed for {prefix!r}: {len(matches)} matching modules')
        return matches[0]

target, source = bundled_module('runtimeLayer-', 'const scanner = yield* AgentSessionScanner;')

def replace_once(old, new):
    global source
    if source.count(old) != 1:
        raise ValueError(f'T3 server layout changed near {old[:70]!r}')
    source = source.replace(old, new, 1)

entry, body = source.split('\n', 1)
asset_module, asset_source = bundled_module('WorkflowStore-', 'function createDeterministicAttachmentId(')
asset_exports = []
for name in ('createDeterministicAttachmentId', 'chatAttachmentStableKey', 'attachmentRelativePath'):
    matches = re.findall(r'\b' + name + r' as ([$\w]+)', asset_source)
    if len(matches) != 1:
        raise ValueError(f'T3 attachment export changed for {name}')
    asset_exports.append(f'{matches[0]} as sync_{name}')
source = (entry + '\nimport { join as syncJoinPath } from "node:path";\n' +
          'import { CodexChangeMonitor, CodexHistoryReader, createCodexStandbyBridge, hashSyncKey, '
          'missingMessages, readCodexSyncConfig, '
          'codexDesktopWorkspaceRoot, codexSyncNamedProjectRoot, newT3ProjectFolderIdentity, openNewCodexDesktopProject, '
          'codexDirectoryChanging, codexDirectoryMatches, '
          'readCodexDesktopProjectRoots, readCodexSyncControls, readCodexSyncLastChange, '
          'readCodexReviewRequests, finishCodexReviewRequest, '
          'codexProjectContainsDirectory, resolveProjectAssignmentTarget, setCodexThreadLookup, '
          'isOrcaBotWorkspace, readOrcaBotConversation, resemblesOrcaBotKickoff, '
          'readT3TranscriptReceipts, t3TranscriptNativeId, t3TranscriptScreenshots, t3TranscriptTotals, writeT3TranscriptRollout, '
          'captureCodexInboundImage, checkCodexInboundImageFile, codexInboundImageId, codexInboundImageProof, codexImagePath, codexImageSourceStamp, '
          'codexHistoryImageRecovery, codexImageHistoryFiles, codexImageRolloutId, matchesLegacyCodexImageMessage, '
          'dropCodexImageCapture, dropSelectedCodexImage, readCodexImageCapture, readSelectedCodexImage, saveCodexImageCapture, '
          'persistCodexInboundImage, matchesCodexInboundImage, syncThreadTitle, watchT3DatabaseWrites, writeCodexSyncState } '
          'from "./codex-sync-source.mjs";\n' +
          'import { ' + ', '.join(asset_exports) + f' }} from "./{asset_module.name}";\n' + body)
replace_once('const V2ThreadStartParams = Struct({\n',
             'const V2ThreadStartParams = Struct({\n\tprojectId: optionalKey(String$2),\n')
replace_once('function messageEvents(input) {\n\tconst ordinal = input.index + 1;\n'
             '\tconst suffix = String(input.index).padStart(6, "0");\n'
             '\tconst messageId = MessageId$2.make(`${input.threadId}:${suffix}`);\n'
             '\tconst turnItemId = TurnItemId.make(`${IMPORT_EVENT_PREFIX}:turn-item:${input.threadId}:${suffix}`);',
             'function messageEvents(input) {\n\tconst ordinal = input.index + 1;\n'
             '\tconst suffix = input.codexItemKey ?? String(input.index).padStart(6, "0");\n'
             '\tconst eventPrefix = input.codexItemKey ? "codex-sync" : IMPORT_EVENT_PREFIX;\n'
             '\tconst messageId = MessageId$2.make(input.codexItemKey ? `${input.threadId}:codex-sync:${suffix}` : `${input.threadId}:${suffix}`);\n'
             '\tconst turnItemId = TurnItemId.make(`${eventPrefix}:turn-item:${input.threadId}:${suffix}`);')
replace_once('id: EventId.make(`${IMPORT_EVENT_PREFIX}:message:${input.threadId}:${suffix}`),',
             'id: EventId.make(`${eventPrefix}:message:${input.threadId}:${suffix}`),')
replace_once('\t\ttext: input.message.text,\n\t\tattachments: [],\n\t\tstreaming: false,',
             '\t\ttext: input.message.text,\n\t\tattachments: input.message.attachments ?? [],\n\t\tstreaming: false,')
replace_once('\t\tinputIntent: "turn_start",\n\t\ttext: input.message.text,\n\t\tattachments: []\n\t} : {',
             '\t\tinputIntent: "turn_start",\n\t\ttext: input.message.text,\n\t\tattachments: input.message.attachments ?? []\n\t} : {')
scanner = re.search(r'const make\$\d+ = gen\$1\(function\* \(\) \{\n\tconst scanner = yield\* AgentSessionScanner;', source)
if scanner is None:
    raise ValueError('T3 agent-session scanner factory changed')
replace_once(scanner[0], (root / 'codex-sync-integration.fragment').read_text() + '\n' + scanner[0])
replace_once('\tconst ceiling = settingsService.managedPolicy?.limits?.maxRuntimeMode;\n'
             '\treturn {\n\t\timportRecentAgentThreads:',
             '\tconst ceiling = settingsService.managedPolicy?.limits?.maxRuntimeMode;\n'
             '\tyield* startCodexHistorySync({ orchestrator, projects, eventSink, idAllocator, runtimes, threadCommands, settingsService });\n'
             '\treturn {\n\t\timportRecentAgentThreads:')
replace_once('\t\tif (isSome(existingReceipt)) return yield* replayCommandReceipt(command, existingReceipt.value);\n'
             '\t\tif ((yield* DispatchModeLimit) !== void 0) {',
             '\t\tif (isSome(existingReceipt)) return yield* replayCommandReceipt(command, existingReceipt.value);\n'
             '\t\tif (codexDirectoryCommands.has(command.type)) {\n'
             '\t\t\tconst primary = commandThreadId(command);\n'
             '\t\t\tconst provider = command.modelSelection?.instanceId;\n'
             '\t\t\tfor (const threadId of new Set([primary, command.sourceThreadId, ...sideChatIds].filter(Boolean))) {\n'
             '\t\t\t\tconst conflict = yield* mapDispatchError(command)(checkCodexThreadDirectory(threadId, threadId === primary ? provider : undefined,\n'
             '\t\t\t\t\tthreadId === primary && (command.type === "thread.create" || command.type === "message.dispatch")));\n'
             '\t\t\t\tif (conflict !== null) return yield* new OrchestratorCommandPreviouslyRejectedError({\n'
             '\t\t\t\t\tcommandId: command.commandId, commandType: command.type, detail: conflict\n'
             '\t\t\t\t});\n'
             '\t\t\t}\n'
             '\t\t}\n'
             '\t\tif ((yield* DispatchModeLimit) !== void 0) {')
replace_once('\t\tif (!(yield* projectionStore.canStartQueuedRun(threadId))) return;',
             '\t\tif (!(yield* projectionStore.canStartQueuedRun(threadId))) return;\n'
             '\t\tif ((yield* checkCodexThreadDirectory(threadId)) !== null) return;')
# The local project sync can also set the managed folder shown by T3's New Project action.
replace_once('\tconst namedProjectsRoot = path.resolve(config.baseDir, "projects");',
             '\tconst namedProjectsRoot = readCodexSyncConfig()?.t3NewProjectsRoot ?? path.resolve(config.baseDir, "projects");')
replace_once('\tconst claimNamedFolder = fn("ManagedProjectFolders.claimNamedFolder")(function* (name) {\n'
             '\t\tyield* fileSystem.makeDirectory(namedProjectsRoot,',
             '\tconst claimNamedFolder = fn("ManagedProjectFolders.claimNamedFolder")(function* (name) {\n'
             '\t\tconst selectedRoot = codexSyncNamedProjectRoot(namedProjectsRoot);\n'
             '\t\tyield* fileSystem.makeDirectory(selectedRoot,')
replace_once('\t\t\tfolder: namedProjectsRoot,', '\t\t\tfolder: selectedRoot,')
replace_once('path.join(namedProjectsRoot, attempt === 1 ? folderName',
             'path.join(selectedRoot, attempt === 1 ? folderName')
replace_once('folder: path.join(namedProjectsRoot, folderName),',
             'folder: path.join(selectedRoot, folderName),')
replace_once('\t\tnamedProjectsRoot,\n\t\tcreateNamedProject',
             '\t\tget namedProjectsRoot() {\n'
             '\t\t\ttry { return codexSyncNamedProjectRoot(namedProjectsRoot); } catch { return namedProjectsRoot; }\n'
             '\t\t},\n\t\tcreateNamedProject')
replace_once('\t\tconst workspaceRoot = yield* claimNamedFolder(input.name);',
             '\t\tconst workspaceRoot = yield* claimNamedFolder(input.name);\n'
             '\t\tconst syncCreatedFolderIdentity = newT3ProjectFolderIdentity(workspaceRoot);')
replace_once('\t\t\t\tcommandId: CommandId.make(`named-project:${id}`),',
             '\t\t\t\tcommandId: CommandId.make(syncCreatedFolderIdentity === null ? `named-project:${id}` : '
             '`named-project:${id}:${syncCreatedFolderIdentity}`),')
# Release a shared Codex writer through the normal, generation-checked idle unload.
replace_once('\t\tconst fiber = yield* sleep(millis(idleTimeoutFor(entry.runtime))).pipe(andThen(unloadIdleThread({\n'
             '\t\t\tproviderSessionId,\n\t\t\tthreadId: pending.threadId,\n\t\t\tproviderThreadId,\n\t\t\tgeneration\n',
             '\t\tconst localCodexHandoff = codexSupportsLocalHandoff(pending.providerThread);\n'
             '\t\tconst delay = localCodexHandoff ? Math.min(1500, idleTimeoutFor(entry.runtime)) : idleTimeoutFor(entry.runtime);\n'
             '\t\tconst fiber = yield* sleep(millis(delay)).pipe(andThen(unloadIdleThread({\n'
             '\t\t\tproviderSessionId,\n\t\t\tthreadId: pending.threadId,\n\t\t\tproviderThreadId,\n'
             '\t\t\tgeneration,\n\t\t\tlocalCodexHandoff\n')
replace_once('entry.runtime.hasPendingBackgroundWorkForThread(pending.providerThread).pipe(catchCause(() => succeed(false)))',
             'entry.runtime.hasPendingBackgroundWorkForThread(pending.providerThread).pipe(catchCause(() => succeed(input.localCodexHandoff === true)))')
replace_once('\t\t\tif (child === "awaiting_delivery") return { retryAfterMs: idleTimeoutFor(entry.runtime) };',
             '\t\t\tif (child === "awaiting_delivery" || (input.localCodexHandoff === true && child === "ready")) '
             'return { retryAfterMs: idleTimeoutFor(entry.runtime) };')
replace_once('\t\t\treturn yield* unloadIdleThread(input);',
             '\t\t\treturn yield* unloadIdleThread({ ...input, localCodexHandoff: false });')

anchor = '\n//# sourceMappingURL='
replace_once(anchor, '''
const layerOfflineCodexSync = mergeAll(layerProjectService, layerEventSink, layer$92, layer$93,
    layer$98, layer$86, layer$27, layerProjectionMaintenanceProvided);
''' + (root / 'codex-sync-offline.fragment').read_text() +
             '\nexport { layerOfflineCodexSync, runOfflineCodexSync };\n' + anchor)
patched_runtime = source

# Use the display projection for previously imported internal control lines.
# Historical cursors still refer to the original, unfiltered records.
projection_target, source = bundled_module('WorkflowStore-', 'function projectThreadProjectionForWire(projection)')
entry, body = source.split('\n', 1)
source = (entry + '\nimport { hideMirroredDisplayMarkers, isHiddenMirroredDisplayItem, sharedT3ClientPath } '
          'from "./codex-sync-source.mjs";\n' + body)
replace_once('\tconst bundledClient = resolve(join(import.meta.dirname, "client"));',
             '\tif (sharedT3ClientPath !== undefined) return sharedT3ClientPath;\n'
             '\tconst bundledClient = resolve(join(import.meta.dirname, "client"));')
replace_once('function projectThreadProjectionForWire(projection) {\n',
             'function projectThreadProjectionForWire(projection) {\n'
             '\tprojection = hideMirroredDisplayMarkers(projection);\n')
replace_once('\t\t\titems: rows,\n\t\t\tnextCursor: bounded.hasMoreHistory ? bounded.nextCursor : page.nextCursor,',
             '\t\t\titems: rows.filter((row) => !isHiddenMirroredDisplayItem(row.item)),\n'
             '\t\t\tnextCursor: bounded.hasMoreHistory ? bounded.nextCursor : page.nextCursor,')

patched_projection = source

server_target, source = bundled_module('server-', 'const resumeNativeThread = fn("CodexAdapterV2.resumeNativeThread")')
entry, body = source.split('\n', 1)
source = entry + '\nimport { codexThreadLookup, isManagedCodexProvider, sharedT3ClientAsset } from "./codex-sync-source.mjs";\n' + body
# A repaired attachment can change in place while its signed URL is still valid.
replace_once('\t\t\tpath: attachmentPath,\n\t\t\t...claims.download ?',
             '\t\t\tpath: attachmentPath,\n\t\t\tcacheControl: "private, no-store",\n\t\t\t...claims.download ?')
replace_once('function assetResponseHeaders(filePath, options) {\n\tconst base = {\n\t\t"Cache-Control": "private, max-age=3600",',
             'function assetResponseHeaders(filePath, options) {\n\tconst base = {\n\t\t"Cache-Control": options?.cacheControl ?? "private, max-age=3600",')
replace_once('const openStaticFile = fn("openStaticFile")(function* (filePath) {\n',
             'const openStaticFile = fn("openStaticFile")(function* (filePath) {\n'
             '\tconst shared = sharedT3ClientAsset(filePath);\n'
             '\tif (shared === null) return null;\n'
             '\tif (shared !== undefined) return {\n'
             '\t\tfile: { readAlloc: (count) => promise(() => shared.read(count)).pipe(map$2((bytes) =>\n'
             '\t\t\tbytes.length > 0 ? some(bytes) : none())) },\n'
             '\t\tinfo: { type: "File", size: shared.size, mtime: some(shared.mtime) }\n'
             '\t};\n')
replace_once(
    '\t\t\tconst resumeNativeThread = fn("CodexAdapterV2.resumeNativeThread")',
    '\t\t\tconst lookupCodexThread = (threadId, cwd, nativeId, forceNew) => suspend(() => {\n'
    '\t\t\t\tif (threadId == null || isDelegatedTaskThread(threadId)) return succeed(undefined);\n'
    '\t\t\t\tif (codexThreadLookup !== undefined) return codexThreadLookup(threadId, adapterOptions.instanceId, cwd, nativeId, forceNew);\n'
    '\t\t\t\treturn isManagedCodexProvider(adapterOptions.instanceId)\n'
    '\t\t\t\t\t? fail$2(new Error("Codex T3 Sync 正在校验会话配对，请稍后重试。")) : succeed(undefined);\n'
    '\t\t\t});\n'
    '\t\t\tconst resumeNativeThread = fn("CodexAdapterV2.resumeNativeThread")')
replace_once(
    'andThen(all([mcpSessions.read(threadInput.threadId), readStdioMcpServers(threadInput.runtimePolicy.cwd)])), '
    'flatMap(([mcpSession, stdioMcpServers]) => client.request("thread/start", {',
    'andThen(all([mcpSessions.read(threadInput.threadId), readStdioMcpServers(threadInput.runtimePolicy.cwd), '
    'lookupCodexThread(threadInput.threadId, threadInput.runtimePolicy.cwd, undefined, threadInput.forceNewNativeThread)])), '
    'flatMap(([mcpSession, stdioMcpServers, destination]) => {\n'
    '\t\t\t\t\tconst params = {')
replace_once(
    '\t\t\t\t\t...isDelegatedTaskThread(threadInput.threadId) ? { threadSource: "subagent" } : {}\n'
    '\t\t\t\t})), tap((response) => {',
    '\t\t\t\t\t...isDelegatedTaskThread(threadInput.threadId) ? { threadSource: "subagent" } : {}\n'
    '\t\t\t\t\t};\n'
    '\t\t\t\t\tif (destination?.threadId !== undefined) {\n'
    '\t\t\t\t\t\treturn client.raw.request("thread/resume", { ...params, threadId: destination.threadId, excludeTurns: true })\n'
    '\t\t\t\t\t\t\t.pipe(tap(decodeCodexResumeMetadata), flatMap((response) => response.thread.id === destination.threadId\n'
    '\t\t\t\t\t\t\t\t? succeed(response) : die(new Error("Codex returned a different conversation than the reserved ID"))));\n'
    '\t\t\t\t\t}\n'
    '\t\t\t\t\treturn client.request("thread/start", params);\n'
    '\t\t\t\t}), tap((response) => {')
replace_once(
    '\t\t\t\t\tconst appThreadId = threadInput.threadId ?? threadInput.providerThread.appThreadId;\n'
    '\t\t\t\t\tif (appThreadId != null) appThreadByNativeThread.set(nativeThreadId, appThreadId);',
    '\t\t\t\t\tconst appThreadId = threadInput.threadId ?? threadInput.providerThread.appThreadId;\n'
    '\t\t\t\t\tif (threadInput.providerThread.ownerNodeId === null) {\n'
    '\t\t\t\t\t\tyield* lookupCodexThread(appThreadId, threadInput.runtimePolicy?.cwd, nativeThreadId);\n'
    '\t\t\t\t\t}\n'
    '\t\t\t\t\tif (appThreadId != null) appThreadByNativeThread.set(nativeThreadId, appThreadId);')
patched_server = source

cli_target, source = bundled_module('binCli-', 'const makeProjectCliRuntimeLayer =')
cli_entry = 'const makeCli = ({ cloudEnabled = hasCloudPublicConfig }'
replace_once(cli_entry, '''
const offlineCodexSyncCommand = make$1("codex-sync-offline", { ...projectLocationFlags }).pipe(
    unlisted,
    withHandler(fn("codex-sync-offline")(function* (flags) {
        if (process.env.CODEX_T3_SYNC_OFFLINE !== "1") return yield* fail(new Error("The sync worker is not enabled."));
        const config = yield* resolveCliAuthConfig(flags, yield* LogLevel);
        const logLevel = succeed$3(MinimumLogLevel, config.logLevel);
        return yield* gen(function* () {
            yield* acquireServerOwnership(config.serverRuntimeStatePath).pipe(provide$1(layer$5));
            const { runOfflineCodexSync, layerOfflineCodexSync } = yield* promise(() => import("./''' + target.name + '''"));
            return yield* runOfflineCodexSync.pipe(provide$1(makeProjectCliRuntimeLayer(layerOfflineCodexSync).pipe(
                provide$2(layer$7(config)), provide$2(logLevel)
            )));
        }).pipe(scoped, provide$1(mergeAll(layerRuntime, layer$14).pipe(
            provideMerge(layer$6), provideMerge(layer$7(config)), provide$2(logLevel)
        )));
    }))
);
''' + cli_entry)
replace_once('\n\tthreadCommand,', '\n\tthreadCommand,\n\tofflineCodexSyncCommand,')

shutil.copy2(root / 'codex-sync-source.mjs', runtime)
target.write_text(patched_runtime)
projection_target.write_text(patched_projection)
server_target.write_text(patched_server)
cli_target.write_text(source)
