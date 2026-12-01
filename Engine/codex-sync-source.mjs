import { execFile, spawn, spawnSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { constants, existsSync, lstatSync, readFileSync, realpathSync, statSync, watch } from 'node:fs';
import { copyFile, link, lstat, mkdir, mkdtemp, open, readdir, readFile, realpath, rename, rm, stat, unlink, writeFile } from 'node:fs/promises';
import { tmpdir, userInfo } from 'node:os';
import { basename, dirname, isAbsolute, join, relative, sep } from 'node:path';
import { createInterface } from 'node:readline';
import { createRequire } from 'node:module';
import { DatabaseSync } from 'node:sqlite';
import { fileURLToPath, pathToFileURL } from 'node:url';

const desktopProjectMappingKey = 'app-server-project-id-by-legacy-project-id-by-host';
const nativeThreadIdPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const legacyDirectoryPattern = /^\d+:\d+$/;
const stableDirectoryPattern = /^v2:([0-9a-f-]{36}):\d+:\d+:\d{1,9}$/;
const directoryProofs = new Map();
const reviewRequestName = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.json$/;
const reviewActions = new Set([
  'checkProject', 'repairProject', 'keepProject', 'retryTranscript',
  'recheckInboundImage', 'repairInboundImage', 'restoreHistory', 'forceContinue',
]);

export async function readT3ArchiveBytes(file, count, offset) {
  const data = Buffer.alloc(count);
  for (let cursor = 0; cursor < count;) {
    const chunk = await file.read(data, cursor, count - cursor, offset + cursor);
    if (!chunk.bytesRead) throw new Error('T3 应用文件不完整。');
    cursor += chunk.bytesRead;
  }
  return data;
}

export async function readT3ArchiveHeader(file) {
  const { size, mtime } = await file.stat();
  const header = await readT3ArchiveBytes(file, 16, 0);
  const length = header.readUInt32LE(12);
  const bodyOffset = 8 + header.readUInt32LE(4);
  if (!Number.isSafeInteger(size) || length > size - 16 || bodyOffset < 16 + length || bodyOffset > size) {
    throw new Error('T3 应用文件格式异常。');
  }
  const { files } = JSON.parse((await readT3ArchiveBytes(file, length, 16)).toString());
  return { files, size, mtime, bodyOffset };
}

export let sharedT3ClientPath;
let sharedClientArchive;

export async function useSharedT3Client(archivePath, expectedHash) {
  // Electron's normal open() extracts individual ASAR entries into temporary files.
  // Pin the verified archive and use positional reads for packed assets.
  const originalFS = createRequire(import.meta.url)('original-fs');
  const file = await originalFS.promises.open(archivePath, 'r');
  try {
    const hash = createHash('sha256');
    const buffer = Buffer.allocUnsafe(1024 * 1024);
    for (let offset = 0;;) {
      const { bytesRead } = await file.read(buffer, 0, buffer.length, offset);
      if (bytesRead === 0) break;
      hash.update(buffer.subarray(0, bytesRead));
      offset += bytesRead;
    }
    if (hash.digest('hex') !== expectedHash) throw new Error('T3 客户端资源与同步组件版本不一致。');
    const header = await readT3ArchiveHeader(file);
    const client = ['apps', 'server', 'dist', 'client'].reduce((entry, segment) => entry?.files?.[segment], header);
    if (!client?.files?.['index.html']) throw new Error('T3 安装包中缺少客户端首页。');
    sharedClientArchive = { file, client, size: header.size, mtime: header.mtime, bodyOffset: header.bodyOffset };
    sharedT3ClientPath = join(archivePath, 'apps/server/dist/client');
  } catch (error) {
    await file.close();
    throw error;
  }
}

export function sharedT3ClientAsset(path) {
  if (sharedT3ClientPath === undefined || !path.startsWith(sharedT3ClientPath + sep)) return undefined;
  const { file, client, size, mtime, bodyOffset } = sharedClientArchive;
  let entry = client;
  for (const part of path.slice(sharedT3ClientPath.length + 1).split(sep)) {
    if (!entry?.files || !Object.hasOwn(entry.files, part)) return null;
    entry = entry.files[part];
  }
  if (entry.link !== undefined || entry.files) return null;
  if (entry.unpacked) return undefined;
  const offset = Number(entry.offset);
  const length = entry.size;
  if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(length) || length < 0 ||
      offset > size - bodyOffset || length > size - bodyOffset - offset) return null;
  let position = 0;
  return {
    size: BigInt(length),
    mtime,
    async read(count) {
      const bytes = await readT3ArchiveBytes(file, Math.min(count, length - position), bodyOffset + offset + position);
      position += bytes.byteLength;
      return bytes;
    },
  };
}

export function t3TranscriptNativeId(codexHome, threadId) {
  const id = createHash('sha256').update(JSON.stringify(['T3 transcript', codexHome, threadId])).digest().subarray(0, 16);
  id[6] = (id[6] & 0x0f) | 0x50;
  id[8] = (id[8] & 0x3f) | 0x80;
  const hex = id.toString('hex');
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join('-');
}

export async function readT3TranscriptReceipts(config) {
  const entries = await readdir(config.transcriptImportsPath, { withFileTypes: true }).catch((error) => {
    if (error.code === 'ENOENT') return [];
    throw error;
  });
  const receipts = [];
  for (const entry of entries) {
    if (!entry.isFile() || !/^[a-f0-9-]{36}\.json$/.test(entry.name)) continue;
    const file = join(config.transcriptImportsPath, entry.name);
    const info = await lstat(file);
    if (!info.isFile() || info.uid !== process.getuid() || info.size > 8192) continue;
    let value;
    try {
      value = JSON.parse(await readFile(file, 'utf8'));
    } catch (error) {
      if (error.code === 'ENOENT' || error instanceof SyntaxError) continue;
      throw error;
    }
    if (value?.version === 1 && typeof value.sourceThreadId === 'string' && typeof value.codexHome === 'string' &&
        t3TranscriptNativeId(value.codexHome, value.sourceThreadId) + '.json' === entry.name &&
        value.nativeId + '.json' === entry.name && ['publishing', 'verified'].includes(value.state)) receipts.push(value);
  }
  return receipts;
}

const transcriptImageExtensions = new Map([
  ['image/png', ['.png']], ['image/jpeg', ['.jpg', '.jpeg']], ['image/webp', ['.webp']], ['image/gif', ['.gif']],
]);

const maxCodexImageBytes = 10 * 1024 * 1024;
const maxEncodedImage = Math.ceil(maxCodexImageBytes / 3) * 4 + 100;

export function codexImagePath(part) {
  if (part.type === 'localImage' && typeof part.path === 'string' && isAbsolute(part.path)) return part.path;
  if (part.type === 'image' && typeof part.url === 'string' && part.url.startsWith('file:')) {
    try { return fileURLToPath(part.url); } catch {}
  }
  return null;
}

function imageType(bytes) {
  if (bytes.length < 12) return null;
  if (bytes.subarray(0, 8).equals(Buffer.from('89504e470d0a1a0a', 'hex'))) return 'image/png';
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return 'image/jpeg';
  const magic = bytes.toString('ascii', 0, 12);
  if (magic.startsWith('GIF87a') || magic.startsWith('GIF89a')) return 'image/gif';
  return magic.startsWith('RIFF') && magic.slice(8) === 'WEBP' ? 'image/webp' : null;
}

async function inlineOrLocalImage(part, sourcePath, sourceAt = null) {
  if (sourcePath !== null) {
    const file = await open(sourcePath, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
      const before = await file.stat({ bigint: true });
      if (!before.isFile() || before.uid !== BigInt(process.getuid())) return null;
      if (before.size > maxCodexImageBytes) {
        throw Object.assign(new Error('The image exceeds the attachment limit'), { code: 'IMAGE_TOO_LARGE' });
      }
      if (sourceAt !== null && Number(before.ctimeNs / 1000000n) > sourceAt) {
        throw Object.assign(new Error('The file at the original path changed after the message'), { code: 'IMAGE_PATH_CHANGED' });
      }
      const buffer = Buffer.alloc(Number(before.size));
      const { bytesRead } = await file.read(buffer, 0, buffer.length, 0);
      const after = await file.stat({ bigint: true });
      return bytesRead === buffer.length && sameTranscriptFile(before, after) ? buffer : null;
    } finally {
      await file.close();
    }
  }
  if (typeof part.url === 'string' && part.url.startsWith('data:image/') && part.url.length > maxEncodedImage) {
    throw Object.assign(new Error('The inline image exceeds the attachment limit'), { code: 'IMAGE_TOO_LARGE' });
  }
  return inlineImage(part.url);
}

function inlineImage(value) {
  if (typeof value !== 'string' || value.length > maxEncodedImage) return null;
  const data = /^data:image\/[a-z0-9+.-]+;base64,([a-z0-9+/]+={0,2})$/i.exec(value);
  if (data === null || data[1].length % 4 !== 0) return null;
  const bytes = Buffer.from(data[1], 'base64');
  return bytes.length <= maxCodexImageBytes ? bytes : null;
}

const inboundImageIdPattern = /^[a-f0-9]{32}$/;
const inboundImageDigestPattern = /^[a-f0-9]{64}$/;
const imageDigest = (bytes) => createHash('sha256').update(bytes).digest('hex');

async function validatedCodexImage(config, bytes, expectedDigest = null) {
  const mimeType = bytes && bytes.length <= maxCodexImageBytes ? imageType(bytes) : null;
  if (mimeType === null) return { reason: 'unsupportedImage' };
  const digest = imageDigest(bytes);
  if (expectedDigest !== null && digest !== expectedDigest) return { reason: 'imageDifferentBytes' };
  return new Promise((resolve) => {
    const child = spawn(config.nativeHelperBinary, ['--decode-codex-image'], { stdio: ['pipe', 'ignore', 'ignore'] });
    const timer = setTimeout(() => child.kill(), 10000);
    child.once('error', () => {
      clearTimeout(timer);
      resolve({ reason: 'imageIO' });
    });
    child.once('close', (code) => {
      clearTimeout(timer);
      resolve(code === 0 ? { bytes, digest, mimeType } : { reason: code === 2 ? 'corruptImage' : 'imageIO' });
    });
    child.stdin.on('error', () => {});
    child.stdin.end(bytes);
  });
}

export function codexInboundImageId(config, nativeId, messageKey, index) {
  return hashSyncKey(JSON.stringify([config.codexHome, config.providerInstanceId, nativeId, messageKey, index]));
}

export function codexInboundImageProof(message, part) {
  return createHash('sha256')
    .update(JSON.stringify([message.key, message.at, message.text, part.index, part.type]))
    .update('\0').update(part.path ?? part.url ?? '').digest('hex');
}

function inboundCapturePath(config, id) {
  if (!inboundImageIdPattern.test(id)) throw new Error('Invalid Codex image capture ID');
  return join(config.inboundImagesPath, id + '.image');
}

