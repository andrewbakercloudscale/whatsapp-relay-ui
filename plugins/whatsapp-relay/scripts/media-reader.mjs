// Open a file someone sent on WhatsApp so an assistant can read it: download and decrypt
// it with the key the message carried, then turn it into text (or an image) the assistant
// can take in.
import { spawn } from "node:child_process";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import { downloadContentFromMessage } from "@whiskeysockets/baileys";

export const MAX_DOWNLOAD_BYTES = 64 * 1024 * 1024;
export const MAX_TEXT_CHARS = 100_000;
export const MAX_IMAGE_BYTES = 5 * 1024 * 1024;

const TEXT_EXTENSIONS = new Set([
  ".txt", ".md", ".markdown", ".csv", ".tsv", ".json", ".xml", ".yaml", ".yml", ".html", ".htm",
  ".log", ".ini", ".conf", ".sql", ".js", ".mjs", ".ts", ".py", ".sh", ".swift", ".go", ".java",
  ".php", ".rb", ".css", ".ics", ".vcf", ".srt", ".rtf"
]);

/** Text, PDF, Word, image, or something we can only describe. */
export function readableKind({ kind, mimetype, fileName }) {
  const mime = String(mimetype ?? "").toLowerCase().split(";")[0].trim();
  const ext = path.extname(String(fileName ?? "")).toLowerCase();
  if (kind === "image" || kind === "sticker") return "image";
  if (mime === "application/pdf" || ext === ".pdf") return "pdf";
  if (ext === ".docx" || mime === "application/vnd.openxmlformats-officedocument.wordprocessingml.document") return "docx";
  if (mime.startsWith("text/") || TEXT_EXTENSIONS.has(ext) || /json|xml|yaml|csv|markdown|javascript/.test(mime)) {
    return "text";
  }
  return "other";
}

export function describeMedia(media) {
  if (!media) return "";
  const size = media.fileLength ? `, ${Math.max(1, Math.round(media.fileLength / 1024))} KB` : "";
  const length = media.seconds ? `, ${media.seconds}s` : "";
  const label = media.ptt ? "voice note" : media.kind;
  return `[${label}${media.fileName ? `: ${media.fileName}` : ""}${size}${length}]`;
}

export async function downloadMedia(media, { download = downloadContentFromMessage } = {}) {
  if (!media?.mediaKey || !(media.directPath || media.url)) {
    throw new Error(
      "This file arrived before the relay kept download details, so it cannot be opened from here. Ask the sender to send it again."
    );
  }
  if (media.fileLength && media.fileLength > MAX_DOWNLOAD_BYTES) {
    throw new Error(`The file is ${Math.round(media.fileLength / 1024 / 1024)} MB; the limit is ${MAX_DOWNLOAD_BYTES / 1024 / 1024} MB.`);
  }
  const type = media.kind === "sticker" ? "sticker" : media.kind;
  let stream;
  try {
    stream = await download(
      { mediaKey: Buffer.from(media.mediaKey, "base64"), directPath: media.directPath, url: media.url },
      type
    );
  } catch (error) {
    throw new Error(
      /404|410|gone|expired/i.test(String(error?.message))
        ? "WhatsApp no longer has this file (media expires after a while). Ask the sender to send it again."
        : `Could not download the file: ${error.message}`
    );
  }
  const chunks = [];
  let size = 0;
  for await (const chunk of stream) {
    size += chunk.length;
    if (size > MAX_DOWNLOAD_BYTES) throw new Error("The file is larger than the download limit.");
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

/** A reader's output is cut off here (a small zip can unpack to gigabytes), and it is stopped after 30 s. */
const MAX_TOOL_OUTPUT_BYTES = 20 * 1024 * 1024;
const TOOL_TIMEOUT_MS = 30_000;

function run(command, args, input, { maxBytes = MAX_TOOL_OUTPUT_BYTES, timeoutMs = TOOL_TIMEOUT_MS } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { stdio: ["pipe", "pipe", "pipe"], timeout: timeoutMs, killSignal: "SIGKILL" });
    const out = [];
    let size = 0;
    let truncated = false;
    let err = "";
    child.stdout.on("data", (chunk) => {
      if (truncated) return;
      size += chunk.length;
      if (size > maxBytes) {
        truncated = true;
        out.push(chunk.subarray(0, chunk.length - (size - maxBytes)));
        child.kill("SIGKILL");
        return;
      }
      out.push(chunk);
    });
    child.stderr.on("data", (chunk) => {
      err = (err + chunk).slice(-1000);
    });
    child.on("error", reject);
    child.on("close", (code, signal) => {
      if (truncated) return resolve(Buffer.concat(out)); // enough to read; the rest is dropped
      if (code === 0) return resolve(Buffer.concat(out));
      if (signal === "SIGKILL") return reject(new Error(`${command} took longer than ${timeoutMs / 1000} s`));
      reject(new Error(err.trim() || `${command} failed`));
    });
    child.stdin.end(input ?? null);
  });
}

