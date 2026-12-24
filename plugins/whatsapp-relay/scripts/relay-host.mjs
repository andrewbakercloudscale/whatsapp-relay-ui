// WhatsApp Relay host: the single long-running owner of the WhatsApp sockets.
//
// Codex starts one MCP server per session. Upstream, each of those opened its
// own WhatsApp socket on the same credentials, and WhatsApp allows one: the
// newer socket replaces the older, which closes with connection_replaced and
// (by design) never reconnects. That is the "it periodically breaks" failure.
//
// This host owns the sockets instead, one per linked WhatsApp account. MCP
// servers see it through relay-host.json, read the cache it keeps, and send
// through each account's outbox. It also serves a small admin API on 127.0.0.1
// for the menu bar app.

import crypto from "node:crypto";
import fs from "node:fs/promises";
import http from "node:http";
import process from "node:process";

import {
  MAIN_ACCOUNT_ID,
  createAccount,
  listAccounts,
  phoneDigits,
  removeAccount,
  renameAccount
} from "./accounts.mjs";
import {
  claimGlobalControllerOwner,
  releaseGlobalControllerOwner,
  takeOverGlobalControllerOwner
} from "./controller-owner.mjs";
import { drainControllerCommands } from "./controller-outbox.mjs";
import { applySignature, loadAssistantSettings, saveAssistantSettings } from "./assistant-settings.mjs";
import { captionWithSignature, readStaged, removeStaged, sendMedia } from "./attachments.mjs";
import { applyTtsChange, loadTtsConfig, publicTtsSettings, saveTtsConfig, synthesizeSpeech } from "./cloud-tts.mjs";
import {
  dataDir,
  ensureRuntimeDirs,
  hostStateFile,
  hostTokenFile
} from "./paths.mjs";
import { WhatsAppRuntime } from "./runtime.mjs";
import { removeStaleTemps, writeFileDurable } from "./safe-file.mjs";
import { systemInfo } from "./system-info.mjs";
import {
  extractMessageText,
  extractMessageType,
  normalizeTimestamp,
  preferredChatName
} from "./store.mjs";

// libsignal prints whole session records (key material) with console.log.
// Keep that out of the log file; the host logs through log() below.
console.log = () => {};
console.info = () => {};
console.debug = () => {};

const HOST = "127.0.0.1";
const PORT = Number(process.env.WHATSAPP_RELAY_HOST_PORT ?? 47321);
const LOG_LEVEL = process.env.WHATSAPP_LOG_LEVEL ?? "warn";
const STATE_WRITE_MS = 5_000;
const OUTBOX_POLL_MS = 1_000;
const WATCHDOG_MS = 5_000;
const QR_WINDOW_MS = 3 * 60_000;
const EVENT_LIMIT = 80;
const MAX_BODY_BYTES = 4096;

const host = {
  startedAt: new Date().toISOString(),
  ownsController: false,
  blockedBy: null,
  events: [],
  shuttingDown: false,
  /** id -> Account, in display order (main first). */
  accounts: new Map()
};

const PREVIEW_WORDS = 20;

// Not something anyone "sent": skip these when picking the last message.
const SILENT_TYPES = new Set([
  "reactionMessage",
  "protocolMessage",
  "senderKeyDistributionMessage",
  "messageContextInfo",
  "pollUpdateMessage",
  "editedMessage",
  "keepInChatMessage",
  "unknown"
]);

const TYPE_LABELS = {
  imageMessage: "Photo",
  videoMessage: "Video",
  audioMessage: "Voice note",
  pttMessage: "Voice note",
  documentMessage: "Document",
  documentWithCaptionMessage: "Document",
  stickerMessage: "Sticker",
  contactMessage: "Contact",
  contactsArrayMessage: "Contacts",
  locationMessage: "Location",
  liveLocationMessage: "Live location",
  pollCreationMessage: "Poll",
  pollCreationMessageV3: "Poll"
};

// The store keeps "[imageMessage]" as the text of media without a caption.
const PLACEHOLDER = /^\[(\w+)\]$/;

function preview(text, type) {
  const placeholder = PLACEHOLDER.exec(text ?? "");
  if (placeholder) type = placeholder[1];
  if (!text || placeholder) {
    return `[${TYPE_LABELS[type] ?? type ?? "message"}]`;
  }
  const words = text.trim().split(/\s+/);
  return words.slice(0, PREVIEW_WORDS).join(" ") + (words.length > PREVIEW_WORDS ? " …" : "");
}

