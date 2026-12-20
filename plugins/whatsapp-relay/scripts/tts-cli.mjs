// whatsapp-relay tts: set up the natural voice for voice notes.
//
//   tts status                          provider, voices, which keys are set
//   tts key <together|openai>           read an API key from stdin (never from the command line)
//   tts key <together|openai> --remove
//   tts default <together|openai>       the provider used when none is asked for
//   tts voice <provider> <voice>        default voice for that provider
//   tts style <provider> "<style>"      default style ("" clears it)
//   tts say "<text>" [--provider p] [--voice v] [--style s] [--speed n] --out note.ogg
import fs from "node:fs/promises";
import process from "node:process";

import {
  PROVIDER_DEFAULTS,
  TTS_PROVIDERS,
  VOICE_HINTS,
  apiKeyFor,
  chooseProvider,
  loadTtsConfig,
  saveTtsConfig,
  synthesizeSpeech,
  ttsConfigFile
} from "./cloud-tts.mjs";

function usage() {
  console.error(
    [
      "usage: whatsapp-relay tts status",
      "       whatsapp-relay tts key <together|openai> [--remove]   (key on stdin)",
      "       whatsapp-relay tts default <together|openai>",
      "       whatsapp-relay tts voice <together|openai> <voice>",
      '       whatsapp-relay tts style <together|openai> "<style>"',
      '       whatsapp-relay tts say "<text>" [--provider p] [--voice v] [--style s] [--speed n] --out note.ogg'
    ].join("\n")
  );
  process.exit(2);
}

function provider(value) {
  if (!TTS_PROVIDERS.includes(value)) usage();
  return value;
}

async function readStdin() {
  if (process.stdin.isTTY) process.stderr.write("Paste the API key, then press Enter: ");
  const chunks = [];
  for await (const chunk of process.stdin) {
    chunks.push(chunk);
    if (process.stdin.isTTY && String(chunk).includes("\n")) break;
  }
  return Buffer.concat(chunks.map((chunk) => Buffer.from(chunk))).toString("utf8").trim();
}

function option(args, name) {
  const index = args.indexOf(`--${name}`);
  return index >= 0 ? args[index + 1] : undefined;
}

async function main() {
  const [command = "status", ...args] = process.argv.slice(2);
  const config = await loadTtsConfig();

  switch (command) {
    case "status": {
      const current = chooseProvider(undefined, config);
      console.log(`default provider: ${current}${config.provider ? "" : " (not set; first with a key)"}`);
      for (const name of TTS_PROVIDERS) {
        const saved = config[name] ?? {};
        const key = apiKeyFor(name, config) ? (saved.apiKey ? "saved" : "from environment") : "missing";
        console.log(
          `${name}: key ${key}; voice ${saved.voice || PROVIDER_DEFAULTS[name].voice}${saved.style ? `; style "${saved.style}"` : ""}`
        );
        console.log(`  voices: ${VOICE_HINTS[name]}`);
      }
      console.log(`settings: ${ttsConfigFile()}`);
      return;
    }
    case "key": {
      const name = provider(args[0]);
      config[name] = { ...(config[name] ?? {}) };
      if (args.includes("--remove")) {
        delete config[name].apiKey;
        await saveTtsConfig(config);
        console.log(`Removed the ${name} key.`);
        return;
      }
      const key = await readStdin();
      if (!key || /\s/.test(key)) throw new Error("No key read (pipe it in, or paste it when asked).");
      config[name].apiKey = key;
      if (!config.provider) config.provider = name;
      await saveTtsConfig(config);
      console.log(`Saved the ${name} key (…${key.slice(-4)}).${config.provider === name ? ` ${name} is the default.` : ""}`);
      return;
    }
    case "default":
      config.provider = provider(args[0]);
      await saveTtsConfig(config);
      console.log(`Voice notes use ${config.provider} unless asked otherwise.`);
      return;
    case "voice":
    case "style": {
      const name = provider(args[0]);
      if (args[1] === undefined) usage();
      config[name] = { ...(config[name] ?? {}), [command]: args[1] };
      if (!args[1]) delete config[name][command];
      await saveTtsConfig(config);
      console.log(`${name} ${command}: ${args[1] || "(default)"}`);
      return;
    }
    case "say": {
      const text = args[0];
      const out = option(args, "out");
      if (!text || !out) usage();
      const note = await synthesizeSpeech(
        {
          text,
          provider: option(args, "provider"),
          voice: option(args, "voice"),
          style: option(args, "style"),
          speed: option(args, "speed") ? Number(option(args, "speed")) : undefined
        },
        { config }
      );
      await fs.writeFile(out, note.buffer);
      console.log(`${out}: ${note.seconds}s, ${note.provider} ${note.model} voice ${note.voice}${note.styled ? ", styled" : ""}`);
      return;
    }
    default:
      usage();
  }
}

main().catch((error) => {
  console.error(`ERROR: ${error.message}`);
  process.exit(1);
});
