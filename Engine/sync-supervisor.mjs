import { execFile, spawn } from 'node:child_process';
import { existsSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname, isAbsolute, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { setTimeout as delay } from 'node:timers/promises';
import { promisify } from 'node:util';
import { pathToFileURL } from 'node:url';
import { StandbyMonitor } from './sync-standby.mjs';

const run = promisify(execFile);
const guard = JSON.parse(process.env.CODEX_T3_SYNC_GUARD ?? 'null');
if (!Array.isArray(guard) || guard.length !== 5 || !guard.every((value) => typeof value === 'string')) {
  throw new Error('后台启动校验配置不完整。');
}
const [validator, home, , port, payload] = guard;
const support = join(home, 'Library/Application Support/Codex T3 Sync');
if (![validator, home, payload].every(isAbsolute) || process.env.CODEX_T3_SYNC_CONFIG !== join(support, 'sync.json')) {
  throw new Error('后台启动配置目录不一致。');
}
const stateFile = join(support, 'worker-process.json');
const base = join(home, '.t3');
const binary = join(support, 'runtime/apps/server/dist/bin.mjs');
const preload = pathToFileURL(join(payload, 'launch-worker.mjs')).href;
const startupFailure = join(support, 'worker-startup.json');
const monitor = new StandbyMonitor(base, support, process.env.CODEX_T3_SYNC_CONFIG);
const idleBeforeStandbyMs = 30000;
const handoffGraceMs = 10000;
const heartbeatIntervalMs = 10000;
let worker;
let standby;
let stopping = false;
let failures = 0;
let retryAt = 0;
let passiveRetries = 0;
let rejectedInput;
let observerCheckedAt = null;
let heartbeatWrittenAt = 0;
let sampling;
let t3DesktopPID = null;

function writeState(mode, workerPID, lastWorkerPID, handoff = false) {
  const temporary = stateFile + '.' + process.pid;
  heartbeatWrittenAt = Date.now();
  try {
    writeFileSync(temporary, JSON.stringify({ supervisorPID: process.pid, workerPID, mode, lastWorkerPID,
      observerCheckedAt, handoff }) + '\n', { mode: 0o600 });
    renameSync(temporary, stateFile);
  } catch (error) {
    process.stderr.write('无法保存同步后台状态（' + (error.code ?? 'unknown') + '）。\n');
  }
}

function launchInput() {
  const configuration = process.env.CODEX_T3_SYNC_CONFIG;
  let config = '';
  let app = dirname(dirname(dirname(process.execPath)));
  try {
    config = readFileSync(configuration, 'utf8');
    const specified = JSON.parse(config).t3Application;
    if (typeof specified === 'string' && isAbsolute(specified)) app = specified;
  } catch {}
  const fingerprints = [join(app, 'Contents/Info.plist'), join(app, 'Contents/Resources/app.asar'),
    join(support, 'runtime-manifest.json'), validator, process.execPath].map((path) => {
    try {
      const info = statSync(path, { bigint: true });
      return [info.dev, info.ino, info.size, info.mtimeNs].join(':');
    } catch (error) { return error.code ?? 'unknown'; }
  });
  return JSON.stringify([config, fingerprints]);
}

async function sampleMonitor() {
  sampling ??= monitor.sample().finally(() => { sampling = undefined; });
  let timeout;
  try {
    return await Promise.race([sampling, new Promise((_, reject) => {
      timeout = setTimeout(() => reject(new Error('The synchronization observer timed out')), 3500);
    })]);
  } finally {
    clearTimeout(timeout);
  }
}

function findT3DesktopPID(stdout) {
  for (const line of stdout.split('\n')) {
    const processRow = /^\s*(\d+)\s+(.*)$/.exec(line);
    if (!processRow) continue;
    const [, pid, command] = processRow;
    if (!command.startsWith(process.execPath)) continue;
    const argumentsAfterExecutable = command.slice(process.execPath.length);
    // The same executable also hosts the sync workers and T3's Electron helpers.
    if (argumentsAfterExecutable === '' || /^ -psn_\d+_\d+$/.test(argumentsAfterExecutable)) return pid;
  }
  return null;
}

async function t3IsOpen() {
  const options = { timeout: 2500, maxBuffer: 4 * 1024 * 1024 };
  if (t3DesktopPID !== null) {
    // Check the full command for this single PID each time, including after PID reuse.
    const result = await run('/bin/ps', ['-ww', '-p', t3DesktopPID, '-o', 'pid=,command='], options)
      .catch((error) => {
        if (error.code === 1 && !error.stderr) return null; // ps exits 1 after the process has gone.
        throw error;
      });
    if (result && findT3DesktopPID(result.stdout) === t3DesktopPID) return true;
    t3DesktopPID = null;
  }
  const { stdout } = await run('/bin/ps', ['-ww', '-axo', 'pid=,command='], options);
  t3DesktopPID = findT3DesktopPID(stdout);
  return t3DesktopPID !== null;
}

function hasUnfinishedT3Work() {
  let db;
  try {
    db = new DatabaseSync(join(base, 'userdata/statev2.sqlite'), { readOnly: true });
    db.exec('PRAGMA busy_timeout = 50');
    return Boolean(db.prepare(`
      SELECT EXISTS(SELECT 1 FROM orchestration_v2_projection_runs
        WHERE status IN ('preparing', 'starting', 'running', 'waiting'))
        OR EXISTS(SELECT 1 FROM orchestration_v2_projection_provider_threads
          WHERE json_array_length(payload_json, '$.pendingBackgroundTasks') > 0) AS busy
    `).get().busy);
  } catch {
    return true;
  } finally {
    db?.close();
  }
}

function start(mode, waking) {
  const serve = ['serve', '--base-dir', base, '--host', '127.0.0.1', '--port', port, '--no-browser', '--log-level', 'warn'];
  const offline = ['codex-sync-offline', '--base-dir', base, '--log-level', 'warn'];
  const child = spawn(process.execPath, ['--import', preload, binary, ...(mode === 'online' ? serve : offline)], {
    stdio: ['ignore', 'inherit', 'inherit', 'ipc'],
    env: { ...process.env, CODEX_T3_SYNC_STANDBY: '1' },
  });
  const startedAt = Date.now();
  const entry = { child, mode, startedAt, idleSince: waking?.idleSince ?? startedAt,
    lastChangeAt: waking?.lastChangeAt, stopping: false, park: null, input: launchInput() };
  worker = entry;
  standby = undefined;
  writeState(mode, child.pid);
  child.on('message', async (message) => {
    if (worker !== entry || message?.channel !== 'codex-sync-standby' || !Number.isSafeInteger(message.id)) return;
    if (message.type === 'begin') entry.park = null;
    let response;
    try {
      const result = await monitor.request(message);
      if (worker === entry && !entry.stopping && entry.mode === 'offline' && message.type === 'finish') {
        const { lastChangeAt, park } = message.result;
        if ((lastChangeAt ?? 0) > (entry.lastChangeAt ?? entry.startedAt)) {
          entry.idleSince = Date.now();
          passiveRetries = 0;
        }
        entry.lastChangeAt = lastChangeAt;
        entry.park = result === null ? null : { generation: result, waiting: park.waiting };
      }
      response = { ok: true, result };
    } catch {
      response = { ok: false };
    }
    if (child.connected) child.send({ channel: message.channel, id: message.id, ...response }, () => {});
  });
  const ended = (reason) => {
    if (worker !== entry) return;
    clearTimeout(entry.stopTimer);
    worker = undefined;
    if (entry.stopping && entry.standby && !stopping) {
      standby = { ...entry.standby, lastWorkerPID: child.pid };
      writeState('standby', null, child.pid);
      return;
    }
    writeState(mode, null);
    if (entry.stopping) return;
    // A refused startup validation needs a new configuration or explicit retry.
    // Repeatedly launching the same failed worker can repeat a macOS prompt.
    if (reason === 0 && existsSync(startupFailure)) {
      rejectedInput = entry.input;
      retryAt = Infinity;
      return;
    }
    failures = Date.now() - entry.startedAt >= 30000 ? 0 : failures + 1;
    retryAt = Date.now() + Math.min(30000, 1000 * 2 ** failures);
    process.stderr.write(`同步进程退出（${mode}，${reason}），后台将重试。\n`);
  };
  child.once('error', (error) => ended(error.code ?? 'spawn'));
  child.once('exit', (code, signal) => ended(signal ?? code));
}

function stop(park) {
  if (worker === undefined || worker.stopping) return;
  worker.stopping = true;
  worker.standby = park;
  const entry = worker;
  if (park === undefined && !stopping) writeState(entry.mode, entry.child.pid, undefined, true);
  worker.child.kill('SIGTERM');
  entry.stopTimer = setTimeout(() => {
    if (worker !== entry || entry.child.exitCode !== null || entry.child.signalCode !== null) return;
    process.stderr.write('旧同步进程交接超时，结束该进程后将核对写入记录。\n');
    entry.child.kill('SIGKILL');
  }, handoffGraceMs).unref();
}

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    stopping = true;
    stop();
  });
}