export async function readCodexImageCapture(config, id, proof) {
  const file = await open(inboundCapturePath(config, id), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
    .catch((error) => { if (error.code === 'ENOENT') return null; throw error; });
  if (file === null) return null;
  try {
    const meta = await file.stat({ bigint: true });
    if (!meta.isFile() || meta.uid !== BigInt(process.getuid()) || (meta.mode & 0o077n) !== 0n ||
        meta.size > maxCodexImageBytes + 256) return { reason: 'captureChanged' };
    const contents = await file.readFile();
    if (!sameTranscriptFile(meta, await file.stat({ bigint: true }))) return { reason: 'captureChanged' };
    const boundary = contents.indexOf(10);
    if (boundary < 1 || boundary > 240) return { reason: 'captureChanged' };
    const header = JSON.parse(contents.toString('utf8', 0, boundary));
    const bytes = contents.subarray(boundary + 1);
    const mimeType = imageType(bytes);
    if (header.version !== 1 || header.proof !== proof || !inboundImageDigestPattern.test(header.digest) ||
        header.digest !== imageDigest(bytes) || bytes.length > maxCodexImageBytes || mimeType === null) {
      return { reason: 'captureChanged' };
    }
    if (header.decoded !== true) {
      const verified = await validatedCodexImage(config, bytes, header.digest);
      if (verified.bytes) await storeCodexImageCapture(config, id, proof, verified).catch(() => {});
      return verified;
    }
    return { bytes, digest: header.digest, mimeType, origin: header.origin };
  } catch {
    return { reason: 'captureChanged' };
  } finally {
    await file.close();
  }
}

async function storeCodexImageCapture(config, id, proof, image) {
  const header = Buffer.from(JSON.stringify({ version: 1, proof, digest: image.digest, decoded: true, origin: image.origin }) + '\n');
  await mkdir(config.inboundImagesPath, { mode: 0o700, recursive: true });
  await writeCodexSyncState(inboundCapturePath(config, id), Buffer.concat([header, image.bytes]));
  return image;
}

export async function saveCodexImageCapture(config, id, proof, bytes) {
  if (!inboundImageDigestPattern.test(proof)) return { reason: 'captureChanged' };
  const image = await validatedCodexImage(config, bytes);
  return image.bytes ? storeCodexImageCapture(config, id, proof, { ...image, origin: 'selected' }) : image;
}

export async function captureCodexInboundImage(config, id, proof, part, recover, expectedDigest = null, sourceAt = null) {
  const path = codexImagePath(part);
  const captured = await readCodexImageCapture(config, id, proof).catch(() => ({ reason: 'imageIO' }));
  const reusable = captured?.bytes && (expectedDigest === null || captured.digest === expectedDigest);
  if (reusable && (expectedDigest !== null || captured.origin === 'selected' || captured.origin === 'inline' ||
      (captured.origin === 'history' && !recover) || sourceAt === null)) return { ...captured, path };
  const save = async (image, origin) => ({
    ...(await storeCodexImageCapture(config, id, proof, { ...image, origin }).catch(() => ({ reason: 'imageIO' }))), path,
  });
  const local = () => inlineOrLocalImage(part, path, expectedDigest === null ? sourceAt : null)
    .then((bytes) => validatedCodexImage(config, bytes, expectedDigest), (error) => ({
    reason: error.code === 'ENOENT' && path !== null ? 'missingImage' :
      error.code === 'IMAGE_TOO_LARGE' ? 'imageTooLarge' :
      error.code === 'IMAGE_PATH_CHANGED' ? 'imagePathChanged' :
        ['EACCES', 'EPERM', 'ELOOP'].includes(error.code) ? 'unreadableImage' : 'imageIO',
  }));
  // An inline input is already tied to the native message. A pathname is only a pointer.
  let image = path === null || expectedDigest !== null || !recover ? await local() : null;
  if (image?.bytes) return save(image, path === null ? 'inline' : 'local');
  const historical = recover ? await recover() : null;
  if (historical?.bytes) return save(historical, 'history');
  if (historical?.reason === 'imageHistoryConflict') return { ...historical, path };
  if (reusable) return { ...captured, path };
  image ??= await local();
  if (image.bytes) return save(image, 'local');
  return { ...(historical && historical.reason !== 'missingImage' ? historical : image), path };
}

export async function dropCodexImageCapture(config, id) {
  await unlink(inboundCapturePath(config, id)).catch((error) => { if (error.code !== 'ENOENT') throw error; });
}

export async function persistCodexInboundImage(capture, directory, allocate) {
  const extension = transcriptImageExtensions.get(capture.mimeType)[0];
  const [attachment, filename] = allocate(capture.bytes, capture.mimeType, extension);
  if (!filename || basename(filename) !== filename) throw new Error('Invalid T3 image attachment path');
  await mkdir(directory, { recursive: true, mode: 0o700 });
  const destination = join(directory, filename);
  const present = await inlineOrLocalImage(null, destination).catch((error) => {
    if (error.code === 'ENOENT') return null;
    throw error;
  });
  if (!present?.equals(capture.bytes)) await writeCodexSyncState(destination, capture.bytes);
  if (imageDigest(await readFile(destination)) !== capture.digest) throw new Error('T3 image readback failed');
  return attachment;
}

export async function matchesCodexInboundImage(capture, directory, filename) {
  if (!filename || basename(filename) !== filename) return false;
  const data = await inlineOrLocalImage(null, join(directory, filename)).catch(() => null);
  return data !== null && data.length === (capture.bytes?.length ?? capture.size) && imageDigest(data) === capture.digest;
}

export async function checkCodexInboundImageFile(config, directory, filename, digest) {
  if (!filename || basename(filename) !== filename) return 'unreadableImage';
  try {
    const bytes = await inlineOrLocalImage(null, join(directory, filename));
    const validated = await validatedCodexImage(config, bytes, digest);
    return validated.bytes ? 'valid' : validated.reason;
  } catch (error) {
    return error.code === 'ENOENT' ? 'missingImage' : 'unreadableImage';
  }
}

export async function codexImageSourceStamp(path) {
  if (path == null) return null;
  const value = await lstat(path, { bigint: true }).catch((error) => error.code ?? 'error');
  return typeof value === 'string' ? value : `${value.dev}:${value.ino}:${value.size}:${value.mtimeNs}:${value.ctimeNs}`;
}

function manualImagePath(config, requestId) {
  if (!reviewRequestName.test(requestId + '.json')) throw new Error('Invalid Codex image request ID');
  return join(config.inboundImagesPath, requestId + '.incoming');
}

export async function readSelectedCodexImage(config, requestId, digest) {
  const bytes = await inlineOrLocalImage(null, manualImagePath(config, requestId)).catch(() => null);
  return bytes !== null && imageDigest(bytes) === digest && imageType(bytes) !== null ? bytes : null;
}

export async function dropSelectedCodexImage(config, requestId) {
  await unlink(manualImagePath(config, requestId)).catch((error) => { if (error.code !== 'ENOENT') throw error; });
}

function isTranscriptScreenshot(message, attachment) {
  return message.role === 'user' && attachment.type === 'image' && transcriptImageExtensions.has(attachment.mimeType);
}

export function t3TranscriptTotals(messages) {
  let count = 0;
  let screenshots = 0;
  for (const message of messages) {
    if (typeof message.id !== 'string' || !message.id || !['user', 'assistant'].includes(message.role)) continue;
    const attachments = message.attachments ?? [];
    if (message.text || attachments.length) count += 1;
    screenshots += attachments.filter((attachment) => isTranscriptScreenshot(message, attachment)).length;
  }
  return { messages: count, screenshots };
}

export function t3TranscriptScreenshots(messages) {
  const names = new Set();
  for (const message of messages) {
    for (const attachment of message.attachments ?? []) {
      if (!isTranscriptScreenshot(message, attachment) ||
          typeof attachment.id !== 'string' || !/^[a-z0-9_-]{1,180}$/i.test(attachment.id)) continue;
      for (const extension of transcriptImageExtensions.get(attachment.mimeType)) names.add(attachment.id + extension);
    }
  }
  return [...names];
}

async function readTranscriptAttachment(directory, attachment) {
  if (directory === null || typeof attachment?.id !== 'string' || !/^[a-z0-9_-]{1,180}$/i.test(attachment.id)) return null;
  const imageExtensions = attachment.type === 'image' ? transcriptImageExtensions.get(attachment.mimeType) : undefined;
  const fileExtension = typeof attachment.name === 'string' ? /\.[a-z0-9]{1,12}$/i.exec(attachment.name)?.[0] : undefined;
  const extensions = imageExtensions ?? [fileExtension?.toLowerCase(), fileExtension].filter(Boolean);
  for (const extension of extensions) {
    const path = await realpath(join(directory, attachment.id + extension)).catch(() => null);
    if (!path || dirname(path) !== directory) continue;
    const info = await stat(path).catch((error) => {
      if (error.code === 'ENOENT' || error.code === 'EACCES') return null;
      throw error;
    });
    if (!info?.isFile()) continue;
    if (!imageExtensions) return { path };
    // Codex accepts at most maxCodexImageBytes per image. A larger T3 picture stays unavailable.
    if (info.size > maxCodexImageBytes) continue;
    const data = await readFile(path).catch((error) => {
      if (error.code === 'ENOENT' || error.code === 'EACCES') return null;
      throw error;
    });
    if (data === null || data.length > maxCodexImageBytes) continue;
    return { path, image: 'data:' + attachment.mimeType + ';base64,' + data.toString('base64') };
  }
  return null;
}

// wantsPicture(message, key, timestamp) can skip reading a screenshot the caller will not write.
// A skipped picture has an undefined URL and must not be emitted.
async function renderT3TranscriptMessages(messages, attachmentsDir, wantsPicture = undefined) {
  const assets = await realpath(attachmentsDir).catch(() => null);
  const rendered = [];
  for (const message of messages) {
    if (typeof message.id !== 'string' || !message.id ||
        (message.role !== 'user' && message.role !== 'assistant')) continue;
    const created = new Date(message.createdAt);
    const timestamp = Number.isNaN(created.getTime()) ? null : created.toISOString();
    const parts = [message.text ?? ''];
    const pictures = [];
    const occurrences = new Map();
    let unavailable = 0;
    for (const attachment of message.attachments ?? []) {
      const label = 'T3 原附件 ' + (attachment.name ?? '文件');
      if (isTranscriptScreenshot(message, attachment)) {
        const occurrence = occurrences.get(attachment.id) ?? 0;
        occurrences.set(attachment.id, occurrence + 1);
        const key = JSON.stringify([attachment.id, occurrence]);
        const wanted = wantsPicture === undefined || wantsPicture(message, key, timestamp);
        const asset = wanted ? await readTranscriptAttachment(assets, attachment) : null;
        const picture = { key, url: wanted ? asset?.image ?? null : undefined, label };
        pictures.push(picture);
        parts.push(picture);
        continue;
      }
      const asset = await readTranscriptAttachment(assets, attachment);
      if (asset?.path) {
        parts.push('本地附件 ' + asset.path);
      } else {
        parts.push(label);
        unavailable += 1;
      }
    }
    const text = parts.filter((part) => typeof part === 'string' && part.length > 0).join('\n\n');
    if (text || pictures.length) rendered.push({
      id: message.id, role: message.role, text, parts, pictures, unavailable, timestamp: created.toISOString(),
    });
  }
  return rendered;
}

function t3TranscriptLines(messages, seed = undefined) {
  const lines = [];
  const add = (timestamp, type, payload, id, pictureKeys) => lines.push(JSON.stringify({
    timestamp, type, payload,
    ...id === undefined ? {} : { t3_transcript_message: id },
    ...pictureKeys === undefined ? {} : { t3_transcript_images: pictureKeys },
    ...lines.length === 0 && seed !== undefined ? { t3_transcript_seed: seed } : {},
  }));
  let turn;
  let lastTime;
  let lastReply = null;
  let images = 0;
  let unavailable = 0;
  let users = 0;
  let assistants = 0;
  const complete = () => {
    if (!turn) return;
    const end = Math.floor(Date.parse(lastTime) / 1000);
    add(lastTime, 'event_msg', {
      type: 'task_complete', turn_id: turn.id, root_turn_id: turn.id, last_agent_message: lastReply,
      started_at: turn.start, completed_at: end, duration_ms: Math.max(0, (end - turn.start) * 1000),
    });
  };
  for (const message of messages) {
    const { timestamp, text } = message;
    const present = message.pictures.filter((picture) => picture.url !== null);
    const imageUrls = present.map((picture) => picture.url);
    const user = message.role === 'user';
    images += imageUrls.length;
    unavailable += message.unavailable;
    if (user || !turn) {
      complete();
      const turnId = randomUUID();
      turn = { id: turnId, start: Math.floor(Date.parse(timestamp) / 1000) };
      lastReply = null;
      add(timestamp, 'event_msg', {
        type: 'task_started', turn_id: turnId, root_turn_id: turnId,
        started_at: turn.start, collaboration_mode_kind: 'default',
        turn_attribution: { turn_id: turnId, root_turn_id: turnId },
      });
    }
    lastTime = timestamp;
    add(timestamp, 'response_item', {
      type: 'message', role: message.role,
      content: [{ type: user ? 'input_text' : 'output_text', text },
        ...imageUrls.map((image_url) => ({ type: 'input_image', image_url }))],
      ...user ? {} : { phase: 'final_answer' },
    });
    if (user) {
      users += 1;
      add(timestamp, 'event_msg', { type: 'user_message', message: text, images: imageUrls, local_images: [], text_elements: [] },
        message.id, present.map((picture) => picture.key));
    } else {
      assistants += 1;
      lastReply = text;
      add(timestamp, 'event_msg', { type: 'agent_message', message: text, phase: 'final_answer' }, message.id);
    }
  }
  complete();
  return { lines, users, assistants, images, unavailable };
}

export async function writeT3TranscriptRollout(config, thread, messages, attachmentsDir, provider, version, id, canApply, restoreRequest) {
  const creation = new Date(thread.created_at).toISOString();
  const rendered = await renderT3TranscriptMessages(messages, attachmentsDir);
  if (restoreRequest) {
    // A restore writes the whole conversation at once. A screenshot whose file is gone is named in
    // the message text instead of holding the restore back; other missing files are named already.
    for (const message of rendered) {
      const gone = message.pictures.filter((picture) => picture.url === null).map((picture) => picture.label + '（文件已不在）');
      if (gone.length > 0) message.text = [message.text, ...gone].filter(Boolean).join('\n\n');
    }
  }
  const firstBlocked = rendered.findIndex((message) => !message.text && !message.pictures.some((p) => p.url !== null));
  const ready = firstBlocked === -1 ? rendered : rendered.slice(0, firstBlocked);
  const { lines, users, assistants, images, unavailable } = t3TranscriptLines(ready);
  if (users === 0) return null;
  const remaining = {
    messages: rendered.length - ready.length,
    screenshots: rendered.reduce((total, message) => total + message.pictures.length, 0) - images,
  };
  const header = JSON.stringify({ timestamp: creation, type: 'session_meta', payload: {
    id, session_id: id, timestamp: creation, cwd: thread.workspace_root,
    runtime_workspace_roots: [thread.workspace_root], originator: 'T3 Code', cli_version: version,
    source: 'vscode', model_provider: provider, account_scoped: false, history_mode: 'legacy',
    t3_transcript_source: thread.thread_id, t3_transcript_tracking: 1,
    ...(restoreRequest ? { t3_history_restore_request: restoreRequest } : {}),
  } });
  const file = await publishT3Rollout(config.codexHome, id, creation, header + '\n' + lines.join('\n') + '\n',
    canApply, Boolean(restoreRequest && thread.archived_at));
  const records = lines.map((line) => JSON.parse(line));
  const indices = new Set(records.flatMap((record, i) => record.t3_transcript_message === undefined ? [] : [i]));
  return { id, file, users, assistants, images, unavailable, remaining, proof: transcriptTurnProof(records, indices) };
}

async function publishT3Rollout(codexHome, id, creation, contents, canApply = () => true, archived = false) {
  const directory = archived ? join(codexHome, 'archived_sessions')
    : join(codexHome, 'sessions', creation.slice(0, 4), creation.slice(5, 7), creation.slice(8, 10));
  const file = join(directory, 'rollout-' + creation.slice(0, 19).replaceAll(':', '-') + '-' + id + '.jsonl');
  await mkdir(directory, { recursive: true, mode: 0o700 });
  const physical = await realpath(directory);
  const subdirectory = relative(codexHome, physical);
  if (archived ? subdirectory !== 'archived_sessions' : !subdirectory.startsWith('sessions' + sep)) {
    throw new Error('Codex transcript destination is outside the verified session directory');
  }
  // Publishing with a hard link keeps a partial write out of Codex and preserves an existing original.
  const temporary = join(directory, '.t3-transcript-' + randomUUID());
  try {
    const staged = await open(temporary, 'wx', 0o600);
    try {
      await staged.writeFile(contents);
      await staged.sync();
    } finally {
      await staged.close();
    }
    if (!canApply()) throw new Error('The Codex conversation directory changed during creation');
    await link(temporary, file);
  } finally {
    await unlink(temporary).catch((error) => { if (error.code !== 'ENOENT') throw error; });
  }
  return file;
}

async function readRolloutHeader(path) {
  const file = await open(path, 'r');
  try {
    const prefix = Buffer.alloc(16384);
    const { bytesRead } = await file.read(prefix);
    const end = prefix.subarray(0, bytesRead).indexOf(10);
    if (end === -1) throw new Error('Could not read the T3 conversation header');
    return JSON.parse(prefix.toString('utf8', 0, end));
  } finally {
    await file.close();
  }
}

function legacyScreenshotKeys(message, urls) {
  if (urls.length === message.pictures.length) return message.pictures.map(({ key }) => key);
  const keys = [];
  let next = 0;
  for (const url of urls) {
    const index = message.pictures.findIndex((picture, position) => position >= next && picture.url === url);
    if (index === -1) return null;
    keys.push(message.pictures[index].key);
    next = index + 1;
  }
  return keys;
}

function isImportedTranscriptTurn(record) {
  return record?.type === 'event_msg' && record.payload?.type === 'task_started' &&
    record.payload.collaboration_mode_kind === 'default' &&
    Object.keys(record.payload).sort().join(',') === 'collaboration_mode_kind,root_turn_id,started_at,turn_attribution,turn_id,type' &&
    Object.keys(record.payload.turn_attribution ?? {}).length === 2;
}

function legacyT3TranscriptSeed(records, messages, checkpoint) {
  let index = 1;
  const ids = [];
  const positions = new Map();
  while (index < records.length) {
    if (checkpoint && ids.length === checkpoint.length) break;
    const start = records[index];
    // The old importer emitted this minimal turn header. A real Codex turn also has native context.
    if (!isImportedTranscriptTurn(start)) break;
    index += 1;
    while (records[index]?.type === 'response_item' && records[index].payload?.type === 'message') {
      const raw = records[index];
      const displayed = records[index + 1];
      const id = checkpoint?.[ids.length];
      const expected = checkpoint ? undefined : messages[ids.length];
      const role = displayed?.payload?.type === 'user_message' ? 'user'
        : displayed?.payload?.type === 'agent_message' ? 'assistant' : null;
      if (displayed?.type !== 'event_msg' || !role || raw.payload.role !== role ||
          displayed.t3_transcript_message !== undefined || (checkpoint && typeof id !== 'string')) return null;
      if (!checkpoint) {
        if (!expected || role !== expected.role || expected.timestamp !== displayed.timestamp) return null;
        const urls = displayed.payload.images ?? [];
        const keys = legacyScreenshotKeys(expected, urls);
        if (keys === null) return null;
        const byKey = new Map(expected.pictures.map((picture) => [picture.key, picture.url]));
        if (urls.some((url, i) => byKey.get(keys[i]) !== null && byKey.get(keys[i]) !== url)) return null;
        const text = expected.parts.map((part) => typeof part === 'string' ? part
          : keys.includes(part.key) ? '' : part.label).filter(Boolean).join('\n\n');
        if (text !== displayed.payload.message) return null;
      }
      const sourceId = id ?? expected.id;
      if (positions.has(sourceId)) return null;
      positions.set(sourceId, index + 1);
      ids.push(sourceId);
      index += 2;
    }
    if (records[index]?.type !== 'event_msg' || records[index].payload?.type !== 'task_complete' ||
        records[index].payload.turn_id !== start.payload.turn_id) return null;
    index += 1;
  }
  return ids.length > 0 && (!checkpoint || ids.length === checkpoint.length) ? { ids, positions } : null;
}

async function withTranscriptWriter(config, nativeId, callback) {
  const child = spawn(config.nativeHelperBinary, ['--hold-transcript-writer', config.codexHome, nativeId], {
    stdio: ['pipe', 'pipe', 'ignore'],
  });
  child.stdin.on('error', () => {});
  const input = createInterface({ input: child.stdout, crlfDelay: Infinity });
  const exited = new Promise((resolve) => child.once('close', resolve));
  const status = await new Promise((resolve) => {
    const done = (value) => { clearTimeout(timer); resolve(value); };
    const timer = setTimeout(() => done('failed'), 6000);
    input.once('line', done);
    child.once('error', () => done('failed'));
    child.once('close', () => done('failed'));
  });
  try {
    if (status === 'busy') return { state: 'busy' };
    if (status !== 'locked') throw new Error('Could not acquire the Codex transcript writer lease');
    return await callback(() => child.exitCode === null && child.signalCode === null);
  } finally {
    input.close();
    child.stdin.end();
    if (status !== 'locked' && status !== 'busy') child.kill();
    await exited;
  }
}

function sameTranscriptFile(before, after) {
  return before.dev === after.dev && before.ino === after.ino && before.size === after.size &&
    before.mtimeNs === after.mtimeNs && before.ctimeNs === after.ctimeNs;
}

function transcriptPlan(records, messages, after) {
  const checkpoint = records.find((record) => Array.isArray(record.t3_transcript_seed))?.t3_transcript_seed;
  const legacy = records[0].payload.t3_transcript_tracking === 1 ? undefined
    : legacyT3TranscriptSeed(records, messages, checkpoint);
  if (legacy === null) return null;
  const positions = legacy?.positions ?? new Map();
  for (const [index, record] of records.entries()) {
    if (typeof record.t3_transcript_message !== 'string') continue;
    if (positions.has(record.t3_transcript_message)) return null;
    positions.set(record.t3_transcript_message, index);
  }
  const pending = { messages: 0, screenshots: 0 };
  const added = [];
  const repairs = [];
  let blocked = false;
  for (const message of messages) {
    if (after !== null && Date.parse(message.timestamp) < after) continue;
    const index = positions.get(message.id);
    if (index === undefined) {
      pending.messages += 1;
      pending.screenshots += message.pictures.length;
      if (!message.text && !message.pictures.some((picture) => picture.url !== null)) blocked = true;
      if (!blocked) added.push(message);
      continue;
    }
    const displayed = records[index];
    const urls = displayed.payload?.images ?? [];
    if (displayed.type !== 'event_msg' || displayed.payload?.type !== (message.role === 'user' ? 'user_message' : 'agent_message') ||
        !Array.isArray(urls)) return null;
    const keys = displayed.t3_transcript_images ?? legacyScreenshotKeys(message, urls);
    if (!Array.isArray(keys) || keys.length !== urls.length ||
        keys.some((key) => typeof key !== 'string') || new Set(keys).size !== keys.length) return null;
    const missing = message.pictures.filter(({ key }) => !keys.includes(key));
    if (!missing.length) continue;
    pending.screenshots += missing.length;
    const available = missing.filter(({ url }) => url !== null);
    if (!available.length) continue;
    const raw = records[index - 1];
    if (raw?.type !== 'response_item' || raw.payload?.type !== 'message' || raw.payload.role !== 'user' ||
        raw.timestamp !== displayed.timestamp ||
        !Array.isArray(raw.payload.content) || raw.payload.content.length !== urls.length + 1 ||
        raw.payload.content[0]?.type !== 'input_text' || raw.payload.content[0].text !== displayed.payload.message ||
        urls.some((url, i) => raw.payload.content[i + 1]?.type !== 'input_image' ||
          raw.payload.content[i + 1].image_url !== url)) return null;
    repairs.push({ index, keys, available });
  }
  return { pending, added, repairs, positions, seed: checkpoint ? undefined : legacy?.ids };
}

const maxTranscriptRolloutBytes = 256 * 1024 * 1024;

// Read only the T3 screenshots that transcriptPlan can write. A tracked record already names
// the picture keys it contains. Older untracked copies compare image data, so they read everything.
function transcriptPictureFilter(records, options) {
  if (records[0]?.payload?.t3_transcript_tracking !== 1) return undefined;
  const recorded = new Map();
  for (const record of records) {
    if (typeof record.t3_transcript_message !== 'string') continue;
    recorded.set(record.t3_transcript_message, Array.isArray(record.t3_transcript_images) ? record.t3_transcript_images : null);
  }
  const after = options.after ?? null;
  return (message, key, timestamp) => {
    if (after !== null && timestamp !== null && Date.parse(timestamp) < after) return false;
    // An inspection only counts pending pictures. It never writes a new message.
    if (!recorded.has(message.id)) return !options.inspectOnly;
    const keys = recorded.get(message.id);
    return keys === null || !keys.includes(key);
  };
}

function transcriptTurnProof(records, indices) {
  const expected = new Map();
  let turnId;
  let items = [];
  let checked = 0;
  for (const [index, record] of records.entries()) {
    if (record.type !== 'event_msg') continue;
    const payload = record.payload;
    if (payload.type === 'task_started') {
      turnId = payload.turn_id;
      items = [];
    } else if (payload.type === 'task_complete') {
      turnId = undefined;
    } else if (turnId && (payload.type === 'user_message' || payload.type === 'agent_message')) {
      items.push(payload.type === 'user_message'
        ? { role: 'user', text: payload.message, images: payload.images ?? [] }
        : { role: 'assistant', text: payload.message, images: [] });
      if (indices.has(index)) {
        expected.set(turnId, items);
        checked += 1;
      }
    }
  }
  return checked === indices.size ? expected : null;
}

function transcriptVisibleItems(turn) {
  return turn.items.filter((item) => ['userMessage', 'agentMessage'].includes(item.type)).map((item) =>
    item.type === 'userMessage' ? {
      role: 'user',
      text: item.content.filter((part) => part.type === 'text').map((part) => part.text).join(''),
      images: item.content.filter((part) => part.type === 'image').map((part) => part.url),
    } : { role: 'assistant', text: item.text, images: [] });
}

function isMigratedT3Transcript(payload) {
  return payload?.history_mode === 'paginated' && payload.originator === 'T3 Code' &&
    payload.t3_transcript_source === undefined;
}

// Yield each LF-terminated line without loading the whole rollout. Codex may still be
// writing the final line, so an unterminated tail is ignored until a later read.
async function* completeRolloutLines(path) {
  const file = await open(path, 'r');
  try {
    let parts = [];
    for await (const chunk of file.createReadStream({ autoClose: false, highWaterMark: 1024 * 1024 })) {
      let start = 0;
      for (let end; (end = chunk.indexOf(10, start)) !== -1; start = end + 1) {
        const piece = chunk.subarray(start, end);
        yield (parts.length ? Buffer.concat([...parts, piece]) : piece).toString('utf8');
        parts = [];
      }
      if (start < chunk.length) parts.push(chunk.subarray(start));
    }
  } finally {
    await file.close();
  }
}

async function importedTranscriptTurns(thread, sourceThreadId, codexHome, restored = false) {
  const turns = new Set();
  let migrated;
  for await (const line of completeRolloutLines(thread.rollout)) {
    if (migrated === undefined) {
      const { payload } = JSON.parse(line);
      // Codex drops extension fields when converting an imported rollout to paginated history.
      migrated = isMigratedT3Transcript(payload) &&
        (restored || thread.id === t3TranscriptNativeId(codexHome, sourceThreadId));
      if (payload?.id !== thread.id || (!migrated && payload?.t3_transcript_source !== sourceThreadId)) {
        throw new Error('The imported history no longer matches the T3 conversation');
      }
      continue;
    }
    if (!line.includes('"task_started"')) continue;
    const record = JSON.parse(line);
    if (isImportedTranscriptTurn(record)) {
      turns.add(record.payload.turn_id);
      continue;
    }
    if (!migrated || record.type !== 'event_msg' || record.payload.type !== 'task_started') continue;
    const turn = record.payload;
    const synthetic = turn.model_context_window === null && turn.collaboration_mode_kind === 'default' &&
      turn.root_turn_id === turn.turn_id && turn.turn_attribution?.turn_id === turn.turn_id &&
      turn.turn_attribution?.turn_trigger === null &&
      /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(turn.turn_id);
    if (synthetic) turns.add(turn.turn_id);
  }
  if (migrated === undefined) throw new Error('Could not read the imported Codex conversation header');
  return turns;
}

async function appendT3TranscriptRollout(config, sourceThreadId, native, messages, attachmentsDir, canApply, verify, options) {
  if (native.historyMode !== 'legacy') return { state: 'format' };
  const file = await realpath(native.path).catch(() => null);
  if (!file) return { state: 'missing' };
  const relativePath = relative(config.codexHome, file);
  if ((!relativePath.startsWith('sessions' + sep) && !relativePath.startsWith('archived_sessions' + sep)) ||
      !basename(file).endsWith('-' + native.id + '.jsonl')) return { state: 'conflict' };
  const before = await lstat(file, { bigint: true }).catch(() => null);
  if (!before) return { state: 'missing' };
  if (!before.isFile() || before.uid !== BigInt(process.getuid()) || await realpath(file) !== file) return { state: 'conflict' };
  // The rewrite holds several copies of the rollout in memory. Leave a very large file untouched.
  if (before.size > BigInt(maxTranscriptRolloutBytes)) return { state: 'format' };
  const original = await readFile(file);
  const current = await lstat(file, { bigint: true }).catch(() => null);
  if (!current || !sameTranscriptFile(before, current)) return { state: 'deferred' };
  if (original.at(-1) !== 10) return { state: 'deferred' };
  const decoded = original.toString('utf8');
  if (!Buffer.from(decoded).equals(original)) return { state: 'conflict' };
  const sourceLines = decoded.slice(0, -1).split('\n');
  let records;
  try {
    records = sourceLines.map((line) => JSON.parse(line));
  } catch (error) {
    if (error instanceof SyntaxError) return { state: 'deferred' };
    throw error;
  }
  const header = records[0];
  if (header?.type !== 'session_meta' || header.payload?.id !== native.id ||
      header.payload.t3_transcript_source !== sourceThreadId) return { state: 'conflict' };
  if (header.payload.history_mode !== 'legacy' || records.some((record) => record.ordinal !== undefined)) return { state: 'format' };

  const rendered = await renderT3TranscriptMessages(messages, attachmentsDir, transcriptPictureFilter(records, options));
  const plan = transcriptPlan(records, rendered, options.after ?? null);
  if (plan === null) return { state: 'conflict' };
  const { positions, pending, repairs, added, seed } = plan;
  if (options.inspectOnly || !canApply()) return { state: 'deferred', pending };
  const expectedIndices = new Set(positions.values());
  if (!repairs.length && !added.length) {
    const unconfirmedPictures = options.acknowledgedScreenshots !== undefined &&
      pending.screenshots !== options.acknowledgedScreenshots;
    if ((options.verifyCurrent !== false || unconfirmedPictures) && !await verify(transcriptTurnProof(records, expectedIndices))) {
      return { state: 'readback', pending };
    }
    return { state: 'current', pending };
  }
  if (!await options.writerCompatible()) return { state: 'format', pending };
  const outcome = await withTranscriptWriter(config, native.id, async (leased) => {
    if (!canApply()) return { state: 'deferred' };
    let recovered = 0;
    for (const { index, keys, available } of repairs) {
      const record = records[index];
      const urls = available.map((picture) => picture.url);
      record.payload.images = [...record.payload.images ?? [], ...urls];
      record.t3_transcript_images = [...keys, ...available.map((picture) => picture.key)];
      records[index - 1].payload.content.push(...urls.map((url) => ({ type: 'input_image', image_url: url })));
      sourceLines[index - 1] = JSON.stringify(records[index - 1]);
      sourceLines[index] = JSON.stringify(record);
      recovered += urls.length;
    }
    if (seed && !added.length) {
      records[repairs[0].index].t3_transcript_seed = seed;
      sourceLines[repairs[0].index] = JSON.stringify(records[repairs[0].index]);
    }
    const { lines, ...counts } = t3TranscriptLines(added, seed);
    for (const line of lines) {
      const record = JSON.parse(line);
      if (record.t3_transcript_message !== undefined) expectedIndices.add(records.length);
      records.push(record);
    }
    const bytes = Buffer.concat([
      repairs.length ? Buffer.from(sourceLines.join('\n') + '\n') : original,
      Buffer.from(lines.length ? lines.join('\n') + '\n' : ''),
    ]);
    const temporary = join(dirname(file), '.t3-transcript-follow-' + randomUUID());
    try {
      const destination = await open(temporary, 'wx', Number(before.mode & 0o777n));
      try {
        await destination.writeFile(bytes);
        await destination.sync();
      } finally {
        await destination.close();
      }
      const latest = await lstat(file, { bigint: true }).catch(() => null);
      if (!latest) return { state: 'missing' };
      if (!leased() || !canApply() || !sameTranscriptFile(before, latest)) return { state: 'deferred' };
      await rename(temporary, file);
      if (!(await readFile(file)).equals(bytes) || !await verify(transcriptTurnProof(records, expectedIndices))) {
        return { state: 'readback' };
      }
      return { state: 'appended', ...counts, recovered, pending: {
        messages: pending.messages - counts.users - counts.assistants,
        screenshots: pending.screenshots - counts.images - recovered,
      } };
    } finally {
      await unlink(temporary).catch((error) => { if (error.code !== 'ENOENT') throw error; });
    }
  });
  return { pending, ...outcome };
}

export let codexThreadLookup;

export function setCodexThreadLookup(lookup) {
  codexThreadLookup = lookup;
}

export function isManagedCodexProvider(instanceId) {
  return readCodexSyncConfig()?.providerInstanceId === instanceId;
}
export function readCodexSyncConfig() {
  const path = process.env.CODEX_T3_SYNC_CONFIG;
  if (!path) return null;
  const config = JSON.parse(readFileSync(path, 'utf8'));
  if (!isAbsolute(config.codexBinary) || !isAbsolute(config.codexHome) ||
      typeof config.providerInstanceId !== 'string' || !Number.isFinite(config.enabledAt)) {
    throw new Error('Invalid local Codex history sync settings');
  }
  const importedThreadProvider = config.importedThreadProviderId ?? config.providerInstanceId;
  if (typeof importedThreadProvider !== 'string' || importedThreadProvider.length === 0 ||
      (config.migrateFromProviderInstanceId !== undefined &&
       config.migrateFromProviderInstanceId !== importedThreadProvider)) {
    throw new Error('Invalid imported Codex conversation settings');
  }
  if ((config.profileId !== undefined && config.profileId !== createHash('sha256').update(config.codexHome).digest('hex')) ||
      (config.directoryIdentity !== undefined && !validDirectoryIdentity(config.directoryIdentity))) {
    throw new Error('Invalid Codex directory binding');
  }
  const state = config.profileId === undefined ? path : join(dirname(path), 'connections', config.profileId, 'state');
  const profilePrefix = config.profileId === undefined ? '' : config.profileId + ':';
  config.importedThreadIdPrefix = 'import:' + importedThreadProvider + ':' + profilePrefix;
  config.controlsPath = state + '.controls';
  config.healthPath = path + '.health';
  config.directoryChangePath = path + '.directory-change';
  config.reviewRequestsPath = join(dirname(path), 'review-requests');
  config.deletedConversationsPath = join(dirname(path), 'deleted-codex-conversations');
  config.transcriptImportsPath = join(dirname(path), 'transcript-imports');
  config.inboundImagesPath = join(dirname(path), 'inbound-images');
  config.preferencesPath = join(dirname(path), 'application-preferences.json');
  config.nativeHelperBinary = join(dirname(path), 'codex-sync-native');
  const support = dirname(path);
  if (basename(support) === 'Codex T3 Sync' && basename(dirname(support)) === 'Application Support' &&
      basename(join(support, '..', '..')) === 'Library') {
    config.orcaUserHome = join(support, '..', '..', '..');
  }
  if (config.projectSyncFromSequence !== undefined &&
      (!Number.isSafeInteger(config.projectSyncFromSequence) || config.projectSyncFromSequence < 0 ||
       typeof config.codexDesktopApplication !== 'string' || !isAbsolute(config.codexDesktopApplication))) {
    throw new Error('Invalid Codex desktop project synchronization settings');
  }
  if (config.t3NewProjectsRoot !== undefined &&
      (typeof config.t3NewProjectsRoot !== 'string' || !isAbsolute(config.t3NewProjectsRoot))) {
    throw new Error('Invalid T3 new project directory');
  }
  return config;
}

export function codexDirectoryChanging(config) {
  return existsSync(config.directoryChangePath);
}

function validDirectoryIdentity(value) {
  return typeof value === 'string' && (legacyDirectoryPattern.test(value) || stableDirectoryPattern.test(value));
}

function stableDirectoryIdentity(volume, metadata) {
  const birth = metadata.birthtimeNs;
  return `v2:${volume}:${metadata.ino}:${birth / 1000000000n}:${birth % 1000000000n}`;
}

function directoryIdentityMatches(config, path, metadata, saved) {
  if (saved === undefined || saved === `${metadata.dev}:${metadata.ino}`) return true;
  const expected = stableDirectoryPattern.exec(saved);
  if (!expected || saved !== stableDirectoryIdentity(expected[1], metadata)) return false;
  // The device number is useful as a process-local cache key, but macOS can reassign it on reboot.
  const stamp = `${metadata.dev}:${metadata.ino}:${metadata.birthtimeNs}`;
  const known = directoryProofs.get(path);
  if (known?.stamp === stamp) return saved === known.identity;
  const proof = spawnSync(config.nativeHelperBinary, ['--directory-identity', path], {
    encoding: 'utf8', timeout: 2000, maxBuffer: 256,
  });
  const identity = proof.status === 0 ? proof.stdout.trim() : '';
  const measured = stableDirectoryPattern.exec(identity);
  if (!measured || identity !== stableDirectoryIdentity(measured[1], metadata)) return false;
  directoryProofs.set(path, { stamp, identity });
  return saved === identity;
}

export function codexDirectoryMatches(config) {
  try {
    const path = realpathSync(config.codexHome);
    const metadata = statSync(path, { bigint: true });
    return path === config.codexHome && metadata.isDirectory() && directoryIdentityMatches(config, path, metadata, config.directoryIdentity);
  } catch {
    return false;
  }
}

export function readCodexSyncControls(config) {
  const authority = JSON.parse(readFileSync(config.controlsPath + '.verified', 'utf8'));
  const data = readFileSync(config.controlsPath);
  const scope = ['codexHome', 'providerInstanceId', 'configurationRevision', 'directoryIdentity'];
  if (authority?.version !== 1 || !Number.isSafeInteger(authority.revision) || authority.revision < 1 ||
      scope.some((key) => (authority[key] ?? null) !== (config[key] ?? null)) ||
      typeof authority.contents !== 'string' || !Buffer.from(authority.contents, 'base64').equals(data) ||
      authority.digest !== createHash('sha256').update(data).digest('hex')) {
    throw new Error('The saved synchronization policy could not be verified');
  }
  const saved = JSON.parse(data.toString('utf8'));
  const projectAdd = config.codexDesktopApplication === undefined ? (saved?.nativeProjectAdd ?? saved?.projectAdd) : saved?.projectAdd;
  const projectRoot = saved?.projectRoot ?? null;
  const retainedProjects = saved?.retainedProjects ?? [];
  const conversationSyncFrom = saved?.conversationSyncFrom ?? null;
  const newProjectTrust = saved?.newProjectTrust ?? null;
  if (saved?.version !== 1 || typeof saved.paused !== 'boolean' || typeof projectAdd !== 'boolean' ||
      !Number.isSafeInteger(saved.projectAddAfter) || saved.projectAddAfter < 0 ||
      (conversationSyncFrom !== null && (!Number.isSafeInteger(conversationSyncFrom) ||
        conversationSyncFrom < 0 || conversationSyncFrom > 8640000000000000)) ||
      (newProjectTrust !== null && (typeof newProjectTrust.root !== 'string' || !isAbsolute(newProjectTrust.root) ||
        !validDirectoryIdentity(newProjectTrust.rootIdentity) ||
        !Number.isSafeInteger(newProjectTrust.afterSequence) || newProjectTrust.afterSequence < 0)) ||
      (projectRoot !== null && (typeof projectRoot !== 'string' || !isAbsolute(projectRoot))) ||
      !Array.isArray(retainedProjects) || retainedProjects.some((id) => !Number.isSafeInteger(id) || id <= 0)) {
    throw new Error('Invalid Codex synchronization controls');
  }
  let preferences = {};
  try { preferences = JSON.parse(readFileSync(config.preferencesPath, 'utf8')); }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
  const waitingLoginStart = preferences.syncAtLogin === false &&
    (!process.env.CODEX_T3_SYNC_LOGIN_SESSION || preferences.startedSession !== process.env.CODEX_T3_SYNC_LOGIN_SESSION);
  return { paused: saved.paused || waitingLoginStart, waitingLoginStart, projectAdd, projectRoot,
    projectAddAfter: saved.projectAddAfter, retainedProjects, conversationSyncFrom, newProjectTrust };
}

export function newT3ProjectFolderIdentity(root, controls, config, recordedIdentity) {
  try {
    config ??= readCodexSyncConfig();
    if (config === null) return null;
    controls ??= readCodexSyncControls(config);
    const scope = controls.newProjectTrust;
    if (scope === null || controls.projectRoot !== scope.root || dirname(root) !== scope.root ||
        realpathSync(root) !== root) return null;
    const parent = lstatSync(scope.root, { bigint: true });
    const folder = lstatSync(root, { bigint: true });
    if (!parent.isDirectory() || !folder.isDirectory() ||
        !directoryIdentityMatches(config, scope.root, parent, scope.rootIdentity)) return null;
    const legacy = `${folder.dev}:${folder.ino}:${folder.birthtimeNs}`;
    const volume = stableDirectoryPattern.exec(scope.rootIdentity)?.[1];
    if (!volume || recordedIdentity === legacy) return legacy;
    return folder.dev === parent.dev && folder.birthtimeNs > 0n ? stableDirectoryIdentity(volume, folder) : null;
  } catch {
    return null;
  }
}

export async function readCodexReviewRequests(config) {
  const folder = config.reviewRequestsPath;
  const files = await readdir(folder, { withFileTypes: true }).catch((error) => {
    if (error.code === 'ENOENT') return [];
    throw error;
  });
  const requests = [];
  for (const entry of files) {
    if (!entry.isFile() || !reviewRequestName.test(entry.name)) continue;
    const path = join(folder, entry.name);
    try {
      const meta = await lstat(path);
      if (!meta.isFile() || meta.uid !== process.getuid() || meta.size > 8192) continue;
      const data = JSON.parse(await readFile(path, 'utf8'));
      if (data.version === 1 && data.id + '.json' === entry.name &&
          typeof data.codexHome === 'string' && typeof data.providerInstanceId === 'string' &&
          typeof data.itemId === 'string' && /^[0-9a-f]{32}$/.test(data.itemId) &&
          reviewActions.has(data.action)) {
        requests.push({ ...data, name: entry.name, createdAt: meta.mtimeMs });
      }
    } catch (error) {
      if (error.code === 'ENOENT' || error instanceof SyntaxError) continue;
      throw error;
    }
  }
  return requests.sort((left, right) => left.createdAt - right.createdAt);
}

// Removes backup folders of deleted Codex conversations after 30 days.
export async function pruneDeletedConversationBackups(config) {
  const folder = config.deletedConversationsPath;
  const cutoff = new Date(Date.now() - 30 * 86400000).toISOString().slice(0, 10);
  const days = await readdir(folder, { withFileTypes: true }).catch((error) => {
    if (error.code === 'ENOENT') return [];
    throw error;
  });
  for (const day of days) {
    if (day.isDirectory() && /^\d{4}-\d{2}-\d{2}$/.test(day.name) && day.name < cutoff) {
      await rm(join(folder, day.name), { recursive: true, force: true });
    }
  }
}

export async function deletedConversationBackupTimes(folder, ids) {
  if (ids.size === 0) return new Map();
  const entries = await readdir(folder, { recursive: true, withFileTypes: true }).catch((error) => {
    if (error.code === 'ENOENT') return [];
    throw error;
  });
  const times = new Map();
  for (const entry of entries) {
    const id = codexImageRolloutId(entry.name);
    if (!entry.isFile() || !ids.has(id) || !/^\d{4}-\d{2}-\d{2}(?:\/|$)/.test(relative(folder, entry.parentPath))) continue;
    const info = await lstat(join(entry.parentPath, entry.name)).catch((error) => {
      if (error.code === 'ENOENT') return null;
      throw error;
    });
    if (info?.isFile()) times.set(id, Math.max(times.get(id) ?? 0, info.ctimeMs));
  }
  return times;
}

async function deletionBackupDigest(path) {
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const hash = createHash('sha256');
    for await (const chunk of file.createReadStream({ autoClose: false })) hash.update(chunk);
    return hash.digest('hex');
  } finally {
    await file.close();
  }
}