function isIncoming(chatId, fromMe) {
  return !fromMe && chatId && chatId !== "status@broadcast" && !chatId.endsWith("@newsletter");
}

function log(message) {
  process.stdout.write(`[${new Date().toISOString()}] ${message}\n`);
}

function recordEvent(kind, detail = null, account = null) {
  host.events.push({ at: new Date().toISOString(), kind, detail, account: account?.id ?? null });
  if (host.events.length > EVENT_LIMIT) {
    host.events.splice(0, host.events.length - EVENT_LIMIT);
  }
  log(`${account ? `[${account.id}] ` : ""}${kind}${detail ? `: ${detail}` : ""}`);
}

function httpError(statusCode, message) {
  return Object.assign(new Error(message), { statusCode });
}

/** One linked (or being linked) WhatsApp account and its socket. */
class Account {
  constructor(info) {
    this.id = info.id;
    this.label = info.label;
    this.main = info.main;
    this.createdAt = info.createdAt ?? null;
    this.paths = info.paths;
    this.runtime = new WhatsAppRuntime({ logLevel: LOG_LEVEL, paths: info.paths });
    this.linking = false;
    this.qrDeadline = null;
    this.lastStatus = null;
    this.lastMessage = null;
    this.lastActivityAt = null;
    this.processingOutbox = false;
  }

  async init() {
    await this.runtime.initialize();
    await fs.mkdir(this.paths.outboxDir, { recursive: true });
    await fs.mkdir(this.paths.outboxFailedDir, { recursive: true });
    this.runtime.on("connection.update", () => noteStatusChange());
    this.runtime.on("messages.upsert", (payload) => this.onMessagesUpsert(payload));
    this.seedLastMessage();
  }

  get user() {
    return this.runtime.summary().user?.id ?? null;
  }

  chatName(chatId) {
    const chats = this.runtime.store.data.chats ?? {};
    const contacts = this.runtime.store.data.contacts ?? {};
    return chats[chatId] ? preferredChatName(chats[chatId], contacts[chatId]) : chatId;
  }

  rememberLastMessage(entry) {
    if (!this.lastMessage || (entry.timestamp ?? 0) >= (this.lastMessage.timestamp ?? 0)) {
      this.lastMessage = entry;
    }
  }

  /** Newest incoming message already in the cache, so the UI has one before live traffic. */
  seedLastMessage() {
    for (const [chatId, list] of Object.entries(this.runtime.store.data.messages ?? {})) {
      for (const message of list ?? []) {
        if (
          !isIncoming(chatId, message.fromMe) ||
          SILENT_TYPES.has(message.messageType) ||
          SILENT_TYPES.has(PLACEHOLDER.exec(message.text ?? "")?.[1])
        ) {
          continue;
        }
        this.rememberLastMessage({
          timestamp: message.timestamp ?? 0,
          chatId,
          chatName: this.chatName(chatId),
          isGroup: chatId.endsWith("@g.us"),
          from: message.pushName || message.participant || this.chatName(chatId),
          preview: preview(message.text, message.messageType),
          live: false
        });
      }
    }
  }

  onMessagesUpsert({ messages = [] } = {}) {
    this.lastActivityAt = new Date().toISOString();
    for (const message of messages) {
      const chatId = message?.key?.remoteJid;
      if (!isIncoming(chatId, message?.key?.fromMe)) continue;
      const type = extractMessageType(message.message);
      if (SILENT_TYPES.has(type)) continue;
      this.rememberLastMessage({
        timestamp: normalizeTimestamp(message.messageTimestamp) ?? Math.floor(Date.now() / 1000),
        chatId,
        chatName: this.chatName(chatId),
        isGroup: chatId.endsWith("@g.us"),
        from: message.pushName || message.key?.participant || this.chatName(chatId),
        preview: preview(extractMessageText(message.message), type),
        live: true
      });
    }
  }

