import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import { DELETE_WINDOW_MS, EDIT_WINDOW_MS, checkDeletable, checkEditable, messageKey, pickMessage, protocolChange } from "./message-edits.mjs";
import { WhatsAppStore, extractMessageText } from "./store.mjs";

const now = 1_800_000_000_000;
const at = (msAgo) => Math.floor((now - msAgo) / 1000);
const messages = [
  { id: "A", chatId: "g@g.us", fromMe: false, participant: "p@s.whatsapp.net", text: "hi", timestamp: at(60_000) },
  { id: "B", chatId: "g@g.us", fromMe: true, text: "mine", timestamp: at(30_000) },
  { id: "C", chatId: "g@g.us", fromMe: false, participant: "p@s.whatsapp.net", text: "last", timestamp: at(10_000) }
];

test("pickMessage: by id, or my newest when allowed; clear errors otherwise", () => {
  assert.equal(pickMessage(messages, { messageId: "A", chatName: "G" }).id, "A");
  assert.equal(pickMessage(messages, { chatName: "G", newestMine: true }).id, "B");
  assert.throws(() => pickMessage(messages, { chatName: "G" }), /messageId/);
  assert.throws(() => pickMessage(messages, { messageId: "Z", chatName: "G" }), /No message Z in G/);
});

test("messageKey: carries the participant for someone else's group message", () => {
  assert.deepEqual(messageKey(messages[0]), { remoteJid: "g@g.us", fromMe: false, id: "A", participant: "p@s.whatsapp.net" });
  assert.deepEqual(messageKey(messages[1]), { remoteJid: "g@g.us", fromMe: true, id: "B" });
});

test("checkEditable: only my text, within 15 minutes", () => {
  checkEditable(messages[1], now);
  assert.throws(() => checkEditable(messages[0], now), /sent from this number/);
  assert.throws(() => checkEditable({ ...messages[1], timestamp: at(EDIT_WINDOW_MS + 60_000) }, now), /15 minutes.*16 minutes ago/);
  assert.throws(() => checkEditable({ ...messages[1], media: { kind: "image" } }, now), /Only text/);
});

test("checkDeletable: mine within 2.5 days, others' only in groups", () => {
  checkDeletable(messages[1], now);
  checkDeletable(messages[0], now); // group: WhatsApp checks admin
  assert.throws(() => checkDeletable({ ...messages[0], chatId: "p@s.whatsapp.net" }, now), /one-to-one/);
  assert.throws(() => checkDeletable({ ...messages[1], timestamp: at(DELETE_WINDOW_MS + 3600_000) }, now), /2.5 days/);
  assert.throws(() => checkDeletable({ ...messages[1], deleted: true }, now), /already deleted/);
});

test("protocolChange: edits and deletes, numeric or named types; other protocol messages ignored", () => {
  assert.deepEqual(protocolChange({ protocolMessage: { key: { id: "B" }, type: 14, editedMessage: { conversation: "new" } } }, extractMessageText), { kind: "edit", id: "B", text: "new" });
  assert.deepEqual(protocolChange({ protocolMessage: { key: { id: "B" } } }, extractMessageText), { kind: "delete", id: "B" });
  assert.deepEqual(protocolChange({ protocolMessage: { key: { id: "B" }, type: "REVOKE" } }, extractMessageText), { kind: "delete", id: "B" });
  assert.equal(protocolChange({ protocolMessage: { type: 5 } }, extractMessageText), null);
  assert.equal(protocolChange({ conversation: "hi" }, extractMessageText), null);
});

test("store: an edit changes the cached message, a delete blanks it; neither adds a message", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "edits-"));
  try {
    const store = new WhatsAppStore(path.join(dir, "store.json"));
    const key = { remoteJid: "x@s.whatsapp.net", fromMe: true };
    store.ingestMessage({ key: { ...key, id: "M1" }, messageTimestamp: 100, message: { conversation: "helo" } });
    store.ingestMessage({ key: { ...key, id: "M2" }, messageTimestamp: 101, message: { documentMessage: { fileName: "a.pdf", mimetype: "application/pdf" } } });
    store.ingestMessage({ key: { ...key, id: "P1" }, messageTimestamp: 102, message: { protocolMessage: { key: { id: "M1" }, type: 14, editedMessage: { conversation: "hello" } } } });
    store.ingestMessage({ key: { ...key, id: "P2" }, messageTimestamp: 103, message: { protocolMessage: { key: { id: "M2" }, type: 0 } } });
    const list = store.getMessages("x@s.whatsapp.net", 10);
    assert.deepEqual(list.map((m) => m.id), ["M1", "M2"]);
    assert.equal(list[0].text, "hello");
    assert.equal(list[0].edited, true);
    assert.equal(list[1].deleted, true);
    assert.equal(list[1].media, undefined);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});
