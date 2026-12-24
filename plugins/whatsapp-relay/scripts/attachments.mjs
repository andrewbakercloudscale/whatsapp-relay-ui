import crypto from "node:crypto";
import dns from "node:dns/promises";
import fs from "node:fs/promises";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import process from "node:process";

import { dataDir as defaultDataDir } from "./paths.mjs";

/** WhatsApp takes documents far bigger than this, but a relay on a Pi should not. */
export const MAX_ATTACHMENT_BYTES = 64 * 1024 * 1024;
const MAX_REDIRECTS = 3;
const FETCH_TIMEOUT_MS = 60_000;

const MIME_BY_EXT = {
  ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png", ".gif": "image/gif",
  ".webp": "image/webp", ".heic": "image/heic",
  ".mp4": "video/mp4", ".mov": "video/quicktime", ".3gp": "video/3gpp", ".webm": "video/webm",
  ".mp3": "audio/mpeg", ".m4a": "audio/mp4", ".aac": "audio/aac", ".ogg": "audio/ogg",
  ".opus": "audio/ogg; codecs=opus", ".wav": "audio/wav",
  ".pdf": "application/pdf", ".txt": "text/plain", ".csv": "text/csv", ".json": "application/json",
  ".zip": "application/zip", ".ics": "text/calendar", ".vcf": "text/vcard",
  ".doc": "application/msword",
  ".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  ".xls": "application/vnd.ms-excel",
  ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
  ".ppt": "application/vnd.ms-powerpoint",
  ".pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation"
};
const EXT_BY_MIME = Object.fromEntries(
  Object.entries(MIME_BY_EXT).reverse().map(([ext, mime]) => [mime.split(";")[0], ext])
);

export function guessMimeType(fileName) {
  return MIME_BY_EXT[path.extname(String(fileName ?? "")).toLowerCase()] ?? "application/octet-stream";
}

/** How WhatsApp shows it: inline photo, video, audio, or a file to download. */
export function mediaKind(mimeType, { asDocument = false } = {}) {
  if (asDocument) return "document";
  const mime = String(mimeType ?? "").toLowerCase();
  // WhatsApp shows these inline; anything else (svg, tiff, mkv...) goes as a file.
  if (/^image\/(jpeg|png|webp|gif)$/.test(mime)) return "image";
  if (/^video\/(mp4|3gpp|quicktime)$/.test(mime)) return "video";
  if (/^audio\//.test(mime)) return "audio";
  return "document";
}

function tooBig(size) {
  return new Error(
    `The attachment is ${(size / 1024 / 1024).toFixed(1)} MB; the limit is ${MAX_ATTACHMENT_BYTES / 1024 / 1024} MB.`
  );
}

function cleanFileName(name, fallback) {
  const base = path.basename(String(name ?? "").replace(/\\/g, "/")).replace(/[\u0000-\u001f]/g, "").trim();
  return base && base !== "." && base !== ".." ? base.slice(0, 200) : fallback;
}

/** Loopback, private, link-local, CGNAT and other non-public addresses. */
export function isPrivateAddress(address) {
  let ip = String(address ?? "").toLowerCase();
  if (ip.startsWith("::ffff:")) ip = ip.slice(7);
  if (net.isIPv4(ip)) {
    const [a, b] = ip.split(".").map(Number);
    return (
      a === 0 || a === 10 || a === 127 || a >= 224 ||
      (a === 100 && b >= 64 && b <= 127) ||
      (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) ||
      (a === 192 && b === 168) ||
      (a === 198 && (b === 18 || b === 19))
    );
  }
  if (net.isIPv6(ip)) {
    return ip === "::" || ip === "::1" || /^f[cd]/.test(ip) || /^fe[89ab]/.test(ip) || ip.startsWith("ff");
  }
  return true;
}

/**
 * The relay must not become a way into the network it runs on (its own admin API is
 * on 127.0.0.1), so a URL has to name a public address, checked again on each redirect.
 */
async function assertPublicUrl(url, lookup) {
  if (url.protocol !== "https:" && url.protocol !== "http:") {
    throw new Error("An attachment URL has to be http or https.");
  }
  if (url.username || url.password) throw new Error("An attachment URL cannot carry a user name or password.");
  const host = url.hostname.replace(/^\[|\]$/g, "");
  const addresses = net.isIP(host) ? [{ address: host }] : await lookup(host, { all: true });
  if (!addresses.length || addresses.some(({ address }) => isPrivateAddress(address))) {
    throw new Error(`${url.hostname} is not a public address; the relay only fetches attachments from the internet.`);
  }
}

async function fetchAttachment(rawUrl, { fetchImpl = fetch, lookup = dns.lookup } = {}) {
  let url;
  try {
    url = new URL(rawUrl);
  } catch {
    throw new Error(`"${rawUrl}" is not a URL.`);
  }
  for (let hop = 0; ; hop += 1) {
    await assertPublicUrl(url, lookup);
    const response = await fetchImpl(url, { redirect: "manual", signal: AbortSignal.timeout(FETCH_TIMEOUT_MS) });
    if (response.status >= 300 && response.status < 400 && response.headers.get("location")) {
      if (hop >= MAX_REDIRECTS) throw new Error("The attachment URL redirects too many times.");
      url = new URL(response.headers.get("location"), url);
      continue;
    }
    if (!response.ok) throw new Error(`Could not download the attachment: HTTP ${response.status}.`);
    const declared = Number(response.headers.get("content-length"));
    if (declared > MAX_ATTACHMENT_BYTES) throw tooBig(declared);

    const chunks = [];
    let size = 0;
    for await (const chunk of response.body ?? []) {
      size += chunk.length;
      if (size > MAX_ATTACHMENT_BYTES) throw tooBig(size);
      chunks.push(Buffer.from(chunk));
    }
    const disposition = response.headers.get("content-disposition") ?? "";
    const named = /filename\*?=(?:UTF-8'')?"?([^";]+)"?/i.exec(disposition)?.[1];
    return {
      buffer: Buffer.concat(chunks),
      fileName: named ? decodeURIComponent(named) : decodeURIComponent(url.pathname.split("/").pop() || ""),
      mimeType: (response.headers.get("content-type") ?? "").split(";")[0].trim()
    };
  }
}

