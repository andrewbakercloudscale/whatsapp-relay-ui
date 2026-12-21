// Editing and deleting WhatsApp messages: which message, whether WhatsApp still allows it,
// and the key WhatsApp needs. Pure, so the MCP server, the relay host and the store share it.

/** WhatsApp lets you edit your own message for 15 minutes after sending it. */
export const EDIT_WINDOW_MS = 15 * 60_000;
/** ...and delete it for everyone for about two and a half days. */
export const DELETE_WINDOW_MS = 60 * 3600_000;

/** Protocol message types (proto.Message.ProtocolMessage.Type). */
const REVOKE = 0;
const MESSAGE_EDIT = 14;

const ageMs = (entry, now) => (entry.timestamp ? now - entry.timestamp * 1000 : Infinity);

function minutes(ms) {
  const m = Math.round(ms / 60_000);
  return m < 120 ? `${m} minutes` : `${Math.round(m / 60)} hours`;
}

/**
 * The message to change: the one with messageId, or (when allowed) the newest message I
 * sent. Throws a message an assistant can act on.
 */
export function pickMessage(messages, { messageId, chatName, newestMine = false }) {
  if (messageId) {
    const found = messages.find((entry) => entry.id === messageId);
    if (!found) throw new Error(`No message ${messageId} in ${chatName}. whatsapp_read_messages lists the ids.`);
    return found;
  }
  if (!newestMine) throw new Error("Give the messageId (whatsapp_read_messages shows it next to each message).");
  const mine = [...messages].reverse().find((entry) => entry.fromMe && !entry.deleted);
  if (!mine) throw new Error(`No message from me among the recent messages in ${chatName}.`);
  return mine;
}

/** The key WhatsApp uses to point at a message. */
export function messageKey(entry) {
  return {
    remoteJid: entry.chatId,
    fromMe: Boolean(entry.fromMe),
    id: entry.id,
    ...(entry.participant ? { participant: entry.participant } : {})
  };
}

/** Throws unless WhatsApp would still accept an edit of this message. */
export function checkEditable(entry, now = Date.now()) {
  if (!entry.fromMe) throw new Error("Only messages sent from this number can be edited.");
  if (entry.deleted) throw new Error("That message was deleted.");
  if (entry.media) throw new Error("Only text messages can be edited, not a file or its caption. Delete it and send it again instead.");
  const age = ageMs(entry, now);
  if (age > EDIT_WINDOW_MS) {
    throw new Error(
      `WhatsApp only allows edits for 15 minutes, and that message was sent ${Number.isFinite(age) ? `${minutes(age)} ago` : "too long ago"}. Delete it and send a new one instead.`
    );
  }
}

/** Throws unless WhatsApp would still accept deleting this message for everyone. */
export function checkDeletable(entry, now = Date.now()) {
  if (entry.deleted) throw new Error("That message is already deleted.");
  if (!entry.fromMe) {
    // Someone else's: only a group admin can, and WhatsApp decides.
    if (!String(entry.chatId).endsWith("@g.us")) throw new Error("Only your own messages can be deleted for everyone in a one-to-one chat.");
    return;
  }
  const age = ageMs(entry, now);
  if (age > DELETE_WINDOW_MS) {
    throw new Error(`WhatsApp only allows deleting for everyone for about 2.5 days; that message was sent ${minutes(age)} ago.`);
  }
}

/**
 * An edit or delete arriving as a protocol message (from anyone, including this number):
 * { kind: "edit" | "delete", id, text? }, or null when the message is something else.
 */
export function protocolChange(payload, extractText) {
  const protocol = payload?.protocolMessage ?? payload?.editedMessage?.message?.protocolMessage;
  const id = protocol?.key?.id;
  if (!id) return null;
  const type = protocol.type ?? REVOKE; // protobuf leaves out the default, 0
  if (type === MESSAGE_EDIT || type === "MESSAGE_EDIT") {
    return { kind: "edit", id, text: extractText(protocol.editedMessage) };
  }
  if (type === REVOKE || type === "REVOKE") return { kind: "delete", id };
  return null;
}
