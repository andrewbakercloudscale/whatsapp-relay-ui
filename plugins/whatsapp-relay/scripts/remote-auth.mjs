// OAuth for the remote MCP service (mcp-http.mjs), so ChatGPT (Dot) or another cloud
// client can reach WhatsApp on this server without a Mac in between.
//
// One owner, so no user accounts: a client is approved by typing a short pairing code
// that only the owner can see (`whatsapp-relay remote pair` on the server, or the menu bar
// app). Everything is stored as files in <data dir>/remote/, tokens only as hashes.

import crypto from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";

import { dataDir } from "./paths.mjs";
import { writeFileDurable } from "./safe-file.mjs";

export const remoteDir = path.join(dataDir, "remote");

const PAIRING_TTL_MS = 10 * 60_000;
const PAIRING_ATTEMPTS = 5;
const AUTH_CODE_TTL_MS = 5 * 60_000;
const ACCESS_TTL_S = 60 * 60;
const REFRESH_TTL_MS = 365 * 24 * 3600_000; // sliding: every refresh renews it

const sha256 = (value) => crypto.createHash("sha256").update(value).digest("hex");
const randomToken = () => crypto.randomBytes(32).toString("base64url");

async function readJson(file, fallback) {
  try {
    return JSON.parse(await fs.readFile(file, "utf8"));
  } catch {
    return fallback;
  }
}

async function writeJson(file, value) {
  await fs.mkdir(path.dirname(file), { recursive: true, mode: 0o700 });
  await writeFileDurable(file, JSON.stringify(value, null, 2));
}

// Every read-change-write of these files runs one at a time. Otherwise parallel requests
// each read the same copy: five guesses at once would each see five tries left, and two
// updates to tokens.json would lose one of them.
let authLock = Promise.resolve();
function exclusive(task) {
  const run = authLock.catch(() => {}).then(task);
  authLock = run;
  return run;
}

// MARK: Settings

export async function loadRemoteConfig(dir = remoteDir) {
  return readJson(path.join(dir, "config.json"), { publicUrl: null });
}

export async function saveRemoteConfig(config, dir = remoteDir) {
  if (config.publicUrl) {
    const url = new URL(config.publicUrl);
    if (url.protocol !== "https:") throw new Error("the public address must start with https://");
    config = { ...config, publicUrl: url.origin };
  }
  await writeJson(path.join(dir, "config.json"), config);
  return config;
}

// MARK: Pairing code

/** A new 8-digit code, valid for 10 minutes and 5 tries; any older code stops working. */
export async function newPairingCode(dir = remoteDir, now = Date.now()) {
  const code = String(crypto.randomInt(0, 100_000_000)).padStart(8, "0");
  await writeJson(path.join(dir, "pairing.json"), {
    hash: sha256(code),
    expiresAt: now + PAIRING_TTL_MS,
    attemptsLeft: PAIRING_ATTEMPTS
  });
  return { code, expiresAt: new Date(now + PAIRING_TTL_MS).toISOString() };
}

/** The code that would work right now (its expiry and tries, never the code), or null. */
export async function activePairing(dir = remoteDir, now = Date.now()) {
  const pairing = await readJson(path.join(dir, "pairing.json"), null);
  if (!pairing || pairing.expiresAt < now || pairing.attemptsLeft <= 0) return null;
  return { expiresAt: new Date(pairing.expiresAt).toISOString(), attemptsLeft: pairing.attemptsLeft };
}

/** Uses up the code on success; a wrong guess costs one of its tries. */
export function checkPairingCode(input, dir = remoteDir, now = Date.now()) {
  return exclusive(() => checkPairingCodeNow(input, dir, now));
}

async function checkPairingCodeNow(input, dir, now) {
  const file = path.join(dir, "pairing.json");
  const pairing = await readJson(file, null);
  if (!pairing || pairing.expiresAt < now || pairing.attemptsLeft <= 0) {
    return { ok: false, reason: "No pairing code is active. Make a new one and try again." };
  }
  const given = Buffer.from(sha256(String(input ?? "").replace(/\D/g, "")));
  const expected = Buffer.from(pairing.hash);
  if (given.length === expected.length && crypto.timingSafeEqual(given, expected)) {
    await fs.rm(file, { force: true });
    return { ok: true };
  }
  pairing.attemptsLeft -= 1;
  await writeJson(file, pairing);
  return {
    ok: false,
    reason: pairing.attemptsLeft > 0
      ? `That code is wrong (${pairing.attemptsLeft} tries left).`
      : "That code is wrong, and it is now used up. Make a new one."
  };
}

