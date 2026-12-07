import test from "node:test";
import assert from "node:assert/strict";
import os from "node:os";
import { listAddresses, prettyNameFromOsRelease, systemInfo } from "./system-info.mjs";

test("prettyNameFromOsRelease reads PRETTY_NAME", () => {
  assert.equal(prettyNameFromOsRelease('NAME="Debian"\nPRETTY_NAME="Debian GNU/Linux 12 (bookworm)"\n'), "Debian GNU/Linux 12 (bookworm)");
  assert.equal(prettyNameFromOsRelease("NAME=x"), "");
});

test("listAddresses drops loopback and link-local, IPv4 first", () => {
  const out = listAddresses({
    lo: [{ address: "127.0.0.1", family: "IPv4", internal: true }],
    "br-5464a3588862": [{ address: "172.18.0.1", family: "IPv4", internal: false }],
    docker0: [{ address: "172.17.0.1", family: "IPv4", internal: false }],
    eth0: [
      { address: "fe80::1", family: "IPv6", internal: false },
      { address: "2001:db8::5", family: "IPv6", internal: false },
      { address: "192.168.1.20", family: "IPv4", internal: false },
    ],
  });
  assert.deepEqual(out.map((a) => a.address), ["192.168.1.20", "2001:db8::5"]);
});

test("systemInfo describes this machine", async () => {
  const info = await systemInfo({ dataDir: os.tmpdir() });
  assert.equal(info.hostname, os.hostname());
  assert.ok(info.os.length > 0);
  assert.ok(info.cpu.count > 0);
  assert.ok(info.memory.totalBytes > 0);
  assert.equal(info.relay.pid, process.pid);
  assert.ok(info.disk && info.disk.totalBytes > 0);
});
