import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import {
  applySignature,
  chooseSendAccount,
  loadAssistantSettings,
  normalizeSettings,
  saveAssistantSettings
} from "./assistant-settings.mjs";

const IDS = ["main", "assistant", "work"];
const LABELS = { main: "Personal", assistant: "Assistant", work: "Work" };

test("defaults: reply from the same number, every number allowed, no signature", () => {
  const settings = normalizeSettings({}, IDS);
  assert.equal(settings.replyFrom, "same");
  assert.deepEqual(settings.accounts.work, { allowSend: true, signature: "" });
});

test("an unknown replyFrom falls back to the same number", () => {
  assert.equal(normalizeSettings({ replyFrom: "gone" }, IDS).replyFrom, "same");
});

test("same number: the chat's account, else the one asked for, else main", () => {
  const settings = normalizeSettings({}, IDS);
  assert.equal(chooseSendAccount(settings, { chatAccount: "work" }).accountId, "work");
  assert.equal(chooseSendAccount(settings, { requested: "assistant", chatAccount: "work" }).accountId, "assistant");
  assert.equal(chooseSendAccount(settings, {}).accountId, "main");
});

test("a number the assistant may not use is refused, naming the allowed ones", () => {
  const settings = normalizeSettings({ accounts: { main: { allowSend: false } } }, IDS);
  assert.throws(
    () => chooseSendAccount(settings, { chatAccount: "main", labels: LABELS }),
    /may not send from Personal.*Assistant or Work/
  );
});

test("always one number: overrides the chat's account and the one asked for, and says so", () => {
  const settings = normalizeSettings({ replyFrom: "assistant", accounts: { main: { allowSend: false } } }, IDS);
  const fromChat = chooseSendAccount(settings, { chatAccount: "main", labels: LABELS });
  assert.equal(fromChat.accountId, "assistant");
  assert.match(fromChat.reason, /always replies from that number/);
  const asked = chooseSendAccount(settings, { requested: "work", labels: LABELS });
  assert.equal(asked.accountId, "assistant");
  assert.equal(chooseSendAccount(settings, { chatAccount: "assistant" }).reason, null);
});

test("signature goes on its own line, once", () => {
  assert.equal(applySignature("Running late", "Andrew's AI Assistant"), "Running late\n\n— Andrew's AI Assistant");
  const once = applySignature("Hi", "Bot");
  assert.equal(applySignature(once, "Bot"), once);
  assert.equal(applySignature("Hi", "  "), "Hi");
});

test("save merges, validates and round trips", async () => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "assistant-"));
  await saveAssistantSettings({ accounts: { main: { signature: "  Andrew's   AI Assistant " } } }, IDS, { root });
  await saveAssistantSettings({ replyFrom: "assistant", accounts: { main: { allowSend: false } } }, IDS, { root });
  const loaded = await loadAssistantSettings(IDS, { root });
  assert.equal(loaded.replyFrom, "assistant");
  assert.deepEqual(loaded.accounts.main, { allowSend: false, signature: "Andrew's AI Assistant" });

  await assert.rejects(saveAssistantSettings({ replyFrom: "main" }, IDS, { root }), /must be allowed to send/);
  await assert.rejects(
    saveAssistantSettings(
      { replyFrom: "same", accounts: { assistant: { allowSend: false }, work: { allowSend: false } } },
      IDS,
      { root }
    ),
    /at least one number/
  );
  await assert.rejects(saveAssistantSettings({ accounts: { nope: {} } }, IDS, { root }), /No account "nope"/);
});