// MARK: OAuth provider (the SDK's OAuthServerProvider interface)

export class RemoteAuthProvider {
  constructor({ dir = remoteDir, now = () => Date.now() } = {}) {
    this.dir = dir;
    this.now = now;
    this.codes = new Map(); // authorization code -> pending grant, in memory only
    this.clientsFile = path.join(dir, "clients.json");
    this.tokensFile = path.join(dir, "tokens.json");
  }

  get clientsStore() {
    return {
      getClient: async (clientId) => (await readJson(this.clientsFile, {}))[clientId],
      registerClient: (client) => exclusive(async () => {
        const clients = await readJson(this.clientsFile, {});
        // Drop registrations that never got approved after a day; ChatGPT registers freely.
        const tokens = await readJson(this.tokensFile, {});
        const approved = new Set(Object.values(tokens).map((t) => t.clientId));
        const cutoff = Math.floor(this.now() / 1000) - 24 * 3600;
        for (const [id, c] of Object.entries(clients)) {
          if (!approved.has(id) && (c.client_id_issued_at ?? 0) < cutoff) delete clients[id];
        }
        const full = {
          ...client,
          client_id: crypto.randomUUID(),
          client_id_issued_at: Math.floor(this.now() / 1000)
        };
        clients[full.client_id] = full;
        await writeJson(this.clientsFile, clients);
        return full;
      })
    };
  }

  /** Shows the approval page; the form posts to /approve (see approve()). */
  async authorize(client, params, res) {
    res.status(200).type("html").send(approvalPage({ client, params }));
  }

  /** The /approve form: right pairing code -> redirect back to the client with a code. */
  async approve(form) {
    const client = await this.clientsStore.getClient(form.client_id);
    if (!client) return { error: "Unknown client. Start the connection again from ChatGPT." };
    if (!(client.redirect_uris ?? []).includes(form.redirect_uri)) {
      return { error: "That return address is not registered for this client." };
    }
    const check = await checkPairingCode(form.pairing_code, this.dir, this.now());
    if (!check.ok) return { error: check.reason, retry: true };

    const code = randomToken();
    this.codes.set(code, {
      clientId: client.client_id,
      codeChallenge: form.code_challenge,
      redirectUri: form.redirect_uri,
      scopes: form.scope ? String(form.scope).split(" ").filter(Boolean) : [],
      resource: form.resource || undefined,
      expiresAt: this.now() + AUTH_CODE_TTL_MS
    });
    const back = new URL(form.redirect_uri);
    back.searchParams.set("code", code);
    if (form.state) back.searchParams.set("state", form.state);
    return { redirect: back.href };
  }