/**
 * Folders a file attachment may come from. A message an assistant reads can try to talk it
 * into sending ~/.ssh/id_ed25519 or the relay's own WhatsApp keys to a stranger, so a path
 * only works inside the places people keep files to share: Downloads, Desktop, Documents,
 * Pictures and the temp folders (where assistants write files they make). More can be added
 * with WHATSAPP_RELAY_ATTACHMENT_DIRS (colon separated).
 */
export function attachmentRoots({ home = os.homedir(), env = process.env } = {}) {
  const extra = (env.WHATSAPP_RELAY_ATTACHMENT_DIRS ?? "").split(":").filter((dir) => path.isAbsolute(dir));
  return [
    ...["Downloads", "Desktop", "Documents", "Pictures"].map((dir) => path.join(home, dir)),
    os.tmpdir(), "/tmp", "/private/tmp", "/private/var/folders", "/var/folders",
    ...extra
  ];
}

const SECRET_NAME = /(^id_(rsa|dsa|ecdsa|ed25519)|\.(pem|key|p12|pfx|kdbx|keychain|keychain-db|ovpn|gpg|asc)$|^\.?env(\..*)?$|^creds\.json$|^credentials(\.json)?$|^remote-mcp\.json$)/i;

/**
 * Why this path may not be sent, or null when it may: it has to resolve (after symlinks)
 * inside an attachment folder, never through a hidden folder or file, never inside the
 * relay's data, and never be named like a key or credentials file.
 */
export async function refusePath(filePath, { roots = attachmentRoots(), dataDir: relayData = defaultDataDir } = {}) {
  const real = await fs.realpath(filePath).catch(() => null);
  if (!real) return null; // missing: the caller reports that
  const inside = (root, target) => {
    const rel = path.relative(root, target);
    return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
  };
  const realRoots = await Promise.all(roots.map((root) => fs.realpath(root).catch(() => root)));
  const root = realRoots.find((candidate) => inside(candidate, real));
  const allowed = "Downloads, Desktop, Documents, Pictures or a temp folder";
  if (!root) return `Only files in ${allowed} can be attached (copy the file there first).`;
  if (relayData && inside(await fs.realpath(relayData).catch(() => relayData), real)) return "The relay's own data can't be attached.";
  const parts = path.relative(root, real).split(path.sep);
  if (parts.some((part) => part.startsWith("."))) return "Hidden files and folders can't be attached.";
  if (SECRET_NAME.test(path.basename(real))) return `${path.basename(real)} looks like a key or credentials file, so it can't be attached.`;
  return null;
}

/**
 * Read an attachment from exactly one of: a local file (only where the caller allows it:
 * never for the remote service), an http(s) URL, or base64 (a data: URL works too).
 */
