from pathlib import Path
import json
import os
import re
import shutil
import struct
import sys

root = Path(__file__).resolve().parent
runtime = root / 'runtime/apps/server/dist'
archive = (Path(sys.argv[1]) if len(sys.argv) > 1 else Path('/Applications/T3 Code (Beta).app')) / 'Contents/Resources/app.asar'

# Read every server module through one handle, so all patches come from the same archive.
with archive.open('rb') as bundled:
    header = struct.unpack('<4I', bundled.read(16))
    entry = json.loads(bundled.read(header[3]))
    for part in ('apps', 'server', 'dist'):
        entry = entry['files'][part]
    module_bytes = {}
    for name, item in entry['files'].items():
        if not name.endswith('.mjs') or 'files' in item or 'link' in item or item.get('unpacked'):
            continue
        bundled.seek(8 + header[1] + int(item['offset']))
        module_bytes[name] = bundled.read(item['size'])
        if len(module_bytes[name]) != item['size']:
            raise ValueError(f'T3 server module {name} is incomplete')
module_texts = {}


def module_text(name):
    if name not in module_texts:
        module_texts[name] = module_bytes[name].decode('utf-8')
    return module_texts[name]


def bundled_module(prefix, marker):
    matches = [(runtime / name, module_text(name)) for name in sorted(module_bytes)
               if name.startswith(prefix) and marker in module_text(name)]
    if len(matches) != 1:
        raise ValueError(f'T3 server layout changed for {prefix!r}: {len(matches)} matching modules')
    return matches[0]


# Bundler-numbered names (layer$92, provide$1, ...) are reassigned by every T3 build.
# Each one the patches reference is resolved through import/export aliases to its
# definition, which must still have the recorded shape.
EXPECTED_BINDINGS = {
    'runtimeLayer-': {
        'String$2': r'= /\*#__PURE__\*/ make\(string\);',
        'optionalKey': r':optionalKey = .*optionalKey\$\d+\(schema\.ast\)',
        'gen$1': r':gen = gen\$\d+;',
        'tap$1': r':tap = tap\$\d+;',
        'logWarning$1': r'logWithLevel\$\d+\("Warn"\)',
        'fail': r'exitFail = \(e\) => exitFailCause\(causeFail\(e\)\)',
        'never': r'callback\$\d+\(constVoid\)',
        'succeed': r'exitSucceed = ',
        'mergeAll': r':mergeAll = \(\.\.\.layers\) => fromBuildMemo\(',
        'layerProjectService': r':layerProjectService = .*\bprovide\(',
        'layerEventSink': r':layerEventSink = ',
        'layerProjectionMaintenanceProvided': r':layerProjectionMaintenanceProvided = ',
        'layer$92': r'= effect\(ProjectionStoreV2,',
        'layer$93': r'= effect\(EffectOutboxV2,',
        'layer$98': r'= succeed\$\d+\(IdAllocatorV2,',
        'layer$86': r'= effect\(ThreadCommandExecutor,',
        'layer$27': r'= effect\(ProviderSessionRuntimeRepository,',
        'ProjectService': r'"t3/project/ProjectService"',
        'ProjectionStoreV2': r'"t3/orchestration-v2/ProjectionStore/ProjectionStoreV2"',
        'EventSinkV2': r'"t3/orchestration-v2/EventSink/EventSinkV2"',
        'IdAllocatorV2': r'/IdAllocator/IdAllocatorV2"',
        'ProviderSessionRuntimeRepository': r'"t3/persistence/ProviderSessionRuntime/ProviderSessionRuntimeRepository"',
        'ThreadCommandExecutor': r'"t3/orchestration-v2/ThreadCommandExecutor"',
        'planThreadDeletion': r'fn\("ThreadDeletion\.planThreadDeletion"\)',
        'ServerSettingsService': r'"t3/serverSettings/ServerSettingsService"',
        'OrchestratorCommandPreviouslyRejectedError': r'TaggedError\(\)\("OrchestratorCommandPreviouslyRejectedError"',
        'commandThreadId': r':commandThreadId\(command\)',
    },
    'WorkflowStore-': {},
    'server-': {
        'suspend': r'op: "Suspend"',
        'succeed': r'exitSucceed = ',
        'fail$2': r'exitFail = \(e\) => exitFailCause\(causeFail\(e\)\)',
        'die': r'= \(defect\) => exitDie\(defect\)',
        'map$2': r'dual\(2, \(self, f\) => new ContImpl\(self, mapCont, f\)\)',
        'promise': r'evaluate\(signal\)\.then',
        'some': r'= \(value\) => new SomeImpl\(value\)',
        'none': r':none = \(\) => none\$\d+;',
        'isDelegatedTaskThread': r'DELEGATED_TASK_THREAD_PREFIX',
        'decodeCodexResumeMetadata': r':decodeCodexResumeMetadata = decodeUnknownEffect\(',
    },
    'binCli-': {
        'make$1': r':make\$1 = \(name, config, handler\) =>',
        'unlisted': r':unlisted = \(self\) => makeCommand\(',
        'withHandler': r':withHandler = .*dual\(2, \(self, handler\) => makeCommand\(',
        'fn': r'"Effect\.fn"',
        'resolveCliAuthConfig': r':resolveCliAuthConfig = \(flags, cliLogLevel',
        'LogLevel': r':LogLevel = .*Setting\("log-level"\)',
        'succeed$3': r'succeedContext\(make\$\d+\(arguments\[0\], arguments\[1\]\)\)',
        'MinimumLogLevel': r'Reference\("effect/References/MinimumLogLevel"',
        'gen': r':gen = gen\$\d+;',
        'fail': r'exitFail = \(e\) => exitFailCause\(causeFail\(e\)\)',
        'acquireServerOwnership': r'fn\("acquireServerOwnership"\)',
        'provide$1': r':provide = provide\$\d+;.*dual\(\(args\) => isEffect\$\d+\(args\[0\]\)',
        'provide$2': r'dual\(2, \(self, that\) => provideWith\(self, that, identity\)\)',
        'provideMerge': r':provideMerge = .*merge\$\d+\(that, self\)',
        'promise': r'evaluate\(signal\)\.then',
        'scoped': r'scopeMakeUnsafe\(\)',
        'mergeAll': r':mergeAll = \(\.\.\.layers\) => fromBuildMemo\(',
        'makeProjectCliRuntimeLayer': r':makeProjectCliRuntimeLayer = \(layerProjectService\) =>',
        'layerRuntime': r':layerRuntime = ',
        'projectLocationFlags': r':projectLocationFlags = \{ baseDir: ',
        'layer$5': r'= effect\(ProcessRunner,',
        'layer$6': r'fiber\.getRef\(Fetch\)',
        'layer$7': r'= \(config\) => succeed\$\d+\(ServerConfig,',
        'layer$14': r'= effect\(WorkspacePaths,',
    },
}
NUMBERED = re.compile(r'(?<![\w$])[A-Za-z_]\w*\$\d+(?![\w$])')
TOP_LEVEL = r'^(?:export )?(?:const|let|var|class|(?:async )?function\*?) '
IMPORTS = re.compile(r'^import \{([^}]*)\} from "\./([^"]+)";', re.M)
EXPORTS = re.compile(r'^export \{([^}]*)\};?', re.M)


