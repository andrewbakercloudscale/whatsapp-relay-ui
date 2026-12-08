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

test("takeOverGlobalControllerOwner stops a live holder, then frees the claim", async () => {
  const { takeOverGlobalControllerOwner } = await import("./controller-owner.mjs");
  await withTempOwnerFile(async (ownerFile) => {
    await fs.writeFile(ownerFile, JSON.stringify({ pid: 4242, startedAt: new Date().toISOString() }));
    let running = true;
    const signals = [];
    const outcome = await takeOverGlobalControllerOwner(
      { pid: 1, graceMs: 1000, alive: () => running, kill: (p, s) => { signals.push([p, s]); running = false; } },
      ownerFile
    );
    assert.equal(outcome, "stopped");
    assert.deepEqual(signals, [[4242, "SIGTERM"]]);
    const claim = await claimGlobalControllerOwner({ pid: process.pid }, ownerFile);
    assert.equal(claim.acquired, true);
  });
});

test("takeOverGlobalControllerOwner kills a holder that ignores SIGTERM, and only deletes stale claims", async () => {
  const { takeOverGlobalControllerOwner } = await import("./controller-owner.mjs");
  await withTempOwnerFile(async (ownerFile) => {
    await fs.writeFile(ownerFile, JSON.stringify({ pid: 4242 }));
    const signals = [];
    let running = true;
    const outcome = await takeOverGlobalControllerOwner(
      { pid: 1, graceMs: 300, alive: () => running, kill: (p, s) => { signals.push(s); if (s === "SIGKILL") running = false; } },
      ownerFile
    );
    assert.equal(outcome, "killed");
    assert.deepEqual(signals, ["SIGTERM", "SIGKILL"]);

    await fs.writeFile(ownerFile, JSON.stringify({ pid: 4242 }));
    const stale = await takeOverGlobalControllerOwner(
      { pid: 1, alive: () => false, kill: () => assert.fail("must not signal a stale pid") },
      ownerFile
    );
    assert.equal(stale, "stale");
    await assert.rejects(fs.access(ownerFile));
  });
});
