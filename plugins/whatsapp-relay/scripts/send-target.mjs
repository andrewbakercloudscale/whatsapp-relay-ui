// Pure helpers for whatsapp_send_message: send to a number that has no chat yet,
// and work out when a scheduled message is due.

const JID_PATTERN = /^[0-9A-Za-z.\-_:]+@(s\.whatsapp\.net|g\.us|lid|newsletter|broadcast)$/;
const MAX_SCHEDULE_MS = 30 * 24 * 60 * 60 * 1000;

/** True when the text is a full WhatsApp id such as 27821234567@s.whatsapp.net. */
export function isJid(value) {
  return JID_PATTERN.test(String(value ?? "").trim());
}

/**
 * A phone number in international format ("+27 82 696 0745", "0027826960745",
 * "27826960745") as digits, or null when the text is not a phone number.
 * Throws when it looks like a local number (leading 0), because the country is unknown.
 */
export function phoneNumberDigits(value) {
  const text = String(value ?? "").trim();
  if (!/^\+?[\d\s().\-]+$/.test(text)) return null;
  let digits = text.replace(/\D/g, "");
  if (text.startsWith("+")) {
    // already international
  } else if (digits.startsWith("00")) {
    digits = digits.slice(2);
  } else if (digits.startsWith("0")) {
    throw new Error(
      `"${text}" looks like a local number. Give it in international format, e.g. +27 82 123 4567.`
    );
  }
  if (digits.length < 8 || digits.length > 15) return null;
  return digits;
}

/** The WhatsApp id for a phone number or id, or null when the text is neither. */
export function directJid(value) {
  if (isJid(value)) return String(value).trim();
  const digits = phoneNumberDigits(value);
  return digits ? `${digits}@s.whatsapp.net` : null;
}

/**
 * When a message should go out: null for now, else a Date.
 * sendAt is ISO 8601; without a zone it is the relay's local time.
 */
export function resolveSendTime({ sendAt, delayMinutes } = {}, now = new Date()) {
  if (sendAt && delayMinutes !== undefined) {
    throw new Error("Give sendAt or delayMinutes, not both.");
  }
  let due = null;
  if (delayMinutes !== undefined) {
    if (!(Number(delayMinutes) > 0)) throw new Error("delayMinutes must be more than 0.");
    due = new Date(now.getTime() + Number(delayMinutes) * 60_000);
  } else if (sendAt) {
    due = new Date(sendAt);
    if (Number.isNaN(due.getTime())) {
      throw new Error(`sendAt "${sendAt}" is not a date and time; use ISO 8601, e.g. 2026-05-01T19:30:00+02:00.`);
    }
  }
  if (!due) return null;
  // A few seconds in the past (the caller's clock, a slow tool call) means now.
  if (due.getTime() < now.getTime() - 60_000) {
    throw new Error(`sendAt ${due.toISOString()} is in the past.`);
  }
  if (due.getTime() - now.getTime() > MAX_SCHEDULE_MS) {
    throw new Error("Messages can be scheduled up to 30 days ahead.");
  }
  return due.getTime() <= now.getTime() + 5_000 ? null : due;
}

/** "Fri 1 May, 19:30 (in 2 h 5 min)" in the relay's local time. */
export function describeDue(due, now = new Date()) {
  const when = due.toLocaleString("en-GB", {
    weekday: "short",
    day: "numeric",
    month: "short",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    timeZoneName: "short"
  });
  const minutes = Math.round((due.getTime() - now.getTime()) / 60_000);
  const rel =
    minutes < 1
      ? "in under a minute"
      : minutes < 60
        ? `in ${minutes} min`
        : `in ${Math.floor(minutes / 60)} h ${minutes % 60} min`;
  return `${when} (${rel})`;
}