  /**
   * One status word for the UI, ordered by what the user has to do about it.
   * healthy: connected. working: connecting/awaiting QR. broken: needs action.
   */
  status() {
    const summary = this.runtime.summary();

    if (host.blockedBy) {
      return { status: "blocked", health: "broken" };
    }

    if (!summary.hasCreds && summary.status !== "awaiting_qr_scan" && summary.status !== "connecting") {
      return { status: "not_linked", health: "broken" };
    }

    switch (summary.status) {
      case "connected":
        return { status: "connected", health: "healthy" };
      case "connecting":
      case "idle":
        return { status: "connecting", health: "working" };
      case "awaiting_qr_scan":
        return { status: "awaiting_qr_scan", health: "working" };
      case "stopped":
        return { status: "stopped", health: "broken" };
      case "logged_out":
      case "not_linked":
        return { status: "not_linked", health: "broken" };
      default:
        return { status: summary.status, health: "broken" };
    }
  }

  snapshot() {
    const summary = this.runtime.summary();
    const { status, health } = this.status();
    return {
      id: this.id,
      label: this.label,
      main: this.main,
      status,
      health,
      rawStatus: summary.status,
      user: summary.user?.id ?? null,
      userName: summary.user?.name ?? null,
      hasCreds: summary.hasCreds,
      connectedAt: summary.connectedAt ?? null,
      lastDisconnect: summary.lastDisconnect ?? null,
      qr: summary.currentQr ?? null,
      lastQrAt: summary.lastQrAt ?? null,
      qrExpiresAt: this.qrDeadline ? new Date(this.qrDeadline).toISOString() : null,
      recentChatCount: summary.recentChatCount,
      lastMessage: this.lastMessage
        ? { ...this.lastMessage, at: new Date(this.lastMessage.timestamp * 1000).toISOString() }
        : null,
      lastActivityAt: this.lastActivityAt,
      dataDir: this.paths.dir,
      storeFile: this.paths.storeFile,
      outboxDir: this.paths.outboxDir
    };
  }

  async connect({ link = false } = {}) {
    if (!(await claimOwnership())) {
      throw httpError(409, `Blocked: the session is held by ${host.blockedBy}.`);
    }

    const { status } = this.runtime.summary();
    if (status === "connected" || status === "connecting") {
      return;
    }

    if (!this.runtime.hasSavedCreds()) {
      if (!link) {
        return;
      }
      this.linking = true;
      this.qrDeadline = Date.now() + QR_WINDOW_MS;
      recordEvent("link_started", "waiting for QR scan", this);
    }

    await this.runtime.start({ printQrToTerminal: false, force: true });
  }

  async reconnect() {
    recordEvent("reconnect_requested", null, this);
    await this.runtime.stop();
    await this.connect({ link: false });
  }

  async disconnect() {
    recordEvent("disconnect_requested", "unlinking this device", this);
    const archived = await this.runtime.logout();
    this.linking = false;
    this.qrDeadline = null;
    recordEvent("unlinked", archived ? `old auth kept at ${archived}` : null, this);
  }

  async watchdog() {
    const summary = this.runtime.summary();

    // Linking window: stop spinning fresh QR codes nobody is scanning.
    if (this.linking && summary.status === "connected") {
      this.linking = false;
      this.qrDeadline = null;
      recordEvent("linked", summary.user?.id ?? null, this);
      await this.checkDuplicate();
    } else if (this.linking && this.qrDeadline && Date.now() > this.qrDeadline && !this.runtime.hasSavedCreds()) {
      this.linking = false;
      this.qrDeadline = null;
      await this.runtime.stop();
      recordEvent("link_expired", "QR not scanned in time", this);
    }

    // The phone removed this linked device: keep the dead auth aside, report it.
    if (summary.status === "logged_out" && this.runtime.hasSavedCreds()) {
      const archived = await this.runtime.archiveAuth("logged-out");
      await this.runtime.stop();
      recordEvent("logged_out_by_phone", archived ? `old auth kept at ${archived}` : null, this);
    }

    // connection_replaced: someone else opened a socket with our credentials.
    // Upstream gives up here; the host is the only intended owner, so take it back
    // after a pause, but say so in the event log because it means a rogue client.
    if (
      summary.status === "disconnected" &&
      summary.lastDisconnect?.label === "connection_replaced" &&
      Date.now() - Date.parse(summary.lastDisconnect.at) > 60_000
    ) {
      recordEvent("reclaiming", "session was replaced by another client; reconnecting", this);
      await this.runtime
        .start({ printQrToTerminal: false, force: true })
        .catch((error) => log(error.message));
    }
  }

