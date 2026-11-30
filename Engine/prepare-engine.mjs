import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { copyFile, mkdir, open, readFile, readdir, stat, writeFile } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { readT3ArchiveBytes, readT3ArchiveHeader } from './codex-sync-source.mjs';

// Electron's file system wrapper would otherwise treat app.asar as a directory.
process.noAsar = true;

const source = dirname(fileURLToPath(import.meta.url));
const destination = resolve(process.argv[2]);
const t3 = resolve(process.argv[3]);
const archive = join(t3, 'Contents/Resources/app.asar');
const manifest = JSON.parse(await readFile(join(source, 'manifest.json'), 'utf8'));

async function digest(path) {
  const hash = createHash('sha256');
  for await (const bytes of createReadStream(path)) hash.update(bytes);
  return hash.digest('hex');
}

async function digestHandle(file) {
  const hash = createHash('sha256');
  const buffer = Buffer.allocUnsafe(1024 * 1024);
  for (let position = 0;;) {
    const { bytesRead } = await file.read(buffer, 0, buffer.length, position);
    if (bytesRead === 0) return hash.digest('hex');
    hash.update(buffer.subarray(0, bytesRead));
    position += bytesRead;
  }
}

const run = promisify(execFile);
let t3Team;

async function signingTeam(path) {
  const { stderr } = await run('/usr/bin/codesign', ['-dv', path], { timeout: 15000 });
  return /^TeamIdentifier=([A-Z0-9]{10})$/m.exec(stderr)?.[1] ?? null;
}

// T3 signs its native modules after packing, so their bytes no longer match the
// archive hash. Such a file must carry a valid signature from T3's own team.
async function verifySignedNativeFile(path) {
  const handle = await open(path, 'r');
  let magic;
  try {
    const { bytesRead, buffer } = await handle.read(Buffer.alloc(4), 0, 4, 0);
    magic = bytesRead === 4 ? buffer.readUInt32BE(0) : 0;
  } finally {
    await handle.close();
  }
  if (![0xcffaedfe, 0xcafebabe].includes(magic)) return false;
  try {
    t3Team ??= await signingTeam(t3);
    await run('/usr/bin/codesign', ['--verify', '--strict', path], { timeout: 15000 });
    return t3Team !== null && await signingTeam(path) === t3Team;
  } catch {
    return false;
  }
}

if ((await readdir(destination)).length !== 0) throw new Error('同步组件暂存目录需要为空。');

// Hash and extract through one handle, so a T3 update that replaces app.asar
// during preparation cannot mix the verified archive with a different one.
const fd = await open(archive, 'r');
try {
  if (await digestHandle(fd) !== manifest.archiveSHA256) throw new Error('T3 应用构建与同步组件不匹配。');
  const { size, bodyOffset, files: entries } = await readT3ArchiveHeader(fd);
  async function extract(entry, segments) {
    if (manifest.shareT3Client && segments.join('/') === 'apps/server/dist/client') return;
    const output = join(destination, 'runtime', ...segments);
    if (!entry || entry.link !== undefined) throw new Error('T3 应用包含未识别的组件。');
    if (entry.files) {
      await mkdir(output, { recursive: true });
      for (const [name, child] of Object.entries(entry.files)) {
        if (name === '.' || name === '..' || name.includes('/')) throw new Error('应用文件名无效。');
        await extract(child, [...segments, name]);
      }
    } else {
      await mkdir(dirname(output), { recursive: true });
      if (entry.unpacked) {
        // Files outside app.asar are checked against the integrity hash in its verified header.
        const expected = entry.integrity;
        if (expected?.algorithm !== 'SHA256' || typeof expected.hash !== 'string') throw new Error('T3 应用包含未识别的组件。');
        await copyFile(join(archive + '.unpacked', ...segments), output);
        const copied = await stat(output);
        if ((copied.size !== entry.size || await digest(output) !== expected.hash) && !await verifySignedNativeFile(output)) {
          throw new Error('T3 应用文件校验失败。');
        }
        return;
      }
      const offset = Number(entry.offset);
      if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(entry.size) ||
          entry.size < 0 || offset + entry.size > size - bodyOffset) throw new Error('应用组件位置无效。');
      await writeFile(output, await readT3ArchiveBytes(fd, entry.size, bodyOffset + offset), { mode: entry.executable ? 0o755 : 0o644 });
    }
  }
  for (const parts of [['apps', 'server'], ['node_modules'], ['package.json'], ['pnpm-workspace.yaml']]) {
    let entry = { files: entries };
    for (const part of parts) entry = entry.files[part];
    await extract(entry, parts);
  }
} finally {
  await fd.close();
}
for (const [name, expected] of Object.entries(manifest.files)) {
  const file = join(destination, name);
  await mkdir(dirname(file), { recursive: true });
  await copyFile(join(name.startsWith('runtime/') ? join(source, 'Patches') : source, name), file);
  if (await digest(file) !== expected) throw new Error('同步组件校验失败。');
}
const helper = 'codex-sync-native';
await copyFile(join(source, helper), join(destination, helper));
if (await digest(join(destination, helper)) !== manifest.nativeHelperSHA256) throw new Error('同步组件校验失败。');
await copyFile(join(source, 'manifest.json'), join(destination, 'runtime-manifest.json'));
