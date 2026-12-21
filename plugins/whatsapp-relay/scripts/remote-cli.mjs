// whatsapp-relay remote <command>: remote access for cloud assistants (ChatGPT / Dot).
//
//   enable <https://address>   publish the MCP service at that address (set up the proxy first)
//   cloudflare <hostname>      set up a Cloudflare tunnel for it and enable (remote-cloudflare.sh;
//                              routed by the whatsapp-relay command, not this file)
//   disable                    turn it off (signed-in assistants stop working)
//   pair                       a pairing code to approve an assistant (10 minutes, 5 tries)
//   status                     address, connector URL and which assistants are signed in
//   signout                    sign every assistant out; they must pair again
//   device-token <name>        a token for one of your own computers (its MCP proxy's HTTPS
//                              fallback when ssh is blocked); run it over ssh, which proves it is you
//
// Prints JSON with --json, for the menu bar app.

import process from "node:process";

import {
  activePairing,
  issueDeviceToken,
  listRemoteClients,
  loadRemoteConfig,
  newPairingCode,
  revokeAllRemote,
  revokeRemoteClient,
  saveRemoteConfig
} from "./remote-auth.mjs";

const [command = "status", arg] = process.argv.slice(2).filter((a) => a !== "--json");
const json = process.argv.includes("--json");

function out(value, text) {
  console.log(json ? JSON.stringify(value) : text);
}

async function status() {
  const { publicUrl } = await loadRemoteConfig();
  const clients = await listRemoteClients();
  const pairing = await activePairing();
  const connector = publicUrl ? `${publicUrl}/mcp` : null;
  out({ enabled: Boolean(publicUrl), publicUrl, connector, clients, pairing }, [
    publicUrl ? `Remote access: on. Connector URL: ${connector}` : "Remote access: off. Turn it on: whatsapp-relay remote enable https://your-address",
    ...(clients.length
      ? clients.map((c) => `  signed in: ${c.name} (${c.redirect ? new URL(c.redirect).host : "?"}), last token ${c.lastSeen}`)
      : ["  no assistant signed in yet"])
  ].join("\n"));
}

try {
  switch (command) {
    case "enable": {
      if (!arg) throw new Error("usage: whatsapp-relay remote enable https://your-address");
      const config = await saveRemoteConfig({ ...(await loadRemoteConfig()), publicUrl: arg });
      out({ enabled: true, publicUrl: config.publicUrl, connector: `${config.publicUrl}/mcp` },
        `Remote access on. Add this connector URL to your assistant: ${config.publicUrl}/mcp`);
      break;
    }
    case "disable":
      await saveRemoteConfig({ ...(await loadRemoteConfig()), publicUrl: null });
      out({ enabled: false }, "Remote access off.");
      break;
    case "pair": {
      const { code, expiresAt } = await newPairingCode();
      out({ code, expiresAt }, `Pairing code: ${code.slice(0, 4)} ${code.slice(4)}  (valid 10 minutes, 5 tries)`);
      break;
    }
    case "device-token": {
      const { publicUrl } = await loadRemoteConfig();
      if (!publicUrl) throw new Error("remote access is off; turn it on first: whatsapp-relay remote enable https://your-address");
      const { name, token } = await issueDeviceToken(arg);
      out({ name, url: `${publicUrl}/mcp`, token }, token);
      break;
    }
    case "signout":
      if (arg) {
        if (!(await revokeRemoteClient(arg))) throw new Error(`no signed in client ${arg}; see: whatsapp-relay remote status`);
        out({ signedOut: arg }, `Signed out ${arg}; it needs a new pairing code to come back.`);
        break;
      }
      await revokeAllRemote();
      out({ signedOut: true }, "Every assistant is signed out; they need a new pairing code to come back.");
      break;
    case "status":
      await status();
      break;
    default:
      throw new Error("usage: whatsapp-relay remote enable <https://address> | cloudflare <hostname> | disable | pair | status | signout [client id] | device-token <name>");
  }
} catch (error) {
  if (json) console.log(JSON.stringify({ error: error.message }));
  else console.error(error.message);
  process.exit(1);
}