  /** Scanning the QR with a phone that is already linked here would only duplicate it. */
  async checkDuplicate() {
    const mine = phoneDigits(this.user);
    if (!mine) return;
    const other = [...host.accounts.values()].find(
      (account) => account !== this && phoneDigits(account.user) === mine
    );
    if (!other) return;
    recordEvent(
      "duplicate_account",
      `+${mine} is already linked as ${other.label}; unlinking this copy`,
      this
    );
    await this.runtime.logout().catch(() => {});
  }

  async processOutbox() {
    if (this.processingOutbox || this.runtime.summary().status !== "connected") {
      return;
    }

    this.processingOutbox = true;
    try {
      await drainControllerCommands(
        async (command) => {
          if (command.type === "edit_message" || command.type === "delete_message") {
            await this.changeMessage(command);
            return;
          }
          if (command.type !== "send_message") {
            throw Object.assign(new Error(`Unknown command type: ${command.type}`), {
              code: "ERR_CONTROLLER_COMMAND_INVALID"
            });
          }
          const { chatId, text, media, quoted } = command.payload ?? {};
          // A reply quotes the message it answers ({key, message}).
          const options = quoted?.key?.id ? { quoted } : undefined;
          const hasText = typeof text === "string" && text.trim();
          if (!chatId || (!hasText && !media?.file)) {
            throw Object.assign(new Error("send_message needs chatId and text or an attachment."), {
              code: "ERR_CONTROLLER_COMMAND_INVALID"
            });
          }
          // The assistant settings are enforced here, whoever queued the message.
          const settings = await loadAssistantSettings([...host.accounts.keys()]);
          const mine = settings.accounts[this.id];
          if (mine && !mine.allowSend) {
            recordEvent("send_refused", `${this.label} is not allowed to send for the assistant`, this);
            await removeStaged(media, this.paths.outboxDir);
            throw Object.assign(new Error(`The assistant may not send from ${this.label}.`), {
              code: "ERR_CONTROLLER_COMMAND_INVALID"
            });
          }
          const socket = await this.runtime.ensureConnected(10_000);
          const target = await resolveTargetFor(this, socket, chatId);
          if (media?.file) {
            const buffer = await readStaged(media, this.paths.outboxDir);
            const caption = captionWithSignature(text, mine?.signature, applySignature);
            await sendMedia(socket, target, media, buffer, caption, options);
            await removeStaged(media, this.paths.outboxDir);
            recordEvent("sent", `${target} (${media.kind}: ${media.fileName})`, this);
            return;
          }
          await socket.sendMessage(target, { text: applySignature(text, mine?.signature) }, options);
          recordEvent("sent", quoted ? `${target} (reply)` : target, this);
        },
        { outboxDir: this.paths.outboxDir, failedDir: this.paths.outboxFailedDir }
      );
    } finally {
      this.processingOutbox = false;
    }
  }

  /** Edits or deletes (for everyone) a message, as queued by whatsapp_edit_message / whatsapp_delete_message. */
  async changeMessage(command) {
    const { key, text } = command.payload ?? {};
    const edit = command.type === "edit_message";
    if (!key?.remoteJid || !key?.id || (edit && !(typeof text === "string" && text.trim()))) {
      throw Object.assign(new Error(`${command.type} needs the message key${edit ? " and the new text" : ""}.`), {
        code: "ERR_CONTROLLER_COMMAND_INVALID"
      });
    }
    // Same rule as sending: an account the assistant may not send from is not changed either.
    const settings = await loadAssistantSettings([...host.accounts.keys()]);
    const mine = settings.accounts[this.id];
    if (mine && !mine.allowSend) {
      recordEvent("send_refused", `${this.label} is not allowed to ${edit ? "edit" : "delete"} for the assistant`, this);
      throw Object.assign(new Error(`The assistant may not change messages on ${this.label}.`), {
        code: "ERR_CONTROLLER_COMMAND_INVALID"
      });
    }
    const socket = await this.runtime.ensureConnected(10_000);
    if (edit) {
      await socket.sendMessage(key.remoteJid, { text: applySignature(text, mine?.signature), edit: key });
      recordEvent("edited", `${key.remoteJid} (message ${key.id})`, this);
    } else {
      await socket.sendMessage(key.remoteJid, { delete: key });
      recordEvent("deleted", `${key.remoteJid} (message ${key.id})`, this);
    }
  }

  async stop() {
    await this.runtime.stop().catch(() => {});
  }
}

/**
 * A chat id seen on another number may be a WhatsApp LID (hidden number), which only
 * means something to the account that saw it. Map it to the phone number id through
 * whichever linked account knows it, so a reply from another number reaches them.
 */
