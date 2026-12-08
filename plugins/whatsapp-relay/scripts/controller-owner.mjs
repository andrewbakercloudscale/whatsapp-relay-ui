import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import process from "node:process";

import {
  globalControllerOwnerFile,
  pluginRoot,
  repoRoot
} from "./paths.mjs";

function isPidRunning(pid) {
  if (!pid) {
    return false;
  }

  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

// When this machine last booted. A claim written before then belongs to a
// process that no longer exists, even if its pid now names something else.
function bootTimeMs(now = Date.now()) {
  return now - os.uptime() * 1000;
}

// The pid's command line, or null when it cannot be read.
function commandOf(pid) {
  try {
    if (process.platform === "linux") {
      return readFileSync(`/proc/${pid}/cmdline`, "utf8").replace(/\0/g, " ");
    }
    return execFileSync("ps", ["-o", "command=", "-p", String(pid)], {
      encoding: "utf8",
      timeout: 2000
    });
  } catch {
    return null;
  }
}

/**
 * Is the owner recorded in the file still the process that wrote it?
 * After a reboot or crash the pid is often reused by an unrelated program
 * (on a Pi, pipewire took the relay's old pid), which kill(pid, 0) alone
 * cannot tell apart from a live relay.
 */
export function isOwnerAlive(owner, { now = Date.now(), bootTime = bootTimeMs(now), command = commandOf } = {}) {
  if (!isPidRunning(owner?.pid)) {
    return false;
  }
  if (owner.pid === process.pid) {
    return true;
  }
  const started = Date.parse(owner.startedAt ?? "");
  // 60s of slack: uptime and the clock are read at different moments.
  if (Number.isFinite(started) && started < bootTime - 60_000) {
    return false;
  }
  const cmd = command(owner.pid);
  if (cmd !== null && !/node|bun|deno/i.test(cmd)) {
    return false;
  }
  return true;
}

async function readControllerOwner(filePath = globalControllerOwnerFile) {
  try {
    return JSON.parse(await fs.readFile(filePath, "utf8"));
  } catch (error) {
    if (error?.code === "ENOENT" || error instanceof SyntaxError) {
      return null;
    }
    throw error;
  }
}

export async function getGlobalControllerOwner(filePath = globalControllerOwnerFile) {
  const owner = await readControllerOwner(filePath);
  if (!owner?.pid) {
    return null;
  }

  if (!isOwnerAlive(owner)) {
    await fs.rm(filePath, { force: true }).catch(() => {});
    return null;
  }

  return owner;
}

export async function claimGlobalControllerOwner(
  {
    pid = process.pid,
    repoRootPath = repoRoot,
    pluginRootPath = pluginRoot,
    startedAt = new Date().toISOString()
  } = {},
  filePath = globalControllerOwnerFile
) {
  const owner = {
    pid,
    repoRoot: repoRootPath,
    pluginRoot: pluginRootPath,
    startedAt
  };

  await fs.mkdir(path.dirname(filePath), { recursive: true });

  for (let attempt = 0; attempt < 2; attempt += 1) {
    try {
      await fs.writeFile(filePath, JSON.stringify(owner, null, 2), {
        flag: "wx"
      });
      return {
        acquired: true,
        owner
      };
    } catch (error) {
      if (error?.code !== "EEXIST") {
        throw error;
      }

      const existingOwner = await getGlobalControllerOwner(filePath);
      if (!existingOwner) {
        continue;
      }

      if (existingOwner.pid === pid) {
        return {
          acquired: true,
          owner: existingOwner
        };
      }

      return {
        acquired: false,
        owner: existingOwner
      };
    }
  }

  return {
    acquired: false,
    owner: null
  };
}

export async function releaseGlobalControllerOwner(
  { pid = process.pid } = {},
  filePath = globalControllerOwnerFile
) {
  const owner = await readControllerOwner(filePath);
  if (!owner) {
    return false;
  }

  if (owner.pid !== pid && isOwnerAlive(owner)) {
    return false;
  }

  await fs.rm(filePath, { force: true }).catch(() => {});
  return true;
}

/**
 * Free the WhatsApp session for `pid`: a leftover claim is deleted, and a live relay
 * process holding it is stopped (SIGTERM, then SIGKILL after `graceMs`). Only a node
 * process is ever signalled; anything else means the claim was stale.
 * Returns what was done: "none" | "stale" | "stopped" | "killed".
 */
export async function takeOverGlobalControllerOwner(
  { pid = process.pid, graceMs = 5000, alive = isOwnerAlive, kill = process.kill.bind(process) } = {},
  filePath = globalControllerOwnerFile
) {
  const owner = await readControllerOwner(filePath);
  if (!owner?.pid || owner.pid === pid) {
    return "none";
  }
  let outcome = "stale";
  if (alive(owner)) {
    outcome = "stopped";
    try { kill(owner.pid, "SIGTERM"); } catch {}
    const deadline = Date.now() + graceMs;
    while (alive(owner) && Date.now() < deadline) {
      await new Promise((resolve) => setTimeout(resolve, 200));
    }
    if (alive(owner)) {
      outcome = "killed";
      try { kill(owner.pid, "SIGKILL"); } catch {}
      await new Promise((resolve) => setTimeout(resolve, 500));
    }
  }
  // Only delete the claim we looked at; the stopped process may have released it already.
  const current = await readControllerOwner(filePath);
  if (current?.pid === owner.pid) {
    await fs.rm(filePath, { force: true }).catch(() => {});
  }
  return outcome;
}
