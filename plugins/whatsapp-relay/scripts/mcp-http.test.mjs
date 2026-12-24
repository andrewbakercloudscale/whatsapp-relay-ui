import test from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";

import { createApp } from "./mcp-http.mjs";
import { RemoteAuthProvider, activePairing, checkPairingCode, listRemoteClients, newPairingCode, revokeRemoteClient } from "./remote-auth.mjs";

function fakeServer() {
  const server = new McpServer({ name: "t", version: "1" });
  server.tool("ping", "says pong", async () => ({ content: [{ type: "text", text: "pong" }] }));
  return server;
}

async function withApp(run) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "remote-"));
  const provider = new RemoteAuthProvider({ dir });
  let listener;
  try {
    // Port first, so the issuer URL matches where it listens.
    const probe = (await import("node:http")).createServer();
    await new Promise((r) => probe.listen(0, "127.0.0.1", r));
    const port = probe.address().port;
    await new Promise((r) => probe.close(r));
    const base = `http://localhost:${port}`;
    const app = createApp({ publicUrl: base, provider, createServer: fakeServer });
    listener = await new Promise((r) => { const s = app.listen(port, "127.0.0.1", () => r(s)); });
    await run({ base, dir });
  } finally {
    listener?.close();
    await fs.rm(dir, { recursive: true, force: true });
  }
}

const mcpHeaders = (token) => ({
  "content-type": "application/json",
  accept: "application/json, text/event-stream",
  ...(token ? { authorization: `Bearer ${token}` } : {})
});

test("remote MCP: no token gets a 401 that points at the OAuth metadata", async () => {
  await withApp(async ({ base }) => {
    const res = await fetch(`${base}/mcp`, { method: "POST", headers: mcpHeaders(), body: "{}" });
    assert.equal(res.status, 401);
    assert.match(res.headers.get("www-authenticate") ?? "", /resource_metadata=".*oauth-protected-resource\/mcp"/);
    const meta = await (await fetch(`${base}/.well-known/oauth-authorization-server`)).json();
    assert.ok(meta.registration_endpoint && meta.code_challenge_methods_supported.includes("S256"));
  });
});

test("remote MCP: register, approve with the pairing code, get a token, call a tool", async () => {
  await withApp(async ({ base, dir }) => {
    const redirect = "https://chatgpt.com/connector_platform_oauth_redirect";
    const client = await (await fetch(`${base}/register`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ client_name: "ChatGPT", redirect_uris: [redirect], token_endpoint_auth_method: "none" })
    })).json();
    assert.ok(client.client_id);

    const verifier = crypto.randomBytes(32).toString("base64url");
    const challenge = crypto.createHash("sha256").update(verifier).digest("base64url");
    const authUrl = new URL(`${base}/authorize`);
    for (const [k, v] of Object.entries({ response_type: "code", client_id: client.client_id, redirect_uri: redirect, code_challenge: challenge, code_challenge_method: "S256", state: "s1" })) {
      authUrl.searchParams.set(k, v);
    }
    const page = await (await fetch(authUrl)).text();
    assert.match(page, /chatgpt\.com/);
    assert.match(page, /pairing code/i);

    const form = (code) => new URLSearchParams({ client_id: client.client_id, redirect_uri: redirect, code_challenge: challenge, state: "s1", scope: "", resource: "", pairing_code: code });
    const { code: pairing } = await newPairingCode(dir);

    const wrong = await fetch(`${base}/approve`, { method: "POST", body: form("00000000" === pairing ? "11111111" : "00000000"), redirect: "manual" });
    assert.equal(wrong.status, 400);
    assert.match(await wrong.text(), /wrong/);

    const ok = await fetch(`${base}/approve`, { method: "POST", body: form(pairing), redirect: "manual" });
    assert.equal(ok.status, 302);
    const back = new URL(ok.headers.get("location"));
    assert.equal(back.origin + back.pathname, redirect);
    assert.equal(back.searchParams.get("state"), "s1");

    const tokens = await (await fetch(`${base}/token`, {
      method: "POST",
      body: new URLSearchParams({ grant_type: "authorization_code", code: back.searchParams.get("code"), code_verifier: verifier, client_id: client.client_id, redirect_uri: redirect })
    })).json();
    assert.ok(tokens.access_token, JSON.stringify(tokens));

    const call = async (token, body) => fetch(`${base}/mcp`, { method: "POST", headers: mcpHeaders(token), body: JSON.stringify(body) });
    const init = await call(tokens.access_token, { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "t", version: "1" } } });
    assert.equal(init.status, 200);
    const result = await (await call(tokens.access_token, { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "ping", arguments: {} } })).json();
    assert.equal(result.result.content[0].text, "pong");

    // The code is single use, and refresh rotates the tokens.
    const reused = await fetch(`${base}/approve`, { method: "POST", body: form(pairing), redirect: "manual" });
    assert.equal(reused.status, 400);
    const refreshed = await (await fetch(`${base}/token`, {
      method: "POST",
      body: new URLSearchParams({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: client.client_id })
    })).json();
    assert.ok(refreshed.access_token && refreshed.access_token !== tokens.access_token);
    assert.equal((await call(tokens.access_token, { jsonrpc: "2.0", id: 3, method: "tools/list" })).status, 401);

    const clients = await listRemoteClients(dir);
    assert.deepEqual(clients.map((c) => c.name), ["ChatGPT"]);
  });
});

