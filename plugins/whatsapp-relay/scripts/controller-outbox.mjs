import crypto from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";

import {
  controllerOutboxDir,
  controllerOutboxFailedDir,
  ensureRuntimeDirs
} from "./paths.mjs";

function commandFileName(id) {
  return `${id}.json`;
}

function failedCommandFileName(id) {
  return `${id}.failed.json`;
}

function errorSummary(error) {
  return {
    message: error?.message ?? String(error),
    name: error?.name ?? "Error"
  };
}

function isRetryableControllerCommandError(error) {
  if (error?.retryable === true) {
    return true;
  }

  if (error?.retryable === false || error?.permanent === true) {
    return false;
  }

  return error?.code !== "ERR_CONTROLLER_COMMAND_INVALID";
}

async function quarantineFailedCommand(command, error, failedDir) {
  const failedCommand = {
    ...command,
    failedAt: new Date().toISOString(),
    error: errorSummary(error)
  };
  const finalPath = path.join(
    failedDir,
    failedCommandFileName(command.id ?? crypto.randomUUID())
  );
  const tempPath = path.join(
    failedDir,
    `.${path.basename(finalPath)}.${crypto.randomUUID()}.tmp`
  );

  await fs.writeFile(tempPath, JSON.stringify(failedCommand, null, 2), { mode: 0o600 });
  await fs.rename(tempPath, finalPath);
}

export async function enqueueControllerCommand(
  { type, payload },
  { outboxDir = controllerOutboxDir, notBefore = null } = {}
) {
  if (!type) {
    throw new Error("Controller command type is required.");
  }

  await ensureRuntimeDirs();

  const id = `${Date.now()}-${process.pid}-${crypto.randomUUID()}`;
  const command = {
    id,
    type,
    payload: payload ?? {},
    createdAt: new Date().toISOString(),
    // A scheduled command stays in the outbox until then.
    ...(notBefore ? { notBefore: new Date(notBefore).toISOString() } : {})
  };

  const finalPath = path.join(outboxDir, commandFileName(id));
  const tempPath = path.join(
    outboxDir,
    `.${commandFileName(id)}.${crypto.randomUUID()}.tmp`
  );

  await fs.writeFile(tempPath, JSON.stringify(command, null, 2), { mode: 0o600 });
  await fs.rename(tempPath, finalPath);

  return command;
}

export async function drainControllerCommands(
  handler,
  {
    outboxDir = controllerOutboxDir,
    failedDir = controllerOutboxFailedDir
  } = {}
) {
  await ensureRuntimeDirs();

  const entries = await fs.readdir(outboxDir, {
    withFileTypes: true
  });
  const files = entries
    .filter((entry) => entry.isFile() && entry.name.endsWith(".json"))
    .map((entry) => entry.name)
    .sort();

  // A command being sent is renamed to .sending first. One still there after a crash (or a
  // failed cleanup) may already have gone out, so it is set aside with that said, never
  // sent a second time.
  for (const entry of entries) {
    if (!entry.isFile() || !entry.name.endsWith(SENDING)) continue;
    const sendingPath = path.join(outboxDir, entry.name);
    const stat = await fs.stat(sendingPath).catch(() => null);
    if (!stat || Date.now() - stat.mtimeMs < STALE_SENDING_MS) continue;
    const command = await readCommand(sendingPath);
    await quarantineFailedCommand(
      command ?? { id: entry.name.slice(0, -SENDING.length).replace(/\.json$/, "") },
      new Error("The relay stopped while sending this, so it may or may not have gone out; it was not sent again."),
      failedDir
    );
    await fs.unlink(sendingPath).catch(() => {});
  }

  for (const file of files) {
    const filePath = path.join(outboxDir, file);
    const command = await readCommand(filePath);

    if (!command) {
      // Unreadable (cut short by a power cut, say): kept in the failed folder, never just deleted.
      await fs.rename(filePath, path.join(failedDir, `${file}.unreadable`)).catch(() => {});
      continue;
    }

    if (command.notBefore && Date.parse(command.notBefore) > Date.now()) {
      continue;
    }

    const sendingPath = `${filePath}${SENDING}`;
    try {
      await fs.rename(filePath, sendingPath);
    } catch {
      continue; // gone (cancelled) meanwhile
    }

    try {
      await handler(command);
      await fs.unlink(sendingPath).catch(() => {});
    } catch (error) {
      const firstFailedAt = command.firstFailedAt ?? new Date().toISOString();
      if (isRetryableControllerCommandError(error) && Date.now() - Date.parse(firstFailedAt) < RETRY_FOR_MS) {
        // Nothing went out: put it back (with when it first failed) for the next poll, and
        // stop here so later messages don't overtake it.
        await writeCommandFile(filePath, { ...command, firstFailedAt, lastError: errorSummary(error) });
        await fs.unlink(sendingPath).catch(() => {});
        break;
      }

      await quarantineFailedCommand(command, error, failedDir);
      await fs.unlink(sendingPath).catch(() => {});
    }
  }
}

const SENDING = ".sending";
/** A .sending file this old is left over from a crash, not a send in progress (64 MB can take a while). */
const STALE_SENDING_MS = 10 * 60_000;
/** A command that keeps failing with a retryable error is set aside after a day, so it can't hold up the queue for ever. */
const RETRY_FOR_MS = 24 * 3600_000;

async function readCommand(file) {
  try {
    return JSON.parse(await fs.readFile(file, "utf8"));
  } catch {
    return null;
  }
}

async function writeCommandFile(finalPath, command) {
  const tempPath = path.join(path.dirname(finalPath), `.${path.basename(finalPath)}.${crypto.randomUUID()}.tmp`);
  await fs.writeFile(tempPath, JSON.stringify(command, null, 2), { mode: 0o600 });
  await fs.rename(tempPath, finalPath);
}

/** Commands that are waiting for their notBefore time, soonest first. */
export async function listScheduledCommands({ outboxDir = controllerOutboxDir } = {}) {
  const entries = await fs.readdir(outboxDir).catch(() => []);
  const scheduled = [];
  for (const name of entries) {
    if (!name.endsWith(".json")) continue;
    try {
      const command = JSON.parse(await fs.readFile(path.join(outboxDir, name), "utf8"));
      if (command.notBefore) scheduled.push(command);
    } catch {
      // being written or already sent
    }
  }
  return scheduled.sort((a, b) => Date.parse(a.notBefore) - Date.parse(b.notBefore));
}

/** Remove a queued command by id; false when it is gone (sent or never existed). */
export async function cancelCommand(id, { outboxDir = controllerOutboxDir } = {}) {
  if (!/^[\w.-]+$/.test(String(id))) return false;
  try {
    await fs.unlink(path.join(outboxDir, commandFileName(id)));
    return true;
  } catch {
    return false;
  }
}