async function resolveTargetFor(account, socket, chatId) {
  if (!String(chatId).endsWith("@lid")) return chatId;
  const lookup = async (sock) => {
    try {
      return (await sock?.signalRepository?.lidMapping?.getPNForLID(chatId)) ?? null;
    } catch {
      return null;
    }
  };
  if (await lookup(socket)) return chatId;  // this number knows them already
  for (const other of host.accounts.values()) {
    if (other === account || other.runtime.summary().status !== "connected") continue;
    const pn = await lookup(other.runtime.socket);
    if (pn) return `${String(pn).split("@")[0].split(":")[0]}@s.whatsapp.net`;
  }
  return chatId;
}

function mainAccount() {
  return host.accounts.get(MAIN_ACCOUNT_ID);
}

function getAccount(id) {
  const account = host.accounts.get(id);
  if (!account) {
    throw httpError(404, `No account "${id}".`);
  }
  return account;
}

async function addAccount(info) {
  const account = new Account(info);
  await account.init();
  host.accounts.set(account.id, account);
  return account;
}

const HEALTH_RANK = { healthy: 0, working: 1, broken: 2 };

/** The worst health of any account: one broken account turns the menu bar icon red. */
function overallHealth(accounts) {
  return accounts.reduce(
    (worst, account) => (HEALTH_RANK[account.health] > HEALTH_RANK[worst] ? account.health : worst),
    "healthy"
  );
}

function snapshot() {
  const accounts = [...host.accounts.values()].map((account) => account.snapshot());
  const main = accounts.find((account) => account.main) ?? accounts[0];
  return {
    pid: process.pid,
    port: PORT,
    // The main account's fields stay at the top level for older clients.
    ...main,
    accountId: main.id,
    overallHealth: overallHealth(accounts),
    accounts,
    blockedBy: host.blockedBy,
    hostStartedAt: host.startedAt,
    updatedAt: new Date().toISOString(),
    events: host.events.slice(-30)
  };
}

async function writeStateFile() {
  const state = snapshot();
  // QR codes and message previews are for the admin API only; keep them off disk.
  const scrub = (entry) => {
    delete entry.qr;
    delete entry.lastMessage;
  };
  scrub(state);
  state.accounts.forEach(scrub);
  await writeFileDurable(hostStateFile, JSON.stringify(state, null, 2));
}

function noteStatusChange() {
  for (const account of host.accounts.values()) {
    const { status } = account.status();
    if (status !== account.lastStatus) {
      const disconnect = account.runtime.summary().lastDisconnect?.label;
      recordEvent(
        `status:${status}`,
        status !== "connected" && disconnect ? `last_disconnect=${disconnect}` : null,
        account
      );
      account.lastStatus = status;
    }
  }
  writeStateFile().catch((error) => log(`failed to write host state: ${error.message}`));
}

async function loadOrCreateToken() {
  try {
    const token = (await fs.readFile(hostTokenFile, "utf8")).trim();
    if (token.length >= 32) {
      return token;
    }
  } catch (error) {
    if (error?.code !== "ENOENT") {
      throw error;
    }
  }

  const token = crypto.randomBytes(32).toString("hex");
  await fs.writeFile(hostTokenFile, `${token}\n`, { mode: 0o600 });
  return token;
}

async function claimOwnership() {
  if (host.ownsController) {
    return true;
  }

  const ownership = await claimGlobalControllerOwner();
  if (ownership.acquired) {
    host.ownsController = true;
    host.blockedBy = null;
    // Temp files an interrupted write left behind (older than an hour, so none in use).
    await removeStaleTemps(hostStateFile).catch(() => {});
    return true;
  }

  const owner = ownership.owner;
  const blockedBy = owner
    ? `pid ${owner.pid} from ${owner.repoRoot ?? "another checkout"}`
    : "another WhatsApp relay process";
  if (host.blockedBy !== blockedBy) {
    host.blockedBy = blockedBy;
    recordEvent("blocked", `the WhatsApp session is held by ${blockedBy}`);
  }
  return false;
}

async function watchdog() {
  // Retry ownership if another process held it, then bring the sockets up.
  if (!host.ownsController) {
    if (await claimOwnership()) {
      recordEvent("ownership_acquired");
      for (const account of host.accounts.values()) {
        await account.connect({ link: false }).catch((error) => log(error.message));
      }
    }
    return;
  }

  for (const account of host.accounts.values()) {
    await account.watchdog().catch((error) => log(`[${account.id}] watchdog: ${error.message}`));
  }
}