test("pairing code: five wrong tries use it up", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "pair-"));
  try {
    const { code } = await newPairingCode(dir);
    const wrong = code === "00000000" ? "11111111" : "00000000";
    for (let i = 0; i < 5; i += 1) assert.equal((await checkPairingCode(wrong, dir)).ok, false);
    assert.equal((await checkPairingCode(code, dir)).ok, false);
    const fresh = await newPairingCode(dir, Date.now() - 11 * 60_000);
    assert.equal((await checkPairingCode(fresh.code, dir)).ok, false, "expired after 10 minutes");
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test("active pairing: reports the live code's expiry, a newer code replaces it, a right guess uses it up", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "pair-"));
  try {
    assert.equal(await activePairing(dir), null);
    const first = await newPairingCode(dir);
    assert.deepEqual(await activePairing(dir), { expiresAt: first.expiresAt, attemptsLeft: 5 });
    const second = await newPairingCode(dir, Date.now() + 1000);
    assert.notEqual((await activePairing(dir)).expiresAt, first.expiresAt);
    assert.equal((await checkPairingCode(first.code, dir)).ok, false);
    assert.equal((await activePairing(dir)).attemptsLeft, 4);
    assert.equal((await checkPairingCode(second.code, dir)).ok, true);
    assert.equal(await activePairing(dir), null);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test("sign out one client: its tokens and registration go, the others stay", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "revoke-"));
  try {
    const later = Date.now() + 3600_000 * 24 * 365;
    await fs.writeFile(path.join(dir, "clients.json"), JSON.stringify({
      a: { client_id: "a", client_name: "ChatGPT" }, b: { client_id: "b", client_name: "Test" }
    }));
    await fs.writeFile(path.join(dir, "tokens.json"), JSON.stringify({
      t1: { clientId: "a", issuedAt: 1, refreshExpiresAt: later }, t2: { clientId: "b", issuedAt: 2, refreshExpiresAt: later }
    }));
    assert.equal(await revokeRemoteClient("b", dir), true);
    assert.deepEqual((await listRemoteClients(dir)).map((c) => c.id), ["a"]);
    assert.equal(await revokeRemoteClient("nope", dir), false);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test("remote MCP: a device token works without OAuth, and signing it out stops it", async () => {
  const { issueDeviceToken } = await import("./remote-auth.mjs");
  const { postOverHttps } = await import("./mcp-ssh-proxy.mjs");
  await withApp(async ({ base, dir }) => {
    const { name, token } = await issueDeviceToken("my mac", dir);
    assert.equal(name, "my-mac");
    const fallback = { url: `${base}/mcp`, token };
    const call = JSON.stringify({ jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "ping", arguments: {} } });
    const reply = JSON.parse(await postOverHttps(call, fallback));
    assert.equal(reply.id, 7);
    assert.equal(reply.result.content[0].text, "pong");
    assert.equal(await postOverHttps(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }), fallback), null);
    assert.ok((await listRemoteClients(dir)).some((c) => c.id === "device:my-mac"));

    // A new token for the same name replaces the old one.
    const second = await issueDeviceToken("my mac", dir);
    assert.match(JSON.parse(await postOverHttps(call, fallback)).error.message, /refused/);
    assert.equal(JSON.parse(await postOverHttps(call, { ...fallback, token: second.token })).result.content[0].text, "pong");

    assert.equal(await revokeRemoteClient("device:my-mac", dir), true);
    assert.match(JSON.parse(await postOverHttps(call, { ...fallback, token: second.token })).error.message, /refused/);
  });
});

