import { createHash } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { copyFile, mkdir, open, readFile, readdir, writeFile } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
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

if ((await readdir(destination)).length !== 0) throw new Error('同步组件暂存目录需要为空。');
if (await digest(archive) !== manifest.archiveSHA256) throw new Error('T3 应用构建与同步组件不匹配。');

const fd = await open(archive, 'r');
try {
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
        await copyFile(join(archive + '.unpacked', ...segments), output);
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
for (const name of ['codex-sync-file-events', 'codex-sync-file-events.c']) {
  await copyFile(join(source, name), join(destination, name));
}
if (await digest(join(destination, 'codex-sync-file-events')) !== manifest.watcherSHA256) throw new Error('文件监听组件校验失败。');
await copyFile(join(source, 'manifest.json'), join(destination, 'runtime-manifest.json'));