async function saveDeletionBackup(file, folder, key, unchanged) {
  const directory = join(folder, key);
  await mkdir(directory, { recursive: true, mode: 0o700 });
  const destination = join(directory, basename(file));
  const existing = await deletionBackupDigest(destination).catch((error) => {
    if (error.code === 'ENOENT') return null;
    throw error;
  });
  if (existing !== null) {
    if (existing !== await deletionBackupDigest(file)) throw new Error('Existing Codex deletion backup does not match the rollout');
    return unchanged();
  }

  const temporary = join(directory, '.backup-' + randomUUID());
  try {
    await copyFile(file, temporary, constants.COPYFILE_EXCL);
    const written = await open(temporary, 'r+');
    try { await written.sync(); } finally { await written.close(); }
    if (!await unchanged()) return false;
    await link(temporary, destination);
    const directoryHandle = await open(directory, 'r');
    try { await directoryHandle.sync(); } finally { await directoryHandle.close(); }
    return true;
  } finally {
    await rm(temporary, { force: true });
  }
}

export async function finishCodexReviewRequest(config, name) {
  if (!reviewRequestName.test(name)) return;
  await unlink(join(config.reviewRequestsPath, name)).catch((error) => {
    if (error.code !== 'ENOENT') throw error;
  });
}

const changedRollout = /^rollout-\d{4}-\d{2}-\d{2}T[0-9.:+-]+-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$/;
const imageMarker = /^<image name=\[Image #([1-9]\d*)\] path="([^"\r\n]+)">$/;
const maxImageHistoryMetadata = 1024 * 1024;
const imagePathIdentity = (path) => typeof path === 'string' && /^\/private\/(?:var|tmp)\//.test(path)
  ? path.slice(8) : path;

export function codexImageRolloutId(path) {
  return changedRollout.exec(basename(path))?.[1] ?? null;
}

export async function codexImageHistoryFiles(home, nativeIds, strict = false) {
  const files = [];
  for (const name of ['sessions', 'archived_sessions']) {
    const entries = await readdir(join(home, name), { recursive: true, withFileTypes: true }).catch((error) => {
      if (strict && error.code !== 'ENOENT') throw error;
      return [];
    });
    for (const entry of entries) {
      if (entry.isFile() && nativeIds.has(codexImageRolloutId(entry.name))) files.push(join(entry.parentPath, entry.name));
      else if (strict && nativeIds.has(codexImageRolloutId(entry.name.replace(/\.zst$/, '')))) {
        files.push(join(entry.parentPath, entry.name));
      }
    }
  }
  return files.sort();
}

export function matchesLegacyCodexImageMessage(message, text) {
  if (!message.pictures?.length || typeof text !== 'string' || !text.includes('<image name=[Image #')) return false;
  const lines = normalizedText(text).split('\n');
  // Early imports copied the model input, including the empty attachment tags at the end.
  for (let position = message.pictures.length - 1; position >= 0; position -= 1) {
    while (lines.at(-1)?.trim() === '') lines.pop();
    if (lines.pop() !== '</image>') return false;
    const marker = imageMarker.exec(lines.pop() ?? '');
    const original = codexImagePath(message.pictures[position]);
    if (!marker || original === null || Number(marker[1]) !== position + 1 ||
        imagePathIdentity(marker[2]) !== imagePathIdentity(original)) return false;
  }
  return normalizedText(lines.join('\n')) === normalizedText(message.text);
}

async function openImageHistoryFile(config, candidate) {
  const path = await realpath(candidate);
  const part = relative(config.codexHome, path);
  if (!(part.startsWith('sessions' + sep) || part.startsWith('archived_sessions' + sep))) return null;
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const meta = await file.stat();
    if (meta.isFile() && meta.uid === process.getuid()) return { path, file, meta };
  } catch (error) {
    await file.close();
    throw error;
  }
  await file.close();
  return null;
}