def specifiers(clause):
    for specifier in clause.split(','):
        parts = [part.strip() for part in specifier.split(' as ')]
        if parts[0]:
            yield parts[0], parts[-1]


def resolve_binding(module, name, depth=0):
    """Follow imports, re-exports and `const a = b;` aliases to the definition."""
    if depth > 8 or module not in module_bytes:
        return None
    text = module_text(module)
    label = module.split('-')[0] + ':'
    found = re.search(TOP_LEVEL + re.escape(name) + r'(?![\w$])', text, re.M)
    if found:
        definition = text[found.end():found.end() + 400]
        hop = label + name + definition
        alias = re.match(r'\s*=\s*([A-Za-z_$][\w$]*);', definition)
        if alias:
            rest = resolve_binding(module, alias.group(1), depth + 1)
            return [hop] + rest if rest else None
        return [hop]
    for clause in IMPORTS.finditer(text):
        for exported, local in specifiers(clause.group(1)):
            if local != name:
                continue
            source = clause.group(2)
            if source not in module_bytes:
                return None
            for exports in EXPORTS.finditer(module_text(source)):
                for inner, alias in specifiers(exports.group(1)):
                    if alias == exported:
                        rest = resolve_binding(source, inner, depth + 1)
                        return [label + 'import ' + name] + rest if rest else None
            return None
    return None