test("ssh proxy: when ssh fails it answers the same requests over HTTPS", async () => {
  const { issueDeviceToken } = await import("./remote-auth.mjs");
  const { spawn } = await import("node:child_process");
  await withApp(async ({ base, dir }) => {
    const { token } = await issueDeviceToken("mac", dir);
    const file = path.join(dir, "remote-mcp.json");
    await fs.writeFile(file, JSON.stringify({ url: `${base}/mcp`, token }));
    const proxy = spawn(process.execPath, [new URL("./mcp-ssh-proxy.mjs", import.meta.url).pathname, "--fallback", file, "/bin/sh", "-c", "sleep 0.2; exit 255"], { stdio: ["pipe", "pipe", "ignore"] });
    let output = "";
    proxy.stdout.on("data", (d) => { output += d; });
    proxy.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "t", version: "1" } } })}\n`);
    proxy.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" })}\n`);
    proxy.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "ping", arguments: {} } })}\n`);
    proxy.stdin.end();
    const code = await new Promise((r) => proxy.on("exit", r));
    const replies = output.trim().split("\n").map((l) => JSON.parse(l));
    assert.equal(code, 0);
    assert.deepEqual(replies.map((r) => r.id), [1, 2]);
    assert.ok(replies[0].result.serverInfo);
    assert.equal(replies[1].result.content[0].text, "pong");
  });
});

test("ssh proxy: ssh that never answers is dropped for HTTPS before the client gives up", async () => {
  const { issueDeviceToken } = await import("./remote-auth.mjs");
  const { spawn } = await import("node:child_process");
  await withApp(async ({ base, dir }) => {
    const { token } = await issueDeviceToken("mac", dir);
    const file = path.join(dir, "remote-mcp.json");
    await fs.writeFile(file, JSON.stringify({ url: `${base}/mcp`, token }));
    const proxy = spawn(process.execPath, [new URL("./mcp-ssh-proxy.mjs", import.meta.url).pathname, "--fallback", file, "/bin/sh", "-c", "sleep 30"], {
      stdio: ["pipe", "pipe", "ignore"],
      env: { ...process.env, WA_RELAY_SSH_SILENT_MS: "300" }
    });
    let output = "";
    proxy.stdout.on("data", (d) => { output += d; });
    const started = Date.now();
    proxy.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "t", version: "1" } } })}\n`);
    proxy.stdin.end();
    const code = await new Promise((r) => proxy.on("exit", r));
    assert.equal(code, 0);
    assert.ok(Date.now() - started < 10_000);
    assert.ok(JSON.parse(output.trim()).result.serverInfo);
    // The menu bar app reads how the connector got through.
    assert.equal(JSON.parse(await fs.readFile(path.join(dir, "connector.json"), "utf8")).state, "https");
  });
});