// Large rows contain multiple inline images. Keep bounded JSON metadata and byte ranges
// instead of materializing all the Base64 strings in one JavaScript object.
async function compactImageHistoryFrame(file, offset, length) {
  const dataUrl = /"(?:image_url|url)"[ \t]*:[ \t]*"data:image\//g;
  const ranges = new Map();
  const metadata = [];
  let metadataSize = 0;
  let pending = '';
  let position = offset;
  let imageStart = null;
  let tokenPrefix = null;
  const append = (piece) => {
    metadataSize += piece.length;
    if (metadataSize > maxImageHistoryMetadata) return false;
    if (piece.length > 0) metadata.push(piece);
    return true;
  };
  for await (const bytes of file.createReadStream({
    start: offset, end: offset + length - 1, autoClose: false, highWaterMark: 128 * 1024,
  })) {
    pending += bytes.toString('latin1');
    let start = 0;
    while (start < pending.length) {
      if (imageStart !== null) {
        const end = pending.indexOf('"', start);
        if (end < 0) {
          start = pending.length;
          break;
        }
        const marker = tokenPrefix + ranges.size;
        ranges.set(marker, { offset: imageStart, length: position + end - imageStart });
        if (!append(JSON.stringify(marker))) return null;
        start = end + 1;
        imageStart = null;
        continue;
      }
      dataUrl.lastIndex = start;
      const match = dataUrl.exec(pending);
      if (!match) {
        const boundary = Math.max(start, pending.length - 96);
        if (!append(pending.slice(start, boundary))) return null;
        start = boundary;
        break;
      }
      const quote = dataUrl.lastIndex - '"data:image/'.length;
      if (!append(pending.slice(start, quote))) return null;
      tokenPrefix ??= '\0codex-sync-range-' + randomUUID() + ':';
      imageStart = position + quote + 1;
      start = dataUrl.lastIndex;
    }
    pending = pending.slice(start);
    position += start;
  }
  if (imageStart !== null || !append(pending)) return null;
  return { data: Buffer.from(metadata.join(''), 'latin1'), ranges };
}

async function* imageHistoryFrames(file, size) {
  if (size === 0) return;
  let offset = 0;
  let length = 0;
  let parts = [];
  let header;
  for await (const chunk of file.createReadStream({ end: size - 1, autoClose: false, highWaterMark: 128 * 1024 })) {
    for (let start = 0; start < chunk.length;) {
      const end = chunk.indexOf(10, start);
      const piece = chunk.subarray(start, end < 0 ? chunk.length : end);
      if (length === 0) header = piece.subarray(0, 4096);
      length += piece.length;
      if (length <= maxImageHistoryMetadata) parts.push(piece);
      else parts = [];
      if (end < 0) break;
      let frame;
      if (length <= maxImageHistoryMetadata) {
        frame = { data: parts.length === 1 ? parts[0] : Buffer.concat(parts, length) };
      } else if (header?.includes('"response_item"') || header?.includes('"item_completed"')) {
        frame = await compactImageHistoryFrame(file, offset, length);
      }
      yield { offset, length, data: frame?.data ?? null, ranges: frame?.ranges };
      offset += length + 1;
      length = 0;
      parts = [];
      start = end + 1;
    }
  }
}

function imageHistoryRecord(data) {
  if (data === null) return null;
  try { return JSON.parse(data.toString('utf8')); } catch { return null; }
}

function imageHistoryPart(input, ordinal, path) {
  const { payload } = input ?? {};
  if (input?.type !== 'response_item' || payload?.role !== 'user' || !Array.isArray(payload.content)) return null;
  const parts = payload.content;
  let found = null;
  for (let index = 1; index + 1 < parts.length; index += 1) {
    if (parts[index]?.type !== 'input_image' || parts[index - 1]?.type !== 'input_text' ||
        typeof parts[index - 1].text !== 'string' || parts[index + 1]?.type !== 'input_text' ||
        typeof parts[index + 1].text !== 'string' || parts[index + 1].text.trim() !== '</image>') continue;
    const marker = imageMarker.exec(parts[index - 1].text.trim());
    if (marker && Number(marker[1]) === ordinal && imagePathIdentity(marker[2]) === imagePathIdentity(path)) {
      if (found !== null) return null;
      found = { index, url: parts[index].image_url };
    }
  }
  return found;
}

function nativeImagePath(part) {
  if (part?.type === 'local_image') return part.path;
  if (part?.type === 'image') return codexImagePath({ type: 'image', url: part.image_url ?? part.url });
  return null;
}

async function indexImageHistory(config, source, filePath, targets, found) {
  const segment = await openImageHistoryFile(config, filePath);
  if (!segment) return;
  const { file, path, meta } = segment;
  const byTurn = new Map();
  for (const message of targets.values()) {
    const group = byTurn.get(message.turnId) ?? [];
    group.push(message);
    byTurn.set(message.turnId, group);
  }
  try {
    let previous;
    let activeTurn;
    for await (const frame of imageHistoryFrames(file, meta.size)) {
      if (!frame.data) {
        previous = undefined;
        continue;
      }
      if (frame.offset === 0) {
        const header = imageHistoryRecord(frame.data);
        if (header?.type !== 'session_meta' || header.payload?.id !== source.id) return;
        continue;
      }
      const media = frame.data.includes('"input_image"');
      if (!(media || previous || frame.data.includes('"task_started"') || frame.data.includes('"task_complete"'))) continue;
      const record = imageHistoryRecord(frame.data);
      const payload = record?.payload;
      if (media && record?.type === 'response_item' && payload?.role === 'user') {
        previous = { ...frame, record };
        continue;
      }
      if (record?.type === 'event_msg' && payload?.type === 'task_started') activeTurn = payload.turn_id;
      if (record?.type === 'event_msg' && payload?.type === 'task_complete') activeTurn = undefined;
      // These records can be inserted between the original input and its message receipt.
      if (record?.type === 'turn_context' || record?.type === 'token_usage_record' ||
          (record?.type === 'event_msg' && payload?.type === 'token_count')) continue;
      const input = previous;
      previous = undefined;
      if (!input || record?.type !== 'event_msg') continue;

      let message;
      let legacyPaths;
      const item = payload?.item;
      if (payload?.type === 'item_completed' && payload.thread_id === source.id && item?.type === 'UserMessage' &&
          Array.isArray(item.content)) {
        const candidate = targets.get(JSON.stringify([payload.turn_id, item.id]));
        if (candidate && Math.abs(candidate.at - payload.started_at_ms) <= 10 &&
            Math.abs(candidate.at - Date.parse(input.record.timestamp)) <= 10) message = candidate;
      } else if (payload?.type === 'user_message' && typeof payload.message === 'string' && Array.isArray(payload.local_images)) {
        // Older rollouts lack a completed item. Use the enclosing identified turn and a unique full input.
        legacyPaths = payload.local_images;
        const candidates = (byTurn.get(payload.turn_id ?? activeTurn) ?? []).filter((candidate) =>
          typeof candidate.text === 'string' && normalizedText(candidate.text) === normalizedText(payload.message) &&
          Math.abs(candidate.at - Date.parse(record.timestamp)) < 1000 &&
          Math.abs(Date.parse(record.timestamp) - Date.parse(input.record.timestamp)) < 1000 &&
          candidate.pictures.length === legacyPaths.length && candidate.pictures.every((part, index) =>
            imagePathIdentity(codexImagePath(part)) === imagePathIdentity(legacyPaths[index])));
        if (candidates.length === 1) message = candidates[0];
      }
      if (!message) continue;
      const inputParts = input.record.payload.content;
      if (!Array.isArray(inputParts)) continue;
      const pictureSlots = inputParts.flatMap((entry, index) => entry.type === 'input_image' ? [index] : []);
      // An inline image has no pathname marker. Only an exact completed native item
      // with every image slot accounted for can locate it in the paired model input.
      const positional = !legacyPaths && pictureSlots.length === message.pictures.length &&
        message.pictures.every((part, index) => {
          const original = codexImagePath(part);
          const native = item.content[part.index];
          if (original === null) return part.type === 'image' && native?.type === 'image' && nativeImagePath(native) === null &&
            !imageMarker.test(inputParts[pictureSlots[index] - 1]?.text?.trim() ?? '');
          return imagePathIdentity(nativeImagePath(native)) === imagePathIdentity(original) &&
            imageHistoryPart(input.record, index + 1, original)?.index === pictureSlots[index];
        });
      for (const [index, part] of message.pictures.entries()) {
        const original = codexImagePath(part);
        const native = item?.content?.[part.index];
        if (original === null && !positional) continue;
        if (original !== null && !legacyPaths && imagePathIdentity(nativeImagePath(native)) !== imagePathIdentity(original)) continue;
        const picture = original === null
          ? { index: pictureSlots[index], url: inputParts[pictureSlots[index]].image_url }
          : imageHistoryPart(input.record, index + 1, original);
        const range = input.ranges?.get(picture?.url);
        if (!range && !(typeof picture?.url === 'string' && picture.url.startsWith('data:image/'))) continue;
        const key = message.key + ':' + part.index;
        const refs = found.get(key) ?? [];
        refs.push({ path, meta, offset: input.offset, length: input.length, index: picture.index, range });
        found.set(key, refs);
      }
    }
  } finally { await file.close(); }
}

