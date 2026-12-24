import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { applySignature } from "./assistant-settings.mjs";
import {
  captionWithSignature,
  isPrivateAddress,
  loadAttachment,
  mediaContent,
  mediaKind,
  readStaged,
  removeStaged,
  refusePath,
  sendMedia,
  stageAttachment,
  stagedPath
} from "./attachments.mjs";
import { inlineLocalAttachment, RefusedCall } from "./mcp-ssh-proxy.mjs";

const PNG = Buffer.from("89504e470d0a1a0a0000000d49484452", "hex");
const publicLookup = async () => [{ address: "93.184.216.34", family: 4 }];

async function tempDir() {
  return fs.mkdtemp(path.join(os.tmpdir(), "wa-attach-"));
}

function fakeResponse(body, { status = 200, headers = {} } = {}) {
  const lower = Object.fromEntries(Object.entries(headers).map(([k, v]) => [k.toLowerCase(), v]));
  return {
    status,
    ok: status >= 200 && status < 300,
    headers: { get: (name) => lower[name.toLowerCase()] ?? null },
    body: body ? [new Uint8Array(body)] : []
  };
}

test("mediaKind: inline photos and videos, audio, everything else a document", () => {
  assert.equal(mediaKind("image/jpeg"), "image");
  assert.equal(mediaKind("image/png", { asDocument: true }), "document");
  assert.equal(mediaKind("image/svg+xml"), "document");
  assert.equal(mediaKind("video/mp4"), "video");
  assert.equal(mediaKind("audio/mpeg"), "audio");
  assert.equal(mediaKind("application/pdf"), "document");
});

test("base64 and data: URLs load, with the type from the name or the data URL", async () => {
  const plain = await loadAttachment({ base64: PNG.toString("base64"), fileName: "chart.png" });
  assert.equal(plain.kind, "image");
  assert.equal(plain.mimeType, "image/png");
  assert.deepEqual(plain.buffer, PNG);

  const dataUrl = await loadAttachment({ base64: `data:application/pdf;base64,${Buffer.from("%PDF-1").toString("base64")}` });
  assert.equal(dataUrl.kind, "document");
  assert.equal(dataUrl.fileName, "attachment.pdf");

  await assert.rejects(loadAttachment({ base64: "not base64!!" }), /not valid base64/);
  await assert.rejects(loadAttachment({ base64: "" }), /exactly one/);
  await assert.rejects(loadAttachment({ base64: "aGk=", url: "https://example.com/a" }), /exactly one/);
});

test("a local path works only where allowed, and only for an absolute path to a file", async () => {
  const dir = await tempDir();
  const file = path.join(dir, "invoice.pdf");
  await fs.writeFile(file, "%PDF-1.7");

  await assert.rejects(loadAttachment({ path: file }), /only works on the relay's own computer/);
  await assert.rejects(loadAttachment({ path: "invoice.pdf" }, { allowPath: true }), /absolute/);
  await assert.rejects(loadAttachment({ path: dir }, { allowPath: true }), /No file/);

  const loaded = await loadAttachment({ path: file }, { allowPath: true });
  assert.equal(loaded.fileName, "invoice.pdf");
  assert.equal(loaded.mimeType, "application/pdf");
  assert.equal(loaded.kind, "document");
});

test("URLs: public only, checked again after a redirect", async () => {
  assert.equal(isPrivateAddress("127.0.0.1"), true);
  assert.equal(isPrivateAddress("192.168.1.5"), true);
  assert.equal(isPrivateAddress("100.100.1.1"), true);
  assert.equal(isPrivateAddress("::1"), true);
  assert.equal(isPrivateAddress("::ffff:10.0.0.1"), true);
  assert.equal(isPrivateAddress("fd00::1"), true);
  assert.equal(isPrivateAddress("93.184.216.34"), false);

  const neverFetch = async () => assert.fail("fetched a private address");
  await assert.rejects(
    loadAttachment({ url: "http://127.0.0.1:47321/v1/status" }, { fetchImpl: neverFetch }),
    /not a public address/
  );
  await assert.rejects(
    loadAttachment({ url: "http://router.local/x" }, { fetchImpl: neverFetch, lookup: async () => [{ address: "192.168.1.1" }] }),
    /not a public address/
  );
  await assert.rejects(loadAttachment({ url: "file:///etc/passwd" }), /http or https/);

  // A public URL that redirects to the relay's own admin API is refused at the redirect.
  const redirecting = async () => fakeResponse(null, { status: 302, headers: { location: "http://127.0.0.1:47321/v1/status" } });
  await assert.rejects(
    loadAttachment({ url: "https://example.com/pic" }, { fetchImpl: redirecting, lookup: publicLookup }),
    /not a public address/
  );

  const ok = async () =>
    fakeResponse(PNG, { headers: { "content-type": "image/png", "content-disposition": 'attachment; filename="photo.png"' } });
  const loaded = await loadAttachment({ url: "https://example.com/download?id=1" }, { fetchImpl: ok, lookup: publicLookup });
  assert.equal(loaded.fileName, "photo.png");
  assert.equal(loaded.kind, "image");

  const huge = async () => fakeResponse(PNG, { headers: { "content-length": String(500 * 1024 * 1024) } });
  await assert.rejects(loadAttachment({ url: "https://example.com/big" }, { fetchImpl: huge, lookup: publicLookup }), /limit/);
  const missing = async () => fakeResponse(null, { status: 404 });
  await assert.rejects(loadAttachment({ url: "https://example.com/x" }, { fetchImpl: missing, lookup: publicLookup }), /HTTP 404/);
});

test("staging keeps the file for the queue; a payload cannot point outside the folder", async () => {
  const outboxDir = path.join(await tempDir(), "controller-outbox");
  const media = await stageAttachment(
    { buffer: PNG, fileName: "chart.png", mimeType: "image/png", kind: "image" },
    outboxDir
  );
  assert.match(media.file, /^[0-9a-f-]+\.png$/);
  assert.deepEqual(await readStaged(media, outboxDir), PNG);
  assert.equal(path.dirname(stagedPath({ file: "../../../etc/passwd" }, outboxDir)), `${outboxDir}.media`);
  await removeStaged(media, outboxDir);
  await assert.rejects(readStaged(media, outboxDir), /gone from the outbox/);
});

test("captions carry the signature; audio sends its caption as a second message", async () => {
  assert.equal(captionWithSignature("Here you go", "Dot", applySignature), "Here you go\n\n— Dot");
  assert.equal(captionWithSignature("", "Dot", applySignature), "— Dot");
  assert.equal(captionWithSignature(undefined, "", applySignature), "");

  assert.deepEqual(
    Object.keys(mediaContent({ kind: "document", mimeType: "application/pdf", fileName: "a.pdf" }, PNG, "hi")).sort(),
    ["caption", "document", "fileName", "mimetype"]
  );
  assert.equal(mediaContent({ kind: "image", mimeType: "image/png" }, PNG, "").caption, undefined);

  const sent = [];
  const socket = { sendMessage: async (to, content) => sent.push(content) };
  await sendMedia(socket, "1@s.whatsapp.net", { kind: "audio", mimeType: "audio/mpeg" }, PNG, "listen");
  assert.equal(sent.length, 2);
  assert.ok(sent[0].audio);
  assert.equal(sent[1].text, "listen");
});

test("the ssh proxy turns a path on this computer into base64 and leaves the rest alone", async () => {
  const dir = await tempDir();
  const file = path.join(dir, "report.pdf");
  await fs.writeFile(file, "%PDF-1.7");

  const call = (attachment) =>
    JSON.stringify({ jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "whatsapp_send_message", arguments: { chatName: "Mum", attachment } } });

  const out = JSON.parse(await inlineLocalAttachment(call({ path: file })));
  assert.equal(out.params.arguments.attachment.path, undefined);
  assert.equal(Buffer.from(out.params.arguments.attachment.base64, "base64").toString(), "%PDF-1.7");
  assert.equal(out.params.arguments.attachment.fileName, "report.pdf");
  assert.equal(out.id, 7);

  const elsewhere = call({ path: "/srv/files/on-the-server.pdf" });
  assert.equal(await inlineLocalAttachment(elsewhere), elsewhere);
  const other = '{"jsonrpc":"2.0","id":1,"method":"tools/list"}';
  assert.equal(await inlineLocalAttachment(other), other);
  assert.equal(await inlineLocalAttachment("not json"), "not json");
});

