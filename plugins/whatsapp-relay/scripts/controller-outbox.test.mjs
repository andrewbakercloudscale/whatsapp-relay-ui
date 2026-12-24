import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import {
  drainControllerCommands,
  enqueueControllerCommand
} from "./controller-outbox.mjs";

test("drainControllerCommands leaves retryable failures in the outbox for the next poll", async () => {
  const tempDir = await fs.mkdtemp(path.join(os.tmpdir(), "controller-outbox-test-"));
  const outboxDir = path.join(tempDir, "outbox");
  const failedDir = path.join(tempDir, "failed");

  await fs.mkdir(outboxDir, { recursive: true });
  await fs.mkdir(failedDir, { recursive: true });

  try {
    const command = await enqueueControllerCommand(
      {
        type: "send_message",
        payload: {
          chatId: "573017169679@s.whatsapp.net",
          text: "hello"
        }
      },
      { outboxDir }
    );

    await drainControllerCommands(
      async () => {
        throw new Error("simulated send failure");
      },
      { outboxDir, failedDir }
    );

    const pendingFiles = await fs.readdir(outboxDir);
    assert.equal(pendingFiles.length, 1);

    const failedFiles = await fs.readdir(failedDir);
    assert.equal(failedFiles.length, 0);
  } finally {
    await fs.rm(tempDir, { recursive: true, force: true });
  }
});

test("drainControllerCommands quarantines non-retryable failures", async () => {
  const tempDir = await fs.mkdtemp(path.join(os.tmpdir(), "controller-outbox-test-"));
  const outboxDir = path.join(tempDir, "outbox");
  const failedDir = path.join(tempDir, "failed");

  await fs.mkdir(outboxDir, { recursive: true });
  await fs.mkdir(failedDir, { recursive: true });

  try {
    const command = await enqueueControllerCommand(
      {
        type: "send_message",
        payload: {
          chatId: "573017169679@s.whatsapp.net",
          text: "hello"
        }
      },
      { outboxDir }
    );

    await drainControllerCommands(
      async () => {
        const error = new Error("invalid command");
        error.retryable = false;
        throw error;
      },
      { outboxDir, failedDir }
    );

    const pendingFiles = await fs.readdir(outboxDir);
    assert.equal(pendingFiles.length, 0);

    const failedFiles = await fs.readdir(failedDir);
    assert.equal(failedFiles.length, 1);

    const failedCommand = JSON.parse(
      await fs.readFile(path.join(failedDir, failedFiles[0]), "utf8")
    );
    assert.equal(failedCommand.id, command.id);
    assert.equal(failedCommand.error.message, "invalid command");
    assert.ok(failedCommand.failedAt);
  } finally {
    await fs.rm(tempDir, { recursive: true, force: true });
  }
});

test("scheduled commands wait for their time and can be cancelled", async () => {
  const { cancelCommand, drainControllerCommands, enqueueControllerCommand, listScheduledCommands } =
    await import("./controller-outbox.mjs");
  const os = await import("node:os");
  const fsp = await import("node:fs/promises");
  const pathMod = await import("node:path");
  const dir = await fsp.mkdtemp(pathMod.join(os.tmpdir(), "outbox-sched-"));
  const failedDir = pathMod.join(dir, "failed");
  await fsp.mkdir(failedDir);

  const later = await enqueueControllerCommand(
    { type: "send_message", payload: { chatId: "a@s.whatsapp.net", text: "later" } },
    { outboxDir: dir, notBefore: Date.now() + 60_000 }
  );
  await enqueueControllerCommand(
    { type: "send_message", payload: { chatId: "a@s.whatsapp.net", text: "now" } },
    { outboxDir: dir }
  );

  const sent = [];
  await drainControllerCommands(async (command) => sent.push(command.payload.text), { outboxDir: dir, failedDir });
  assert.deepEqual(sent, ["now"]);

  const scheduled = await listScheduledCommands({ outboxDir: dir });
  assert.equal(scheduled.length, 1);
  assert.equal(scheduled[0].id, later.id);
  assert.equal(await cancelCommand(later.id, { outboxDir: dir }), true);
  assert.equal((await listScheduledCommands({ outboxDir: dir })).length, 0);
  assert.equal(await cancelCommand("../etc/passwd", { outboxDir: dir }), false);
});

test("outbox: an unreadable command is kept, and one cut off mid-send is never sent twice", async () => {
  const tempDir = await fs.mkdtemp(path.join(os.tmpdir(), "controller-outbox-test-"));
  const outboxDir = path.join(tempDir, "outbox");
  const failedDir = path.join(tempDir, "failed");
  await fs.mkdir(outboxDir, { recursive: true });
  await fs.mkdir(failedDir, { recursive: true });
  try {
    await fs.writeFile(path.join(outboxDir, "1-broken.json"), '{"id": "1-bro');
    const interrupted = path.join(outboxDir, "2-x.json.sending");
    await fs.writeFile(interrupted, JSON.stringify({ id: "2-x", type: "send_message", payload: { chatId: "a", text: "hi" } }));
    const old = new Date(Date.now() - 3600_000);
    await fs.utimes(interrupted, old, old);

    const handled = [];
    await drainControllerCommands(async (command) => handled.push(command.id), { outboxDir, failedDir });

    assert.deepEqual(handled, []);
    assert.deepEqual(await fs.readdir(outboxDir), []);
    const failed = (await fs.readdir(failedDir)).sort();
    assert.deepEqual(failed, ["1-broken.json.unreadable", "2-x.failed.json"]);
    const record = JSON.parse(await fs.readFile(path.join(failedDir, "2-x.failed.json"), "utf8"));
    assert.match(record.error.message, /may or may not have gone out/);
  } finally {
    await fs.rm(tempDir, { recursive: true, force: true });
  }
});

test("outbox: a command that has failed for a day is set aside so the queue moves on", async () => {
  const tempDir = await fs.mkdtemp(path.join(os.tmpdir(), "controller-outbox-test-"));
  const outboxDir = path.join(tempDir, "outbox");
  const failedDir = path.join(tempDir, "failed");
  await fs.mkdir(outboxDir, { recursive: true });
  await fs.mkdir(failedDir, { recursive: true });
  try {
    const stuck = { id: "1-stuck", type: "send_message", payload: {}, firstFailedAt: new Date(Date.now() - 25 * 3600_000).toISOString() };
    await fs.writeFile(path.join(outboxDir, "1-stuck.json"), JSON.stringify(stuck));
    await enqueueControllerCommand({ type: "send_message", payload: { chatId: "a", text: "next" } }, { outboxDir });

    const handled = [];
    await drainControllerCommands(async (command) => {
      if (command.id === "1-stuck") throw new Error("still failing");
      handled.push(command.payload.text);
    }, { outboxDir, failedDir });

    assert.deepEqual(handled, ["next"]);
    assert.deepEqual(await fs.readdir(failedDir), ["1-stuck.failed.json"]);
  } finally {
    await fs.rm(tempDir, { recursive: true, force: true });
  }
});
