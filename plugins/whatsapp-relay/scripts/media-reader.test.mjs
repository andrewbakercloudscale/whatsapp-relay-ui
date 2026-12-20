import assert from "node:assert/strict";
import { Readable } from "node:stream";
import test from "node:test";

import { describeMedia, downloadMedia, mediaToContent, readableKind } from "./media-reader.mjs";
import { WhatsAppStore, extractMediaInfo } from "./store.mjs";

const documentMessage = {
  documentMessage: {
    url: "https://mmg.whatsapp.net/v/t62/abc",
    directPath: "/v/t62/abc",
    mediaKey: new Uint8Array([1, 2, 3, 4]),
    mimetype: "text/markdown",
    fileName: "Watcher.md",
    fileLength: { low: 2048, high: 0, unsigned: true }
  }
};

test("a media message keeps what it takes to download it; text keeps nothing", () => {
  const media = extractMediaInfo(documentMessage);
  assert.equal(media.kind, "document");
  assert.equal(media.fileName, "Watcher.md");
  assert.equal(media.fileLength, 2048);
  assert.equal(media.mediaKey, Buffer.from([1, 2, 3, 4]).toString("base64"));
  assert.equal(extractMediaInfo({ conversation: "hi" }), null);
  // A captioned document is wrapped one level deeper.
  assert.equal(extractMediaInfo({ documentWithCaptionMessage: { message: documentMessage } }).fileName, "Watcher.md");
  // After a JSON round trip a key may look like {0: 1, 1: 2, ...}.
  const roundTripped = JSON.parse(JSON.stringify({ imageMessage: { mediaKey: new Uint8Array([9, 8]), directPath: "/x" } }));
  assert.equal(extractMediaInfo(roundTripped).mediaKey, Buffer.from([9, 8]).toString("base64"));
});

test("the store saves media details with the message", () => {
  const store = new WhatsAppStore("/dev/null");
  store.scheduleSave = () => {};
  store.ingestMessage({ key: { remoteJid: "1@s.whatsapp.net", id: "M1" }, messageTimestamp: 1, message: documentMessage });
  const [saved] = store.getMessages("1@s.whatsapp.net", 5);
  assert.equal(saved.media.fileName, "Watcher.md");
  assert.equal(describeMedia(saved.media), "[document: Watcher.md, 2 KB]");
});

test("which files read as text, PDF, Word or image", () => {
  assert.equal(readableKind({ kind: "document", mimetype: "application/octet-stream", fileName: "notes.md" }), "text");
  assert.equal(readableKind({ kind: "document", mimetype: "application/pdf" }), "pdf");
  assert.equal(readableKind({ kind: "document", fileName: "plan.docx" }), "docx");
  assert.equal(readableKind({ kind: "image", mimetype: "image/jpeg" }), "image");
  assert.equal(readableKind({ kind: "document", mimetype: "application/zip", fileName: "a.zip" }), "other");
});

test("download: decrypts through Baileys; a message without a key says to ask again", async () => {
  await assert.rejects(downloadMedia({ kind: "document" }), /Ask the sender to send it again/);
  let asked = null;
  const download = async (keys, type) => {
    asked = { keys, type };
    return Readable.from([Buffer.from("# Watcher\n"), Buffer.from("It watches.")]);
  };
  const media = extractMediaInfo(documentMessage);
  const buffer = await downloadMedia(media, { download });
  assert.equal(buffer.toString(), "# Watcher\nIt watches.");
  assert.equal(asked.type, "document");
  assert.deepEqual([...asked.keys.mediaKey], [1, 2, 3, 4]);

  const gone = async () => {
    throw new Error("Failed to fetch stream from https://mmg.whatsapp.net: 410");
  };
  await assert.rejects(downloadMedia(media, { download: gone }), /no longer has this file/);
});

test("content: text as text, an image as an image, anything else described", async () => {
  const text = await mediaToContent({ kind: "document", fileName: "Watcher.md" }, Buffer.from("# Watcher"), "header");
  assert.deepEqual(text.map((part) => part.type), ["text", "text"]);
  assert.equal(text[1].text, "# Watcher");

  const image = await mediaToContent({ kind: "image", mimetype: "image/png" }, Buffer.from([137, 80]), "header");
  assert.equal(image[1].type, "image");
  assert.equal(image[1].mimeType, "image/png");

  const other = await mediaToContent({ kind: "document", mimetype: "application/zip", fileName: "a.zip" }, Buffer.from("PK"), "header");
  assert.match(other[0].text, /cannot be read as text/);
});
