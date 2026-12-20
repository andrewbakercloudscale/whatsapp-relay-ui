import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { mediaContent } from "./attachments.mjs";
import {
  buildRequest,
  chooseProvider,
  clampSpeed,
  loadTtsConfig,
  saveTtsConfig,
  synthesizeSpeech,
  tempoFilter
} from "./cloud-tts.mjs";

const hasFfmpeg = spawnSync("ffmpeg", ["-version"]).status === 0;

/** One second of 16-bit mono silence as a WAV file. */
function silenceWav(seconds = 1, rate = 24000) {
  const data = Buffer.alloc(seconds * rate * 2);
  const header = Buffer.alloc(44);
  header.write("RIFF", 0);
  header.writeUInt32LE(36 + data.length, 4);
  header.write("WAVEfmt ", 8);
  header.writeUInt32LE(16, 16);
  header.writeUInt16LE(1, 20);
  header.writeUInt16LE(1, 22);
  header.writeUInt32LE(rate, 24);
  header.writeUInt32LE(rate * 2, 28);
  header.writeUInt16LE(2, 32);
  header.writeUInt16LE(16, 34);
  header.write("data", 36);
  header.writeUInt32LE(data.length, 40);
  return Buffer.concat([header, data]);
}

test("provider: asked for, else the saved default, else the first with a key", () => {
  assert.equal(chooseProvider("openai", {}, {}), "openai");
  assert.throws(() => chooseProvider("elevenlabs", {}, {}), /Unknown voice provider/);
  assert.equal(chooseProvider(undefined, { provider: "openai" }, {}), "openai");
  assert.equal(chooseProvider(undefined, {}, { OPENAI_API_KEY: "sk-x" }), "openai");
  assert.equal(chooseProvider(undefined, {}, {}), "together");
});

test("Together: Qwen3 takes the style; a Kokoro voice switches model and has no style", () => {
  const qwen = buildRequest("together", { text: "hi", style: "warm and light", speed: 1.5 });
  assert.equal(qwen.model, "Qwen/Qwen3-TTS-12Hz-1.7B");
  assert.equal(qwen.voice, "aiden");
  assert.equal(qwen.styled, true);
  assert.deepEqual(qwen.body.extra_params, { instructions: "warm and light" });
  assert.equal(qwen.body.speed, undefined); // speed is applied by ffmpeg
  assert.equal(qwen.tempoInFfmpeg, true);

  const kokoro = buildRequest("together", { text: "hi", voice: "bf_emma", style: "cheerful" });
  assert.equal(kokoro.model, "hexgrad/Kokoro-82M");
  assert.equal(kokoro.styled, false);
  assert.equal(kokoro.body.extra_params, undefined);
});

test("OpenAI: instructions carry the style and speed goes to the API", () => {
  const request = buildRequest("openai", { text: "hi", style: "calm, British accent", speed: 0.8 }, { openai: { voice: "cedar" } });
  assert.equal(request.body.model, "gpt-4o-mini-tts");
  assert.equal(request.body.voice, "cedar");
  assert.equal(request.body.instructions, "calm, British accent");
  assert.equal(request.body.speed, 0.8);
  assert.equal(request.tempoInFfmpeg, false);
});

test("speed is clamped to 0.5 to 2", () => {
  assert.equal(clampSpeed(5), 2);
  assert.equal(clampSpeed(0.1), 0.5);
  assert.equal(clampSpeed(undefined), 1);
  assert.equal(tempoFilter(1), null);
  assert.equal(tempoFilter(1.25), "atempo=1.25");
});

test("settings are saved privately and read back", async () => {
  const file = path.join(await fs.mkdtemp(path.join(os.tmpdir(), "wa-tts-")), "tts.json");
  await saveTtsConfig({ provider: "together", together: { apiKey: "k", voice: "ryan" } }, file);
  assert.equal((await fs.stat(file)).mode & 0o777, 0o600);
  assert.equal((await loadTtsConfig(file)).together.voice, "ryan");
});

test("no key: a clear message naming the command that adds one", async () => {
  await assert.rejects(
    synthesizeSpeech({ text: "hi", provider: "openai" }, { config: {}, env: {} }),
    /whatsapp-relay tts key openai/
  );
});

test("a provider error is passed on with its message", async () => {
  const failing = async () => ({ ok: false, status: 404, json: async () => ({ error: { message: "Model not found" } }) });
  await assert.rejects(
    synthesizeSpeech({ text: "hi" }, { config: { together: { apiKey: "k" } }, env: {}, fetchImpl: failing }),
    /together text-to-speech failed \(HTTP 404\): Model not found/
  );
});

test("the audio comes back as an Ogg/Opus voice note with its length", { skip: !hasFfmpeg && "no ffmpeg" }, async () => {
  let sent = null;
  const fetchImpl = async (url, init) => {
    sent = { url, headers: init.headers, body: JSON.parse(init.body) };
    return { ok: true, arrayBuffer: async () => silenceWav(2) };
  };
  const note = await synthesizeSpeech(
    { text: "Hello there", style: "upbeat", speed: 2 },
    { config: { together: { apiKey: "tg-key" } }, env: {}, fetchImpl }
  );
  assert.equal(sent.url, "https://api.together.ai/v1/audio/speech");
  assert.equal(sent.headers.Authorization, "Bearer tg-key");
  assert.equal(sent.body.input, "Hello there");
  assert.equal(note.buffer.subarray(0, 4).toString(), "OggS");
  assert.equal(note.mimeType, "audio/ogg; codecs=opus");
  assert.equal(note.seconds, 1); // two seconds at double speed
  assert.equal(note.styled, true);

  const content = mediaContent({ kind: "audio", mimeType: note.mimeType, ptt: true, seconds: note.seconds }, note.buffer, "");
  assert.equal(content.ptt, true);
  assert.equal(content.seconds, 1);
});

test("the app's view never carries a key; changes set and clear fields", async () => {
  const { applyTtsChange, publicTtsSettings } = await import("./cloud-tts.mjs");
  let config = applyTtsChange({}, { provider: "openai", speed: 3, together: { apiKey: "tgp_secret_abcd", voice: "bf_emma", style: "warm" } });
  assert.equal(config.provider, "openai");
  assert.equal(config.speed, 2);
  const view = publicTtsSettings(config, {});
  assert.equal(JSON.stringify(view).includes("tgp_secret"), false);
  assert.equal(view.providers.together.keyHint, "abcd");
  assert.equal(view.providers.together.voice, "bf_emma");
  assert.equal(view.providers.openai.hasKey, false);
  assert.ok(view.providers.together.voices.some((voice) => voice.id === "bf_emma"));

  config = applyTtsChange(config, { together: { apiKey: "", style: "" } });
  assert.equal(config.together.apiKey, undefined);
  assert.equal(config.together.style, undefined);
  assert.equal(config.together.voice, "bf_emma");
  assert.throws(() => applyTtsChange(config, { provider: "elevenlabs" }), /together or openai/);
  assert.throws(() => applyTtsChange(config, { openai: { apiKey: "sk with spaces" } }), /API key/);
});

test("a preview is an .m4a the Mac can play", { skip: !hasFfmpeg && "no ffmpeg" }, async () => {
  const fetchImpl = async () => ({ ok: true, arrayBuffer: async () => silenceWav(1) });
  const note = await synthesizeSpeech({ text: "hi" }, { config: { together: { apiKey: "k" } }, env: {}, fetchImpl, preview: true });
  assert.equal(note.mimeType, "audio/mp4");
  assert.equal(note.buffer.subarray(4, 8).toString(), "ftyp");
});
