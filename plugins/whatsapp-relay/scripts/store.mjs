import fs from "node:fs/promises";
import { protocolChange } from "./message-edits.mjs";
import { removeStaleTemps, writeFileDurable } from "./safe-file.mjs";

const DEFAULT_MAX_MESSAGES_PER_CHAT = 200;

function emptyStore() {
  return {
    meta: {
      updatedAt: null,
      lastConnection: null,
      messageLimitByChat: {}
    },
    chats: {},
    contacts: {},
    messages: {}
  };
}

export function normalizeTimestamp(value) {
  if (value === undefined || value === null) {
    return null;
  }

  if (typeof value === "number") {
    return value;
  }

  if (typeof value === "bigint") {
    return Number(value);
  }

  if (typeof value === "object") {
    if (typeof value.low === "number") {
      return value.low;
    }

    if (typeof value.toNumber === "function") {
      return value.toNumber();
    }
  }

  const parsed = Number(value);
  return Number.isFinite(parsed) ? parsed : null;
}

export function unwrapMessage(message) {
  if (!message) {
    return null;
  }

  if (message.ephemeralMessage?.message) {
    return unwrapMessage(message.ephemeralMessage.message);
  }

  if (message.viewOnceMessage?.message) {
    return unwrapMessage(message.viewOnceMessage.message);
  }

  if (message.viewOnceMessageV2?.message) {
    return unwrapMessage(message.viewOnceMessageV2.message);
  }

  if (message.documentWithCaptionMessage?.message) {
    return unwrapMessage(message.documentWithCaptionMessage.message);
  }

  return message;
}

export function extractMessageText(message) {
  const payload = unwrapMessage(message);
  if (!payload) {
    return "";
  }

  if (typeof payload.conversation === "string") {
    return payload.conversation;
  }

  if (typeof payload.extendedTextMessage?.text === "string") {
    return payload.extendedTextMessage.text;
  }

  if (typeof payload.imageMessage?.caption === "string") {
    return payload.imageMessage.caption;
  }

  if (typeof payload.videoMessage?.caption === "string") {
    return payload.videoMessage.caption;
  }

  if (typeof payload.documentMessage?.caption === "string") {
    return payload.documentMessage.caption;
  }

  if (typeof payload.buttonsResponseMessage?.selectedDisplayText === "string") {
    return payload.buttonsResponseMessage.selectedDisplayText;
  }

  if (typeof payload.listResponseMessage?.title === "string") {
    return payload.listResponseMessage.title;
  }

  if (typeof payload.templateButtonReplyMessage?.selectedDisplayText === "string") {
    return payload.templateButtonReplyMessage.selectedDisplayText;
  }

  if (typeof payload.pollCreationMessage?.name === "string") {
    return payload.pollCreationMessage.name;
  }

  const type = extractMessageType(message);
  return type && type !== "unknown" ? `[${type}]` : "";
}

export function extractMessageType(message) {
  const payload = unwrapMessage(message);
  if (!payload) {
    return "unknown";
  }

  // Group messages often carry key/metadata fields alongside (and before) the real
  // content, e.g. { senderKeyDistributionMessage, imageMessage }: skip those.
  const keys = Object.keys(payload).filter((key) => payload[key] != null);
  return keys.find((key) => !METADATA_KEYS.has(key)) ?? keys[0] ?? "unknown";
}

const METADATA_KEYS = new Set(["senderKeyDistributionMessage", "messageContextInfo"]);

const MEDIA_KINDS = {
  imageMessage: "image",
  videoMessage: "video",
  audioMessage: "audio",
  documentMessage: "document",
  stickerMessage: "sticker",
  ptvMessage: "video"
};

/** Bytes as base64, whatever shape they arrive in (Uint8Array, Buffer JSON, base64). */
function toBase64(value) {
  if (!value) return null;
  if (typeof value === "string") return value;
  if (value instanceof Uint8Array) return Buffer.from(value).toString("base64");
  if (Array.isArray(value?.data)) return Buffer.from(value.data).toString("base64");
  if (typeof value === "object") {
    const bytes = Object.values(value);
    if (bytes.length && bytes.every((byte) => Number.isInteger(byte))) return Buffer.from(bytes).toString("base64");
  }
  return null;
}

/**
 * What a media message is, and what it takes to download it later: WhatsApp media sits
 * encrypted on its servers, and the key travels in the message. Null for text.
 */