async function readHistoryImage(config, ref) {
  const segment = await openImageHistoryFile(config, ref.path).catch(() => null);
  if (!segment) return null;
  try {
    // A rollout is append-only while Codex keeps writing it. Growth after indexing keeps the
    // indexed bytes in place. Any other change requires a fresh index.
    const end = ref.range ? ref.range.offset + ref.range.length : ref.offset + ref.length;
    const intact = (stat) => stat.dev === ref.meta.dev && stat.ino === ref.meta.ino && (stat.size > ref.meta.size
      ? ref.meta.size >= end
      : ['size', 'mtimeMs', 'ctimeMs'].every((key) => stat[key] === ref.meta[key]));
    if (!intact(segment.meta)) return null;
    if (ref.range) {
      const data = await readT3ArchiveBytes(segment.file, ref.range.length, ref.range.offset);
      return intact(await segment.file.stat()) ? inlineImage(data.toString('ascii')) : null;
    }
    const data = await readT3ArchiveBytes(segment.file, ref.length, ref.offset);
    return intact(await segment.file.stat()) ? inlineImage(imageHistoryRecord(data)?.payload?.content?.[ref.index]?.image_url) : null;
  } catch {
    return null;
  } finally { await segment.file.close(); }
}

export function codexHistoryImageRecovery(config, source, messages, olderPaths) {
  const targets = new Map(messages.filter((message) => message.pictures.length > 0)
    .map((message) => [JSON.stringify([message.turnId, message.id]), message]));
  const scan = async (files) => {
    const indexed = new Map();
    for (const file of files) await indexImageHistory(config, source, file, targets, indexed).catch(() => {});
    return indexed;
  };
  let current;
  let older;
  const resolve = async (refs, expectedDigest) => {
    let image;
    let reason = 'missingImage';
    const tried = new Set();
    for (const ref of refs ?? []) {
      if (ref.range?.length > maxEncodedImage) {
        reason = 'imageTooLarge';
        continue;
      }
      const bytes = await readHistoryImage(config, ref);
      if (!bytes) continue;
      const digest = imageDigest(bytes);
      if (tried.has(digest)) continue;
      tried.add(digest);
      const decoded = await validatedCodexImage(config, bytes, expectedDigest);
      if (!decoded.bytes) {
        reason = decoded.reason;
        continue;
      }
      if (image) return { reason: 'imageHistoryConflict' };
      image = decoded;
    }
    return image ?? { reason };
  };
  return async (message, part, expectedDigest = null) => {
    const key = message.key + ':' + part.index;
    current ??= scan([source.rollout]);
    const original = await resolve((await current).get(key), expectedDigest);
    if (original.bytes || original.reason === 'imageHistoryConflict') return original;
    older ??= (olderPaths?.(source.id) ?? codexImageHistoryFiles(config.codexHome, new Set([source.id]))).then((paths) =>
      scan(paths.filter((path) => path !== source.rollout)));
    const fallback = await resolve((await older).get(key), expectedDigest);
    return fallback.reason === 'missingImage' ? original : fallback;
  };
}

const activeRolloutPollMs = 3500;
const rolloutVersion = (meta, archived) =>
  `${meta.dev}:${meta.ino}:${meta.size}:${meta.mtimeMs}:${meta.ctimeMs}:${archived}`;

function conversationTurn({ id, status, startedAt, completedAt, items }) {
  // Tool output can be large. Retain the messages this sync pass can actually use.
  return { id, status, startedAt, completedAt, items: items.filter(({ type }) => type === 'userMessage' || type === 'agentMessage') };
}

export class CodexChangeMonitor {
  #watcher;
  #changed = new Set();
  #rescan = true;
  #nextOpen = 0;
  #resolve;
  #wakeRequested = false;
  #notBefore = 0;
  #nextActivePoll = 0;
  #archiveStamp;

  constructor(root) {
    this.root = root;
  }

  requestRescan() {
    this.#rescan = true;
    this.#resolve?.();
  }

  wake() {
    this.#wakeRequested = true;
    this.#resolve?.();
  }

  take() {
    const now = Date.now();
    if (!this.#watcher && now >= this.#nextOpen) this.#open();
    const pollActive = now >= this.#nextActivePoll;
    if (pollActive) {
      // Moving or restoring an archived rollout can be missed by the recursive watch.
      let stamp;
      try {
        const info = statSync(join(this.root, 'archived_sessions'), { bigint: true });
        stamp = `${info.dev}:${info.ino}:${info.mtimeNs}:${info.ctimeNs}`;
      } catch (error) { stamp = error.code ?? 'unreadable'; }
      if (this.#archiveStamp !== stamp) this.#rescan = true;
      this.#archiveStamp = stamp;
    }
    const rescan = this.#rescan || !this.#watcher;
    if (rescan || pollActive) this.#nextActivePoll = now + activeRolloutPollMs;
    const result = { rescan, ids: this.#changed, pollActive };
    this.#rescan = false;
    this.#wakeRequested = false;
    this.#changed = new Set();
    this.#notBefore = now + 350;
    return result;
  }

  #open() {
    this.#nextOpen = Date.now() + 60000;
    try {
      this.#watcher = watch(this.root, { recursive: true }, (event, path) => {
        if (path === null) {
          this.requestRescan();
          return;
        }
        const scope = path === 'sessions' || path === 'archived_sessions' ||
          path.startsWith('sessions/') || path.startsWith('archived_sessions/');
        if (!scope) return;
        const match = changedRollout.exec(basename(path));
        if (event === 'rename' || match === null) this.#rescan = true;
        if (match !== null) this.#changed.add(match[1]);
        this.#resolve?.();
      });
      this.#watcher.on('error', () => {
        this.close();
        this.requestRescan();
      });
      this.#rescan = true;
    } catch {
      // A periodic scan takes over when the volume does not support recursive events.
    }
  }

  async wait(signal) {
    const wait = (delay, interruptible) => new Promise((resolve) => {
      const complete = () => {
        clearTimeout(timer);
        signal?.removeEventListener('abort', complete);
        if (this.#resolve === complete) this.#resolve = undefined;
        resolve();
      };
      const timer = setTimeout(complete, delay);
      signal?.addEventListener('abort', complete, { once: true });
      if (interruptible) this.#resolve = complete;
      if (signal?.aborted) complete();
    });
    if (!this.#wakeRequested && !this.#rescan && this.#changed.size === 0) {
      const untilPoll = this.#nextActivePoll - Date.now();
      await wait(untilPoll > 0 ? Math.min(untilPoll, activeRolloutPollMs) : activeRolloutPollMs, true);
    }
    const delay = this.#notBefore - Date.now();
    if (delay > 0 && !signal?.aborted) await wait(delay);
  }

  close() {
    const watcher = this.#watcher;
    this.#watcher = undefined;
    watcher?.close();
  }
}

export function codexSyncNamedProjectRoot(fallback) {
  try {
    const config = readCodexSyncConfig();
    return config === null ? fallback : readCodexSyncControls(config).projectRoot ?? fallback;
  } catch {
    return fallback;
  }
}

export function readCodexSyncLastChange(config) {
  try {
    const snapshot = JSON.parse(readFileSync(config.healthPath, 'utf8'));
    if (snapshot?.codexHome === config.codexHome && snapshot?.providerInstanceId === config.providerInstanceId &&
        Number.isSafeInteger(snapshot.lastChangeAt)) {
      return { at: snapshot.lastChangeAt, kind: snapshot.lastChangeKind ?? null };
    }
  } catch {
    // A new directory has no previous snapshot.
  }
  return { at: null, kind: null };
}

async function readCodexDesktopProjects(codexHome, includePlacement = false) {
  const databasePath = join(codexHome, '.codex-global-state.sqlite');
  const host = 'local:' + codexHome;
  const placement = (get) => includePlacement ? {
    assignments: get('thread-project-assignments', undefined),
    projectless: get('projectless-thread-ids', undefined),
  } : {};
  const placementMaps = (stored = {}, fallback = {}) => includePlacement ? {
    assignments: stored.assignments ?? fallback.assignments ?? {},
    projectless: new Set(stored.projectless ?? fallback.projectless ?? []),
  } : {};
  let nativeIds;
  let storedPlacement;
  if (await stat(databasePath).then((entry) => entry.isFile(), (error) => {
    if (error.code === 'ENOENT') return false;
    throw error;
  })) {
    const database = new DatabaseSync(databasePath, { readOnly: true });
    try {
      // node:sqlite blocks the T3 server event loop while it waits for a lock.
      database.exec('PRAGMA busy_timeout = 150');
      const projects = readDesktopSetting(database, 'local-projects', undefined);
      nativeIds = readDesktopSetting(database, desktopProjectMappingKey, {})[host] ?? {};
      storedPlacement = placement((key, fallback) => readDesktopSetting(database, key, fallback));
      if (projects !== undefined) return { projects, nativeIds, registryAvailable: true, ...placementMaps(storedPlacement) };
    } finally {
      database.close();
    }
  }
  const legacy = JSON.parse(await readFile(join(codexHome, '.codex-global-state.json'), 'utf8').catch((error) => {
    if (error.code === 'ENOENT') return '{}';
    throw error;
  }));
  return {
    projects: legacy['local-projects'] ?? {},
    nativeIds: nativeIds ?? legacy[desktopProjectMappingKey]?.[host] ?? {},
    registryAvailable: Object.hasOwn(legacy, 'local-projects'),
    ...placementMaps(storedPlacement, placement((key, fallback) => legacy[key] ?? fallback)),
  };
}

export async function readCodexDesktopProjectRoots(codexHome) {
  const { projects, nativeIds } = await readCodexDesktopProjects(codexHome);
  const roots = new Map();
  for (const project of Object.values(projects)) {
    if (typeof project?.id !== 'string' || !Array.isArray(project.rootPaths)) continue;
    for (const path of project.rootPaths) {
      if (typeof path !== 'string' || !isAbsolute(path)) continue;
      roots.set(await realpath(path).catch(() => path), { id: project.id, nativeId: nativeIds[project.id] });
    }
  }
  return roots;
}

function withCodexDesktopThreadCatalog(codexHome, readOnly, operation) {
  const directory = join(codexHome, 'sqlite');
  const path = join(directory, 'codex.db');
  const owner = process.getuid();
  const parent = lstatSync(directory, { throwIfNoEntry: false });
  if (!parent?.isDirectory() || parent.uid !== owner) return null;
  const file = lstatSync(path, { throwIfNoEntry: false });
  if (!file?.isFile() || file.uid !== owner) return null;

  const url = pathToFileURL(path);
  url.searchParams.set('mode', readOnly ? 'ro' : 'rw');
  const database = new DatabaseSync(url.href, { readOnly });
  try {
    // A catalog lock must not keep the T3 event loop waiting.
    database.exec('PRAGMA busy_timeout = 150');
    const { amount } = database.prepare(`SELECT count(*) AS amount FROM sqlite_schema WHERE type='table' AND name IN (
      'local_thread_catalog', 'local_thread_catalog_hosts', 'local_thread_catalog_metadata',
      'local_thread_catalog_sync_state', 'local_thread_catalog_scan_checkpoints', 'local_thread_catalog_scan_entries')`).get();
    if (amount !== 6 || database.prepare("SELECT host_kind FROM local_thread_catalog_hosts WHERE host_id='local'").get()?.host_kind !== 'local') {
      return null;
    }
    return operation(database);
  } finally {
    database.close();
  }
}

export async function codexDesktopWorkspaceRoot(path) {
  if (!isAbsolute(path)) throw new Error('A Codex project needs an absolute local folder');
  const canonical = await realpath(path);
  if (!(await stat(canonical)).isDirectory()) throw new Error('A Codex project needs an existing local folder');
  return canonical;
}

export async function openNewCodexDesktopProject(config, root) {
  const desktopHome = await realpath(join(userInfo().homedir, '.codex')).catch(() => null);
  if (desktopHome !== config.codexHome || await codexDesktopWorkspaceRoot(root) !== root) {
    throw new Error('The project is outside the verified Codex desktop connection');
  }
  // The desktop's own folder event registers both its sidebar entry and the native project.
  return new Promise((resolve, reject) => {
    execFile('/usr/bin/open', ['-g', '-a', config.codexDesktopApplication, root], { timeout: 10000 }, (error) => {
      if (error) reject(error);
      else resolve();
    });
  });
}

function readDesktopSetting(database, key, fallback) {
  const entry = database.prepare("SELECT value FROM settings WHERE scope = 'global' AND key = ?").get(key);
  return entry === undefined ? fallback : JSON.parse(entry.value);
}

function isLocalFolderProject(project) {
  return typeof project?.id === 'string' && Array.isArray(project.rootPaths) && project.rootPaths.length === 1 &&
    typeof project.rootPaths[0] === 'string' && isAbsolute(project.rootPaths[0]) &&
    project.chatGptBacking == null && project.chatGptCreation == null && project.retiredChatGptBacking == null;
}

const nativeProjectRegistrationKey = 'codex.t3Sync.registrationKey';

async function nativeFolderProjectRoot(project) {
  if (typeof project?.id !== 'string' || project.roots?.length !== 1 ||
      ['codex.chatGptBacking', 'codex.chatGptBackingCreation', 'codex.retiredChatGptBacking'].some(
        (key) => project.metadata?.[key] != null)) return null;
  const path = project.roots[0]?.path;
  return typeof path === 'string' && isAbsolute(path) ? await realpath(path).catch(() => path) : null;
}

export async function codexProjectContainsDirectory(root, directory) {
  if (typeof directory !== 'string' || !isAbsolute(directory)) return false;
  const path = await realpath(directory).catch(() => null);
  if (path === null) return false;
  const child = relative(root, path);
  return !isAbsolute(child) && child !== '..' && !child.startsWith('..' + sep);
}

export async function resolveProjectAssignmentTarget(target, catalog) {
  if (target.codex_project_id === null) return { reason: 'projectChatWaitingForRegistration' };
  const root = await codexDesktopWorkspaceRoot(target.workspace_root).catch(() => null);
  if (root === null) return { reason: 'missingProjectFolder' };
  if (root !== target.bound_root) return { reason: 'projectRegistrationChanged' };
  if (catalog === null) return { reason: 'projectChatCatalogUnavailable' };
  let nativeId = target.codex_project_id;
  let legacyId = null;
  if (target.native_project_key === null) {
    legacyId = nativeId;
    if (catalog.desktopRoots.get(legacyId) !== root) return { reason: 'projectRegistrationChanged' };
    nativeId = catalog.nativeIds[legacyId];
    if (typeof nativeId !== 'string') return { reason: 'projectChatWaitingForRegistration', root, legacyId };
  }
  if (catalog.nativeRoots.get(nativeId) !== root) return { reason: 'projectRegistrationChanged', root, legacyId };
  return { nativeId, legacyId, root };
}