  #grant(code, client) {
    const grant = this.codes.get(code);
    if (!grant || grant.expiresAt < this.now() || grant.clientId !== client.client_id) {
      this.codes.delete(code);
      throw new Error("invalid authorization code");
    }
    return grant;
  }

  async challengeForAuthorizationCode(client, code) {
    return this.#grant(code, client).codeChallenge;
  }

  async exchangeAuthorizationCode(client, code, _verifier, redirectUri) {
    const grant = this.#grant(code, client);
    this.codes.delete(code);
    if (redirectUri && redirectUri !== grant.redirectUri) throw new Error("redirect_uri mismatch");
    return exclusive(() => this.#issue(client.client_id, grant.scopes, grant.resource));
  }

  exchangeRefreshToken(client, refreshToken) {
    // Locked, so one refresh token can't be swapped twice by two requests at once.
    return exclusive(() => this.#refresh(client, refreshToken));
  }

  async #refresh(client, refreshToken) {
    const tokens = await readJson(this.tokensFile, {});
    const entry = Object.entries(tokens).find(([, t]) => t.refreshHash === sha256(refreshToken));
    if (!entry || entry[1].clientId !== client.client_id || entry[1].refreshExpiresAt < this.now()) {
      throw new Error("invalid refresh token");
    }
    delete tokens[entry[0]];
    await writeJson(this.tokensFile, tokens);
    return this.#issue(client.client_id, entry[1].scopes, entry[1].resource);
  }

  async #issue(clientId, scopes, resource) {
    const access = randomToken();
    const refresh = randomToken();
    const tokens = await readJson(this.tokensFile, {});
    const now = this.now();
    for (const [id, t] of Object.entries(tokens)) {
      if (t.refreshExpiresAt < now) delete tokens[id];
    }
    tokens[crypto.randomUUID()] = {
      clientId,
      scopes,
      resource,
      accessHash: sha256(access),
      accessExpiresAt: now + ACCESS_TTL_S * 1000,
      refreshHash: sha256(refresh),
      refreshExpiresAt: now + REFRESH_TTL_MS,
      issuedAt: new Date(now).toISOString()
    };
    await writeJson(this.tokensFile, tokens);
    return {
      access_token: access,
      token_type: "bearer",
      expires_in: ACCESS_TTL_S,
      refresh_token: refresh,
      scope: scopes.join(" ")
    };
  }

  async verifyAccessToken(token) {
    const tokens = await readJson(this.tokensFile, {});
    const hash = sha256(token);
    const device = Object.entries(await readJson(path.join(this.dir, "devices.json"), {})).find(([, d]) => d.hash === hash);
    if (device) {
      // A device token (the Mac's fallback when ssh is blocked): no expiry until signed out.
      return { token, clientId: `device:${device[0]}`, scopes: [], expiresAt: Math.floor(this.now() / 1000) + ACCESS_TTL_S };
    }
    const t = Object.values(tokens).find((x) => x.accessHash === hash);
    if (!t || t.accessExpiresAt < this.now()) {
      // The SDK's bearer middleware turns this into a 401 with WWW-Authenticate.
      const { InvalidTokenError } = await import("@modelcontextprotocol/sdk/server/auth/errors.js");
      throw new InvalidTokenError("invalid or expired token");
    }
    return {
      token,
      clientId: t.clientId,
      scopes: t.scopes ?? [],
      expiresAt: Math.floor(t.accessExpiresAt / 1000),
      resource: t.resource ? new URL(t.resource) : undefined
    };
  }

  revokeToken(client, { token }) {
    return exclusive(() => this.#revoke(client, token));
  }

  async #revoke(client, token) {
    const tokens = await readJson(this.tokensFile, {});
    const hash = sha256(token);
    for (const [id, t] of Object.entries(tokens)) {
      if (t.clientId === client.client_id && (t.accessHash === hash || t.refreshHash === hash)) delete tokens[id];
    }
    await writeJson(this.tokensFile, tokens);
  }
}

// MARK: Device tokens

/**
 * A long-lived token for one of the owner's own computers, so its MCP proxy can reach this
 * server over HTTPS when ssh is blocked (a corporate proxy such as Zscaler, say). Issued over
 * ssh, which proves it is the owner; a new one for the same name replaces the old one.
 */
export function issueDeviceToken(name, dir = remoteDir, now = Date.now()) {
  return exclusive(() => issueDeviceTokenNow(name, dir, now));
}

async function issueDeviceTokenNow(name, dir, now) {
  const clean = String(name ?? "").trim().replace(/[^A-Za-z0-9._-]/g, "-").slice(0, 64);
  if (!clean) throw new Error("a device token needs a name, e.g. my-mac");
  const token = `wrd_${randomToken()}`;
  const file = path.join(dir, "devices.json");
  const devices = await readJson(file, {});
  devices[clean] = { hash: sha256(token), issuedAt: new Date(now).toISOString() };
  await writeJson(file, devices);
  return { name: clean, token };
}

/** Who is signed in: one line per approved client. */
export async function listRemoteClients(dir = remoteDir, now = Date.now()) {
  const clients = await readJson(path.join(dir, "clients.json"), {});
  const tokens = await readJson(path.join(dir, "tokens.json"), {});
  const byClient = new Map();
  for (const t of Object.values(tokens)) {
    if (t.refreshExpiresAt < now) continue;
    const last = byClient.get(t.clientId);
    if (!last || last < t.issuedAt) byClient.set(t.clientId, t.issuedAt);
  }
  const devices = await readJson(path.join(dir, "devices.json"), {});
  return [
    ...[...byClient].map(([id, lastSeen]) => ({
      id,
      name: clients[id]?.client_name ?? "unnamed client",
      redirect: clients[id]?.redirect_uris?.[0] ?? null,
      lastSeen
    })),
    ...Object.entries(devices).map(([name, d]) => ({ id: `device:${name}`, name: `${name} (device token)`, redirect: null, lastSeen: d.issuedAt }))
  ];
}

