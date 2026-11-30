import { lstatSync, readFileSync, readdirSync, watch } from 'node:fs';
import { dirname, isAbsolute, join, relative } from 'node:path';
import {
  CodexDeletionEvents, codexDeletionWatchScope, codexDirectoryChanging, codexDirectoryMatches, codexImageRolloutId, readCodexSyncConfig,
  readCodexSyncControls, watchT3DatabaseWrites, writeCodexSyncState,
} from './codex-sync-source.mjs';

const rolloutPath = /^(sessions|archived_sessions)\/(?:[^/]+\/)*rollout-[^/]+\.jsonl$/;
const imageName = /^[a-z0-9_-]{1,180}\.[a-z0-9]{1,12}$/i;
const indexName = /^(state[_-]\d+|\.codex-global-state)\.sqlite$/;
const rolloutFileName = /^rollout-[^/]+-[0-9a-f]{8}-[0-9a-f-]{27}\.jsonl$/i;

function metadata(path) {
  try { return lstatSync(path, { bigint: true }); }
  catch (error) { if (error.code === 'ENOENT' || error.code === 'ENOTDIR') return null; throw error; }
}

function stamp(path) {
  const file = metadata(path);
  return file === null ? '' : `${file.dev}:${file.ino}:${file.size}:${file.mtimeNs}:${file.ctimeNs}`;
}

function entries(path) {
  try { return readdirSync(path, { withFileTypes: true }); }
  catch (error) { if (error.code === 'ENOENT' || error.code === 'ENOTDIR') return []; throw error; }
}

function archiveDays(sessions) {
  const children = (folder, pattern) => entries(folder).filter((entry) => entry.isDirectory() && pattern.test(entry.name))
    .map((entry) => join(folder, entry.name)).sort();
  return children(sessions, /^\d{4}$/).flatMap((year) => children(year, /^\d{2}$/)
    .flatMap((month) => children(month, /^\d{2}$/)));
}

// A persistent read-only observer reports commits. Closing a writer can rotate
// its WAL without changing the data version, so that handoff is not new work.
class DatabaseChange {
  constructor(path) { this.path = path; }

  read() {
    const file = metadata(this.path);
    const identity = file?.isFile() ? `${file.dev}:${file.ino}` : '';
    if (this.identity !== identity || !this.db) {
      this.close();
      this.identity = identity;
      this.db = identity ? watchT3DatabaseWrites(this.path) : null;
    }
    if (!identity) return '';
    const version = this.db?.version();
    if (version == null) return stamp(this.path) + ':' + stamp(this.path + '-wal');
    return identity + ':' + version;
  }

  close() {
    this.db?.close();
    this.db = null;
  }
}

export class StandbyMonitor {
  #events = new Map();
  #watched = new Map();
  #indexes = new Map();
  #tail = Promise.resolve();
  #lastProbe = 0;
  #signature;
  #hint = false;
  #config;
  #deletions;
  #deletionKey;
  #deletionGeneration;
  #rollouts = [];
  #known = new Set();
  #attachments = [];
  #inboundPaths = [];
  #imageHistoryIds = new Set();
  #imageHistory = [];
  #dayFolders = [];
  #folders = new Map();
  #nextTree = 0;
  #nextFolders = 0;
  #folderOffset = 0;
  #discovered = [];
  #deletionCopies = false;
  #journalDirty = false;
  #checked = 0;

  constructor(base, support, configuration) {
    this.configuration = configuration;
    this.support = support;
    this.userdata = join(base, 'userdata');
    this.attachmentsDir = join(this.userdata, 'attachments');
    this.t3Database = new DatabaseChange(join(this.userdata, 'statev2.sqlite'));
    this.journal = join(support, 'standby-journal.json');
    this.generation = 0;
    try {
      const record = JSON.parse(readFileSync(this.journal, 'utf8'));
      if (record.version === 1 && Number.isSafeInteger(record.observed) && record.observed >= 0) {
        this.generation = record.observed;
        if (Number.isSafeInteger(record.checked) && record.checked <= record.observed) this.#checked = record.checked;
      }
    } catch {
      // Every supervisor startup reconciles once against the authoritative sources.
    }
  }