export async function writeCodexSyncState(path, text) {
  const temp = path + '.' + randomUUID() + '.tmp';
  try {
    const file = await open(temp, 'wx', 0o600);
    try {
      await file.writeFile(text);
      // Flush before rename so a crash cannot publish an empty or partial state file.
      await file.sync();
    } finally {
      await file.close();
    }
    await rename(temp, path);
  } finally {
    await unlink(temp).catch(() => {});
  }
}

const staleTranscriptTemporary = /^\.t3-transcript-(?:follow-)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

// Publishing stages files beside the rollouts. A crash can leave one behind, so remove old
// staging files owned by this user. A recent one may belong to a write in progress.
async function removeStaleTranscriptTemporaries(codexHome, olderThanMs = 60 * 60 * 1000) {
  const cutoff = Date.now() - olderThanMs;
  for (const name of ['sessions', 'archived_sessions']) {
    const root = join(codexHome, name);
    const entries = await readdir(root, { recursive: true, withFileTypes: true }).catch(() => []);
    for (const entry of entries) {
      if (!entry.isFile() || !staleTranscriptTemporary.test(entry.name)) continue;
      const path = join(entry.parentPath, entry.name);
      const place = relative(root, path);
      if (isAbsolute(place) || place.startsWith('..')) continue;
      const meta = await lstat(path).catch(() => null);
      if (!meta?.isFile() || meta.uid !== process.getuid() || meta.mtimeMs > cutoff) continue;
      await unlink(path).catch(() => {});
    }
  }
}

export function hashSyncKey(value) {
  return createHash('sha256').update(value).digest('hex').slice(0, 32);
}

const orcaBotKickoff = 'Orca: you were just created. Start your first-run setup.';

function orcaBotsDirectory(config) {
  if (config.resolvedOrcaBotsPath === undefined) {
    const path = join(config.orcaUserHome, '.orca', 'bots');
    try {
      config.resolvedOrcaBotsPath = realpathSync(path);
    } catch {
      config.resolvedOrcaBotsPath = path;
    }
  }
  return config.resolvedOrcaBotsPath;
}

export function isOrcaBotWorkspace(config, source) {
  return config.orcaUserHome !== undefined && source.originator === 'orca_desktop' &&
    typeof source.workspaceRoot === 'string' &&
    dirname(source.workspaceRoot) === orcaBotsDirectory(config);
}

export function resemblesOrcaBotKickoff(message) {
  if (message.role !== 'user' || message.pictures.length > 0) return false;
  const text = message.text.trim();
  return text.startsWith(orcaBotKickoff) ||
    (text.startsWith('[Orca: you are in your first run ') && text.includes(orcaBotKickoff));
}

export async function readOrcaBotConversation(config, source) {
  if (!isOrcaBotWorkspace(config, source) || source.parentThreadId != null || source.attachedToThreadId != null) return null;
  const root = source.workspaceRoot;
  const storage = join(config.orcaUserHome, 'Library', 'Application Support', 'Orca');
  let profile, journal;
  try {
    const [definition, profiles] = await Promise.all([
      readFile(join(root, 'bot.json'), 'utf8').then(JSON.parse),
      readFile(join(storage, 'orca-profile-index.json'), 'utf8').then(JSON.parse),
    ]);
    const id = profiles.activeProfileId;
    if (typeof id !== 'string' || !/^[A-Za-z0-9_-]+$/.test(id) || definition.agent !== 'codex') return null;
    profile = new DatabaseSync(join(storage, 'profiles', id, 'profile-state.db'), { readOnly: true });
    profile.exec('PRAGMA busy_timeout = 60');
    const document = profile.prepare('SELECT payload FROM profile_state_documents WHERE domain = ?');
    const bots = JSON.parse(document.get('bots')?.payload ?? '[]');
    const workspaces = JSON.parse(document.get('folderWorkspaces')?.payload ?? '[]');
    const bot = bots.find((item) => item.id === definition.id && item.agent === 'codex' && item.hostId === 'local' &&
      item.folder === basename(root));
    if (!bot || typeof bot.folderWorkspaceId !== 'string') return null;
    const workspace = workspaces.find((item) => item.id === bot.folderWorkspaceId && item.connectionId == null);
    const workspacePath = workspace?.folderPath;
    if (typeof workspacePath !== 'string' || !isAbsolute(workspacePath) ||
        await realpath(workspacePath).catch(() => null) !== root) return null;

    journal = new DatabaseSync(join(storage, 'agent-session-domain.db'), { readOnly: true });
    journal.exec('PRAGMA busy_timeout = 60');
    const sessions = journal.prepare(`
      SELECT DISTINCT chat.session_id FROM journal_chat_state AS chat
      WHERE chat.workspace_id = ? AND (
        EXISTS (SELECT 1 FROM journal_submission_attempts AS attempt
          WHERE attempt.session_id = chat.session_id AND attempt.epoch = chat.epoch AND attempt.codex_thread_id = ?)
        OR EXISTS (SELECT 1 FROM journal_items AS item
          WHERE item.session_id = chat.session_id AND item.epoch = chat.epoch AND item.codex_thread_id = ?)
      ) LIMIT 2
    `).all('folder:' + bot.folderWorkspaceId, source.id, source.id);
    if (sessions.length !== 1) return null;
    const submissions = journal.prepare(`
      SELECT DISTINCT attempt.codex_turn_id AS turn, json_extract(item.payload_json, '$.body.origin') AS origin
      FROM journal_submission_attempts AS attempt
      JOIN journal_items AS item ON item.session_id = attempt.session_id AND item.epoch = attempt.epoch
        AND item.item_id = attempt.item_id
      WHERE attempt.session_id = ? AND attempt.codex_thread_id = ? AND attempt.codex_turn_id IS NOT NULL
        AND item.message_role = 'user'
    `).all(sessions[0].session_id, source.id);
    const label = String(bot.name ?? '').replace(/\s+/g, ' ').trim() || basename(root);
    const title = bot.folder === 'bot' ? 'Orca Bot' : 'Orca Bot · ' + Array.from(label).slice(0, 100).join('');
    return { id: bot.id, root, workspacePath, title,
      submittedTurns: new Set(submissions.map(({ turn }) => turn)),
      kickoffTurns: new Set(submissions.filter(({ origin }) => origin === 'bot-created').map(({ turn }) => turn)) };
  } catch {
    // Orca may still be committing the session or may have relocated an inactive profile.
    return null;
  } finally {
    journal?.close();
    profile?.close();
  }
}

export function isBrowserCompletionMarker(text) {
  return typeof text === 'string' && /^\s*::browser-complete\{title="(?:[^"\\\r\n]|\\.)*"\}\s*$/.test(text);
}

function isMirroredDisplayRecord(record, messageId) {
  return record.runId === null &&
    (record.threadId?.startsWith('import:codex-desktop-local:') || messageId?.includes(':codex-sync:'));
}

export function isMirroredBrowserMessage(message) {
  return message.role === 'assistant' && isMirroredDisplayRecord(message, message.id) &&
    isBrowserCompletionMarker(message.text);
}

export function isMirroredBrowserItem(item) {
  return item.type === 'assistant_message' && isMirroredDisplayRecord(item, item.messageId) &&
    isBrowserCompletionMarker(item.text);
}

export function isHiddenMirroredDisplayItem(item) {
  return isMirroredBrowserItem(item) ||
    ((item.type === 'user_message' || item.type === 'assistant_message') && item.text === '' &&
      !item.attachments?.length && isMirroredDisplayRecord(item, item.messageId));
}

export function hideMirroredDisplayMarkers(projection) {
  return {
    ...projection,
    messages: projection.messages.filter((message) =>
      !isMirroredBrowserMessage(message) &&
      !(message.text === '' && !message.attachments?.length && isMirroredDisplayRecord(message, message.id))),
    turnItems: projection.turnItems.filter((item) => !isHiddenMirroredDisplayItem(item)),
    visibleTurnItems: projection.visibleTurnItems.filter(({ item }) => !isHiddenMirroredDisplayItem(item)),
  };
}

export function createCodexStandbyBridge() {
  if (process.env.CODEX_T3_SYNC_STANDBY !== '1' || !process.connected) return null;
  let sequence = 0;
  const requests = new Map();
  const receive = (message) => {
    if (message?.channel !== 'codex-sync-standby' || !requests.has(message.id)) return;
    requests.get(message.id)(message);
  };
  process.on('message', receive);
  const request = (type, data = {}) => new Promise((resolve, reject) => {
    const id = ++sequence;
    const expire = () => {
      requests.delete(id);
      reject(new Error('The sync supervisor did not acknowledge ' + type));
    };
    const timer = setTimeout(expire, 4500).unref();
    requests.set(id, (message) => {
      clearTimeout(timer);
      requests.delete(id);
      if (message.ok) resolve(message.result);
      else reject(new Error('The sync supervisor could not perform ' + type));
    });
    process.send({ channel: 'codex-sync-standby', id, type, ...data }, (error) => {
      if (!error || !requests.has(id)) return;
      clearTimeout(timer);
      expire();
    });
  });
  return {
    begin: (force) => request('begin', { force }),
    finish: (result) => request('finish', { result }),
    close: () => {
      process.off('message', receive);
      for (const finish of requests.values()) finish({ ok: false });
    },
  };
}

export function watchT3DatabaseWrites(dbPath) {
  let db;
  try {
    db = new DatabaseSync(dbPath, { readOnly: true });
    db.exec("PRAGMA busy_timeout = 50");
    const read = db.prepare("PRAGMA data_version");
    return {
      version() {
        try { return read.get().data_version; }
        catch { return null; }
      },
      close: () => db.close(),
    };
  } catch {
    db?.close();
    return null;
  }
}

export class CodexHistoryReader {
  #child;
  #pending = new Map();
  #nextId = 0;
  #inventory;
  #observedTurns = new Map();
  #readTurns = new Map();
  #lastFullScan = 0;
  #transcriptWriterCompatibility;
  #ready;
  // Listed threads the last full scan could not sync, and unlisted IDs on a short backoff.
  // A file event for them alone does not repeat the full scan. The periodic scan still does.
  #unsyncableIds = new Set();
  #cleanupStarted = false;
  #unlistedUntil = new Map();

  constructor(config) {
    this.config = config;
    this.observed = new Map();
  }

