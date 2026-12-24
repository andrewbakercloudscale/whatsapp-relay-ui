import { randomUUID } from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";

/**
 * Write a file so a power cut never leaves it empty or half written: the data goes
 * to a temp file, is flushed to disk, then renamed over the target (atomic on the
 * same filesystem), and the directory entry is flushed too.
 */
export async function writeFileDurable(file, data, { mode = 0o600 } = {}) {
  const tmp = `${file}.${process.pid}.${randomUUID()}.tmp`;
  let handle;
  try {
    handle = await fs.open(tmp, "w", mode);
    await handle.writeFile(data);
    await handle.sync();
    await handle.close();
    handle = null;
    await fs.rename(tmp, file);
  } catch (error) {
    await handle?.close().catch(() => {});
    await fs.rm(tmp, { force: true }).catch(() => {});
    throw error;
  }
  await syncDir(path.dirname(file));
}

async function syncDir(dir) {
  let handle;
  try {
    handle = await fs.open(dir, "r");
    await handle.sync();
  } catch {
    // Some filesystems refuse fsync on a directory; the rename has still happened.
  } finally {
    await handle?.close().catch(() => {});
  }
}

/** Remove temp files an interrupted writeFileDurable (or an older writer) left beside file. */
export async function removeStaleTemps(file, { olderThanMs = 60 * 60 * 1000, now = Date.now() } = {}) {
  const dir = path.dirname(file);
  const prefix = `${path.basename(file)}.`;
  const names = await fs.readdir(dir).catch(() => []);
  let removed = 0;
  for (const name of names) {
    if (!name.startsWith(prefix) || !name.endsWith(".tmp")) continue;
    const full = path.join(dir, name);
    const stat = await fs.stat(full).catch(() => null);
    if (stat?.isFile() && now - stat.mtimeMs > olderThanMs) {
      await fs.rm(full, { force: true }).catch(() => {});
      removed += 1;
    }
  }
  return removed;
}

/** Run writes one at a time per key, so two saves of one file never overlap. */
export function serialized() {
  const chains = new Map();
  return (key, task) => {
    const previous = chains.get(key) ?? Promise.resolve();
    const next = previous.catch(() => {}).then(task);
    chains.set(key, next);
    next.finally(() => {
      if (chains.get(key) === next) chains.delete(key);
    }).catch(() => {});
    return next;
  };
}