async function withTempFile(buffer, ext, fn) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "wa-media-"));
  try {
    const file = path.join(dir, `file${ext}`);
    await fs.writeFile(file, buffer);
    return await fn(file);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
}

export async function pdfToText(buffer) {
  try {
    return String(await withTempFile(buffer, ".pdf", (file) => run("pdftotext", ["-layout", "-enc", "UTF-8", file, "-"])));
  } catch (error) {
    if (error.code === "ENOENT") throw new Error("Reading PDFs needs pdftotext (poppler-utils) on the relay's computer.");
    throw new Error(`Could not read the PDF: ${error.message}`);
  }
}

/** The words of a .docx: paragraphs from word/document.xml, without the markup. */
export async function docxToText(buffer) {
  let xml;
  try {
    xml = String(await withTempFile(buffer, ".docx", (file) => run("unzip", ["-p", file, "word/document.xml"])));
  } catch (error) {
    if (error.code === "ENOENT") throw new Error("Reading Word files needs unzip on the relay's computer.");
    throw new Error(`Could not read the Word file: ${error.message}`);
  }
  return xml
    .replace(/<w:tab\/>/g, "\t")
    .replace(/<\/w:p>/g, "\n")
    .replace(/<w:br\/>/g, "\n")
    .replace(/<[^>]+>/g, "")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&amp;/g, "&");
}

function clip(text) {
  const clean = String(text).replace(/\u0000/g, "").trim();
  return clean.length > MAX_TEXT_CHARS
    ? `${clean.slice(0, MAX_TEXT_CHARS)}\n\n[... cut at ${MAX_TEXT_CHARS} characters of ${clean.length}]`
    : clean;
}

/**
 * MCP content for a file: its text, or the image itself, after a header line naming it.
 * Anything unreadable is described rather than refused, so the assistant can say what it is.
 */
export async function mediaToContent(media, buffer, header) {
  const kind = readableKind(media);
  const head = { type: "text", text: header };
  switch (kind) {
    case "text":
      return [head, { type: "text", text: clip(buffer.toString("utf8")) || "(the file is empty)" }];
    case "pdf":
      return [head, { type: "text", text: clip(await pdfToText(buffer)) || "(no text in this PDF: it may be scanned images)" }];
    case "docx":
      return [head, { type: "text", text: clip(await docxToText(buffer)) || "(no text in this document)" }];
    case "image":
      if (buffer.length > MAX_IMAGE_BYTES) {
        return [{ type: "text", text: `${header}\nThe image is too large to show here (${Math.round(buffer.length / 1024 / 1024)} MB).` }];
      }
      return [head, { type: "image", data: buffer.toString("base64"), mimeType: (media.mimetype || "image/jpeg").split(";")[0] }];
    default:
      return [
        {
          type: "text",
          text: `${header}\nThis kind of file (${media.mimetype || "unknown type"}) cannot be read as text here. Text, Markdown, CSV, JSON, PDF, Word (.docx) and images can.`
        }
      ];
  }
}