  close() {
    if (this.#child) this.#disconnect(this.#child);
  }

  // Every caller waits for the same handshake. A request must not reach the app-server
  // before initialize completes.
  #connect() {
    if (!this.#ready) {
      const ready = this.#start().catch((error) => {
        if (this.#ready === ready) this.#ready = undefined;
        throw error;
      });
      this.#ready = ready;
    }
    return this.#ready;
  }

  async #start() {
    const child = spawn(this.config.codexBinary, ['app-server', '--listen', 'stdio://'], {
      env: { ...process.env, CODEX_HOME: this.config.codexHome },
      stdio: ['pipe', 'pipe', 'ignore'],
      cwd: this.config.codexHome,
    });
    this.#child = child;
    child.stdin.on('error', () => this.#disconnect(child));
    child.on('error', () => this.#disconnect(child));
    child.on('exit', () => this.#disconnect(child));
    const receive = (line) => {
      let message;
      try {
        message = JSON.parse(line);
      } catch {
        return;
      }
      const pending = this.#pending.get(message.id);
      if (!pending) return;
      this.#pending.delete(message.id);
      clearTimeout(pending.timer);
      if (message.error) {
        const error = new Error(pending.method + ' returned ' + message.error.code);
        error.rpcMessage = message.error.message;
        pending.reject(error);
      } else pending.resolve(message.result);
    };
    // App-server frames are delimited by LF. readline can also split on a lone CR in a response.
    let partial = '';
    child.stdout.setEncoding('utf8').on('data', (chunk) => {
      let start = 0;
      for (let end; (end = chunk.indexOf('\n', start)) !== -1; start = end + 1) {
        receive(partial + chunk.slice(start, end));
        partial = '';
      }
      partial += chunk.slice(start);
    });
    try {
      const initialized = await this.#send('initialize', {
        clientInfo: { name: 't3_code_local_history_sync', version: '1.0.0' },
        capabilities: { experimentalApi: true },
      });
      this.cliVersion = /\/(\d+\.\d+[^\s]*)/.exec(initialized.userAgent ?? '')?.[1];
      child.stdin.write('{"method":"initialized","params":{}}\n');
    } catch (error) {
      this.#disconnect(child);
      throw error;
    }
  }

  // Stop the app-server and wait until it no longer uses its home directory.
  async #shutdown() {
    const child = this.#child;
    if (!child) return;
    const exited = child.exitCode !== null || child.signalCode !== null ? Promise.resolve()
      : new Promise((resolve) => {
        const timer = setTimeout(resolve, 5000);
        child.once('close', () => { clearTimeout(timer); resolve(); });
      });
    this.#disconnect(child);
    await exited;
  }

  #disconnect(child) {
    if (!child || this.#child !== child) return;
    this.#child = undefined;
    this.#ready = undefined;
    this.#transcriptWriterCompatibility = undefined;
    child.kill();
    for (const request of this.#pending.values()) {
      clearTimeout(request.timer);
      request.reject(new Error('Codex history reader disconnected'));
    }
    this.#pending.clear();
  }

  #send(method, params) {
    const child = this.#child;
    if (!child) return Promise.reject(new Error('Codex history reader disconnected'));
    const id = ++this.#nextId;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => this.#disconnect(child), 18000);
      this.#pending.set(id, { method, timer, resolve, reject });
      try {
        child.stdin.write(JSON.stringify({ id, method, params }) + '\n');
      } catch (error) {
        clearTimeout(timer);
        this.#pending.delete(id);
        reject(error);
      }
    });
  }

  async #paged(method, params, mapEntry = undefined) {
    await this.#connect();
    const data = [];
    let cursor = null;
    const visited = new Set();
    do {
      const page = await this.#send(method, { ...params, cursor });
      data.push(...(mapEntry === undefined ? page.data : page.data.map(mapEntry)));
      cursor = page.nextCursor ?? null;
      // A repeated cursor would return the same page forever, and the list would be incomplete.
      if (cursor !== null && visited.has(cursor)) throw new Error(method + ' returned a repeated page cursor');
      visited.add(cursor);
    } while (cursor !== null);
    return data;
  }

  async listFolderProjects() {
    const projects = await this.#paged('project/list', { limit: 100 });
    const roots = new Map();
    for (const project of projects) {
      const root = await nativeFolderProjectRoot(project);
      if (root === null) continue;
      const matches = roots.get(root) ?? [];
      matches.push({ id: project.id, name: project.name, registrationKey: project.metadata?.[nativeProjectRegistrationKey] });
      roots.set(root, matches);
    }
    return roots;
  }

  async trustNewT3ProjectFolder(root, canTrust) {
    await this.#connect();
    const snapshot = await this.#send('config/read', { includeLayers: true, cwd: null });
    const projects = snapshot.config?.projects ?? {};
    if (projects[root]?.trust_level != null) return true;
    const untrustedRoots = await Promise.all(Object.entries(projects)
      .filter(([path, project]) => isAbsolute(path) && project?.trust_level === 'untrusted')
      .map(([path]) => realpath(path).catch(() => path)));
    if (untrustedRoots.some((parent) => {
      const child = relative(parent, root);
      return !isAbsolute(child) && child !== '..' && !child.startsWith('..' + sep);
    })) return true;
    if (!canTrust()) return false;
    const userLayer = snapshot.layers?.find((layer) => layer.name?.type === 'user');
    const result = await this.#send('config/batchWrite', {
      edits: [{ keyPath: `projects.${JSON.stringify(root)}.trust_level`, mergeStrategy: 'replace', value: 'trusted' }],
      expectedVersion: userLayer?.version ?? null,
      filePath: null,
    });
    if (result.status !== 'ok') throw new Error('Codex kept the existing folder trust policy');
    const verified = await this.#send('config/read', { includeLayers: false, cwd: null });
    return verified.config?.projects?.[root]?.trust_level === 'trusted';
  }

  async projectAssignmentCatalog(includeDesktop) {
    const projects = await this.listFolderProjects();
    const nativeRoots = new Map();
    for (const [root, matches] of projects) {
      for (const { id } of matches) nativeRoots.set(id, root);
    }
    const desktopRoots = new Map();
    const desktop = includeDesktop ? await readCodexDesktopProjects(this.config.codexHome, true) : null;
    for (const project of Object.values(desktop?.projects ?? {})) {
      if (!isLocalFolderProject(project)) continue;
      const root = await realpath(project.rootPaths[0]).catch(() => null);
      if (root !== null) desktopRoots.set(project.id, root);
    }
    return {
      nativeRoots, desktopRoots, nativeIds: desktop?.nativeIds ?? {},
      placements: desktop?.assignments ?? {}, projectless: desktop?.projectless ?? new Set(),
    };
  }

  async addFolderProject(root, name, registrationKey) {
    await this.#connect();
    const { project } = await this.#send('project/create', {
      idempotencyKey: registrationKey,
      name,
      roots: [{ path: root }],
      metadata: { [nativeProjectRegistrationKey]: registrationKey },
    });
    if (await nativeFolderProjectRoot(project) !== root ||
        project.metadata?.[nativeProjectRegistrationKey] !== registrationKey) {
      throw new Error('Codex returned a project that does not match the requested folder');
    }
    return project.id;
  }

  async readProject(projectId) {
    await this.#connect();
    try {
      return (await this.#send('project/read', { projectId })).project;
    } catch (error) {
      if (error.rpcMessage === 'project not found: ' + projectId) return null;
      throw error;
    }
  }

  async transcriptImportDefaults() {
    await this.#connect();
    const defaults = await this.#send('config/read', { includeLayers: false, cwd: null });
    const provider = defaults.config?.model_provider;
    return { provider: typeof provider === 'string' && provider.length > 0 ? provider : 'openai', version: this.cliVersion ?? '0.171.0' };
  }

  async prepareT3NativeThread({ threadId, id, cwd, createdAt, published }, canApply) {
    if (id !== t3TranscriptNativeId(this.config.codexHome, threadId)) throw new Error('The new Codex conversation ID changed');
    const workspace = await realpath(cwd);
    if (!await this.hasNativeThread(id)) {
      if (published) throw new Error('The original Codex conversation is missing');
      const { provider, version } = await this.transcriptImportDefaults();
      const creation = new Date(createdAt).toISOString();
      const header = {
        timestamp: creation, ordinal: 0, type: 'session_meta',
        payload: {
          id, session_id: id, timestamp: creation, cwd: workspace, runtime_workspace_roots: [workspace],
          originator: 'T3 Code', cli_version: version, source: 'vscode', model_provider: provider,
          account_scoped: false, history_mode: 'paginated', t3_native_source: threadId,
        },
      };
      try {
        await publishT3Rollout(this.config.codexHome, id, creation, JSON.stringify(header) + '\n', canApply);
      } catch (error) {
        if (error.code !== 'EEXIST') throw error;
      }
    }
    const thread = await this.requireLocalThread(id);
    if (thread.originator !== 'T3 Code' || thread.historyMode !== 'paginated' ||
        thread.parentThreadId != null || thread.attachedToThreadId != null) {
      throw new Error('The prepared Codex conversation does not match its T3 source');
    }
    if (!published) {
      const meta = await readRolloutHeader(thread.path);
      if (meta.type !== 'session_meta' || meta.payload?.id !== id ||
          meta.payload.t3_native_source !== threadId || (await realpath(thread.cwd)) !== workspace) {
        throw new Error('The reserved Codex conversation does not match its T3 source');
      }
    }
    return thread;
  }

  async requireT3Transcript(id, sourceThreadId, cwd) {
    const thread = await this.requireT3TranscriptOwnership(id, sourceThreadId);
    const workspace = await realpath(cwd).catch(() => null);
    if (workspace === null || (await realpath(thread.cwd).catch(() => null)) !== workspace) {
      throw new Error('Codex did not recognize the imported T3 conversation');
    }
    return thread;
  }

  async requireT3TranscriptOwnership(id, sourceThreadId) {
    const thread = await this.requireLocalThread(id);
    if (id !== t3TranscriptNativeId(this.config.codexHome, sourceThreadId) || thread.originator !== 'T3 Code') {
      throw new Error('The Codex copy is no longer owned by the paired T3 conversation');
    }
    const meta = await readRolloutHeader(thread.path);
    if (meta.type !== 'session_meta' || meta.payload?.id !== id ||
        (meta.payload.t3_transcript_source !== sourceThreadId && !isMigratedT3Transcript(meta.payload))) {
      throw new Error('The imported Codex conversation does not match its T3 source');
    }
    return thread;
  }

  async finishT3TranscriptImport(id, source, destination, proof = undefined) {
    const thread = await this.requireT3Transcript(id, source.thread_id, source.workspace_root);
    return this.#finishTranscript(thread, source, destination, proof);
  }

  async #finishTranscript(thread, source, destination, proof) {
    const id = thread.id;
    if (thread.name !== source.title) await this.#send('thread/name/set', { threadId: id, name: source.title });
    if (destination?.nativeId && thread.projectId == null) {
      const project = await this.readProject(destination.nativeId);
      if (project?.id !== destination.nativeId || await nativeFolderProjectRoot(project) !== source.workspace_root) {
        throw new Error('The imported conversation project changed');
      }
      await this.#send('thread/metadata/update', { threadId: id, projectId: destination.nativeId });
    }
    const archived = relative(this.config.codexHome, thread.path).startsWith('archived_sessions' + sep);
    const expectedProject = thread.projectId ?? destination?.nativeId;
    // The desktop uses indexed history. Seeing the rollout on disk alone is not enough.
    const { data } = await this.#send('thread/list', {
      archived, includedThreadIds: [id], cwd: source.workspace_root, useStateDbOnly: true,
      currentAccountOnly: true, modelProviders: [], sourceKinds: ['vscode'], limit: 2,
      ...(expectedProject === undefined ? {} : { projectId: expectedProject }),
    });
    const indexedTitle = data[0]?.name ?? data[0]?.preview;
    if (data.length !== 1 || data[0].id !== id || indexedTitle !== source.title) {
      return { reason: 'transcriptWaitingForCodexList' };
    }
    if (proof !== undefined && !await this.verifyT3TranscriptVisibility(id, proof)) return { reason: 'transcriptReadback' };
    return { counts: await this.t3TranscriptCounts(id) };
  }

  async restoreT3History(nativeId, source, messages, attachmentsDir, destination, requestId, canApply) {
    if (!nativeThreadIdPattern.test(nativeId)) return { state: 'historyRestoreConflict' };
    const expectedRoot = await realpath(source.workspace_root).catch(() => null);
    if (expectedRoot !== source.workspace_root) return { state: 'historyRestoreProjectChanged' };
    const files = await codexImageHistoryFiles(this.config.codexHome, new Set([nativeId]), true);
    if (files.length > 1) return { state: 'historyRestoreConflict' };
    let proof;
    if (files.length === 1) {
      const file = await this.localRollout(files[0]);
      if (!file) return { state: 'historyRestoreConflict' };
      const { payload } = await readRolloutHeader(file);
      if (payload?.id !== nativeId || payload.t3_transcript_source !== source.thread_id ||
          payload.t3_history_restore_request !== requestId) return { state: 'historyRestorePresent' };
      const records = [];
      let header = true;
      for await (const line of completeRolloutLines(file)) {
        if (header) header = false;
        else if (line.trim()) records.push(JSON.parse(line));
      }
      const selected = new Set(records.flatMap((row, index) => row.t3_transcript_message === undefined ? [] : [index]));
      proof = transcriptTurnProof(records, selected);
    } else {
      const defaults = await this.transcriptImportDefaults();
      const output = await withTranscriptWriter(this.config, nativeId, async (leased) => {
        if (!leased() || !canApply()) return { state: 'historyRestorePaused' };
        if (await this.hasNativeThread(nativeId) ||
            (await codexImageHistoryFiles(this.config.codexHome, new Set([nativeId]), true)).length > 0) {
          return { state: 'historyRestorePresent' };
        }
        const written = await writeT3TranscriptRollout(this.config, source, messages, attachmentsDir,
          defaults.provider, defaults.version, nativeId, () => leased() && canApply(), requestId);
        return written === null ? { state: 'historyRestoreSourceIncomplete' } : { proof: written.proof };
      });
      if (output.state) return { state: output.state === 'busy' ? 'historyRestoreBusy' : output.state };
      proof = output.proof;
    }

    if (!await this.hasNativeThread(nativeId)) return { state: 'historyRestoreIndexing' };
    const thread = await this.requireLocalThread(nativeId);
    const archived = relative(this.config.codexHome, thread.path).startsWith('archived_sessions' + sep);
    if (archived !== Boolean(source.archived_at) || thread.originator !== 'T3 Code' ||
        (await realpath(thread.cwd).catch(() => null)) !== expectedRoot ||
        (thread.projectId != null && destination?.nativeId != null && thread.projectId !== destination.nativeId) ||
        (await readRolloutHeader(thread.path)).payload?.t3_history_restore_request !== requestId) {
      return { state: 'historyRestoreConflict' };
    }
    if (!canApply()) return { state: 'historyRestorePaused' };
    const verified = await this.#finishTranscript(thread, source, destination, proof);
    return verified.counts ? { state: 'historyRestored', counts: verified.counts }
      : { state: verified.reason === 'transcriptWaitingForCodexList' ? 'historyRestoreIndexing' : 'historyRestoreReadback' };
  }

  async t3TranscriptCounts(id) {
    const turns = await this.#paged('thread/turns/list', { threadId: id, itemsView: 'full', limit: 30 });
    const items = turns.flatMap((turn) => turn.items);
    const users = items.filter((item) => item.type === 'userMessage');
    const assistants = items.filter((item) => item.type === 'agentMessage');
    return {
      users: users.length, assistants: assistants.length,
      images: users.reduce((total, item) => total + item.content.filter((content) => content.type === 'image').length, 0),
    };
  }

  async verifyT3TranscriptVisibility(id, proof) {
    if (proof === null) return false;
    await this.#connect();
    const expected = new Map(proof);
    let cursor = null;
    while (expected.size > 0) {
      const page = await this.#send('thread/turns/list', { threadId: id, itemsView: 'full', limit: 20, cursor });
      for (const turn of page.data) {
        const wanted = expected.get(turn.id);
        if (wanted === undefined) continue;
        if (JSON.stringify(transcriptVisibleItems(turn)) !== JSON.stringify(wanted)) return false;
        expected.delete(turn.id);
      }
      if (!page.nextCursor || page.nextCursor === cursor) break;
      cursor = page.nextCursor;
    }
    return expected.size === 0;
  }

  async syncT3TranscriptFollowup(sourceThreadId, nativeId, messages, attachmentsDir, canApply, options = {}) {
    if (t3TranscriptNativeId(this.config.codexHome, sourceThreadId) !== nativeId) return { state: 'conflict' };
    if (!await this.hasNativeThread(nativeId)) return { state: 'missing' };
    const native = await this.requireLocalThread(nativeId);
    if (native.historyMode !== 'legacy') return { state: 'format' };
    const verify = (proof) => this.verifyT3TranscriptVisibility(nativeId, proof).catch(() => false);
    return appendT3TranscriptRollout(this.config, sourceThreadId, native, messages, attachmentsDir, canApply, verify, {
      ...options,
      writerCompatible: () => this.#writerCompatible(),
    });
  }

  // Codex's answer is kept for this app-server connection. A probe that could not run
  // (timeout, spawn or cleanup failure) is retried later instead of disabling follow-ups.
  #writerCompatible() {
    const cached = this.#transcriptWriterCompatibility;
    if (typeof cached === 'boolean') return Promise.resolve(cached);
    if (cached?.promise) return cached.promise;
    if (cached?.retryAt > Date.now()) return Promise.resolve(false);
    const state = {};
    state.promise = this.#probeTranscriptWriter().catch(() => 'error').then((result) => {
      if (this.#transcriptWriterCompatibility === state) {
        this.#transcriptWriterCompatibility = result === 'error' ? { retryAt: Date.now() + 60000 } : result === 'verified';
      }
      return result === 'verified';
    });
    this.#transcriptWriterCompatibility = state;
    return state.promise;
  }

  async #probeTranscriptWriter() {
    const home = await realpath(await mkdtemp(join(tmpdir(), 'codex-transcript-lease-')));
    const config = { ...this.config, codexHome: home };
    const isolated = new CodexHistoryReader(config);
    try {
      await writeFile(join(home, 'config.toml'), 'cli_auth_credentials_store = "file"\n[analytics]\nenabled = false\n');
      const now = new Date().toISOString();
      const copy = await writeT3TranscriptRollout(config,
        { thread_id: 'writer-test', created_at: now, workspace_root: home },
        [{ id: 'writer-test-message', role: 'user', text: 'Local writer compatibility test', createdAt: now }],
        home, 'openai', this.cliVersion ?? '0.171.0', t3TranscriptNativeId(home, 'writer-test'));
      await isolated.#connect();
      const guard = await withTranscriptWriter(config, copy.id, async () => {
        try {
          await isolated.#send('thread/resume', { threadId: copy.id, excludeTurns: true });
          return { state: 'unsupported' };
        } catch (error) {
          // Without an RPC error the app-server did not answer, so the probe is inconclusive.
          if (error.rpcMessage === undefined) return { state: 'error' };
          return { state: error.rpcMessage === 'thread ' + copy.id + ' already has an active writer' ? 'verified' : 'unsupported' };
        }
      });
      return guard.state === 'verified' || guard.state === 'unsupported' ? guard.state : 'error';
    } catch {
      return 'error';
    } finally {
      await isolated.#shutdown().catch(() => {});
      await rm(home, { recursive: true, force: true, maxRetries: 3 }).catch(() => {});
    }
  }

  async assignThreadToFolderProject(nativeId, { nativeId: projectId, legacyId, root }, canApply, orcaBot = null) {
    const thread = await this.requireLocalThread(nativeId);
    if (thread.projectId === projectId) return 'projectChatVerified';
    const origin = orcaBot?.root === root ? 'orca_desktop' : 'T3 Code';
    if (thread.projectId != null || thread.originator !== origin ||
        thread.attachedToThreadId != null || thread.parentThreadId != null) return 'retained';
    if (!await codexProjectContainsDirectory(root, thread.cwd)) return 'projectChatFolderMismatch';
    if (this.config.codexDesktopApplication !== undefined) {
      const { projects, nativeIds, assignments, projectless } = await readCodexDesktopProjects(this.config.codexHome, true);
      const placement = assignments[nativeId];
      const correctPlacement = placement?.projectKind === 'local' && (placement.projectId === legacyId ||
          placement.projectId === projectId || nativeIds[placement.projectId] === projectId);
      if (correctPlacement && orcaBot === null) return 'projectChatDesktopVerified';
      if (!correctPlacement && (placement != null || projectless.has(nativeId))) return 'retained';
      const legacy = projects[legacyId];
      if (legacyId !== null && (nativeIds[legacyId] !== projectId ||
          !isLocalFolderProject(legacy) ||
          await realpath(legacy.rootPaths[0]).catch(() => null) !== root)) return 'projectRegistrationChanged';
    }
    const project = await this.readProject(projectId);
    if (project?.id !== projectId || await nativeFolderProjectRoot(project) !== root) return 'projectRegistrationChanged';

    // Respect an assignment made in Codex while its project was being checked.
    const current = await this.requireLocalThread(nativeId);
    if (current.projectId === projectId) return 'projectChatVerified';
    if (current.projectId != null) return 'retained';
    if (!canApply()) return 'deferred';
    const { thread: updated } = await this.#send('thread/metadata/update', { threadId: nativeId, projectId });
    if (updated?.id !== nativeId || updated.projectId !== projectId) {
      throw new Error('Codex did not confirm the conversation project');
    }
    if ((await this.requireLocalThread(nativeId)).projectId !== projectId) {
      throw new Error('Codex did not persist the conversation project');
    }
    return 'assigned';
  }

  async changes(change = { rescan: true, ids: new Set() }) {
    if (!this.#cleanupStarted) {
      this.#cleanupStarted = true;
      removeStaleTranscriptTemporaries(this.config.codexHome).catch(() => {});
    }
    try {
      let inventory = this.#inventory;
      const now = Date.now();
      const unknown = inventory ? [...change.ids].filter((id) => !inventory.records.has(id) &&
        !this.#unsyncableIds.has(id) && !(this.#unlistedUntil.get(id) > now)) : [];
      if (!inventory || change.rescan || change.discoverIds?.length || now - this.#lastFullScan >= 60000 ||
          unknown.length > 0) {
        inventory = await this.#refreshInventory(change.discoverIds);
        for (const id of unknown) {
          if (!inventory.present.has(id)) this.#unlistedUntil.set(id, Date.now() + 15000);
        }
      } else {
        const ids = new Set([...change.ids].filter((id) => inventory.records.has(id)));
        if (change.pollActive) await this.#collectChangedActiveRollouts(inventory.records, ids);
        for (const id of ids) {
          const current = inventory.records.get(id);
          const updated = await this.#inspectRollout(current.entry, current.archived);
          if (!updated?.version || updated.rollout !== current.rollout) {
            inventory = await this.#refreshInventory();
            break;
          }
          updated.diskOnly = current.diskOnly;
          inventory.records.set(id, updated);
        }
      }
      const candidates = [...inventory.records.values()].filter((source) =>
        source.version !== this.observed.get(source.id));
      return { ...inventory, candidates, lastFullScanAt: this.#lastFullScan };
    } catch (error) {
      this.#inventory = undefined;
      throw error;
    }
  }

  unresolvedDiscovery(ids) {
    return ids.filter((id) => !this.#inventory?.records.has(id));
  }

  async #collectChangedActiveRollouts(records, ids) {
    // A directory event can be missed while Codex keeps the rollout open. Probe known active files
    // in small batches and let the normal inventory/readback path validate any changed file.
    const active = [...records.values()].filter((source) => !source.archived && !ids.has(source.id));
    for (let offset = 0; offset < active.length; offset += 32) {
      await Promise.all(active.slice(offset, offset + 32).map(async (source) => {
        const meta = await stat(source.rollout).catch(() => null);
        if (!meta?.isFile() || rolloutVersion(meta, source.archived) !== source.version) ids.add(source.id);
      }));
    }
  }

  async #inspectRollout(entry, archived) {
    if (entry.ephemeral || !entry.path || !isAbsolute(entry.cwd)) return null;
    const rollout = await this.localRollout(entry.path);
    if (rollout === false) return { foreign: true };
    const meta = rollout === null ? null : await stat(rollout).catch(() => null);
    if (!meta?.isFile()) return null;
    const version = rolloutVersion(meta, archived);
    const previous = this.#inventory?.records.get(entry.id);
    const workspaceRoot = previous?.entry.cwd === entry.cwd && previous.workspaceRoot
      ? previous.workspaceRoot : await realpath(entry.cwd).catch(() => null);
    return { ...entry, entry, archived, version, workspaceRoot, rollout, inode: meta.ino, size: meta.size, modifiedAt: meta.mtimeMs };
  }

  async #refreshInventory(discoverIds = []) {
    const records = new Map();
    const present = new Set();
    const archiveStates = new Map();
    const foreignRollouts = new Set();
    for (const archived of [false, true]) {
      const query = {
        archived,
        useStateDbOnly: true,
        sortKey: 'updated_at',
        sortDirection: 'desc',
        // Omission restricts Codex to the current model provider, even inside this same home.
        modelProviders: [],
        sourceKinds: ['cli', 'vscode', 'appServer', 'exec'],
        limit: 100,
      };
      const entries = await this.#paged('thread/list', query);
      const listed = new Set(entries.map(({ id }) => id));
      const missing = new Set(discoverIds.filter((id) => !listed.has(id) && !records.has(id)));
      if (missing.size > 0) {
        // The native index-only ID filter cannot find a rollout that has just been restored.
        // Scan only while resolving new paths, and retain only the IDs the observer saw.
        let cursor = null;
        const visited = new Set();
        do {
          const page = await this.#send('thread/list', { ...query, useStateDbOnly: false, cursor });
          for (const entry of page.data) if (missing.delete(entry.id)) entries.push(entry);
          cursor = page.nextCursor ?? null;
          if (visited.has(cursor)) break;
          visited.add(cursor);
        } while (cursor !== null && missing.size > 0);
      }
      for (const entry of entries) {
        present.add(entry.id);
        const record = await this.#inspectRollout(entry, archived);
        if (record?.foreign) {
          foreignRollouts.add(entry.id);
          continue;
        }
        if (record === null) continue;
        record.diskOnly = !listed.has(entry.id);
        const previous = archiveStates.get(entry.id);
        // A conversation can appear in both lists if the source archives it between reads.
        archiveStates.set(entry.id, previous === undefined || previous === archived ? archived : null);
        records.set(entry.id, record);
      }
    }
    // A disk-discovered thread may be readable before the Codex state index is rebuilt.
    for (const old of this.#inventory?.records.values() ?? []) {
      if (!old.diskOnly || present.has(old.id)) continue;
      const kept = await this.#inspectRollout(old.entry, old.archived);
      if (!kept || kept.foreign) continue;
      kept.diskOnly = true;
      records.set(kept.id, kept);
      present.add(kept.id);
      archiveStates.set(kept.id, kept.archived);
    }
    this.#lastFullScan = Date.now();
    this.#unsyncableIds = new Set([...present].filter((id) => !records.has(id)));
    for (const [id, until] of this.#unlistedUntil) {
      if (until <= this.#lastFullScan || present.has(id)) this.#unlistedUntil.delete(id);
    }
    for (const id of this.observed.keys()) {
      if (!present.has(id)) this.forgetObserved(id);
    }
    this.#inventory = { records, present, archiveStates, foreignRollouts };
    return this.#inventory;
  }

  async localRollout(path) {
    if (typeof path !== 'string' || !isAbsolute(path)) return false;
    const normalized = await realpath(path).catch((error) => {
      if (error.code === 'ENOENT') return null;
      throw error;
    });
    if (normalized === null) return null;
    const child = relative(this.config.codexHome, normalized);
    return child.startsWith('sessions' + sep) || child.startsWith('archived_sessions' + sep) ? normalized : false;
  }

  async requireLocalThread(nativeId) {
    await this.#connect();
    const { thread } = await this.#send('thread/read', { threadId: nativeId, includeTurns: false });
    if (thread?.id !== nativeId || !await this.localRollout(thread.path)) {
      throw new Error('The conversation rollout cannot be verified inside its bound Codex directory');
    }
    return thread;
  }

  async deleteThread(source, backupFolder, intent, canApply) {
    const nativeId = source.id;
    let thread;
    try {
      thread = await this.requireLocalThread(nativeId);
    } catch (error) {
      if (!await this.hasNativeThread(nativeId) &&
          (await codexImageHistoryFiles(this.config.codexHome, new Set([nativeId]), true)).length === 0) return 'missing';
      throw error;
    }
    const file = await this.localRollout(thread.path);
    if (file !== intent.rollout) return 'changed';
    const unchanged = async () => {
      const info = await lstat(file).catch((error) => {
        if (error.code === 'ENOENT') return null;
        throw error;
      });
      return info?.isFile() && rolloutVersion(info, source.archived) === intent.version;
    };
    if (!canApply() || !await unchanged()) return 'changed';
    const folder = join(backupFolder, new Date(intent.startedAt).toISOString().slice(0, 10));
    const key = hashSyncKey(JSON.stringify([this.config.codexHome, nativeId, intent]));
    if (!await saveDeletionBackup(file, folder, key, unchanged) || !canApply() || !await unchanged()) return 'changed';
    try {
      await this.#send('thread/delete', { threadId: nativeId });
    } catch (error) {
      if (await this.hasNativeThread(nativeId) || await this.localRollout(file)) throw error;
    }
    if (await this.hasNativeThread(nativeId) || await this.localRollout(file)) return 'changed';
    this.forgetObserved(nativeId);
    // The cached listing would still show it until the next full scan.
    this.#inventory?.records.delete(nativeId);
    this.#inventory?.present.delete(nativeId);
    return 'deleted';
  }

  deletedDesktopEntries(nativeIds) {
    return withCodexDesktopThreadCatalog(this.config.codexHome, true, (database) => {
      const entry = database.prepare("SELECT 1 FROM local_thread_catalog WHERE host_id='local' AND thread_id=?");
      return [...nativeIds].filter((id) => nativeThreadIdPattern.test(id) && entry.get(id));
    }) ?? [];
  }

  async removeDeletedDesktopEntry(nativeId, canApply) {
    if (!nativeThreadIdPattern.test(nativeId) || !canApply()) return 'changed';
    const result = await withTranscriptWriter(this.config, nativeId, async (stillLocked) => {
      if (await this.hasNativeThread(nativeId) ||
          (await codexImageHistoryFiles(this.config.codexHome, new Set([nativeId]), true)).length > 0) {
        return { state: 'changed' };
      }
      const state = withCodexDesktopThreadCatalog(this.config.codexHome, false, (database) => {
        database.exec('BEGIN IMMEDIATE');
        try {
          if (!stillLocked() || !canApply()) {
            database.exec('ROLLBACK');
            return 'changed';
          }
          const removed = database.prepare(`DELETE FROM local_thread_catalog
            WHERE host_id='local' AND thread_id=? RETURNING missing_candidate`).get(nativeId);
          if (removed) {
            // Advance the observation so an already-running catalog scan cannot reuse its old result.
            if (database.prepare(`UPDATE local_thread_catalog_sync_state SET observation_sequence=observation_sequence+1
              WHERE host_id='local'`).run().changes !== 1) throw new Error('The local Codex catalog has no sync state');
            if (database.prepare("SELECT 1 FROM local_thread_catalog_scan_checkpoints WHERE host_id='local'").get()) {
              database.prepare(`INSERT INTO local_thread_catalog_scan_entries(host_id,thread_id,removed) VALUES('local',?,1)
                ON CONFLICT(host_id,thread_id) DO UPDATE SET removed=1`).run(nativeId);
            }
            if (removed.missing_candidate === 0 && database.prepare(`UPDATE local_thread_catalog_metadata
              SET catalog_revision=catalog_revision+1 WHERE id=1`).run().changes !== 1) {
              throw new Error('The local Codex catalog has no revision');
            }
          }
          database.exec('COMMIT');
          return removed ? 'removed' : 'missing';
        } catch (error) {
          database.exec('ROLLBACK');
          throw error;
        }
      });
      return { state: state ?? 'changed' };
    });
    return result.state;
  }

  async hasNativeThread(nativeId) {
    await this.#connect();
    try {
      const result = await this.#send('thread/read', { threadId: nativeId, includeTurns: false });
      if (result.thread?.id !== nativeId) throw new Error('Unexpected original Codex conversation');
      return true;
    } catch (error) {
      if (error.rpcMessage === 'thread not loaded: ' + nativeId ||
          error.rpcMessage === 'no rollout found for thread id ' + nativeId) return false;
      throw error;
    }
  }

  markObserved(thread) {
    this.observed.set(thread.id, thread.version);
    const read = this.#readTurns.get(thread.id);
    if (read?.version === thread.version) this.#observedTurns.set(thread.id, read);
    this.#readTurns.delete(thread.id);
  }

  forgetObserved(id) {
    this.observed.delete(id);
    this.#observedTurns.delete(id);
    this.#readTurns.delete(id);
  }

  restoreObserved(records, checkpoints) {
    for (const checkpoint of checkpoints) {
      const thread = records.get(checkpoint.native_id);
      if (!thread || thread.version !== checkpoint.version || thread.rollout !== checkpoint.rollout) continue;
      this.observed.set(thread.id, thread.version);
      this.#observedTurns.set(thread.id, {
        anchor: checkpoint.anchor, inode: thread.inode, rollout: thread.rollout, size: thread.size, version: thread.version,
      });
    }
  }

  async #turnsSince(thread, previous) {
    if (!previous?.anchor || previous.inode !== thread.inode || previous.rollout !== thread.rollout ||
        thread.size <= previous.size) return null;
    await this.#connect();
    const newest = [];
    let cursor = null;
    const visited = new Set();
    do {
      const result = await this.#send('thread/turns/list', {
        threadId: thread.id, sortDirection: 'desc', itemsView: 'full', limit: 20, cursor,
      });
      for (const turn of result.data) {
        if (turn.id === previous.anchor) return newest.reverse();
        newest.push(conversationTurn(turn));
      }
      cursor = result.nextCursor ?? null;
      if (visited.has(cursor)) return null;
      visited.add(cursor);
    } while (cursor !== null);
    return null;
  }

  async read(thread, paired, transcriptSource, whole = false, after = null, restored = undefined) {
    // Another sync task can read this thread at the same time. A stored read is keyed by the
    // rollout version, so keep it until a newer result replaces it or markObserved consumes it.
    let restoredTranscript = false;
    if (restored && transcriptSource === undefined && thread.originator === 'T3 Code') {
      const { payload } = await readRolloutHeader(thread.rollout);
      restoredTranscript = (payload?.t3_transcript_source === restored.threadId && Boolean(payload.t3_history_restore_request)) ||
        (restored.verified && isMigratedT3Transcript(payload));
      if (restoredTranscript) transcriptSource = restored.threadId;
    }
    const previous = paired && !whole ? this.#observedTurns.get(thread.id) : undefined;
    const incremental = await this.#turnsSince(thread, previous).catch(() => null);
    const turns = incremental ?? await this.#paged('thread/turns/list', {
      threadId: thread.id, sortDirection: 'asc', itemsView: 'full', limit: 20,
    }, conversationTurn);
    const anchor = turns.findLast((turn) => turn.status !== 'inProgress' &&
      turn.items.some((item) => item.type === 'userMessage' && item.content.some((part) =>
        part.type === 'image' || part.type === 'localImage' || (part.type === 'text' && part.text.trim()))))?.id
      ?? (incremental === null ? undefined : previous.anchor);
    let excluded;
    if (transcriptSource !== undefined) {
      if (previous?.inode === thread.inode && previous.rollout === thread.rollout && previous.size <= thread.size) {
        excluded = previous.excluded;
      }
      excluded ??= await importedTranscriptTurns(thread, transcriptSource, this.config.codexHome, restoredTranscript);
    }
    this.#readTurns.set(thread.id, { anchor, inode: thread.inode, rollout: thread.rollout, size: thread.size, version: thread.version, excluded });
    const eligibleTurns = after === null ? turns : turns.filter((turn) => {
      const firstUser = turn.items.find((item) => item.type === 'userMessage');
      return (firstUser?.startedAtMs ?? (turn.startedAt ?? thread.createdAt) * 1000) >= after;
    });
    const originalTurns = eligibleTurns.filter((turn) => !excluded?.has(turn.id) &&
      (transcriptSource === undefined || turn.status !== 'inProgress'));
    const messages = originalTurns.flatMap((turn) => turn.items.flatMap((item) => {
      const user = item.type === 'userMessage';
      if (!user && item.type !== 'agentMessage') return [];
      if (!user && turn.status === 'inProgress' && !item.completedAtMs) return [];
      const text = user ? item.content.filter((part) => part.type === 'text').map((part) => part.text).join('\n') : item.text;
      const pictures = user ? item.content.flatMap((part, index) =>
        part.type === 'image' || part.type === 'localImage' ? [{ ...part, index }] : []) : [];
      if (!user && isBrowserCompletionMarker(text)) return [];
      if (pictures.length === 0 && (!text?.trim() ||
          (user && /^\s*<(environment_context|user_instructions|recommended_plugins)>[\s\S]*<\/\1>\s*$/.test(text)))) return [];
      const fallback = user ? turn.startedAt : turn.completedAt ?? turn.startedAt;
      const at = item.startedAtMs ?? item.completedAtMs ?? (fallback ?? thread.createdAt) * 1000;
      return [{
        role: user ? 'user' : 'assistant',
        text: text ?? '',
        pictures,
        id: item.id,
        key: hashSyncKey(JSON.stringify([turn.id, item.id])),
        turnId: turn.id,
        at,
        createdAt: new Date(at).toISOString(),
      }];
    }));
    return {
      messages, incremental: incremental !== null, anchor: anchor ?? null,
      previousVersion: incremental === null ? null : previous.version,
    };
  }
}

