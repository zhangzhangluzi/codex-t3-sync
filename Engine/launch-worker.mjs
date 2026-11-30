import { spawnSync } from 'node:child_process';
import { closeSync, constants, openSync } from 'node:fs';
import { rm } from 'node:fs/promises';
import { dirname, isAbsolute, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DatabaseSync } from 'node:sqlite';

// Preload inside the installed T3 executable so its macOS permission identity stays intact.
const configuration = process.env.CODEX_T3_SYNC_CONFIG;
if (process.connected) process.once('disconnect', () => process.kill(process.pid, 'SIGTERM'));
let startupFailure;
let lock;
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
  closeSync(descriptor);
  lock = new DatabaseSync(lockPath);
  try {
    lock.exec('PRAGMA busy_timeout = 0; BEGIN EXCLUSIVE');
  } catch (error) {
    if (error.errcode === 5) throw new Error('已有同步后台正在使用此目录。');
    throw error;
  }
  process.once('exit', () => lock.close());

  const result = spawnSync(validator,
    ['--validate-worker', home, label, port, payload, process.execPath, ...process.argv.slice(1)],
    { encoding: 'utf8', timeout: 15000, maxBuffer: 65536 });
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
  const report = startupFailure ?? (typeof configuration === 'string' && isAbsolute(configuration)
    ? join(dirname(configuration), 'worker-startup.json') : undefined);
  if (report) {
    // Keep the application copy available for startup errors. On a successful launch
    // only the validated runtime copy of this module needs to be loaded.
    await import('./codex-sync-source.mjs')
      .then(({ writeCodexSyncState }) => writeCodexSyncState(report, JSON.stringify({ message, occurredAt: Date.now() }) + '\n'))
      .catch(() => {});
  }
  process.stderr.write(message + '\n');
  process.exit(0);
}