// MARK: Admin API

function sendJson(res, statusCode, body) {
  const payload = JSON.stringify(body);
  res.writeHead(statusCode, {
    "content-type": "application/json",
    "cache-control": "no-store"
  });
  res.end(payload);
}

async function readJsonBody(req) {
  let body = "";
  for await (const chunk of req) {
    body += chunk;
    if (body.length > MAX_BODY_BYTES) {
      throw httpError(413, "request too large");
    }
  }
  if (!body.trim()) return {};
  try {
    return JSON.parse(body);
  } catch {
    throw httpError(400, "invalid JSON");
  }
}

async function handle(req, url) {
  const method = req.method;
  let parts = url.pathname.split("/").filter(Boolean); // ["v1", ...]

  if (method === "GET" && url.pathname === "/v1/status") {
    return snapshot();
  }

  if (method === "GET" && url.pathname === "/v1/system") {
    return systemInfo({ dataDir });
  }

  // How the assistant replies: which number, which numbers never, and the signature.
  if (url.pathname === "/v1/assistant") {
    const ids = [...host.accounts.keys()];
    if (method === "GET") return loadAssistantSettings(ids);
    if (method === "PUT") {
      const settings = await saveAssistantSettings(await readJsonBody(req), ids);
      recordEvent("assistant_settings", "assistant reply settings changed");
      return settings;
    }
    throw httpError(405, "method not allowed");
  }

  // Voice notes: provider, keys (never sent back), voice, style, speed; and a sample to play.
  if (url.pathname === "/v1/tts") {
    if (method === "GET") return publicTtsSettings(await loadTtsConfig());
    if (method === "PUT") {
      const change = await readJsonBody(req);
      let next;
      try {
        next = applyTtsChange(await loadTtsConfig(), change);
      } catch (error) {
        throw httpError(400, error.message);
      }
      await saveTtsConfig(next);
      const keyChanged = ["together", "openai"].some((name) => change?.[name]?.apiKey !== undefined);
      recordEvent("voice_settings", keyChanged ? "voice note settings changed (API key updated)" : "voice note settings changed");
      return publicTtsSettings(next);
    }
    throw httpError(405, "method not allowed");
  }
  if (method === "POST" && url.pathname === "/v1/tts/preview") {
    const { text, provider, voice, style, speed } = await readJsonBody(req);
    try {
      const note = await synthesizeSpeech(
        { text: String(text ?? "").slice(0, 500), provider, voice, style, speed },
        { preview: true }
      );
      return {
        audio: note.buffer.toString("base64"),
        mimeType: note.mimeType,
        seconds: note.seconds,
        provider: note.provider,
        voice: note.voice,
        styled: note.styled
      };
    } catch (error) {
      throw httpError(400, error.message);
    }
  }

  // Blocked by another relay process: stop it (or clear its leftover claim) and connect.
  if (method === "POST" && url.pathname === "/v1/takeover") {
    if (!host.ownsController) {
      const outcome = await takeOverGlobalControllerOwner();
      recordEvent("takeover", outcome === "stale" ? "cleared a leftover lock" : `${outcome} the other relay process`);
      await watchdog();
    }
    noteStatusChange();
    return snapshot();
  }

  // Legacy single-account routes (/v1/connect etc.) act on the main account.
  if (method === "POST" && parts.length === 2 && ["connect", "reconnect", "disconnect"].includes(parts[1])) {
    parts = ["v1", "accounts", MAIN_ACCOUNT_ID, parts[1]];
  }

  if (parts[0] !== "v1" || parts[1] !== "accounts") {
    throw httpError(404, "not_found");
  }

  // POST /v1/accounts {label}: add an account and start linking it (QR).
  if (parts.length === 2 && method === "POST") {
    const { label } = await readJsonBody(req);
    const info = await createAccount(label);
    const account = await addAccount(info);
    recordEvent("account_added", account.label, account);
    await account.connect({ link: true });
    return snapshot();
  }

  const account = getAccount(parts[2]);
  const action = parts[3];

  if (parts.length === 3 && method === "DELETE") {
    if (account.main) throw httpError(400, "The main account can be unlinked but not removed.");
    if (account.runtime.hasSavedCreds()) await account.disconnect();
    await account.stop();
    host.accounts.delete(account.id);
    const movedTo = await removeAccount(account);
    recordEvent("account_removed", `${account.label}; files kept at ${movedTo}`);
    return snapshot();
  }

  if (parts.length === 3 && method === "PATCH") {
    const { label } = await readJsonBody(req);
    const renamed = await renameAccount(account, label);
    account.label = renamed.label;
    recordEvent("account_renamed", renamed.label, account);
    return snapshot();
  }

  if (parts.length === 4 && method === "POST" && action === "lookup") {
    // Is this number on WhatsApp, and under which id? Lets callers start a new chat.
    const { phone } = await readJsonBody(req);
    const digits = String(phone ?? "").replace(/\D/g, "");
    if (digits.length < 8 || digits.length > 15) throw httpError(400, "phone must be 8 to 15 digits");
    if (account.runtime.summary().status !== "connected") throw httpError(409, `${account.label} is not connected`);
    const socket = await account.runtime.ensureConnected(10_000);
    const [result] = (await socket.onWhatsApp(digits)) ?? [];
    return { phone: digits, exists: Boolean(result?.exists), jid: result?.exists ? result.jid : null };
  }

  if (parts.length === 4 && method === "POST") {
    if (action === "connect") await account.connect({ link: true });
    else if (action === "reconnect") await account.reconnect();
    else if (action === "disconnect") await account.disconnect();
    else throw httpError(404, "not_found");
    noteStatusChange();
    return snapshot();
  }

  throw httpError(404, "not_found");
}

