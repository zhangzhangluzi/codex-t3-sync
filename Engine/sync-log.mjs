import { randomUUID } from 'node:crypto';
import { constants } from 'node:fs';
import { open, rename, rm } from 'node:fs/promises';
import { Writable } from 'node:stream';

const logLimitBytes = 256 * 1024 * 1024;
const logKeptBytes = 32 * 1024 * 1024;

export function createSyncLog(path, limit = logLimitBytes, keep = logKeptBytes) {
  let file;
  let size = 0;
  const flags = constants.O_RDWR | constants.O_CREAT | constants.O_APPEND | constants.O_NOFOLLOW;

  async function rotate(banner, incoming) {
    const temporary = `${path}.${randomUUID()}.rotation`;
    let next = await open(temporary, flags | constants.O_EXCL, 0o600);
    try {
      const buffer = Buffer.allocUnsafe(64 * 1024);
      let start = Math.max(0, size - Math.max(0, Math.min(keep, limit - banner.length - incoming)));
      if (start > 0 && start < size) {
        const previousByte = await file.read(buffer, 0, 1, start - 1);
        if (previousByte.bytesRead === 1 && buffer[0] !== 10) {
          // Align to the first full line, retaining the raw tail when a single line fills it.
          for (let offset = start; offset < size;) {
            const { bytesRead } = await file.read(buffer, 0, Math.min(buffer.length, size - offset), offset);
            if (bytesRead === 0) throw new Error('Sync log changed during rotation');
            const line = buffer.subarray(0, bytesRead).indexOf(10);
            if (line !== -1) { start = offset + line + 1; break; }
            offset += bytesRead;
          }
        }
      }
      await next.writeFile(banner);
      for (let offset = start; offset < size;) {
        const { bytesRead } = await file.read(buffer, 0, Math.min(buffer.length, size - offset), offset);
        if (bytesRead === 0) throw new Error('Sync log changed during rotation');
        await next.writeFile(buffer.subarray(0, bytesRead));
        offset += bytesRead;
      }
      await next.sync();
      await rename(temporary, path);
      const previous = file;
      file = next;
      next = undefined;
      size = banner.length + size - start;
      await previous.close();
    } finally {
      if (next !== undefined) {
        try { await next.close(); } finally { await rm(temporary, { force: true }); }
      }
    }
  }

  async function append(chunk) {
    if (!file) {
      file = await open(path, flags, 0o600);
      size = (await file.stat()).size;
    }
    if (size + chunk.length > limit) {
      const banner = Buffer.from(`[${new Date().toISOString()}] 日志已轮转，保留最新内容。\n`).subarray(0, limit);
      chunk = chunk.subarray(Math.max(0, chunk.length - (limit - banner.length)));
      await rotate(banner, chunk.length);
    }
    await file.writeFile(chunk);
    size += chunk.length;
  }

  // Streams from the worker and diagnostics from the supervisor share one append queue.
  // The previous inode remains readable until the replacement is complete.
  return new Writable({
    write(chunk, _encoding, done) {
      append(chunk).then(() => done(), async (error) => {
        const previous = file;
        file = undefined;
        await previous?.close().catch(() => {});
        process.stderr.write('无法保存同步日志（' + (error.code ?? 'unknown') + '）。\n');
        done();
      });
    },
    final(done) {
      if (file) file.close().then(() => done(), done);
      else done();
    },
  });
}
