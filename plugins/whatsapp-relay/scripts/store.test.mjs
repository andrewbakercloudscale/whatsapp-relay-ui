import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { removeStaleTemps, writeFileDurable } from "./safe-file.mjs";
import { WhatsAppStore } from "./store.mjs";

async function tempDir() {
  return fs.mkdtemp(path.join(os.tmpdir(), "wa-store-"));
}

const incoming = (id, text, seconds) => ({
  key: { remoteJid: "1@s.whatsapp.net", id, fromMe: false },
  messageTimestamp: seconds,
  message: { conversation: text }
});

test("store: overlapping saves never leave a damaged file, and it is private", async () => {
  const dir = await tempDir();
  const store = new WhatsAppStore(path.join(dir, "store.json"));
  store.ingestMessage(incoming("a", "x".repeat(50_000), 1));
  const first = store.save();
  store.data.messages = {}; // the second save is much shorter than the first
  await Promise.all([first, store.save()]);
  const parsed = JSON.parse(await fs.readFile(store.filePath, "utf8"));
  assert.deepEqual(parsed.messages, {});
  assert.equal((await fs.stat(store.filePath)).mode & 0o777, 0o600);
  assert.deepEqual((await fs.readdir(dir)).filter((name) => name.endsWith(".tmp")), []);
});

test("store: a damaged file is kept aside and the last good copy loads", async () => {
  const dir = await tempDir();
  const file = path.join(dir, "store.json");
  const store = new WhatsAppStore(file);
  store.ingestMessage(incoming("a", "hello", 1));
  await store.save();
  await store.save(); // the second save backs up the first
  assert.ok(JSON.parse(await fs.readFile(`${file}.bak`, "utf8")).messages["1@s.whatsapp.net"]);
  await fs.writeFile(file, '{"meta": {"upd'); // cut short by a power cut

  // A reader never repairs: it reports the problem and leaves the files alone.
  await assert.rejects(new WhatsAppStore(file).load());
  const repaired = new WhatsAppStore(file);
  await repaired.load({ repair: true });
  assert.equal(repaired.getMessages("1@s.whatsapp.net")[0].text, "hello");
  assert.ok((await fs.readdir(dir)).some((name) => name.startsWith("store.json.corrupt-")));
});

test("store: messages trimmed off a chat are archived, not dropped", async () => {
  const dir = await tempDir();
  const store = new WhatsAppStore(path.join(dir, "store.json"));
  for (let i = 0; i < 205; i += 1) store.ingestMessage(incoming(`m${i}`, `n${i}`, i + 1));
  await store.save();
  assert.equal(store.getMessageCount("1@s.whatsapp.net"), 200);
  const archived = (await fs.readFile(store.archiveFile, "utf8")).trim().split("\n").map((l) => JSON.parse(l));
  assert.deepEqual(archived.map((m) => m.id), ["m0", "m1", "m2", "m3", "m4"]);
  clearTimeout(store.pendingSave);
});

test("store: an edit or delete keeps the original text locally", async () => {
  const dir = await tempDir();
  const store = new WhatsAppStore(path.join(dir, "store.json"));
  store.ingestMessage(incoming("a", "first", 1));
  store.applyChange("1@s.whatsapp.net", { kind: "edit", id: "a", text: "second" });
  store.applyChange("1@s.whatsapp.net", { kind: "delete", id: "a" });
  const [message] = store.getMessages("1@s.whatsapp.net");
  assert.equal(message.text, "");
  assert.equal(message.deleted, true);
  assert.deepEqual(message.previousTexts, ["first"]);
  assert.equal(message.deletedText, "second");
  clearTimeout(store.pendingSave);
});

test("safe files: a durable write replaces the file whole, old temps are cleared", async () => {
  const dir = await tempDir();
  const file = path.join(dir, "state.json");
  await writeFileDurable(file, "one");
  await writeFileDurable(file, "two");
  assert.equal(await fs.readFile(file, "utf8"), "two");
  const stale = `${file}.123.abc.tmp`;
  await fs.writeFile(stale, "");
  const old = new Date(Date.now() - 2 * 3600_000);
  await fs.utimes(stale, old, old);
  await fs.writeFile(`${file}.456.def.tmp`, ""); // fresh: maybe in use, kept
  assert.equal(await removeStaleTemps(file), 1);
  assert.deepEqual((await fs.readdir(dir)).sort(), ["state.json", "state.json.456.def.tmp"]);
});