  #queue(action) {
    const result = this.#tail.then(action);
    this.#tail = result.catch(() => {});
    return result;
  }

  #mark() {
    this.generation += 1;
    this.#journalDirty = true;
  }

  async #save() {
    if (!this.#journalDirty) return;
    await writeCodexSyncState(this.journal, JSON.stringify({
      version: 1, observed: this.generation, checked: this.#checked,
      configurationRevision: this.#config?.configurationRevision ?? null,
    }) + '\n');
    this.#journalDirty = false;
  }

  #watch(key, folder, accept, recursive = false) {
    if (this.#watched.get(key) === folder && this.#events.has(key)) return;
    this.#events.get(key)?.close();
    this.#events.delete(key);
    this.#watched.delete(key);
    if (!folder) return;
    try {
      const listener = watch(folder, { recursive }, (_event, name) => {
        if (name === null || accept(name)) this.#hint = true;
      });
      listener.on('error', () => {
        if (this.#events.get(key) !== listener) return;
        listener.close();
        this.#events.delete(key);
        this.#hint = true;
      });
      this.#events.set(key, listener);
      this.#watched.set(key, folder);
    } catch {
      // A missing directory or an unsupported notification source is polled.
    }
  }

  async #configure() {
    const revision = stamp(this.configuration);
    if (this.configStamp === revision) return;
    this.configStamp = revision;
    let config;
    try { config = readCodexSyncConfig(); } catch {}
    this.#config = config ?? null;
    this.#rollouts = [];
    this.#known.clear();
    this.#attachments = [];
    this.#inboundPaths = [];
    this.#imageHistoryIds.clear();
    this.#imageHistory = [];
    this.#dayFolders = [];
    this.#folders.clear();
    this.#nextTree = 0;
    this.#nextFolders = 0;
    this.#discovered = [];
    for (const index of this.#indexes.values()) index.close();
    this.#indexes.clear();
    await this.#closeDeletions();
    this.#signature = undefined;
    this.#mark();
  }

  async #closeDeletions() {
    const previous = this.#deletions;
    this.#deletions = undefined;
    this.#deletionKey = undefined;
    this.#deletionGeneration = undefined;
    this.#deletionCopies = false;
    await previous?.close();
  }

  async #deletionEvents(scope) {
    const config = this.#config;
    if (config === null || config.codexHome !== scope.home || codexDirectoryChanging(config) || !codexDirectoryMatches(config)) {
      throw new Error('The sync deletion scope is unavailable');
    }
    const current = readCodexSyncControls(config);
    const expected = codexDeletionWatchScope(current, scope.copies === true);
    if (expected?.floor !== scope.floor || expected.epoch !== scope.epoch) {
      throw new Error('The sync deletion activation window changed');
    }
    const key = JSON.stringify([config.configurationRevision, scope.home, scope.floor, scope.epoch]);
    if (this.#deletionKey !== key) {
      await this.#closeDeletions();
      this.#deletions = new CodexDeletionEvents({ ...config, deleteFromEventId: scope.floor, deletionEpoch: scope.epoch });
      this.#deletionKey = key;
      this.#deletionGeneration = 0;
    }
    this.#deletionCopies = scope.copies === true;
    return this.#deletions;
  }

  async #checkDeletions() {
    if (!this.#deletions) return;
    const config = this.#config;
    if (!codexDirectoryMatches(config) || codexDirectoryChanging(config)) {
      await this.#closeDeletions();
      return;
    }
    let controls;
    try { controls = readCodexSyncControls(config); } catch {}
    const scope = controls && codexDeletionWatchScope(controls, this.#deletionCopies);
    // Preserve the evidence already collected during a temporary settings fault.
    if (controls && (scope?.floor !== this.#deletions.config.deleteFromEventId ||
        scope.epoch !== this.#deletions.config.deletionEpoch)) {
      await this.#closeDeletions();
      return;
    }
    const { generation } = await this.#deletions.observe(controls?.deleteImportedSource ? controls.deleteImportedAfter : null);
    if (this.#deletionGeneration !== generation) {
      this.#deletionGeneration = generation;
      this.#mark();
    }
  }

  #discover(root) {
    const now = Date.now();
    if (root === null) {
      this.#folders.clear();
      this.#discovered = [];
      this.#nextTree = 0;
      return [];
    }
    const archived = join(root, 'archived_sessions');
    const current = new Date();
    const date = current.toISOString().slice(0, 10).split('-');
    const localDate = [current.getFullYear(), current.getMonth() + 1, current.getDate()]
      .map((value) => String(value).padStart(2, '0'));
    const sessions = join(root, 'sessions');
    const today = new Set([join(sessions, ...date), join(sessions, ...localDate)]);
    if (now >= this.#nextTree) {
      this.#dayFolders = archiveDays(sessions);
      this.#nextTree = now + (this.#imageHistoryIds.size > 0 ? 2600 : 12000);
      const available = new Set([archived, ...today, ...this.#dayFolders]);
      for (const folder of this.#folders.keys()) if (!available.has(folder)) this.#folders.delete(folder);
    }
    if (now >= this.#nextFolders) {
      this.#nextFolders = now + 1400;
      const days = this.#dayFolders;
      const batch = Math.min(days.length, Math.max(24, Math.ceil(days.length / 24)));
      const selected = new Set([archived, ...today, ...days.slice(-2)]);
      for (let i = 0; i < batch; i++) selected.add(days[(this.#folderOffset + i) % days.length]);
      this.#folderOffset = days.length ? (this.#folderOffset + batch) % days.length : 0;
      for (const folder of selected) {
        const revision = stamp(folder);
        if (this.#folders.get(folder)?.revision === revision) continue;
        const files = revision ? entries(folder).filter((entry) => entry.isFile() && rolloutFileName.test(entry.name))
          .map((entry) => join(folder, entry.name)) : [];
        this.#folders.set(folder, { revision, files });
      }
    }
    this.#discovered = [...this.#folders.values()].flatMap(({ files }) => files.filter((path) => !this.#known.has(path))).sort();
    return this.#discovered;
  }

  #pathsSignature() {
    const config = this.#config;
    const root = config && codexDirectoryMatches(config) ? config.codexHome : null;
    this.#watch('codex', root, (name) =>
      name === 'sessions' || name === 'archived_sessions' || rolloutPath.test(name) ||
      /^thread-writer-locks(?:\/[^/]+\.lock)?$/.test(name), true);
    this.#watch('attachments', this.attachmentsDir, (name) => imageName.test(name));
    this.#watch('support', this.support, (name) =>
      name === 'sync.json' || name === 'sync.json.directory-change' || name === 'application-preferences.json' || name === 'review-requests');
    this.#watch('controls', config ? dirname(config.controlsPath) : null,
      (name) => /^(state|sync\.json)\.controls(?:\.verified)?$/.test(name));
    this.#watch('reviews', config?.reviewRequestsPath, (name) => name.endsWith('.json'));
    const indexes = new Set();
    if (root) {
      for (const name of readdirSync(root)) if (indexName.test(name)) indexes.add(join(root, name));
    }
    for (const [path, index] of this.#indexes) {
      if (indexes.has(path)) continue;
      index.close();
      this.#indexes.delete(path);
    }
    for (const path of indexes) if (!this.#indexes.has(path)) this.#indexes.set(path, new DatabaseChange(path));
    const discovered = this.#discover(root);
    this.#imageHistory = discovered.flatMap((path) => {
      const id = codexImageRolloutId(path);
      if (!this.#imageHistoryIds.has(id)) return [];
      try { return [[id, path, stamp(path)]]; } catch { return [[id, path, 'unreadable']]; }
    });
    return [
      root, this.t3Database.read(), stamp(join(this.userdata, 'settings.json')), stamp(this.attachmentsDir),
      config && stamp(config.controlsPath), config && stamp(config.controlsPath + '.verified'), config && stamp(config.preferencesPath),
      config && stamp(config.reviewRequestsPath), config && stamp(config.directoryChangePath),
      root && stamp(join(root, 'sessions')), root && stamp(join(root, 'archived_sessions')),
      root && stamp(join(root, 'session_index.jsonl')), root && stamp(join(root, '.codex-global-state.json')),
      root && stamp(join(root, 'thread-writer-locks')),
      ...[...this.#indexes].map(([path, index]) => path + ':' + index.read()).sort(),
      ...this.#rollouts.map(stamp),
      ...this.#attachments.map((name) => stamp(join(this.attachmentsDir, name))),
      ...this.#inboundPaths.map((path) => { try { return stamp(path); } catch { return ''; } }),
      discovered, this.#imageHistory,
    ];
  }

  async #probe(force) {
    if (!force && !this.#hint && Date.now() - this.#lastProbe < 1500) return this.generation;
    this.#lastProbe = Date.now();
    await this.#configure();
    await this.#checkDeletions();
    const hinted = this.#hint;
    this.#hint = false;
    const signature = JSON.stringify(this.#pathsSignature());
    if (hinted || (this.#signature !== undefined && signature !== this.#signature)) this.#mark();
    this.#signature = signature;
    await this.#save();
    return this.generation;
  }

  sample(force = false) { return this.#queue(() => this.#probe(force)); }

  request(message) {
    return this.#queue(async () => {
      switch (message.type) {
        case 'begin': {
          const generation = await this.#probe(message.force === true);
          return { generation, discovered: this.#discovered, imageHistory: this.#imageHistory };
        }
        case 'finish': {
          const { rollouts, inventoryPaths, inboundPaths, imageHistoryIds, attachments, generation, park } = message.result;
          const root = this.#config?.codexHome;
          const validRollouts = (paths) => root ? paths.filter((path) =>
            typeof path === 'string' && rolloutPath.test(relative(root, path))) : [];
          if (Array.isArray(rollouts)) {
            this.#rollouts = [...new Set(validRollouts(rollouts))].sort();
          }
          if (Array.isArray(inventoryPaths)) this.#known = new Set(validRollouts(inventoryPaths));
          if (Array.isArray(attachments)) this.#attachments = [...new Set(attachments.filter((name) => imageName.test(name)))].sort();
          if (Array.isArray(inboundPaths)) this.#inboundPaths = [...new Set(inboundPaths.filter((path) =>
            typeof path === 'string' && path.length < 4096 && isAbsolute(path)))].sort();
          if (Array.isArray(imageHistoryIds)) {
            if (this.#imageHistoryIds.size === 0 && imageHistoryIds.length > 0) this.#nextTree = 0;
            this.#imageHistoryIds = new Set(imageHistoryIds.filter((id) =>
              typeof id === 'string' && /^[0-9a-f-]{36}$/.test(id)));
          }
          const observed = await this.#probe(park !== null);
          if (!park || observed !== generation) return null;
          if (this.#checked !== observed) {
            this.#checked = observed;
            this.#journalDirty = true;
            await this.#save();
          }
          return observed;
        }
        case 'deletionIdle':
          return (await (await this.#deletionEvents(message.scope)).observe(message.scope.copyFloor)).idle;
        case 'deletionPoll': {
          const events = await this.#deletionEvents(message.scope);
          const root = this.#config.codexHome;
          const origins = message.origins.filter(({ rollout }) => rolloutPath.test(relative(root, rollout)));
          const records = new Map(origins.map(({ native_id, rollout, inode }) =>
            [native_id, { rollout, inode, originator: 'T3 Code' }]));
          const pending = await events.poll(origins, records, message.scope.copyFloor);
          return { ready: events.ready, gap: events.gap,
            events: pending.map((event) => ({ ...event, id: event.id?.toString() ?? null })) };
        }
        case 'deletionCheckpoint': {
          const events = await this.#deletionEvents(message.scope);
          if (message.gap !== null) events.acknowledgeGap(message.gap);
          for (const event of message.acknowledged) {
            events.acknowledge({ ...event, id: event.id === null ? null : BigInt(event.id) });
          }
          await events.checkpoint();
          return null;
        }
        default:
          throw new Error('Unknown sync supervisor request');
      }
    });
  }

  close() {
    return this.#queue(async () => {
      for (const watcher of this.#events.values()) watcher.close();
      this.#events.clear();
      this.t3Database.close();
      for (const index of this.#indexes.values()) index.close();
      await this.#closeDeletions();
      await this.#save();
    });
  }
}
