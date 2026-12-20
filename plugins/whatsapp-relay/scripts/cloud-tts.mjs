// Natural-sounding voice notes from a cloud text-to-speech service (OpenAI or Together AI),
// turned into the Ogg/Opus voice note WhatsApp plays inline.
import { spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import { dataDir } from "./paths.mjs";

export const TTS_PROVIDERS = ["together", "openai"];
export const MAX_TTS_CHARS = 4000;
export const MIN_SPEED = 0.5;
export const MAX_SPEED = 2;

// Kokoro names its voices <language><gender>_<name>: af_heart is American female,
// bm_george British male. Any such voice runs on Kokoro; others on Qwen3, which also
// takes a style.
const KOKORO_VOICE = /^[abefhijpz][fm]_[a-z]+$/;
export const PROVIDER_DEFAULTS = {
  together: { model: "Qwen/Qwen3-TTS-12Hz-1.7B", kokoroModel: "hexgrad/Kokoro-82M", voice: "aiden" },
  // OpenAI shuts gpt-4o-mini-tts down on 2027-01-06 with no Speech API replacement yet.
  openai: { model: "gpt-4o-mini-tts", voice: "marin" }
};
export const VOICE_HINTS = {
  together:
    "Qwen3 (takes a style): aiden, ryan. Kokoro (no style): American af_heart, af_bella, af_nicole, am_adam, am_michael; British bf_emma, bf_isabella, bm_george, bm_lewis.",
  openai: "marin, cedar (best), alloy, ash, ballad, coral, echo, fable, nova, onyx, sage, shimmer, verse."
};

export const ttsConfigFile = () => path.join(process.env.WHATSAPP_RELAY_DATA_DIR || dataDir, "tts.json");
const ENV_KEYS = { openai: "OPENAI_API_KEY", together: "TOGETHER_API_KEY" };

export async function loadTtsConfig(file = ttsConfigFile()) {
  try {
    const parsed = JSON.parse(await fs.readFile(file, "utf8"));
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    return {};
  }
}

export async function saveTtsConfig(config, file = ttsConfigFile()) {
  await fs.mkdir(path.dirname(file), { recursive: true });
  const temp = `${file}.${crypto.randomUUID()}.tmp`;
  await fs.writeFile(temp, `${JSON.stringify(config, null, 2)}\n`, { mode: 0o600 });
  await fs.rename(temp, file);
}

export function apiKeyFor(provider, config, env = process.env) {
  return String(config?.[provider]?.apiKey || env[ENV_KEYS[provider]] || "").trim();
}

/** The provider to use: the one asked for, else the saved default, else whichever has a key. */
export function chooseProvider(requested, config, env = process.env) {
  if (requested) {
    if (!TTS_PROVIDERS.includes(requested)) throw new Error(`Unknown voice provider "${requested}". Use together or openai.`);
    return requested;
  }
  if (TTS_PROVIDERS.includes(config?.provider)) return config.provider;
  return TTS_PROVIDERS.find((provider) => apiKeyFor(provider, config, env)) ?? "together";
}

export function clampSpeed(speed) {
  const value = Number(speed ?? 1);
  if (!Number.isFinite(value) || value <= 0) return 1;
  return Math.min(MAX_SPEED, Math.max(MIN_SPEED, value));
}

/** What to ask the provider for: model, voice, and the request body. */
export function buildRequest(provider, { text, voice, style, speed }, config = {}) {
  const saved = config[provider] ?? {};
  const defaults = PROVIDER_DEFAULTS[provider];
  const chosenVoice = String(voice || saved.voice || defaults.voice).trim();
  const instructions = String(style ?? saved.style ?? "").trim().slice(0, provider === "together" ? 500 : 4000);

  if (provider === "openai") {
    const model = saved.model || defaults.model;
    return {
      url: "https://api.openai.com/v1/audio/speech",
      model,
      voice: chosenVoice,
      styled: Boolean(instructions),
      tempoInFfmpeg: false,
      body: {
        model,
        input: text,
        voice: chosenVoice,
        response_format: "wav",
        speed: clampSpeed(speed),
        ...(instructions ? { instructions } : {})
      }
    };
  }

  const kokoro = KOKORO_VOICE.test(chosenVoice);
  const model = kokoro ? defaults.kokoroModel : saved.model || defaults.model;
  const styled = Boolean(instructions) && /qwen3-tts/i.test(model);
  return {
    url: "https://api.together.ai/v1/audio/speech",
    model,
    voice: chosenVoice,
    styled,
    tempoInFfmpeg: true, // Together has no speed setting
    body: {
      model,
      input: text,
      voice: chosenVoice,
      response_format: "wav",
      ...(styled ? { extra_params: { instructions } } : {})
    }
  };
}

/** Speed for providers that have no speed setting; atempo keeps the pitch. */
export function tempoFilter(speed) {
  const value = clampSpeed(speed);
  return Math.abs(value - 1) < 0.01 ? null : `atempo=${value.toFixed(2)}`;
}

function run(command, args, { input } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { stdio: ["pipe", "pipe", "pipe"] });
    const out = [];
    let err = "";
    child.stdout.on("data", (chunk) => out.push(chunk));
    child.stderr.on("data", (chunk) => {
      err = (err + chunk).slice(-2000);
    });
    child.on("error", (error) =>
      reject(error.code === "ENOENT" ? new Error(`${command} is not installed; voice notes need it.`) : error)
    );
    child.on("close", (code) =>
      code === 0 ? resolve(Buffer.concat(out)) : reject(new Error(`${command} failed: ${err.trim().split("\n").pop()}`))
    );
    child.stdin.end(input ?? null);
  });
}

