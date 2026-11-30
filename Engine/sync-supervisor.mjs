import { execFile, spawn } from 'node:child_process';
import { closeSync, ftruncateSync, openSync, readFileSync, readSync, rmSync, statSync, writeSync } from 'node:fs';
import { dirname, isAbsolute, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { setTimeout as delay } from 'node:timers/promises';
import { promisify } from 'node:util';
import { pathToFileURL } from 'node:url';
import { StandbyMonitor, writeStateFile } from './sync-standby.mjs';

const run = promisify(execFile);
// launch-worker.mjs exits with EX_TEMPFAIL for a startup failure that is worth retrying.
const transientExitCode = 75;

// A launch configuration that cannot be used does not improve by restarting. Report it
// and exit successfully, so launchd's KeepAlive does not restart the job every few seconds.
function refuseConfiguration(message) {
  const configuration = process.env.CODEX_T3_SYNC_CONFIG;
  if (typeof configuration === 'string' && isAbsolute(configuration)) {
    try {
      writeStateFile(join(dirname(configuration), 'worker-startup.json'),
        JSON.stringify({ message, occurredAt: Date.now() }) + '\n');
    } catch {}
  }
  process.stderr.write(message + '\n');
  process.exit(0);
}

let guard = null;
try { guard = JSON.parse(process.env.CODEX_T3_SYNC_GUARD ?? 'null'); } catch {}
if (!Array.isArray(guard) || guard.length !== 5 || !guard.every((value) => typeof value === 'string')) {
  refuseConfiguration('后台启动校验配置不完整。');
}
const [validator, home, , port, payload] = guard;
const support = join(home, 'Library/Application Support/Codex T3 Sync');
if (![validator, home, payload].every(isAbsolute) || process.env.CODEX_T3_SYNC_CONFIG !== join(support, 'sync.json')) {
  refuseConfiguration('后台启动配置目录不一致。');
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
// Temporary startup failures in a row. A cause that keeps returning is reported instead of retried forever.
let transientFailures = 0;
const transientFailureLimit = 10;
let retryAt = 0;
let passiveRetries = 0;
let rejectedInput;
let observerCheckedAt = null;
let heartbeatWrittenAt = 0;
let sampling;
let t3DesktopPID = null;
let reaping;
let unfinishedWorkUnreadableSince = null;
const unreadableWorkLimitMs = 5 * 60 * 1000;
// launchd appends the background's output to this log. Past 256 MB only its newest 32 MB are kept.
const logFile = join(support, 'server-startup.log');
const logLimitBytes = 256 * 1024 * 1024;
const logKeptBytes = 32 * 1024 * 1024;
let logCheckedAt = 0;

function capLog() {
  if (Date.now() - logCheckedAt < 60000) return;
  logCheckedAt = Date.now();
  let fd;
  try {
    const size = statSync(logFile).size;
    if (size <= logLimitBytes) return;
    fd = openSync(logFile, 'r+');
    const tail = Buffer.alloc(logKeptBytes);
    const read = readSync(fd, tail, 0, logKeptBytes, size - logKeptBytes);
    // Start at a whole line. Writers use O_APPEND, so they continue after the kept part.
    const kept = Buffer.concat([
      Buffer.from(`[${new Date().toISOString()}] 日志超过 256 MB，已删除较早的内容。\n`),
      tail.subarray(tail.subarray(0, read).indexOf(10) + 1, read),
    ]);
    ftruncateSync(fd, 0);
    writeSync(fd, kept, 0, kept.length, 0);
  } catch (error) {
    if (error.code !== 'ENOENT') process.stderr.write('无法整理同步日志（' + (error.code ?? 'unknown') + '）。\n');
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

function writeState(mode, workerPID, lastWorkerPID, handoff = false) {
  heartbeatWrittenAt = Date.now();
  try {
    writeStateFile(stateFile, JSON.stringify({ supervisorPID: process.pid, workerPID, mode, lastWorkerPID,
      observerCheckedAt, handoff }) + '\n');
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

// The same executable also runs scripts in Node mode: this supervisor, the sync
// workers and T3's own server. Those always name a script or a Node loader option.
const nodeModeArguments = /(?:^| )(?:--import|--require|-r|--eval|-e|--print|-p|--loader|--experimental-loader|--type)(?:[ =]|$)|\.[cm]?js(?: |$)/;

function findT3DesktopPID(stdout) {
  for (const line of stdout.split('\n')) {
    const processRow = /^\s*(\d+)\s+(.*)$/.exec(line);
    if (!processRow) continue;
    const [, pid, command] = processRow;
    if (!command.startsWith(process.execPath) || Number(pid) === process.pid || Number(pid) === worker?.child.pid) continue;
    const argumentsAfterExecutable = command.slice(process.execPath.length);
    if (argumentsAfterExecutable === '' || /^ -psn_\d+_\d+$/.test(argumentsAfterExecutable)) return pid;
    // The app opened with extra arguments, e.g. from a terminal or with `open --args`.
    if (argumentsAfterExecutable.startsWith(' ') && !nodeModeArguments.test(argumentsAfterExecutable)) return pid;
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
    const busy = Boolean(db.prepare(`
      SELECT EXISTS(SELECT 1 FROM orchestration_v2_projection_runs
        WHERE status IN ('preparing', 'starting', 'running', 'waiting'))
        OR EXISTS(SELECT 1 FROM orchestration_v2_projection_provider_threads
          WHERE json_array_length(payload_json, '$.pendingBackgroundTasks') > 0) AS busy
    `).get().busy);
    unfinishedWorkUnreadableSince = null;
    return busy;
  } catch {
    // Keep serving while the state is briefly unreadable, but not indefinitely
    // after T3 has closed.
    unfinishedWorkUnreadableSince ??= Date.now();
    return Date.now() - unfinishedWorkUnreadableSince < unreadableWorkLimitMs;
  } finally {
    db?.close();
  }
}

function readStartupFailure() {
  try {
    return JSON.parse(readFileSync(startupFailure, 'utf8'));
  } catch (error) {
    return error.code === 'ENOENT' ? null : {};
  }
}

// Stop an unresponsive worker together with every process it started, such as
// Codex app servers and transcript lock holders. The worker stays in this job's
// process group, so launchd still ends all of them when the job itself stops.
async function killWorkerTree(entry) {
  const root = entry.child.pid;
  try { process.kill(root, 'SIGSTOP'); } catch {}
  const tree = [];
  try {
    const { stdout } = await run('/bin/ps', ['-axo', 'pid=,ppid='], { timeout: 2500, maxBuffer: 4 * 1024 * 1024 });
    const children = new Map();
    for (const line of stdout.split('\n')) {
      const row = /^\s*(\d+)\s+(\d+)\s*$/.exec(line);
      if (!row) continue;
      const [pid, parent] = [Number(row[1]), Number(row[2])];
      if (!children.has(parent)) children.set(parent, []);
      children.get(parent).push(pid);
    }
    for (let index = 0, pending = [root]; index < pending.length; index++) {
      for (const child of children.get(pending[index]) ?? []) {
        if (child === process.pid || pending.includes(child)) continue;
        pending.push(child);
        tree.push(child);
      }
    }
  } catch {}
  if (entry.child.exitCode === null && entry.child.signalCode === null) entry.child.kill('SIGKILL');
  for (const pid of tree) {
    try { process.kill(pid, 'SIGKILL'); } catch {}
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
    const failure = reason === 0 || reason === transientExitCode ? readStartupFailure() : null;
    const transient = reason === transientExitCode || failure?.transient === true;
    // A refused startup validation needs a new configuration or explicit retry.
    // Repeatedly launching the same failed worker can repeat a macOS prompt.
    if (failure !== null && !transient) {
      rejectedInput = entry.input;
      retryAt = Infinity;
      return;
    }
    transientFailures = transient ? transientFailures + 1 : 0;
    if (transientFailures >= transientFailureLimit) {
      transientFailures = 0;
      try {
        writeStateFile(startupFailure, JSON.stringify({ occurredAt: Date.now(), message: (failure?.message ??
          '同步后台启动校验暂时未完成。') + '已连续重试 ' + transientFailureLimit + ' 次仍未成功，不再自动重试。可以点「更新同步组件」再试。' }) + '\n');
      } catch {}
      rejectedInput = entry.input;
      retryAt = Infinity;
      return;
    }
    failures = Date.now() - entry.startedAt >= 30000 ? 0 : failures + 1;
    // A temporary startup failure, such as a busy instance lock, is retried more patiently.
    retryAt = Date.now() + Math.min(transient ? 60000 : 30000, 1000 * 2 ** failures);
    process.stderr.write(`同步进程退出（${mode}，${reason}），后台将重试。\n`);
  };
  // After a successful spawn, 'error' reports a failed signal or message, not an exit.
  child.on('error', (error) => {
    if (child.pid === undefined) ended(error.code ?? 'spawn');
    else process.stderr.write('同步进程通信失败（' + (error.code ?? 'unknown') + '）。\n');
  });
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
    // No replacement starts until the old worker's processes have been signalled.
    reaping = killWorkerTree(entry).finally(() => { reaping = undefined; });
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
while (!stopping || worker !== undefined || reaping !== undefined) {
  capLog();
  if (!stopping) {
    try {
      const open = await t3IsOpen();
      const checkingWork = worker?.mode === 'online' && !open && !wasOpen;
      // A read failure only counts toward the limit while T3 stays closed; an old one must not stop a later drain.
      if (!checkingWork) unfinishedWorkUnreadableSince = null;
      const draining = checkingWork && hasUnfinishedT3Work();
      const next = open || wasOpen || draining ? 'online' : 'offline';
      wasOpen = open;
      if (rejectedInput !== undefined && launchInput() !== rejectedInput) {
        rejectedInput = undefined;
        retryAt = 0;
        failures = 0;
        transientFailures = 0;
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
      if (!stopping && worker === undefined && !reaping && !standby && Date.now() >= retryAt) start(desired);
      let generation;
      try {
        generation = await sampleMonitor();
        observerCheckedAt = Date.now();
        if (standby && !worker && observerCheckedAt - heartbeatWrittenAt >= heartbeatIntervalMs) {
          writeState('standby', null, standby.lastWorkerPID);
        }
      } catch (error) {
        // Wake the worker to diagnose a failed observer while it was in standby.
        if (!stopping && standby && worker === undefined && !reaping && Date.now() >= retryAt) start(desired, standby);
        throw error;
      }
      if (!stopping && desired === 'offline') {
        if (worker === undefined && !reaping && Date.now() >= retryAt) {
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