let desired = 'offline';
let wasOpen = false;
while (!stopping || worker !== undefined) {
  if (!stopping) {
    try {
      const open = await t3IsOpen();
      const draining = worker?.mode === 'online' && !open && !wasOpen && hasUnfinishedT3Work();
      const next = open || wasOpen || draining ? 'online' : 'offline';
      wasOpen = open;
      if (rejectedInput !== undefined && launchInput() !== rejectedInput) {
        rejectedInput = undefined;
        retryAt = 0;
        failures = 0;
        rmSync(startupFailure, { force: true });
      }
      if (next !== desired) {
        if (rejectedInput === undefined) {
          retryAt = 0;
          failures = 0;
          rmSync(startupFailure, { force: true });
        }
        passiveRetries = 0;
        standby = undefined;
        desired = next;
      }
      if (worker !== undefined && worker.mode !== desired) stop();
      if (!stopping && worker === undefined && !standby && Date.now() >= retryAt) start(desired);
      let generation;
      try {
        generation = await sampleMonitor();
        observerCheckedAt = Date.now();
        if (standby && !worker && observerCheckedAt - heartbeatWrittenAt >= heartbeatIntervalMs) {
          writeState('standby', null, standby.lastWorkerPID);
        }
      } catch (error) {
        // Wake the worker to diagnose a failed observer while it was in standby.
        if (!stopping && standby && worker === undefined && Date.now() >= retryAt) start(desired, standby);
        throw error;
      }
      if (!stopping && desired === 'offline') {
        if (worker === undefined && Date.now() >= retryAt) {
          if (!standby || generation !== standby.generation || Date.now() >= standby.retryAt) start(desired, standby);
        } else if (worker?.mode === 'offline' && worker.park?.generation === generation &&
            Date.now() - worker.idleSince >= idleBeforeStandbyMs) {
          const nextAttempt = worker.park.waiting ? Date.now() + Math.min(60000, 10000 * 2 ** Math.min(3, passiveRetries++)) : Infinity;
          if (!worker.park.waiting) passiveRetries = 0;
          stop({ generation, retryAt: nextAttempt, idleSince: worker.idleSince, lastChangeAt: worker.lastChangeAt });
        }
      }
    } catch (error) {
      process.stderr.write(`无法检查 T3 运行状态（${error.code ?? 'unknown'}）。\n`);
    }
  }
  await delay(stopping ? 100 : 900);
}
await monitor.close().catch(() => {});
rmSync(stateFile, { force: true });