export async function loadAttachment(
  { path: filePath, url, base64, fileName, mimeType, asDocument = false },
  { allowPath = false, fetchImpl, lookup, pathPolicy } = {}
) {
  const sources = [filePath, url, base64].filter((value) => value !== undefined && value !== "");
  if (sources.length !== 1) throw new Error("An attachment needs exactly one of path, url or base64.");

  let loaded;
  if (filePath) {
    if (!allowPath) {
      throw new Error("A file path only works on the relay's own computer; send the file as url or base64 instead.");
    }
    if (!path.isAbsolute(filePath)) throw new Error("The attachment path has to be absolute.");
    const stat = await fs.stat(filePath).catch(() => null);
    if (!stat?.isFile()) throw new Error(`No file at ${filePath}.`);
    const refused = await refusePath(filePath, pathPolicy);
    if (refused) throw new Error(refused);
    if (stat.size > MAX_ATTACHMENT_BYTES) throw tooBig(stat.size);
    loaded = { buffer: await fs.readFile(filePath), fileName: path.basename(filePath), mimeType: "" };
  } else if (url) {
    loaded = await fetchAttachment(url, { fetchImpl, lookup });
  } else {
    const match = /^data:([^;,]+)?(?:;[^,]*)?,/.exec(base64);
    const data = (match ? base64.slice(match[0].length) : base64).replace(/\s+/g, "");
    if (!/^[A-Za-z0-9+/_-]*={0,2}$/.test(data)) throw new Error("The attachment base64 is not valid base64.");
    const buffer = Buffer.from(data, "base64");
    if (buffer.length > MAX_ATTACHMENT_BYTES) throw tooBig(buffer.length);
    loaded = { buffer, fileName: "", mimeType: match?.[1] ?? "" };
  }
  if (!loaded.buffer.length) throw new Error("The attachment is empty.");

  const generic = !loaded.mimeType || loaded.mimeType === "application/octet-stream";
  const name0 = cleanFileName(fileName ?? loaded.fileName, "");
  const mime =
    mimeType || (generic && name0 ? guessMimeType(name0) : loaded.mimeType) || "application/octet-stream";
  const name = name0 || `attachment${EXT_BY_MIME[mime.split(";")[0]] ?? ""}`;
  return { buffer: loaded.buffer, fileName: name, mimeType: mime, kind: mediaKind(mime, { asDocument }) };
}

/** Where a queued message keeps its file until it sends: beside the outbox. */
export function mediaDirFor(outboxDir) {
  return `${outboxDir}.media`;
}

/** Keep the file for a queued (maybe scheduled) message; the payload names it. */
export async function stageAttachment(attachment, outboxDir) {
  const dir = mediaDirFor(outboxDir);
  await fs.mkdir(dir, { recursive: true, mode: 0o700 });
  const file = `${crypto.randomUUID()}${path.extname(attachment.fileName).slice(0, 12)}`;
  await fs.writeFile(path.join(dir, file), attachment.buffer, { mode: 0o600 });
  return {
    file,
    fileName: attachment.fileName,
    mimeType: attachment.mimeType,
    kind: attachment.kind,
    size: attachment.buffer.length,
    ...(attachment.ptt ? { ptt: true, seconds: attachment.seconds } : {})
  };
}

/** The staged file of a queued message. The name is reduced to a base name: no escaping the folder. */
export function stagedPath(media, outboxDir) {
  const file = path.basename(String(media?.file ?? ""));
  if (!file || file === "." || file === "..") throw new Error("The queued attachment has no file.");
  return path.join(mediaDirFor(outboxDir), file);
}

export async function readStaged(media, outboxDir) {
  try {
    return await fs.readFile(stagedPath(media, outboxDir));
  } catch {
    throw Object.assign(new Error(`The attachment ${media?.fileName ?? ""} is gone from the outbox.`), {
      code: "ERR_CONTROLLER_COMMAND_INVALID"
    });
  }
}

export async function removeStaged(media, outboxDir) {
  if (!media?.file) return;
  await fs.unlink(stagedPath(media, outboxDir)).catch(() => {});
}

/** The Baileys message content for a file, with the caption (images, videos, documents). */
export function mediaContent({ kind, mimeType, fileName, ptt, seconds }, buffer, caption) {
  const withCaption = caption ? { caption } : {};
  switch (kind) {
    case "image":
      return { image: buffer, mimetype: mimeType, ...withCaption };
    case "video":
      return { video: buffer, mimetype: mimeType, ...withCaption };
    case "audio":
      // WhatsApp audio has no caption; the caller sends the text after it. ptt makes it a
      // voice note (the waveform bubble) rather than an audio file.
      return {
        audio: buffer,
        mimetype: mimeType,
        ...(ptt ? { ptt: true } : {}),
        ...(Number(seconds) > 0 ? { seconds: Number(seconds) } : {})
      };
    default:
      return { document: buffer, mimetype: mimeType, fileName, ...withCaption };
  }
}

/** Text plus signature as a caption; a bare signature when there is no text. */
export function captionWithSignature(text, signature, applySignature) {
  const body = String(text ?? "").trim();
  if (body) return applySignature(body, signature);
  const sig = String(signature ?? "").trim();
  return sig ? `— ${sig}` : "";
}

/**
 * Send a file (and its caption). Audio cannot carry a caption, so the caption follows
 * as its own message.
 */
export async function sendMedia(socket, target, media, buffer, caption, options) {
  await socket.sendMessage(target, mediaContent(media, buffer, caption), options);
  // A voice note's words are in the audio already; a signature line after it would be noise.
  if (media.kind === "audio" && caption && !media.ptt) await socket.sendMessage(target, { text: caption });
}
