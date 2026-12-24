import { claimGlobalControllerOwner, releaseGlobalControllerOwner } from "./controller-owner.mjs";
import { WhatsAppRuntime } from "./runtime.mjs";

// Two processes on one session fight over its keys and overwrite each other's message
// store, so this refuses to run while the relay service (or anything else) holds it.
const ownership = await claimGlobalControllerOwner();
if (!ownership.acquired) {
  const owner = ownership.owner;
  process.stderr.write(
    `The WhatsApp session is in use by ${owner ? `pid ${owner.pid}` : "another relay process"} (the relay service?).\n` +
      "Link from the menu bar app or `whatsapp-relay link` instead, or stop the service first.\n"
  );
  process.exit(1);
}
const release = () => releaseGlobalControllerOwner().catch(() => {});

const runtime = new WhatsAppRuntime({
  logLevel: process.env.WHATSAPP_LOG_LEVEL ?? "error"
});

process.stdout.write("Starting WhatsApp terminal QR authentication...\n");
process.stdout.write(
  "Open WhatsApp on your phone, then go to Settings -> Linked Devices -> Link a Device.\n"
);

await runtime.start({ printQrToTerminal: true, force: true });

try {
  const socket = await runtime.waitForConnection(5 * 60_000);
  const user = socket.user?.id ?? "unknown";
  process.stdout.write(`\nAuthenticated successfully as ${user}.\n`);
  await runtime.stop();
  await release();
  process.exit(0);
} catch (error) {
  process.stderr.write(`\nAuthentication failed: ${error.message}\n`);
  await release();
  process.exit(1);
}