class Patch:
    def __init__(self, prefix, marker):
        self.prefix = prefix
        self.target, self.original = bundled_module(prefix, marker)
        self.source = self.original
        self.header = ''
        self.inserted = []
        self.insertions = []

    def replace_once(self, old, new):
        if self.source.count(old) != 1:
            raise ValueError(f'T3 server layout changed near {old[:70]!r}')
        self.source = self.source.replace(old, new, 1)
        self.inserted.append((old, new))

    def insert_before(self, anchor, text):
        # Larger additions are placed after every anchor replacement, so anchors
        # are only ever matched against T3's own code.
        self.insertions.append((anchor, text))

    def prepend(self, imports):
        self.header += imports

    def verify(self):
        expected = EXPECTED_BINDINGS[self.prefix]
        added = ''.join(text for _, text in self.insertions)
        declared = set(re.findall(TOP_LEVEL + r'([A-Za-z_$][\w$]*)', added, re.M))
        referenced = set(NUMBERED.findall(added))
        for old, new in self.inserted:
            referenced |= set(NUMBERED.findall(new)) - set(NUMBERED.findall(old))
        unknown = sorted(referenced - declared - set(expected))
        if unknown:
            raise ValueError(f'{self.target.name}: the patch references bundler-numbered names without a '
                             f'recorded expectation in apply-sync.py: {", ".join(unknown)}')
        for name, shape in expected.items():
            chain = resolve_binding(self.target.name, name)
            if chain is None:
                raise ValueError(f'T3 server layout changed: {self.target.name} no longer defines {name!r}, '
                                 'which the sync patch references')
            if not re.search(shape, '\n'.join(chain), re.S):
                found = chain[-1].split('\n', 1)[0][:120]
                raise ValueError(f'T3 server layout changed: {name!r} in {self.target.name} now refers to '
                                 f'{found!r}; expected a definition matching {shape!r}')

    def finish(self):
        self.verify()
        positions = []
        for anchor, text in self.insertions:
            if self.source.count(anchor) != 1:
                raise ValueError(f'T3 server layout changed near {anchor[:70]!r}')
            positions.append((self.source.index(anchor), text))
        source = self.source
        for position, text in sorted(positions, key=lambda item: item[0], reverse=True):
            source = source[:position] + text + source[position:]
        if self.header:
            first, rest = source.split('\n', 1)
            source = first + '\n' + self.header + rest
        return source


current = None


def begin(prefix, marker):
    global current
    current = Patch(prefix, marker)
    return current


def replace_once(old, new):
    current.replace_once(old, new)


runtime_patch = begin('runtimeLayer-', 'const scanner = yield* AgentSessionScanner;')
target = runtime_patch.target
asset_module, asset_source = bundled_module('WorkflowStore-', 'function createDeterministicAttachmentId(')
asset_exports = []
for name in ('createDeterministicAttachmentId', 'chatAttachmentStableKey', 'attachmentRelativePath'):
    matches = re.findall(r'\b' + name + r' as ([$\w]+)', asset_source)
    if len(matches) != 1:
        raise ValueError(f'T3 attachment export changed for {name}')
    asset_exports.append(f'{matches[0]} as sync_{name}')
runtime_patch.prepend('import { join as syncJoinPath } from "node:path";\n' +
          'import { CodexChangeMonitor, CodexHistoryReader, createCodexStandbyBridge, hashSyncKey, '
          'missingMessages, readCodexSyncConfig, '
          'codexDesktopWorkspaceRoot, codexSyncNamedProjectRoot, newT3ProjectFolderIdentity, openNewCodexDesktopProject, '
          'codexDirectoryChanging, codexDirectoryMatches, '
          'readCodexDesktopProjectRoots, readCodexSyncControls, readCodexSyncLastChange, '
          'readCodexReviewRequests, finishCodexReviewRequest, deletedConversationBackupTimes, pruneDeletedConversationBackups, '
          'codexProjectContainsDirectory, resolveProjectAssignmentTarget, setCodexThreadLookup, '
          'isOrcaBotWorkspace, readOrcaBotConversation, resemblesOrcaBotKickoff, '
          'readT3TranscriptReceipts, t3TranscriptNativeId, t3TranscriptScreenshots, t3TranscriptTotals, writeT3TranscriptRollout, '
          'captureCodexInboundImage, checkCodexInboundImageFile, codexInboundImageId, codexInboundImageProof, codexImagePath, codexImageSourceStamp, '
          'codexHistoryImageRecovery, codexImageHistoryFiles, codexImageRolloutId, matchesLegacyCodexImageMessage, '
          'dropCodexImageCapture, dropSelectedCodexImage, readCodexImageCapture, readSelectedCodexImage, saveCodexImageCapture, '
          'persistCodexInboundImage, matchesCodexInboundImage, syncThreadTitle, watchT3DatabaseWrites, writeCodexSyncState } '
          'from "./codex-sync-source.mjs";\n' +
          'import { ' + ', '.join(asset_exports) + f' }} from "./{asset_module.name}";\n')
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
scanner = re.search(r'const make\$\d+ = gen\$1\(function\* \(\) \{\n\tconst scanner = yield\* AgentSessionScanner;', runtime_patch.source)
if scanner is None:
    raise ValueError('T3 agent-session scanner factory changed')
