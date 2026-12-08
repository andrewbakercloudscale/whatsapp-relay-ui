// How the assistant (Dot, Codex, Claude: anything sending through the relay) replies:
// which number it sends from, which numbers it may never send from, and the signature
// added to what it sends. Kept in assistant.json in the data dir, next to the session,
// and enforced by the relay service, so no client can get around it.

import fs from "node:fs/promises";
import path from "node:path";

import { dataDir } from "./paths.mjs";

export const SAME_NUMBER = "same";
export const MAX_SIGNATURE = 80;
const FILE = "assistant.json";

export function assistantSettingsFile(root = dataDir) {
  return path.join(root, FILE);
}

/** Settings with every field present: replyFrom, and per account allowSend + signature. */
export function normalizeSettings(raw = {}, accountIds = []) {
  const replyFrom =
    typeof raw.replyFrom === "string" && (raw.replyFrom === SAME_NUMBER || accountIds.includes(raw.replyFrom))
      ? raw.replyFrom
      : SAME_NUMBER;
  const accounts = {};
  for (const id of accountIds) {
    const entry = raw.accounts?.[id] ?? {};
    accounts[id] = {
      allowSend: entry.allowSend !== false,
      signature: String(entry.signature ?? "").replace(/\s+/g, " ").trim().slice(0, MAX_SIGNATURE)
    };
  }
  return { replyFrom, accounts };
}

export async function loadAssistantSettings(accountIds, { root = dataDir } = {}) {
  let raw = {};
  try {
    raw = JSON.parse(await fs.readFile(assistantSettingsFile(root), "utf8"));
  } catch {
    raw = {};
  }
  return normalizeSettings(raw, accountIds);
}

/** Merge a change in, check it makes sense, and save. Throws with statusCode 400 when it does not. */
export async function saveAssistantSettings(change, accountIds, { root = dataDir } = {}) {
  const current = await loadAssistantSettings(accountIds, { root });
  const merged = {
    replyFrom: change.replyFrom ?? current.replyFrom,
    accounts: { ...current.accounts }
  };
  for (const [id, entry] of Object.entries(change.accounts ?? {})) {
    if (!accountIds.includes(id)) throw badRequest(`No account "${id}".`);
    merged.accounts[id] = { ...merged.accounts[id], ...entry };
  }
  if (merged.replyFrom !== SAME_NUMBER && !accountIds.includes(merged.replyFrom)) {
    throw badRequest(`No account "${merged.replyFrom}" to reply from.`);
  }
  const settings = normalizeSettings(merged, accountIds);
  if (settings.replyFrom !== SAME_NUMBER && !settings.accounts[settings.replyFrom].allowSend) {
    throw badRequest("The number the assistant always replies from must be allowed to send.");
  }
  if (!Object.values(settings.accounts).some((entry) => entry.allowSend)) {
    throw badRequest("Allow the assistant at least one number, or it cannot send anything.");
  }
  await fs.mkdir(root, { recursive: true });
  const file = assistantSettingsFile(root);
  await fs.writeFile(`${file}.tmp`, `${JSON.stringify(settings, null, 2)}\n`, { mode: 0o600 });
  await fs.rename(`${file}.tmp`, file);
  return settings;
}

function badRequest(message) {
  return Object.assign(new Error(message), { statusCode: 400 });
}

/**
 * Which account sends. requested: the account the caller named (or null); chatAccount:
 * the account the chat was found on (or null). Returns { accountId, reason } where
 * reason explains an override, or throws when the only candidate may not send.
 */
export function chooseSendAccount(settings, { requested = null, chatAccount = null, labels = {} } = {}) {
  const name = (id) => labels[id] ?? id;
  if (settings.replyFrom !== SAME_NUMBER) {
    const fixed = settings.replyFrom;
    const reason =
      (requested && requested !== fixed) || (!requested && chatAccount && chatAccount !== fixed)
        ? `sent from ${name(fixed)}: the assistant always replies from that number (WhatsApp Relay setting)`
        : null;
    return { accountId: fixed, reason };
  }
  const accountId = requested ?? chatAccount ?? "main";
  if (settings.accounts[accountId]?.allowSend === false) {
    const allowed = Object.entries(settings.accounts)
      .filter(([, entry]) => entry.allowSend)
      .map(([id]) => name(id));
    throw new Error(
      `The assistant may not send from ${name(accountId)} (WhatsApp Relay setting). ` +
        `Send from ${allowed.join(" or ")} instead, by passing account.`
    );
  }
  return { accountId, reason: null };
}

/** The text with the account's signature on its own line, once. */
export function applySignature(text, signature) {
  const sig = String(signature ?? "").trim();
  if (!sig) return text;
  const line = `— ${sig}`;
  return text.trimEnd().endsWith(line) ? text : `${text.trimEnd()}\n\n${line}`;
}
