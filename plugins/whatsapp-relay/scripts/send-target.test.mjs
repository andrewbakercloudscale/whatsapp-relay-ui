import assert from "node:assert/strict";
import test from "node:test";

import { directJid, isJid, phoneNumberDigits, resolveSendTime } from "./send-target.mjs";

test("international numbers become WhatsApp ids", () => {
  assert.equal(directJid("+27 82 696 0745"), "27826960745@s.whatsapp.net");
  assert.equal(directJid("0027826960745"), "27826960745@s.whatsapp.net");
  assert.equal(directJid("27826960745"), "27826960745@s.whatsapp.net");
  assert.equal(directJid("+1 (555) 010-4444"), "15550104444@s.whatsapp.net");
});

test("ids pass through and names are not numbers", () => {
  assert.equal(directJid("27826960745@s.whatsapp.net"), "27826960745@s.whatsapp.net");
  assert.equal(directJid("1203630@g.us"), "1203630@g.us");
  assert.ok(isJid("123@lid"));
  assert.equal(directJid("Edith Goddard"), null);
  assert.equal(directJid("12345"), null);
});

test("local numbers are refused with a hint", () => {
  assert.throws(() => phoneNumberDigits("082 696 0745"), /international format/);
});

test("send time", () => {
  const now = new Date("2026-05-01T17:00:00Z");
  assert.equal(resolveSendTime({}, now), null);
  assert.equal(resolveSendTime({ sendAt: "2026-05-01T17:00:02Z" }, now), null);
  assert.equal(resolveSendTime({ delayMinutes: 10 }, now).toISOString(), "2026-05-01T17:10:00.000Z");
  assert.equal(
    resolveSendTime({ sendAt: "2026-05-01T19:34:46+02:00" }, now).toISOString(),
    "2026-05-01T17:34:46.000Z"
  );
  assert.throws(() => resolveSendTime({ sendAt: "2026-05-01T10:00:00Z" }, now), /past/);
  assert.throws(() => resolveSendTime({ sendAt: "tomorrow-ish" }, now), /ISO 8601/);
  assert.throws(() => resolveSendTime({ delayMinutes: 60 * 24 * 40 }, now), /30 days/);
  assert.throws(() => resolveSendTime({ sendAt: "2026-05-02T00:00:00Z", delayMinutes: 5 }, now), /not both/);
});
