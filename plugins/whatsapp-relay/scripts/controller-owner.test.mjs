import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import process from "node:process";

import {
  claimGlobalControllerOwner,
  getGlobalControllerOwner,
  releaseGlobalControllerOwner
} from "./controller-owner.mjs";

async function withTempOwnerFile(run) {
  const tempDir = await fs.mkdtemp(path.join(os.tmpdir(), "controller-owner-"));
  const ownerFile = path.join(tempDir, "owner.json");
  try {
    await run(ownerFile);
  } finally {
    await fs.rm(tempDir, { recursive: true, force: true });
  }
}

test("claimGlobalControllerOwner prevents a second live owner from taking over", async () => {
  await withTempOwnerFile(async (ownerFile) => {
    const initial = await claimGlobalControllerOwner(
      {
        pid: process.pid,
        repoRootPath: "/repo/first",
        pluginRootPath: "/plugin/first"
      },
      ownerFile
    );
    assert.equal(initial.acquired, true);

    const blocked = await claimGlobalControllerOwner(
      {
        pid: process.pid + 100_000,
        repoRootPath: "/repo/second",
        pluginRootPath: "/plugin/second"
      },
      ownerFile
    );

    assert.equal(blocked.acquired, false);
    assert.equal(blocked.owner?.repoRoot, "/repo/first");
  });
});

test("claimGlobalControllerOwner clears stale owners before granting a new claim", async () => {
  await withTempOwnerFile(async (ownerFile) => {
    await fs.writeFile(
      ownerFile,
      JSON.stringify({
        pid: 999_999,
        repoRoot: "/repo/stale",
        pluginRoot: "/plugin/stale",
        startedAt: new Date().toISOString()
      })
    );

    const claimed = await claimGlobalControllerOwner(
      {
        pid: process.pid,
        repoRootPath: "/repo/current",
        pluginRootPath: "/plugin/current"
      },
      ownerFile
    );

    assert.equal(claimed.acquired, true);
    assert.equal(claimed.owner.repoRoot, "/repo/current");
    assert.equal((await getGlobalControllerOwner(ownerFile))?.pid, process.pid);
  });
});

test("releaseGlobalControllerOwner only removes the lock for the owner pid", async () => {
  await withTempOwnerFile(async (ownerFile) => {
    await claimGlobalControllerOwner(
      {
        pid: process.pid,
        repoRootPath: "/repo/current",
        pluginRootPath: "/plugin/current"
      },
      ownerFile
    );

    assert.equal(
      await releaseGlobalControllerOwner({ pid: process.pid + 100_000 }, ownerFile),
      false
    );
    assert.equal((await getGlobalControllerOwner(ownerFile))?.pid, process.pid);

    assert.equal(await releaseGlobalControllerOwner({ pid: process.pid }, ownerFile), true);
    assert.equal(await getGlobalControllerOwner(ownerFile), null);
  });
});

test("isOwnerAlive: a claim from before the last boot is stale even if its pid is reused", async () => {
  const { isOwnerAlive } = await import("./controller-owner.mjs");
  const now = Date.parse("2026-12-08T13:30:00Z");
  const bootTime = Date.parse("2026-12-08T13:29:00Z");
  const pid = process.ppid; // alive, and not this process
  const node = () => "/usr/bin/node relay-host.mjs";
  assert.equal(isOwnerAlive({ pid, startedAt: "2026-12-08T11:52:38Z" }, { now, bootTime, command: node }), false);
  assert.equal(isOwnerAlive({ pid, startedAt: "2026-12-08T13:29:40Z" }, { now, bootTime, command: node }), true);
});

test("isOwnerAlive: a live pid that is not a node process is stale", async () => {
  const { isOwnerAlive } = await import("./controller-owner.mjs");
  const opts = { now: Date.now(), bootTime: 0 };
  const pid = process.ppid;
  assert.equal(isOwnerAlive({ pid }, { ...opts, command: () => "/usr/bin/pipewire -c filter-chain.conf" }), false);
  assert.equal(isOwnerAlive({ pid }, { ...opts, command: () => null }), true);
  assert.equal(isOwnerAlive({ pid: 999_999 }, { ...opts, command: () => "node" }), false);
});
