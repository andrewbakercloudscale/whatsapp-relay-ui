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
/** Voices offered in the app, with a plain label. styled: follows a style. */
export const VOICES = {
  together: [
    { id: "aiden", label: "Aiden · American man · follows style", styled: true },
    { id: "ryan", label: "Ryan · man · follows style", styled: true },
    { id: "af_heart", label: "Heart · American woman" },
    { id: "af_bella", label: "Bella · American woman" },
    { id: "af_nicole", label: "Nicole · American woman, soft" },
    { id: "am_adam", label: "Adam · American man" },
    { id: "am_michael", label: "Michael · American man" },
    { id: "bf_emma", label: "Emma · British woman" },
    { id: "bf_isabella", label: "Isabella · British woman" },
    { id: "bm_george", label: "George · British man" },
    { id: "bm_lewis", label: "Lewis · British man" }
  ],
  openai: ["marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer", "verse"].map(
    (id) => ({ id, label: id[0].toUpperCase() + id.slice(1) + (id === "marin" || id === "cedar" ? " · best quality" : ""), styled: true })
  )
};
export const KEY_PAGES = {
  together: "https://api.together.ai/settings/api-keys",
  openai: "https://platform.openai.com/api-keys"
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

/** The settings for the app: never the keys themselves, only whether one is set and its last 4. */
export function publicTtsSettings(config = {}, env = process.env) {
  const providers = {};
  for (const name of TTS_PROVIDERS) {
    const saved = config[name] ?? {};
    const key = apiKeyFor(name, config, env);
    providers[name] = {
      hasKey: Boolean(key),
      keySource: saved.apiKey ? "saved" : key ? "environment" : "none",
      keyHint: key ? key.slice(-4) : "",
      voice: saved.voice || PROVIDER_DEFAULTS[name].voice,
      style: saved.style ?? "",
      voices: VOICES[name],
      keyPage: KEY_PAGES[name]
    };
  }
  return {
    provider: chooseProvider(undefined, config, env),
    speed: clampSpeed(config.speed ?? 1),
    providers,
    openaiShutdown: "2027-01-06"
  };
}

/** Apply a change from the app: { provider, speed, together: { apiKey, voice, style }, openai: {...} }. "" clears. */
export function applyTtsChange(config = {}, change = {}) {
  const next = { ...config };
  if (change.provider !== undefined) {
    if (!TTS_PROVIDERS.includes(change.provider)) throw new Error("provider must be together or openai");
    next.provider = change.provider;
  }
  if (change.speed !== undefined) next.speed = clampSpeed(change.speed);
  for (const name of TTS_PROVIDERS) {
    const part = change[name];
    if (!part || typeof part !== "object") continue;
    const saved = { ...(next[name] ?? {}) };
    for (const field of ["apiKey", "voice", "style"]) {
      if (part[field] === undefined) continue;
      const value = String(part[field] ?? "").trim();
      if (field === "apiKey" && value && (/\s/.test(value) || value.length > 300)) throw new Error("That does not look like an API key.");
      if (field === "voice" && value.length > 60) throw new Error("voice is too long");
      if (field === "style" && value.length > 500) throw new Error("style is at most 500 characters");
      if (value) saved[field] = value;
      else delete saved[field];
    }
    next[name] = saved;
  }
  return next;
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
export async function toVoiceNote(audio, { speed = 1, tempo = true, preview = false } = {}) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "wa-tts-"));
  try {
    const input = path.join(dir, "in");
    const output = path.join(dir, preview ? "out.m4a" : "out.ogg");
    await fs.writeFile(input, audio);
    const filter = tempo ? tempoFilter(speed) : null;
    await run("ffmpeg", [
      "-hide_banner", "-loglevel", "error", "-y", "-i", input,
      ...(filter ? ["-filter:a", filter] : []),
      ...(preview
        ? ["-ac", "1", "-ar", "44100", "-c:a", "aac", "-b:a", "96k", output]
        : ["-ac", "1", "-ar", "48000", "-c:a", "libopus", "-b:a", "48k", "-application", "voip", output])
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
  { text, provider: requested, voice, style, speed },
  { config, env = process.env, fetchImpl = fetch, preview = false } = {}
) {
  const body = String(text ?? "").trim();
  if (!body) throw new Error("Nothing to say: text is empty.");
  if (body.length > MAX_TTS_CHARS) throw new Error(`Voice notes take up to ${MAX_TTS_CHARS} characters.`);
  const cfg = config ?? (await loadTtsConfig());
  const provider = chooseProvider(requested, cfg, env);
  speed = clampSpeed(speed ?? cfg.speed ?? 1);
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
  const note = await toVoiceNote(audio, { speed, tempo: request.tempoInFfmpeg, preview });
  return {
    ...note,
    // A preview is AAC in .m4a, which a Mac plays; a voice note is Ogg/Opus, which WhatsApp wants.
    mimeType: preview ? "audio/mp4" : "audio/ogg; codecs=opus",
    provider,
    model: request.model,
    voice: request.voice,
    styled: request.styled,
    speed: clampSpeed(speed)
  };
}