const normalizedText = (text) => text.trim().replace(/\r\n/g, '\n');

function legacyBoundary(source, legacy, timestamp, enabledAt) {
  for (let target = legacy.length - 1; target >= 0; target -= 1) {
    const message = legacy[target];
    const possible = source.flatMap((item, index) =>
      item.role === message.role && (normalizedText(item.text) === normalizedText(message.text) ||
        matchesLegacyCodexImageMessage(item, message.text))
        ? [{ index, difference: Math.abs(item.at - timestamp(message.createdAt)) }]
        : []);
    if (possible.length === 0) continue;
    possible.sort((left, right) => left.difference - right.difference || left.index - right.index);
    if (possible[0].difference <= 10000 || possible.length === 1) return possible[0].index;
  }
  return source.findLastIndex((message) => message.at < enabledAt);
}

export function missingMessages(source, destination, timestamp, enabledAt, incremental = false) {
  if (!destination) return source;
  const threadId = destination.thread.id;
  const knownMessages = new Set(destination.messages.map((message) => message.id));
  const ownTurns = new Set(destination.providerTurns
    .filter((turn) => turn.nativeTurnRef?.driver === 'codex' && turn.nativeTurnRef.nativeId)
    .map((turn) => turn.nativeTurnRef.nativeId));
  const legacy = destination.messages.filter((message) =>
    message.runId === null && message.id.startsWith(`${threadId}:`) &&
    /^\d+$/.test(message.id.slice(threadId.length + 1)));
  const boundary = !incremental && legacy.length > 0 ? legacyBoundary(source, legacy, timestamp, enabledAt) : -1;
  return source.filter((message, index) =>
    index > boundary && !ownTurns.has(message.turnId) &&
    !knownMessages.has(`${threadId}:codex-sync:${message.key}`));
}

export function syncThreadTitle(thread, messages) {
  const firstUser = messages.find((message) => message.role === 'user');
  const text = thread.name?.trim() || firstUser?.text.trim() || basename(thread.cwd);
  return Array.from(text.split('\n')[0]).slice(0, 120).join('') || 'Codex';
}
