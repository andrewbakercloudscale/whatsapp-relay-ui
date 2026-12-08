import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

// Installs run on machines with no private registry (a Linux server, a fresh Mac):
// every tarball in the lockfile must come from the public npm registry.
test("package-lock resolves only from registry.npmjs.org", () => {
  const lock = JSON.parse(readFileSync(new URL("../package-lock.json", import.meta.url), "utf8"));
  const bad = Object.entries(lock.packages ?? {})
    .filter(([, p]) => p.resolved && !p.resolved.startsWith("https://registry.npmjs.org/"))
    .map(([name, p]) => `${name}: ${p.resolved}`);
  assert.deepEqual(bad, []);
});