test("sendMedia: passes the reply's quoted message through to WhatsApp", async () => {
  const { sendMedia } = await import("./attachments.mjs");
  const calls = [];
  const socket = { sendMessage: async (...args) => calls.push(args) };
  const quoted = { key: { remoteJid: "g@g.us", id: "X", fromMe: false }, message: { conversation: "hi" } };
  await sendMedia(socket, "g@g.us", { kind: "document", mimeType: "application/pdf", fileName: "a.pdf" }, Buffer.from("x"), "cap", { quoted });
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0][2], { quoted });
});

test("attachment paths: only share folders, never keys, hidden files or the relay's data", async () => {
  const home = await tempDir();
  const roots = [path.join(home, "Downloads")];
  const policy = { roots, dataDir: path.join(home, "Downloads", "relay-data") };
  const put = async (rel, body = "x") => {
    const file = path.join(home, rel);
    await fs.mkdir(path.dirname(file), { recursive: true });
    await fs.writeFile(file, body);
    return file;
  };
  assert.equal(await refusePath(await put("Downloads/invoice.pdf"), policy), null);
  assert.match(await refusePath(await put(".ssh/id_ed25519"), policy), /Only files in/);
  assert.match(await refusePath(await put("Downloads/.secret/notes.txt"), policy), /Hidden/);
  assert.match(await refusePath(await put("Downloads/id_rsa"), policy), /key or credentials/);
  assert.match(await refusePath(await put("Downloads/.env"), policy), /Hidden/);
  assert.match(await refusePath(await put("Downloads/server.pem"), policy), /key or credentials/);
  assert.match(await refusePath(await put("Downloads/relay-data/store.json"), policy), /relay's own data/);
  // A symlink in Downloads pointing at a key is judged by where it really goes.
  const key = await put("Library/keys/backup.txt");
  await fs.symlink(key, path.join(home, "Downloads", "harmless.pdf"));
  assert.match(await refusePath(path.join(home, "Downloads", "harmless.pdf"), policy), /Only files in/);
  await assert.rejects(loadAttachment({ path: path.join(home, ".ssh/id_ed25519") }, { allowPath: true, pathPolicy: policy }), /Only files in/);
});

test("ssh proxy: a local key file is refused on the Mac, never sent", async () => {
  const dir = await fs.mkdtemp(path.join(os.homedir(), ".wa-proxy-test-"));
  try {
    const file = path.join(dir, "id_ed25519");
    await fs.writeFile(file, "PRIVATE KEY");
    const line = JSON.stringify({ jsonrpc: "2.0", id: 9, method: "tools/call", params: { name: "whatsapp_send_message", arguments: { attachment: { path: file } } } });
    await assert.rejects(inlineLocalAttachment(line), (error) => error instanceof RefusedCall && error.id === 9);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});