runtime_patch.insert_before(scanner[0], (root / 'codex-sync-integration.fragment').read_text() + '\n')
replace_once('\tconst ceiling = settingsService.managedPolicy?.limits?.maxRuntimeMode;\n'
             '\treturn {\n\t\timportRecentAgentThreads:',
             '\tconst ceiling = settingsService.managedPolicy?.limits?.maxRuntimeMode;\n'
             '\tconst projections = yield* ProjectionStoreV2;\n'
             '\tyield* startCodexHistorySync({ projections, projects, eventSink, idAllocator, runtimes, threadCommands, settingsService });\n'
             '\treturn {\n\t\timportRecentAgentThreads:')
replace_once('layerFromProviderInstanceRegistry, layer$86)));\nconst layerThreadManagementProvided',
             'layerFromProviderInstanceRegistry, layer$86, layer$92)));\nconst layerThreadManagementProvided')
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
runtime_patch.insert_before(anchor, '''
const layerOfflineCodexSync = mergeAll(layerProjectService, layerEventSink, layer$92, layer$93,
    layer$98, layer$86, layer$27, layerProjectionMaintenanceProvided);
''' + (root / 'codex-sync-offline.fragment').read_text() +
             '\nexport { layerOfflineCodexSync, runOfflineCodexSync };\n')
patched_runtime = runtime_patch.finish()

# Use the display projection for previously imported internal control lines.
# Historical cursors still refer to the original, unfiltered records.
projection_patch = begin('WorkflowStore-', 'function projectThreadProjectionForWire(projection)')
projection_target = projection_patch.target
projection_patch.prepend('import { hideMirroredDisplayMarkers, isHiddenMirroredDisplayItem, sharedT3ClientPath } '
                         'from "./codex-sync-source.mjs";\n')
replace_once('\tconst bundledClient = resolve(join(import.meta.dirname, "client"));',
             '\tif (sharedT3ClientPath !== undefined) return sharedT3ClientPath;\n'
             '\tconst bundledClient = resolve(join(import.meta.dirname, "client"));')
replace_once('function projectThreadProjectionForWire(projection) {\n',
             'function projectThreadProjectionForWire(projection) {\n'
             '\tprojection = hideMirroredDisplayMarkers(projection);\n')
replace_once('\t\t\titems: rows,\n\t\t\tnextCursor: bounded.hasMoreHistory ? bounded.nextCursor : page.nextCursor,',
             '\t\t\titems: rows.filter((row) => !isHiddenMirroredDisplayItem(row.item)),\n'
             '\t\t\tnextCursor: bounded.hasMoreHistory ? bounded.nextCursor : page.nextCursor,')

patched_projection = projection_patch.finish()

server_patch = begin('server-', 'const resumeNativeThread = fn("CodexAdapterV2.resumeNativeThread")')
server_target = server_patch.target
server_patch.prepend('import { codexThreadLookup, isManagedCodexProvider, sharedT3ClientAsset } from "./codex-sync-source.mjs";\n')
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
patched_server = server_patch.finish()

cli_patch = begin('binCli-', 'const makeProjectCliRuntimeLayer =')
cli_target = cli_patch.target
cli_entry = 'const makeCli = ({ cloudEnabled = hasCloudPublicConfig }'
cli_patch.insert_before(cli_entry, '''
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
''')
replace_once('\n\tthreadCommand,', '\n\tthreadCommand,\n\tofflineCodexSyncCommand,')
patched_cli = cli_patch.finish()

# Every module is patched and checked before any output is written.
outputs = [(runtime / 'codex-sync-source.mjs', (root / 'codex-sync-source.mjs').read_bytes()),
           (target, patched_runtime.encode()), (projection_target, patched_projection.encode()),
           (server_target, patched_server.encode()), (cli_target, patched_cli.encode())]
for path, data in outputs:
    temporary = path.with_name(path.name + '.patching')
    temporary.write_bytes(data)
    os.replace(temporary, path)
