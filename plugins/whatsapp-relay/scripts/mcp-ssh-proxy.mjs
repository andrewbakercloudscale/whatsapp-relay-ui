// In server mode the MCP server runs on the server, over ssh, so a file path an assistant
// on this computer passes would name a file the server cannot see. This sits between the
// client and ssh, passes every message through untouched, and turns a local attachment
// path into the file's bytes on the way.
//
//   node mcp-ssh-proxy.mjs /usr/bin/ssh -T ... host "whatsapp-relay mcp"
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

async function main() {
  const [command, ...args] = process.argv.slice(2);
  if (!command) {
    process.stderr.write("usage: mcp-ssh-proxy.mjs <ssh> [args...]\n");
    process.exit(2);
  }
  const child = spawn(command, args, { stdio: ["pipe", "inherit", "inherit"] });
  child.on("exit", (code, signal) => process.exit(code ?? (signal ? 1 : 0)));
  child.on("error", (error) => {
    process.stderr.write(`mcp-ssh-proxy: ${error.message}\n`);
    process.exit(1);
  });

  // In order: each line waits for the one before it, so replies keep their order.
  let chain = Promise.resolve();
  const input = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  input.on("line", (line) => {
    chain = chain.then(async () => {
      const out = await inlineLocalAttachment(line).catch(() => line);
      child.stdin.write(`${out}\n`);
    });
  });
  input.on("close", () => chain.then(() => child.stdin.end()));
  for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => child.kill(signal));
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  await main();
}