/** Audio in any format → mono Ogg/Opus, the format WhatsApp voice notes use; and its length. */
export async function toVoiceNote(audio, { speed = 1, tempo = true } = {}) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "wa-tts-"));
  try {
    const input = path.join(dir, "in");
    const output = path.join(dir, "out.ogg");
    await fs.writeFile(input, audio);
    const filter = tempo ? tempoFilter(speed) : null;
    await run("ffmpeg", [
      "-hide_banner", "-loglevel", "error", "-y", "-i", input,
      ...(filter ? ["-filter:a", filter] : []),
      "-ac", "1", "-ar", "48000", "-c:a", "libopus", "-b:a", "48k", "-application", "voip", output
    ]);
    const probe = await run("ffprobe", [
      "-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", output
    ]).catch(() => Buffer.from(""));
    const seconds = Math.max(1, Math.round(Number.parseFloat(String(probe)) || 0));
    return { buffer: await fs.readFile(output), seconds };
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
}

/**
 * Speak text in a natural voice. style is free text ("warm and upbeat, British accent");
 * speed 0.5 to 2. Returns an Ogg/Opus voice note.
 */
export async function synthesizeSpeech(
  { text, provider: requested, voice, style, speed = 1 },
  { config, env = process.env, fetchImpl = fetch } = {}
) {
  const body = String(text ?? "").trim();
  if (!body) throw new Error("Nothing to say: text is empty.");
  if (body.length > MAX_TTS_CHARS) throw new Error(`Voice notes take up to ${MAX_TTS_CHARS} characters.`);
  const cfg = config ?? (await loadTtsConfig());
  const provider = chooseProvider(requested, cfg, env);
  const key = apiKeyFor(provider, cfg, env);
  if (!key) {
    throw new Error(
      `No ${provider === "openai" ? "OpenAI" : "Together AI"} API key on the relay. The owner adds one with: whatsapp-relay tts key ${provider}`
    );
  }
  const request = buildRequest(provider, { text: body, voice, style, speed }, cfg);
  const response = await fetchImpl(request.url, {
    method: "POST",
    headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
    body: JSON.stringify(request.body),
    signal: AbortSignal.timeout(120_000)
  });
  if (!response.ok) {
    let detail = "";
    try {
      const error = await response.json();
      detail = error?.error?.message ?? error?.message ?? "";
    } catch {
      // not JSON
    }
    throw new Error(`${provider} text-to-speech failed (HTTP ${response.status})${detail ? `: ${detail}` : ""}`);
  }
  const audio = Buffer.from(await response.arrayBuffer());
  const note = await toVoiceNote(audio, { speed, tempo: request.tempoInFfmpeg });
  return {
    ...note,
    mimeType: "audio/ogg; codecs=opus",
    provider,
    model: request.model,
    voice: request.voice,
    styled: request.styled,
    speed: clampSpeed(speed)
  };
}