function startAdminServer(token) {
  const expected = Buffer.from(`Bearer ${token}`);

  const server = http.createServer(async (req, res) => {
    // Browsers can reach 127.0.0.1; refuse anything that looks like a web page.
    if (req.headers.origin) {
      return sendJson(res, 403, { error: "forbidden" });
    }

    const url = new URL(req.url ?? "/", `http://${HOST}`);

    if (req.method === "GET" && url.pathname === "/v1/health") {
      return sendJson(res, 200, { ok: true, pid: process.pid });
    }

    const given = Buffer.from(req.headers.authorization ?? "");
    if (given.length !== expected.length || !crypto.timingSafeEqual(given, expected)) {
      return sendJson(res, 401, { error: "unauthorized" });
    }

    try {
      return sendJson(res, 200, await handle(req, url));
    } catch (error) {
      return sendJson(res, error.statusCode ?? 500, { error: error.message });
    }
  });

  server.on("error", (error) => {
    log(`admin server failed: ${error.message}`);
    process.exit(1);
  });

  server.listen(PORT, HOST, () => log(`admin API listening on http://${HOST}:${PORT}`));
  return server;
}

async function shutdown(code = 0) {
  if (host.shuttingDown) {
    return;
  }
  host.shuttingDown = true;
  recordEvent("host_stopping");

  await Promise.all([...host.accounts.values()].map((account) => account.stop()));
  if (host.ownsController) {
    await releaseGlobalControllerOwner().catch(() => {});
  }
  await fs.rm(hostStateFile, { force: true }).catch(() => {});
  process.exit(code);
}

process.on("SIGTERM", () => void shutdown(0));
process.on("SIGINT", () => void shutdown(0));

await ensureRuntimeDirs();
for (const info of await listAccounts()) {
  await addAccount(info);
}
const token = await loadOrCreateToken();

recordEvent("host_started", `data=${dataDir}, accounts=${host.accounts.size}`);
startAdminServer(token);

if (await claimOwnership()) {
  for (const account of host.accounts.values()) {
    if (account.runtime.hasSavedCreds()) {
      await account
        .connect({ link: false })
        .catch((error) => recordEvent("connect_failed", error.message, account));
    } else if (account.main) {
      recordEvent("not_linked", "open the menu bar app and choose Connect, or run: whatsapp-relay link", account);
    }
  }
}

noteStatusChange();

setInterval(() => {
  writeStateFile().catch(() => {});
}, STATE_WRITE_MS);

setInterval(() => {
  watchdog()
    .then(() => noteStatusChange())
    .catch((error) => log(`watchdog failed: ${error.message}`));
}, WATCHDOG_MS);

setInterval(() => {
  for (const account of host.accounts.values()) {
    account.processOutbox().catch((error) => log(`[${account.id}] outbox failed: ${error.message}`));
  }
}, OUTBOX_POLL_MS);