/** Signs one client out (its tokens and registration); false when there was no such client. */
export function revokeRemoteClient(clientId, dir = remoteDir) {
  return exclusive(() => revokeRemoteClientNow(clientId, dir));
}

async function revokeRemoteClientNow(clientId, dir) {
  if (String(clientId).startsWith("device:")) {
    const file = path.join(dir, "devices.json");
    const devices = await readJson(file, {});
    const name = clientId.slice("device:".length);
    if (!devices[name]) return false;
    delete devices[name];
    await writeJson(file, devices);
    return true;
  }
  const clients = await readJson(path.join(dir, "clients.json"), {});
  const tokens = await readJson(path.join(dir, "tokens.json"), {});
  let found = Boolean(clients[clientId]);
  for (const [id, t] of Object.entries(tokens)) {
    if (t.clientId === clientId) { delete tokens[id]; found = true; }
  }
  delete clients[clientId];
  await writeJson(path.join(dir, "tokens.json"), tokens);
  await writeJson(path.join(dir, "clients.json"), clients);
  return found;
}

/** Signs every client out; they must pair again. */
export async function revokeAllRemote(dir = remoteDir) {
  await fs.rm(path.join(dir, "tokens.json"), { force: true });
  await fs.rm(path.join(dir, "clients.json"), { force: true });
  await fs.rm(path.join(dir, "pairing.json"), { force: true });
  await fs.rm(path.join(dir, "devices.json"), { force: true });
}

// MARK: Approval page

const escapeHtml = (value) =>
  String(value ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);

export function approvalPage({ client, params, error = "" }) {
  const hidden = {
    client_id: client.client_id,
    redirect_uri: params.redirectUri,
    code_challenge: params.codeChallenge,
    state: params.state ?? "",
    scope: (params.scopes ?? []).join(" "),
    resource: params.resource?.href ?? ""
  };
  let host = "";
  try {
    host = new URL(params.redirectUri).host;
  } catch {}
  return `<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Connect WhatsApp Relay</title>
<style>
:root{color-scheme:light dark;--bg:#f4f6f8;--card:#fff;--text:#0f172a;--muted:#475569;--accent:#16a34a;--red:#dc2626}
@media (prefers-color-scheme:dark){:root{--bg:#0b1220;--card:#111a2e;--text:#e2e8f0;--muted:#94a3b8}}
body{margin:0;background:var(--bg);color:var(--text);font:16px/1.5 -apple-system,system-ui,sans-serif;display:grid;place-items:center;min-height:100vh;padding:16px;box-sizing:border-box}
main{background:var(--card);border-radius:14px;padding:24px;max-width:420px;width:100%;box-shadow:0 4px 24px #0002}
h1{font-size:20px;margin:0 0 8px}p{color:var(--muted);margin:0 0 16px}
input{font:600 24px ui-monospace,monospace;letter-spacing:4px;width:100%;box-sizing:border-box;padding:10px;border-radius:8px;border:1px solid #94a3b8;text-align:center;background:transparent;color:var(--text)}
button{margin-top:14px;width:100%;padding:12px;border:0;border-radius:8px;background:var(--accent);color:#fff;font-weight:600;font-size:16px;cursor:pointer}
.err{color:var(--red);font-weight:600}code{font-size:14px}
</style></head><body><main>
<h1>Connect ${escapeHtml(client.client_name || "an app")} to your WhatsApp</h1>
<p><strong>${escapeHtml(host)}</strong> is asking to read and send WhatsApp messages through your relay.</p>
<p>Enter the pairing code shown in the WhatsApp Relay UI app (Remote access → Connect ChatGPT), or run <code>whatsapp-relay remote pair</code> on the server.</p>
${error ? `<p class="err">${escapeHtml(error)}</p>` : ""}
<form method="post" action="approve">
${Object.entries(hidden).map(([k, v]) => `<input type="hidden" name="${k}" value="${escapeHtml(v)}">`).join("\n")}
<input name="pairing_code" inputmode="numeric" autocomplete="one-time-code" maxlength="12" placeholder="12345678" autofocus required>
<button type="submit">Allow</button>
</form>
<p style="margin-top:16px;font-size:13px">Didn't start this? Close the page. Nothing is shared without the code.</p>
</main></body></html>`;
}
