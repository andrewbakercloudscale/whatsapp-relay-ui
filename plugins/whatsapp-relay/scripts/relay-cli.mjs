// Terminal admin for a relay host without the menu bar app (server mode on a Linux server):
//
//   node relay-cli.mjs status          accounts and their state
//   node relay-cli.mjs link [account]  show the QR code in the terminal until it is scanned
//   node relay-cli.mjs add <name>      link another WhatsApp account
//   node relay-cli.mjs token           print the admin token (for the Mac's tunnel)

import fs from "node:fs/promises";
import process from "node:process";

import { readRelayHost, relayHostRequest, renderQrText } from "./relay-host-client.mjs";
import { hostTokenFile } from "./paths.mjs";

const [command = "status", ...rest] = process.argv.slice(2);

function line(account) {
  const user = account.user ? ` +${account.user.split(/[:@]/)[0]}` : "";
  const name = account.userName ? ` (${account.userName})` : "";
  return `${account.label.padEnd(12)} ${account.status.padEnd(14)}${user}${name}`;
}

function pick(accounts, ref) {
  if (!ref) return accounts.find((a) => a.main) ?? accounts[0];
  const want = ref.toLowerCase();
  const found = accounts.find(
    (a) => a.id === ref || a.label.toLowerCase() === want || (a.user ?? "").startsWith(ref.replace(/\D/g, "") || "-")
  );
  if (!found) throw new Error(`No account "${ref}". Accounts: ${accounts.map((a) => a.label).join(", ")}`);
  return found;
}

async function showQrUntilLinked(id) {
  let lastQr = null;
  const until = Date.now() + 3 * 60_000 + 10_000;
  while (Date.now() < until) {
    const status = await relayHostRequest("GET", "/v1/status");
    const account = (status.accounts ?? []).find((a) => a.id === id);
    if (!account) throw new Error("The account disappeared.");
    if (account.status === "connected") {
      process.stdout.write(`\nLinked: ${line(account)}\n`);
      return 0;
    }
    if (account.qr && account.qr !== lastQr) {
      lastQr = account.qr;
      process.stdout.write("\x1b[2J\x1b[H");
      process.stdout.write(`Link "${account.label}": on the phone open WhatsApp > Settings > Linked devices > Link a device, and scan:\n\n`);
      process.stdout.write(renderQrText(account.qr));
      process.stdout.write("\nWaiting for the scan (the code refreshes by itself)...\n");
    }
    await new Promise((resolve) => setTimeout(resolve, 1500));
  }
  process.stdout.write("The code was not scanned in time. Run link again.\n");
  return 1;
}

async function main() {
  if (command === "token") {
    process.stdout.write((await fs.readFile(hostTokenFile, "utf8")).trim() + "\n");
    return 0;
  }

  if (!(await readRelayHost())) {
    process.stderr.write("The relay service is not running: systemctl --user status whatsapp-relay\n");
    return 2;
  }

  if (command === "status") {
    const status = await relayHostRequest("GET", "/v1/status");
    for (const account of status.accounts ?? []) process.stdout.write(line(account) + "\n");
    return (status.accounts ?? []).every((a) => a.status === "connected") ? 0 : 1;
  }

  if (command === "link") {
    const status = await relayHostRequest("GET", "/v1/status");
    const account = pick(status.accounts ?? [], rest[0]);
    if (account.status === "connected") {
      process.stdout.write(`Already linked: ${line(account)}\n`);
      return 0;
    }
    await relayHostRequest("POST", `/v1/accounts/${encodeURIComponent(account.id)}/connect`);
    return showQrUntilLinked(account.id);
  }

  if (command === "add") {
    const label = rest.join(" ").trim();
    if (!label) throw new Error("usage: add <name>");
    const before = new Set(((await relayHostRequest("GET", "/v1/status")).accounts ?? []).map((a) => a.id));
    const status = await relayHostRequest("POST", "/v1/accounts", { body: { label } });
    const added = (status.accounts ?? []).find((a) => !before.has(a.id));
    if (!added) throw new Error("The relay did not add the account.");
    return showQrUntilLinked(added.id);
  }

  process.stderr.write("usage: relay-cli.mjs status | link [account] | add <name> | token\n");
  return 2;
}

main()
  .then((code) => process.exit(code))
  .catch((error) => {
    process.stderr.write(`${error.message}\n`);
    process.exit(1);
  });
