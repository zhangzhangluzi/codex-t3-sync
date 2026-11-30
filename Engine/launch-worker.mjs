import { spawnSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { closeSync, constants, fstatSync, fsyncSync, lstatSync, openSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { rm } from 'node:fs/promises';
import { dirname, isAbsolute, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DatabaseSync } from 'node:sqlite';

// Preload inside the installed T3 executable so its macOS permission identity stays intact.
const configuration = process.env.CODEX_T3_SYNC_CONFIG;
if (process.connected) process.once('disconnect', () => process.kill(process.pid, 'SIGTERM'));
// The supervisor retries a temporary startup failure with backoff (EX_TEMPFAIL).
const transientExitCode = 75;
let startupFailure;
let lock;

class TransientStartupError extends Error {}

function busy(error) {
  const code = Number(error?.errcode) & 0xff;
  return code === 5 || code === 6; // SQLITE_BUSY, SQLITE_LOCKED
}

function writeReport(path, text) {
  const temporary = `${path}.${randomUUID()}.tmp`;
  let descriptor = openSync(temporary, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
  try {
    writeFileSync(descriptor, text);
    fsyncSync(descriptor);
    closeSync(descriptor);
    descriptor = undefined;
    renameSync(temporary, path);
  } finally {
    if (descriptor !== undefined) closeSync(descriptor);
    rmSync(temporary, { force: true });
  }
}

try {
  const guard = JSON.parse(process.env.CODEX_T3_SYNC_GUARD ?? 'null');
  delete process.env.CODEX_T3_SYNC_GUARD;
  if (!Array.isArray(guard) || guard.length !== 5 || !guard.every((argument) => typeof argument === 'string') ||
      !isAbsolute(guard[0]) || !isAbsolute(guard[1])) {
    throw new Error('后台启动校验配置不完整。');
  }
  const [validator, home, label, port, payload] = guard;
  const support = join(home, 'Library/Application Support/Codex T3 Sync');
  if (configuration !== join(support, 'sync.json')) throw new Error('后台启动配置目录不一致。');
  startupFailure = join(support, 'worker-startup.json');

  const lockPath = join(support, '.worker-instance.sqlite');
  const descriptor = openSync(lockPath, constants.O_CREAT | constants.O_RDWR | constants.O_NOFOLLOW, 0o600);
  try {
    const opened = fstatSync(descriptor);
    try {
      lock = new DatabaseSync(lockPath);
    } catch (error) {
      if (busy(error)) throw new TransientStartupError('已有同步后台正在使用此目录。');
      throw error;
    }
    // SQLite opens the lock by name; it must still be the regular file checked above.
    const current = lstatSync(lockPath);
    if (!opened.isFile() || !current.isFile() || current.dev !== opened.dev || current.ino !== opened.ino) {
      throw new Error('同步后台的实例锁文件无效。');
    }
  } finally {
    closeSync(descriptor);
  }
  try {
    lock.exec('PRAGMA busy_timeout = 0; BEGIN EXCLUSIVE');
  } catch (error) {
    if (busy(error)) throw new TransientStartupError('已有同步后台正在使用此目录。');
    throw error;
  }
  process.once('exit', () => lock.close());

  const result = spawnSync(validator,
    ['--validate-worker', home, label, port, payload, process.execPath, ...process.argv.slice(1)],
    { encoding: 'utf8', timeout: 15000, maxBuffer: 65536 });
  // A validator that timed out, was interrupted or could not be started for lack of
  // resources has not refused this launch.
  if (result.error?.code === 'ETIMEDOUT' || result.error?.code === 'EAGAIN' ||
      (result.status === null && result.signal !== null)) {
    throw new TransientStartupError('同步后台启动校验暂时未完成，稍后自动重试。');
  }
  if (result.status !== 0) throw new Error(result.stderr?.trim() || '无法验证 T3 后台及同步组件。');
  const { loginSession, clientArchivePath, clientArchiveSHA256 } = JSON.parse(result.stdout);
  delete process.env.CODEX_T3_SYNC_OFFLINE;
  if (process.argv[2] === 'codex-sync-offline') process.env.CODEX_T3_SYNC_OFFLINE = '1';
  delete process.env.CODEX_T3_SYNC_LOGIN_SESSION;
  if (loginSession) process.env.CODEX_T3_SYNC_LOGIN_SESSION = loginSession;
  if (clientArchivePath) {
    const engine = await import(pathToFileURL(join(support, 'runtime/apps/server/dist/codex-sync-source.mjs')).href);
    await engine.useSharedT3Client(clientArchivePath, clientArchiveSHA256);
  }
  await rm(startupFailure, { force: true });
} catch (error) {
  const message = error instanceof Error ? error.message : '同步后台启动校验失败。';
  const transient = error instanceof TransientStartupError;
  const report = startupFailure ?? (typeof configuration === 'string' && isAbsolute(configuration)
    ? join(dirname(configuration), 'worker-startup.json') : undefined);
  if (report) {
    try {
      writeReport(report, JSON.stringify({ message, occurredAt: Date.now(), ...(transient ? { transient: true } : {}) }) + '\n');
    } catch {}
  }
  process.stderr.write(message + '\n');
  process.exit(transient ? transientExitCode : 0);
}