export function extractMediaInfo(message) {
  const payload = unwrapMessage(message);
  if (!payload) return null;
  const field = Object.keys(MEDIA_KINDS).find((key) => payload[key]);
  if (!field) return null;
  const media = payload[field];
  const length = Number(media.fileLength?.low ?? media.fileLength ?? 0);
  return {
    kind: MEDIA_KINDS[field],
    mimetype: media.mimetype ?? null,
    fileName: media.fileName ?? null,
    fileLength: Number.isFinite(length) && length > 0 ? length : null,
    seconds: media.seconds ?? null,
    ptt: Boolean(media.ptt),
    url: media.url ?? null,
    directPath: media.directPath ?? null,
    mediaKey: toBase64(media.mediaKey)
  };
}

export function extractAudioMessage(message) {
  const payload = unwrapMessage(message);
  if (!payload?.audioMessage) {
    return null;
  }

  return payload.audioMessage;
}

export function preferredChatName(chat, contact) {
  return (
    chat.name ||
    chat.subject ||
    chat.pushName ||
    contact?.name ||
    contact?.notify ||
    contact?.verifiedName ||
    chat.id
  );
}

export class WhatsAppStore {
  constructor(filePath) {
    this.filePath = filePath;
    this.data = emptyStore();
    this.pendingSave = null;
    this.saving = Promise.resolve();
    this.lastBackupAt = 0;
  }

  get backupFile() {
    return `${this.filePath}.bak`;
  }

  get archiveFile() {
    return this.filePath.replace(/\.json$/, "") + "-archive.jsonl";
  }

  /**
   * Load the store. A file that won't parse (cut short by a power cut) is never treated as
   * empty: with repair (the process that writes the store) it is kept aside as
   * store.json.corrupt-<time> and the last good copy (store.json.bak) is loaded instead.
   */
  async load({ repair = false } = {}) {
    let raw;
    try {
      raw = await fs.readFile(this.filePath, "utf8");
    } catch (error) {
      if (error?.code !== "ENOENT") throw error;
      return;
    }
    let parsed;
    try {
      parsed = JSON.parse(raw);
    } catch (error) {
      const backup = await fs.readFile(this.backupFile, "utf8").then(JSON.parse).catch(() => null);
      if (!repair || !backup) throw error;
      const aside = `${this.filePath}.corrupt-${new Date().toISOString().replace(/[:.]/g, "-")}`;
      await fs.rename(this.filePath, aside);
      console.error(`WhatsApp store ${this.filePath} was damaged; kept it as ${aside} and loaded the last good copy`);
      parsed = backup;
    }
    this.#apply(parsed);
    if (repair) await removeStaleTemps(this.filePath);
  }

