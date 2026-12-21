// In server mode the MCP server runs on the server, over ssh, so a file path an assistant
// on this computer passes would name a file the server cannot see. This sits between the
// client and ssh, passes every message through untouched, and turns a local attachment
// path into the file's bytes on the way.
//
// With --fallback, a file holding the server's HTTPS address and a device token
// ({url, token}, from `whatsapp-relay remote device-token`), it carries on over HTTPS when
// ssh fails or drops: a corporate proxy such as Zscaler can cut ssh through a tunnel while
// HTTPS still gets through. The HTTPS service is stateless, so a session can switch mid-way.
//
//   node mcp-ssh-proxy.mjs [--fallback ~/.whatsapp-relay/remote-mcp.json] /usr/bin/ssh -T ... host "whatsapp-relay mcp"
import { spawn } from "node:child_process";
import fs from "node:fs/promises";
import path from "node:path";
import process from "node:process";
import readline from "node:readline";
import { pathToFileURL } from "node:url";

import { MAX_ATTACHMENT_BYTES } from "./attachments.mjs";

/** The same message, with a local attachment path replaced by base64. Anything else is returned as is. */
export async function inlineLocalAttachment(line) {
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    return line;
  }
  const attachment = message?.method === "tools/call" ? message.params?.arguments?.attachment : null;
  const filePath = attachment?.path;
  if (typeof filePath !== "string" || !path.isAbsolute(filePath)) return line;

  const stat = await fs.stat(filePath).catch(() => null);
  if (!stat?.isFile()) return line; // not here: maybe a path on the server itself
  if (stat.size > MAX_ATTACHMENT_BYTES) {
    // Let the server refuse it, with its own message, rather than read it into memory.
    return line;
  }
  const { path: _local, ...rest } = attachment;
  message.params.arguments.attachment = {
    ...rest,
    base64: (await fs.readFile(filePath)).toString("base64"),
    fileName: rest.fileName ?? path.basename(filePath)
  };
  return JSON.stringify(message);
}

/** The fallback's address and token ({url, token}), or null when there is none or it is unreadable. */
export async function loadFallback(file) {
  if (!file) return null;
  try {
    const { url, token } = JSON.parse(await fs.readFile(file, "utf8"));
    return typeof url === "string" && /^(https:\/\/|http:\/\/(localhost|127\.0\.0\.1)[:/])/.test(url) && typeof token === "string" && token ? { url, token } : null;
  } catch {
    return null;
  }
}

/**
 * Sends one MCP message to the server's HTTPS endpoint and returns the reply line, or null
 * when the message wants none (a notification). A failure becomes a JSON-RPC error, so the
 * client is told rather than left waiting.
 */
export async function postOverHttps(line, { url, token }, fetchImpl = fetch) {
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    return null;
  }
  const id = message?.id;
  const wantsReply = id !== undefined && id !== null && typeof message.method === "string";
  const fail = (text) => (wantsReply ? JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32000, message: text } }) : null);
  try {
    const response = await fetchImpl(url, {
      method: "POST",
      headers: {
        authorization: `Bearer ${token}`,
        "content-type": "application/json",
        accept: "application/json, text/event-stream"
      },
      body: line
    });
    const body = await response.text();
    if (response.status === 202 || !body.trim()) return wantsReply ? fail(`no reply from ${new URL(url).host}`) : null;
    if (response.status === 401) return fail(`WhatsApp Relay over HTTPS refused this Mac's device token; run the installer again to get a new one`);
    // A JSON reply, or (if the server ever streams) the data lines of an event stream.
    const data = body.trimStart().startsWith("{") || body.trimStart().startsWith("[")
      ? body.trim()
      : body.split("\n").filter((l) => l.startsWith("data:")).map((l) => l.slice(5).trim()).join("");
    return wantsReply ? data : null;
  } catch (error) {
    return fail(`WhatsApp Relay is unreachable over ssh and HTTPS (${error.message})`);
  }
}

async function main() {
  let argv = process.argv.slice(2);
  let fallbackFile = null;
  if (argv[0] === "--fallback") {
    fallbackFile = argv[1];
    argv = argv.slice(2);
  }
  const [command, ...args] = argv;
  if (!command) {
    process.stderr.write("usage: mcp-ssh-proxy.mjs [--fallback <file>] <ssh> [args...]\n");
    process.exit(2);
  }

  const out = (line) => process.stdout.write(`${line}\n`);
  // Requests sent over ssh and not yet answered: if ssh drops, they are sent again over HTTPS.
  const pending = new Map();
  let fallback = null; // set once ssh has failed and HTTPS takes over
  let stdinClosed = false;
  let sshAnswered = false; // whether ssh ever replied, i.e. whether a pending request may have run

  async function sendHttps(line) {
    const reply = await postOverHttps(line, fallback);
    if (reply) out(reply);
  }

  const child = spawn(command, args, { stdio: ["pipe", "pipe", "inherit"] });
  child.stdin.on("error", () => {}); // ssh gone; its exit handler decides what happens
  readline.createInterface({ input: child.stdout, crlfDelay: Infinity }).on("line", (line) => {
    try {
      const id = JSON.parse(line)?.id;
      if (id !== undefined) pending.delete(JSON.stringify(id));
    } catch { /* passed on as is */ }
    sshAnswered = true;
    out(line);
  });

  let chain = Promise.resolve();
  let gone = false;
  const onChildGone = async (code, signal) => {
    if (gone) return;
    gone = true;
    // The client is done and ssh closed with it: a normal end, nothing to carry on with.
    if (stdinClosed && pending.size === 0) process.exit(code ?? (signal ? 1 : 0));
    const https = await loadFallback(fallbackFile);
    if (!https) process.exit(code ?? (signal ? 1 : 0));
    process.stderr.write(`mcp-ssh-proxy: ssh ended (${signal ?? code}); continuing over HTTPS at ${new URL(https.url).host}\n`);
    chain = chain.then(async () => {
      fallback = https;
      const unanswered = [...pending.values()];
      pending.clear();
      for (const line of unanswered) {
        // A tool call that was in flight when an open ssh session dropped may already have
        // sent its message; sending it again could send it twice, so say so instead.
        const message = JSON.parse(line);
        if (sshAnswered && message.method === "tools/call") {
          out(JSON.stringify({ jsonrpc: "2.0", id: message.id, error: { code: -32000, message: "The connection to WhatsApp Relay dropped during this call, so it may or may not have gone through. Check (e.g. read the chat) before trying again." } }));
        } else {
          await sendHttps(line);
        }
      }
      if (stdinClosed) process.exit(0);
    });
  };
  child.on("close", (code, signal) => { onChildGone(code, signal); }); // after its output is read
  child.on("error", (error) => {
    process.stderr.write(`mcp-ssh-proxy: ${error.message}\n`);
    onChildGone(1, null);
  });

  // In order: each line waits for the one before it, so replies keep their order.
  const input = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  input.on("line", (line) => {
    chain = chain.then(async () => {
      const ready = await inlineLocalAttachment(line).catch(() => line);
      if (fallback) return sendHttps(ready);
      try {
        const message = JSON.parse(ready);
        if (message?.id !== undefined && typeof message.method === "string") pending.set(JSON.stringify(message.id), ready);
      } catch { /* not JSON: ssh gets it as is */ }
      child.stdin.write(`${ready}\n`);
    });
  });
  input.on("close", () => chain.then(() => {
    stdinClosed = true;
    if (fallback) process.exit(0);
    child.stdin.end();
  }));
  for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => { child.kill(signal); process.exit(0); });
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  await main();
}
