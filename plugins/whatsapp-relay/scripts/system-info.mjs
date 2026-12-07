// Facts about the machine the relay host runs on, for the admin app's
// "Server details" view: GET /v1/system.
import { execFile } from "node:child_process";
import fs from "node:fs/promises";
import os from "node:os";
import process from "node:process";
import { fileURLToPath } from "node:url";

const REPO_ROOT = fileURLToPath(new URL("../../../", import.meta.url));

function run(cmd, args, cwd) {
  return new Promise((resolve) => {
    execFile(cmd, args, { cwd, timeout: 3000 }, (error, stdout) => resolve(error ? "" : String(stdout).trim()));
  });
}

async function readText(path) {
  try {
    return (await fs.readFile(path, "utf8")).replace(/\0/g, "").trim();
  } catch {
    return "";
  }
}

/** PRETTY_NAME from os-release text, e.g. "Debian GNU/Linux 12 (bookworm)". */
export function prettyNameFromOsRelease(text) {
  const line = String(text ?? "").split("\n").find((l) => l.startsWith("PRETTY_NAME="));
  return line ? line.slice("PRETTY_NAME=".length).replace(/^["']|["']$/g, "") : "";
}

// Container and VM bridges (Docker, libvirt) say nothing about how to reach the machine.
const VIRTUAL_INTERFACE = /^(br-|docker|veth|virbr|cni|flannel)/;

/** Non-internal addresses of real interfaces, IPv4 first. */
export function listAddresses(interfaces = os.networkInterfaces()) {
  const out = [];
  for (const [name, entries] of Object.entries(interfaces)) {
    if (VIRTUAL_INTERFACE.test(name)) continue;
    for (const entry of entries ?? []) {
      if (entry.internal) continue;
      if (entry.family === "IPv6" && entry.address.toLowerCase().startsWith("fe80")) continue;
      out.push({ interface: name, family: entry.family, address: entry.address });
    }
  }
  return out.sort((a, b) => (a.family === b.family ? 0 : a.family === "IPv4" ? -1 : 1));
}

let versionCache;
async function relayVersion() {
  if (!versionCache) {
    const [count, commit] = await Promise.all([
      run("git", ["rev-list", "--count", "HEAD"], REPO_ROOT),
      run("git", ["rev-parse", "--short", "HEAD"], REPO_ROOT),
    ]);
    versionCache = { version: count ? `1.0.${count}` : null, commit: commit || null };
  }
  return versionCache;
}

async function osName() {
  if (process.platform === "linux") {
    return prettyNameFromOsRelease(await readText("/etc/os-release")) || `Linux ${os.release()}`;
  }
  if (process.platform === "darwin") {
    const [name, version] = await Promise.all([run("sw_vers", ["-productName"]), run("sw_vers", ["-productVersion"])]);
    return name && version ? `${name} ${version}` : `macOS (Darwin ${os.release()})`;
  }
  return `${os.type()} ${os.release()}`;
}

async function machineModel() {
  if (process.platform === "linux") return readText("/proc/device-tree/model");
  if (process.platform === "darwin") return run("sysctl", ["-n", "hw.model"]);
  return "";
}

async function cpuTemperatureC() {
  const raw = await readText("/sys/class/thermal/thermal_zone0/temp");
  const milli = Number.parseInt(raw, 10);
  return Number.isFinite(milli) ? Math.round(milli / 100) / 10 : null;
}

async function diskFree(dir) {
  try {
    const s = await fs.statfs(dir);
    return { freeBytes: s.bavail * s.bsize, totalBytes: s.blocks * s.bsize };
  } catch {
    return null;
  }
}

export async function systemInfo({ dataDir } = {}) {
  const cpus = os.cpus();
  const [osPretty, model, temperatureC, disk, version] = await Promise.all([
    osName(),
    machineModel(),
    cpuTemperatureC(),
    dataDir ? diskFree(dataDir) : null,
    relayVersion(),
  ]);
  return {
    hostname: os.hostname(),
    os: osPretty,
    kernel: `${os.type()} ${os.release()}`,
    platform: process.platform,
    arch: os.arch(),
    model: model || null,
    cpu: { count: cpus.length, model: cpus[0]?.model?.trim() || null },
    memory: { totalBytes: os.totalmem(), freeBytes: os.freemem() },
    loadAverage: os.loadavg().map((n) => Math.round(n * 100) / 100),
    uptimeSeconds: Math.round(os.uptime()),
    temperatureC,
    disk,
    addresses: listAddresses(),
    timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    node: process.version,
    relay: {
      pid: process.pid,
      uptimeSeconds: Math.round(process.uptime()),
      user: os.userInfo().username,
      dataDir: dataDir ?? null,
      ...version,
    },
  };
}