  #apply(parsed) {
    {
      this.data = {
        ...emptyStore(),
        ...parsed,
        meta: {
          ...emptyStore().meta,
          ...(parsed.meta ?? {}),
          messageLimitByChat: parsed.meta?.messageLimitByChat ?? {}
        },
        chats: parsed.chats ?? {},
        contacts: parsed.contacts ?? {},
        messages: parsed.messages ?? {}
      };
    }
  }

  /**
   * Write the store safely: one save at a time (two overlapping writes could leave a mix of
   * both), each to a temp file that is flushed and renamed over store.json, so a power cut
   * leaves the old copy or the new one, never half of one. Every 10 minutes the previous
   * good copy is kept as store.json.bak first.
   */
  save() {
    const run = this.saving.catch(() => {}).then(async () => {
      this.data.meta.updatedAt = new Date().toISOString();
      const json = JSON.stringify(this.data, null, 2);
      if (Date.now() - this.lastBackupAt > 10 * 60 * 1000) {
        // Only a copy that worked counts (there is nothing to copy before the first save).
        if (await fs.copyFile(this.filePath, this.backupFile).then(() => true, () => false)) {
          await fs.chmod(this.backupFile, 0o600).catch(() => {});
          this.lastBackupAt = Date.now();
        }
      }
      await writeFileDurable(this.filePath, json);
    });
    this.saving = run;
    return run;
  }

  /** Messages trimmed off a chat's window go to an append-only archive, never just dropped. */
  #archive(messages) {
    if (!messages.length) return;
    const lines = messages.map((message) => JSON.stringify(message)).join("\n") + "\n";
    this.saving = this.saving.catch(() => {}).then(() => fs.appendFile(this.archiveFile, lines, { mode: 0o600 }).catch((error) => {
      console.error("failed to archive old WhatsApp messages", error);
    }));
  }

  scheduleSave() {
    if (this.pendingSave) {
      clearTimeout(this.pendingSave);
    }

    this.pendingSave = setTimeout(() => {
      this.pendingSave = null;
      this.save().catch((error) => {
        console.error("failed to save WhatsApp store", error);
      });
    }, 300);
  }

  updateMeta(partial) {
    this.data.meta = {
      ...this.data.meta,
      ...partial
    };
    this.scheduleSave();
  }

  getMessageLimit(chatId) {
    return this.data.meta.messageLimitByChat?.[chatId] ?? DEFAULT_MAX_MESSAGES_PER_CHAT;
  }

  ensureMessageCapacity(chatId, minimumLimit) {
    if (!chatId) {
      return;
    }

    const nextLimit = Math.max(this.getMessageLimit(chatId), minimumLimit);
    if (nextLimit === this.getMessageLimit(chatId)) {
      return;
    }

    this.data.meta.messageLimitByChat = {
      ...(this.data.meta.messageLimitByChat ?? {}),
      [chatId]: nextLimit
    };
    this.scheduleSave();
  }

  upsertContact(contact) {
    if (!contact?.id) {
      return;
    }

    this.data.contacts[contact.id] = {
      ...(this.data.contacts[contact.id] ?? {}),
      id: contact.id,
      name: contact.name ?? this.data.contacts[contact.id]?.name ?? null,
      notify: contact.notify ?? this.data.contacts[contact.id]?.notify ?? null,
      verifiedName:
        contact.verifiedName ?? this.data.contacts[contact.id]?.verifiedName ?? null,
      updatedAt: new Date().toISOString()
    };

    this.scheduleSave();
  }

  upsertChat(chat) {
    if (!chat?.id) {
      return;
    }

    const existing = this.data.chats[chat.id] ?? {};
    const contact = this.data.contacts[chat.id];
    const normalized = {
      ...existing,
      id: chat.id,
      name:
        chat.name ??
        chat.subject ??
        existing.name ??
        contact?.name ??
        contact?.notify ??
        null,
      archived: chat.archived ?? existing.archived ?? false,
      unreadCount: chat.unreadCount ?? existing.unreadCount ?? 0,
      timestamp:
        normalizeTimestamp(
          chat.conversationTimestamp ??
            chat.lastMessageRecvTimestamp ??
            chat.lastMsgTimestamp ??
            chat.timestamp
        ) ?? existing.timestamp ?? null,
      isGroup: chat.id.endsWith("@g.us"),
      updatedAt: new Date().toISOString()
    };

    normalized.displayName = preferredChatName(normalized, contact);
    this.data.chats[chat.id] = normalized;
    this.scheduleSave();
  }

  ingestHistory(history = {}) {
    for (const contact of history.contacts ?? []) {
      this.upsertContact(contact);
    }

    for (const chat of history.chats ?? []) {
      this.upsertChat(chat);
    }

    for (const message of history.messages ?? []) {
      this.ingestMessage(message, {
        incrementUnread: false
      });
    }
  }

  ingestMessage(message, { incrementUnread = true } = {}) {
    const remoteJid = message?.key?.remoteJid;
    if (!remoteJid) {
      return;
    }

    // An edit or delete changes the message it points at, rather than being a message itself.
    const change = protocolChange(unwrapMessage(message.message), extractMessageText);
    if (change) {
      this.applyChange(remoteJid, change);
      return;
    }

    const timestamp = normalizeTimestamp(message.messageTimestamp);
    const messageEntry = {
      id: message.key?.id ?? `${remoteJid}:${timestamp ?? Date.now()}`,
      chatId: remoteJid,
      participant: message.key?.participant ?? null,
      fromMe: Boolean(message.key?.fromMe),
      pushName: message.pushName ?? null,
      timestamp,
      text: extractMessageText(message.message),
      messageType: extractMessageType(message.message)
    };
    const media = extractMediaInfo(message.message);
    if (media) messageEntry.media = media;

    const list = this.data.messages[remoteJid] ?? [];
    const existingIndex = list.findIndex((item) => item.id === messageEntry.id);

    if (existingIndex >= 0) {
      list[existingIndex] = {
        ...list[existingIndex],
        ...messageEntry
      };
    } else {
      list.push(messageEntry);
    }

    list.sort((a, b) => (a.timestamp ?? 0) - (b.timestamp ?? 0));
    const limit = this.getMessageLimit(remoteJid);
    if (list.length > limit) this.#archive(list.slice(0, list.length - limit));
    this.data.messages[remoteJid] = list.slice(-limit);

    const currentChat = this.data.chats[remoteJid] ?? {
      id: remoteJid,
      isGroup: remoteJid.endsWith("@g.us")
    };
    const currentLastTimestamp =
      currentChat.lastMessageTimestamp ?? currentChat.timestamp ?? null;
    const shouldUpdateLastMessage =
      currentLastTimestamp === null ||
      (messageEntry.timestamp ?? 0) >= currentLastTimestamp;

    const contact = this.data.contacts[remoteJid];
    this.data.chats[remoteJid] = {
      ...currentChat,
      displayName: preferredChatName(currentChat, contact),
      name:
        currentChat.name ??
        message.pushName ??
        contact?.name ??
        contact?.notify ??
        null,
      ...(shouldUpdateLastMessage
        ? {
            lastMessageText: messageEntry.text,
            lastMessageType: messageEntry.messageType,
            lastMessageTimestamp: messageEntry.timestamp
          }
        : {}),
      unreadCount:
        incrementUnread && !messageEntry.fromMe
          ? (currentChat.unreadCount ?? 0) + 1
          : currentChat.unreadCount ?? 0,
      updatedAt: new Date().toISOString()
    };

    this.scheduleSave();
  }

  listChats({ limit = 20, query, unreadOnly = false } = {}) {
    const normalizedQuery = query?.trim().toLowerCase();
    const chats = Object.values(this.data.chats)
      .map((chat) => ({
        ...chat,
        displayName: preferredChatName(chat, this.data.contacts[chat.id])
      }))
      .filter((chat) => {
        if (unreadOnly && !(chat.unreadCount > 0)) {
          return false;
        }

        if (!normalizedQuery) {
          return true;
        }

        const haystack = [
          chat.id,
          chat.displayName,
          chat.name,
          this.data.contacts[chat.id]?.name,
          this.data.contacts[chat.id]?.notify
        ]
          .filter(Boolean)
          .join(" ")
          .toLowerCase();

        return haystack.includes(normalizedQuery);
      })
      .sort(
        (a, b) =>
          (b.lastMessageTimestamp ?? b.timestamp ?? 0) -
          (a.lastMessageTimestamp ?? a.timestamp ?? 0)
      );

    return chats.slice(0, limit);
  }

  /** Applies an edit ({kind: "edit", id, text}) or a delete ({kind: "delete", id}) to a cached message. */
  applyChange(chatId, change) {
    const list = this.data.messages[chatId] ?? [];
    const target = list.find((item) => item.id === change.id);
    if (!target) return false;
    // The original stays in the local copy (previousTexts, deletedText, deletedMedia): an
    // edit or delete, by anyone, never erases what was said here.
    if (change.kind === "edit") {
      if (target.text && target.text !== change.text) target.previousTexts = [...(target.previousTexts ?? []), target.text];
      target.text = change.text;
      target.edited = true;
    } else {
      if (target.text) target.deletedText = target.text;
      if (target.media) target.deletedMedia = target.media;
      target.deleted = true;
      target.text = "";
      delete target.media;
    }
    const chat = this.data.chats[chatId];
    if (chat && list[list.length - 1] === target) {
      chat.lastMessageText = target.deleted ? "[deleted]" : target.text;
    }
    this.scheduleSave();
    return true;
  }

  getMessages(chatId, limit = 20) {
    const messages = this.data.messages[chatId] ?? [];
    return messages.slice(-limit).sort((a, b) => (a.timestamp ?? 0) - (b.timestamp ?? 0));
  }

  getMessageCount(chatId) {
    return (this.data.messages[chatId] ?? []).length;
  }

  getOldestMessage(chatId) {
    const messages = this.data.messages[chatId] ?? [];
    if (!messages.length) {
      return null;
    }

    return messages[0];
  }

  resolveChat({ chatId, chatName }) {
    if (chatId) {
      const exact = this.data.chats[chatId];
      if (exact) {
        return {
          match: exact,
          candidates: [exact]
        };
      }

      return {
        match: null,
        candidates: []
      };
    }

    const query = chatName?.trim().toLowerCase();
    if (!query) {
      return {
        match: null,
        candidates: []
      };
    }

    const candidates = this.listChats({ limit: 50, query });
    const exact = candidates.find((chat) => {
      const names = [
        chat.id,
        chat.displayName,
        chat.name,
        this.data.contacts[chat.id]?.name,
        this.data.contacts[chat.id]?.notify
      ]
        .filter(Boolean)
        .map((value) => value.toLowerCase());

      return names.includes(query);
    });

    if (exact) {
      return {
        match: exact,
        candidates
      };
    }

    return {
      match: candidates.length === 1 ? candidates[0] : null,
      candidates
    };
  }
}
