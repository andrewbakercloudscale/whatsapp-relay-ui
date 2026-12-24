# WhatsApp Relay UI

Keeps OpenAI Codex, Claude Code and Claude Desktop connected to your WhatsApp, on one
number or several. One always running background service owns the WhatsApp sessions, and a menu
bar app shows whether each is up (green / orange / red), the last message that came in, a
QR screen to link, and an alert when one drops.

<p align="center"><img src="docs/screenshots/menu.png" width="420" alt="Menu bar dropdown with two WhatsApp accounts connected"></p>

Fork of [abuiles/codex-whatsapp-relay](https://github.com/abuiles/codex-whatsapp-relay)
(the Codex plugin itself, MIT). Its original README is in
[docs/UPSTREAM-README.md](docs/UPSTREAM-README.md).

## Install or update: one line

```bash
curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/get.sh | bash
```

Then **quit and reopen** the ChatGPT app (Codex), Claude Code and Claude Desktop. To update:
**About → Update now**, or run the same line again.

- Needs macOS 14+, git, Node.js 20+ (`brew install node@20`) and the Xcode command line
  tools (`xcode-select --install`).
- It downloads to `~/.local/share/whatsapp-relay-ui`, installs the service (starts at
  login, restarted if it ever exits), builds `~/Applications/WhatsApp Relay UI.app`, and
  registers Codex's `whatsapp-relay` plugin (adding it to Codex on a new Mac), and adds the
  same `whatsapp-relay` MCP server to Claude Code (user scope) and Claude Desktop if they
  are installed. All clients share the one host, so they never knock each other off. An existing WhatsApp session (from the original
  plugin or an earlier install) is copied over, so there is no new QR scan.
- Options: `... | bash -s -- --no-codex` (leave Codex alone), `--no-claude` (leave Claude
  alone), `--no-migrate`.
- Reading and sending work from every client. The WhatsApp → Codex *controller* tools
  (drive a Codex session from your phone) work in Codex only.
- New Mac, or not linked yet? The app opens its window with a QR code as soon as it starts:
  scan it from WhatsApp → Settings → Linked Devices → Link a Device (see
  [First run](#first-run-link-with-a-qr-code)). Or menu bar icon → **Connect with QR**.
- **About → Share with a friend** sends this install line by Messages, WhatsApp, Mail or
  AirDrop.

From a clone: `npm ci && bash scripts/install-macos.sh`.

To remove (service, the server's service in server mode, the app, the checkout, and the
`whatsapp-relay` entries in Codex, Claude Code and Claude Desktop; each config file is backed
up first as `*.bak-<time>`):

```bash
curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/scripts/uninstall.sh | bash
```

The WhatsApp session and message cache are kept, so reinstalling needs no QR scan. Add
`-s -- --purge` to also unlink WhatsApp (it leaves the phone's Linked Devices) and delete
that data; it asks first (`--yes` skips the question). Then quit and reopen the ChatGPT
app, Claude Code and Claude Desktop.

## Screens

All screenshots use invented demo data (`WhatsAppRelayUI --demo setup|single|multi|qr|add|added|down`).

### Menu bar icon

A speech bubble reading **WA**: green when every account is connected, orange while one is
connecting or waiting for a QR scan, red when one is down or the service is not running.
Click it for the dropdown above; **⧉** opens the same view as a window. On a crowded menu
bar macOS may hide it under the overflow arrow: hold ⌘ and drag it out.

### First run: link with a QR code

On a Mac that has never been linked the window opens by itself with a QR code. On the
phone: WhatsApp → Settings → Linked Devices → Link a Device, and scan. The code refreshes
itself; after 3 minutes unscanned it stops, and **Show a new QR code** starts again.

<p align="center"><img src="docs/screenshots/setup-qr.png" width="440" alt="First run: Link this Mac with a QR code"></p>

### Connected

One card per account. Its title is the account's name (`WhatsApp: Personal`) and the first
line is the number and WhatsApp profile name it is linked as, so you always know which
WhatsApp a card is. Below that: how long it has been up, how many chats are cached, the
last message that came in (proof that traffic flows), and its buttons:

- **✎** (beside the status): rename the account. The name is a tag for you and for Codex
  and Claude ("send it from my Personal WhatsApp"); it does not change anything in
  WhatsApp. Enter saves, Esc or the red **Cancel** backs out. Works for the main account too.
- **Reconnect**: drop the WhatsApp connection and open a fresh one (no new QR).
- **Disconnect**: unlink this Mac from that number (asks first; old session files are kept
  aside, not deleted). Linking again needs a new QR scan.
- **⋯**: rename, or remove an extra account.

The footer restarts the background service (**↻**), opens its log, opens **About** (purple,
bottom right), and quits the menu bar app (the service keeps running).

<p align="center"><img src="docs/screenshots/window.png" width="440" alt="Main window with one account connected"></p>

### When it drops

The card turns red with the reason (`connection closed`, `bad session (500)`, `logged out
from the phone`…) and the Recent events list shows when. If an account stays down for 90
seconds you get a notification and the window opens; you get another when it is back. At
login the app checks once after 25 seconds and pops up if anything is wrong.

<p align="center"><img src="docs/screenshots/down.png" width="440" alt="An account that has dropped"></p>

## Multiple WhatsApp accounts

Link a second number (a work phone, a WhatsApp Business number) to the same relay.
**Add WhatsApp account** (in the menu or the window) opens a short guided window:

1. **Name** the account, such as `Work`. That name is how you pick it in Codex or Claude.
2. **Scan** the QR code from the phone with that number: WhatsApp → Settings → Linked
   devices → Link a device. A bar shows how long the code stays valid; if it runs out or
   the phone is already linked here, **New code** tries again.
3. **Done**: the window shows the number it linked and the account gets its own card.

The red **Cancel** (or closing the window) before scanning removes the unfinished account
again. Rename an account later with **✎** on its card.

<p align="center">
  <img src="docs/screenshots/add-name.png" width="270" alt="Add account: name it">
  <img src="docs/screenshots/add-scan.png" width="270" alt="Add account: scan the QR code">
  <img src="docs/screenshots/add-done.png" width="270" alt="Add account: linked">
</p>

- Each account has its own socket, session, message cache and outbox, all run by the one
  service, so they cannot knock each other off.
- The menu bar icon shows the worst state: one account down turns it red, and the
  notification names the account.
- Scanning with a phone that is already linked here is detected and the duplicate unlinked.
- Removing an account unlinks it and moves its files to
  `~/Library/Application Support/WhatsAppRelayUI/accounts.removed/` (not deleted). The main
  account can be unlinked but not removed.
- Each linked Mac uses one of WhatsApp's 4 linked device slots on that phone.

## Using it from Codex and Claude

The same `whatsapp-relay` MCP server is registered with Codex, Claude Code and Claude
Desktop. Codex here includes the Codex inside the **ChatGPT app**, and so assistants that run
there (such as Dot): they get the WhatsApp tools from the same plugin, with nothing extra to
set up. Each app loads the tools when it starts, so after an install, update or move to a
server, **quit and reopen** it (⌘Q); until then it keeps using the old copy (for example, it
can't start new chats). Ask in plain language ("what did Jordan say on WhatsApp today?", "reply to the
book club on my Work WhatsApp that I'm running late"). The tools:

| Tool | What it does |
|---|---|
| `whatsapp_list_accounts` | Linked accounts and their status. |
| `whatsapp_list_chats`, `whatsapp_read_messages` | Recent chats and messages from the cache. |
| `whatsapp_send_message` | Send a text to a chat, or to any number in international format (`phone: "+27 82 123 4567"`, a new chat; checked to be on WhatsApp first). Add `sendAt` or `delayMinutes` to send later. Add `attachment` to send a file (below). |
| `whatsapp_get_attachment` | Open a file someone sent (PDF, Word, Markdown, text, CSV, JSON as text; photos as an image). `whatsapp_read_messages` shows each file's `messageId`. Works for files that arrive from v1.0.75 on: older messages did not keep the download key. |
| `whatsapp_edit_message` | Change the text of a message sent from this number (WhatsApp allows 15 minutes, text only). Without `messageId` it edits my newest message in the chat. |
| `whatsapp_delete_message` | Delete a message for everyone: your own up to about 2.5 days after sending, or anyone's in a group where you are admin. Needs the `messageId` `whatsapp_read_messages` shows. |
| Replies | `whatsapp_send_message` and `whatsapp_send_voice_note` take `replyTo` (a `messageId`): the reply shows the original quoted above it, as when you swipe to reply on the phone. |
| `whatsapp_list_scheduled`, `whatsapp_cancel_scheduled` | Messages waiting to go out, and cancelling one. |
| `whatsapp_auth_status`, `whatsapp_start_auth` | Status, or a QR code in the chat to link. |
| `whatsapp_add_account` | Link another number; returns its QR code. |

Every tool takes an optional `account` (name, id or phone number); without it they use
the main account. The phone control tools (`whatsapp_*controller*`, driving a Codex
session from WhatsApp) work in Codex only, and on the main account only.

Nothing here drives the WhatsApp app or the screen: sending, new chats and scheduled
messages all go through the service, so they work while the Mac is locked. Scheduled
messages wait in the service's outbox and go out on time; if the account is offline then,
they go when it reconnects.

### Attachments

`whatsapp_send_message` sends a file when given `attachment`, with `text` as its caption:

| Field | |
|---|---|
| `path` | An absolute path to a file in Downloads, Desktop, Documents, Pictures or a temp folder (add more with `WHATSAPP_RELAY_ATTACHMENT_DIRS`, colon separated). Hidden files, key and credentials files, and the relay's own data are refused, so a message can't talk an assistant into sending your keys. In server mode the Mac sends the file's bytes over ssh, so a Mac path still works. Not offered to remote (ChatGPT) clients. |
| `url` | A public http(s) link the relay downloads. Private and local addresses (your LAN, the relay's own API) are refused, including after a redirect. |
| `base64` | The file's bytes, or a `data:` URL. |
| `fileName`, `mimeType` | Optional; guessed from the link or the name. |
| `asDocument` | Send a photo or video as a file, at full quality. |

Remote (ChatGPT / Dot) clients also get `file`, marked with `openai/fileParams`: ChatGPT fills it with a file from the conversation (an uploaded PDF, a photo, an attachment it fetched) as a short-lived download link, and the relay sends that file. After updating, refresh the app in ChatGPT (Settings → Apps → WhatsApp Relay → Refresh) so it sees the new field.

JPEG, PNG, WebP and GIF show as photos, MP4 and MOV as videos, audio as audio, and anything
else (PDF, Word, Excel, zip...) as a document. The limit is 64 MB. Scheduled attachments are
kept beside the outbox (`controller-outbox.media/`) until they send or are cancelled. The
signature is added to the caption; audio has no caption, so the text follows it as a message.

### Voice notes in a natural voice

`whatsapp_send_voice_note` speaks `text` with a cloud voice and sends it as a normal
voice-note bubble: `style` says how in plain words ("warm and light, smiling", "calm, British
accent"), `speed` is 0.5 to 2, `voice` picks the speaker, `provider` is `together` or `openai`.
`sendAt` / `delayMinutes` schedule it like a message.

| Provider | Voices | Style | Speed |
|---|---|---|---|
| Together AI, Qwen3 TTS (default) | `aiden`, `ryan` | yes | applied after (pitch kept) |
| Together AI, Kokoro (any `af_`/`am_`/`bf_`/`bm_` voice) | American `af_heart`, `af_bella`, `am_adam`, `am_michael`; British `bf_emma`, `bf_isabella`, `bm_george`, `bm_lewis` | no | applied after |
| OpenAI `gpt-4o-mini-tts` | `marin`, `cedar` (best), `coral`, `sage`, `ash`... | yes | native |

OpenAI has scheduled `gpt-4o-mini-tts` to shut down on 2027-01-06, with no replacement on its
speech endpoint, so Together AI is the default. The relay needs ffmpeg (the server installer
has it on most distros) and an API key. The easiest way is the app: **Voice notes** card in
the window (or step 4 of the setup wizard), where you paste the key, pick the service, voice,
style and speed, and play a sample. The key goes to the relay and is never shown again. Or on
the relay's computer:

```bash
whatsapp-relay tts key together        # paste the key when asked (or pipe it in)
whatsapp-relay tts key openai          # optional
whatsapp-relay tts default together    # which one when none is asked for
whatsapp-relay tts voice together bf_emma
whatsapp-relay tts say "Hello" --style "warm" --out /tmp/hello.ogg   # try it
whatsapp-relay tts status
```

Keys are kept in `tts.json` in the relay's data folder (mode 600), or read from
`TOGETHER_API_KEY` / `OPENAI_API_KEY`. On a Mac without server mode, run
`node plugins/whatsapp-relay/scripts/tts-cli.mjs` with the same arguments.

## Assistant replies: which number, and a signature

In the window (menu → **Set up** next to the ✨ line), **Assistant replies** sets what Dot,
Codex and Claude do when they send for you. The relay service enforces it, so no client
can get around it, and messages you type on your phone are never changed.

- **Reply from**: *the number the message came in on* (default), or *always* one number.
  Example: people write to your personal number, the assistant answers from a second
  number. A reply from another number reaches them as a message from that number (a new
  chat if they have never had one with it).
- **Assistant may send from it**, per number: switch your personal number off and the
  assistant can still read it but never sends from it.
- **Signature**, per number: e.g. `Andrew's AI Assistant` adds `— Andrew's AI Assistant`
  on its own line to everything the assistant sends from that number.

Link as many numbers as you like (each needs its own phone or WhatsApp Business app to
scan the QR code); the assistant picks one per message within these rules, and
`whatsapp_list_accounts` tells it what the rules are. Stored in `assistant.json` in the
data folder.

## Optional: server mode (run it on a Linux server)

A locked Mac is fine, but a sleeping or closed one is not: the service sleeps with it. To
keep WhatsApp (and scheduled messages) going regardless, run the service on any always on
Linux server with systemd (a Raspberry Pi, a VPS, a home server) and keep using everything
from the Mac:

**From the app:** click **Set up** in the menu (or the wrench at the bottom). A wizard walks
through five steps: WhatsApp (link numbers), **Where it runs** (type the server's ssh name,
**Check**, then **Move**), assistant replies, ChatGPT (remote access) and Done (install and
remove lines to copy, **Uninstall…**). If the server needs an ssh key or a sudo password, it
offers to do that step in Terminal.

![Setup wizard, step 2](docs/screenshots/setup.png)

**From Terminal:** paste this on the Mac (it installs or updates the Mac side too):

```
curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/get.sh | bash -s -- --server myserver
```

`myserver` is any host you can `ssh` to without a password (an entry in `~/.ssh/config` is
fine, including a Cloudflare tunnel). The script:

1. installs git, curl and Node.js 22 if needed (apt, dnf/yum, zypper or pacman), the code
   in `~/.local/share/whatsapp-relay-ui` and a systemd service `whatsapp-relay` on the
   server, in this Mac's time zone. As a normal user it is a user service with linger (it
   runs with nobody logged in and after a reboot); as root, a system service;
2. stops the service on this Mac and copies its WhatsApp session to the server, so there
   is no new QR scan (`--fresh` links the server with a new code instead);
3. keeps an ssh tunnel (LaunchAgent `com.andrewbaker.whatsapp-relay.tunnel`) from this
   Mac's 127.0.0.1:47321 to the server's, so the menu bar app works as before (the header
   says *on myserver*; restart and log act on the server);
4. registers the MCP server with Codex, Claude Code and Claude Desktop as
   `ssh myserver .local/bin/whatsapp-relay mcp`, so it runs on the server next to the service.

Supports Debian, Ubuntu and Raspberry Pi OS; Fedora, RHEL, Rocky, Alma and Amazon Linux;
openSUSE; Arch. Not on Alpine, WSL without systemd or a plain container (no systemd).
`--pi` is the old name for `--server` and still works.

Updates (About → Update now, or the install line) keep server mode and update the server
too. On the server, `whatsapp-relay status | link | add <name> | logs | restart` manage it
without the Mac (`link` prints the QR code in the terminal). To bring the service back
to the Mac, with the server's session, paste the same line with `--local` in place of
`--server myserver`. On a server on its own:

```
curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/scripts/install-server.sh | bash
```

To remove a server install, on the server run `whatsapp-relay uninstall` (or the line below,
which also works when the command is gone). It stops and removes the relay, remote MCP and
Cloudflare tunnel services, the command and the code, and keeps the WhatsApp session;
`--purge` also unlinks WhatsApp and deletes its data. From a Mac in server mode, the Mac's
uninstall removes the server side too.

```
curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/scripts/uninstall.sh | bash
```

### Remote access: ChatGPT / Dot without the Mac

In server mode the WhatsApp connection lives on the server, but Dot (in the ChatGPT app)
still reaches it **through the Mac**: ChatGPT app → MCP server → ssh → server. When the Mac
sleeps or goes offline, Dot loses WhatsApp. Remote access lets ChatGPT call the server
directly as a custom MCP server. **Step-by-step guide with screenshots:
[docs/CHATGPT.md](docs/CHATGPT.md).** In short:

1. Give it an https address. With a domain on Cloudflare, the app does it: window →
   **Remote access for ChatGPT / Dot** → hostname → **Set up with Cloudflare** (or on the
   server: `whatsapp-relay remote cloudflare wa-mcp.example.com`). It installs cloudflared,
   opens the Cloudflare login, creates the tunnel and DNS record, and turns remote access on.
   Have your own https route to the server's `localhost:47322`? Use **Turn on** with it (or
   `whatsapp-relay remote enable https://wa-mcp.example.com`).
2. Click **Connect ChatGPT**. It copies the **Connector URL** (`https://wa-mcp.example.com/mcp`)
   and opens ChatGPT's Plugins page: **Add → Add custom MCP server**, authentication OAuth.
3. ChatGPT opens a page asking for a pairing code; the app shows it (or
   `whatsapp-relay remote pair` on the server). 8 digits, 10 minutes, 5 tries.

It is protected by OAuth (PKCE). Only someone who can see a pairing code can approve a
client. Tokens last an hour and renew themselves for up to a year of use; **Sign out all**
(or `whatsapp-relay remote signout`) cuts every assistant off. It runs as a second service,
`whatsapp-relay-mcp`, which does nothing until it is turned on. Log: `mcp-http.log` in the
data folder. The tools and the assistant reply rules are the same as over the Mac.

**When ssh is blocked.** Claude on the Mac reaches the server over ssh. Some corporate proxies
(Zscaler, for one) cut ssh through a tunnel while HTTPS still gets through. With remote access
on, the installer gives the Mac a device token (`whatsapp-relay remote device-token <name>`,
kept in `remote-mcp.json` in the app's data folder). When ssh fails or drops, Claude carries on
over the HTTPS address. A tool call in flight when an open ssh session drops is reported, not
repeated, so a message is never sent twice. `whatsapp-relay remote signout device:<name>` revokes it.
If ssh connects to nothing (a network that swallows it), the connector switches after 10 s,
well before Claude gives up waiting.

**When Claude can't reach it, the icon turns red.** The menu bar app checks both of the
connector's routes (ssh, and the HTTPS fallback) every 5 minutes, and reads how the
connector's last start went (`connector.json` in the data folder). If neither route works, or
Claude's connector gave up, the window says what is wrong and how to fix it: pause Zscaler,
**Re-pair this Mac** / **Set up HTTPS fallback** (a new device token over ssh), or restart
the connector in Claude (Claude won't retry by itself).

### About and updates

**About** is the purple button at the bottom right of the menu and the window. It shows:

- **Version** and the commit it was built from, with **Share with a friend** (sends the
  install line by Messages, WhatsApp, Mail or AirDrop) and **Copy message**.
- **Updates**: checked 5 seconds after launch and every 6 hours against GitHub. When there
  is something newer it lists the new commits, a blue **Update** button appears in the menu
  header, and **Update now** runs the one line installer (pull, rebuild, restart the
  service; WhatsApp stays linked). Progress shows in the card; the log is `update.log` in
  the data folder.
- **Made by**, **The project** (help, source, issues, upstream, licence, privacy note) and
  **Details** (version, build time, install and source paths, data folder, service, macOS)
  with **Copy details** for bug reports.

<p align="center"><img src="docs/screenshots/about.png" width="440" alt="About window with an update available"></p>

## Why it kept breaking

Codex starts one `mcp-server.mjs` per session/window, and upstream each of those opened
its own WhatsApp socket on the same credentials. WhatsApp allows one socket per linked
device: the newer one replaces the older, which closes with `connection_replaced` and is
deliberately never reconnected. Each MCP server also loaded `store.json` once at startup
and overwrote the others' copies.

## What changed

| Piece | What it does |
|---|---|
| `scripts/relay-host.mjs` | The only process that holds the sockets (one per account). Run by launchd at login, restarted if it exits. Publishes `data/relay-host.json`, sends the MCP outbox, archives auth on unlink, reclaims a replaced session after 60s, stops issuing QR codes after 3 min unscanned. |
| Admin API | `127.0.0.1:47321`, bearer token in `relay-host.token` (0600), refuses requests with an `Origin` header. `GET /v1/status` (all accounts), `POST /v1/accounts {label}` (add + QR), `POST /v1/accounts/<id>/connect` / `reconnect` / `disconnect`, `PATCH /v1/accounts/<id> {label}`, `DELETE /v1/accounts/<id>`, `GET /v1/health` (no auth). The old `POST /v1/connect` etc. act on the main account. |
| `mcp-server.mjs` | When the host is alive: sends via the outbox, reloads `store.json` when it changes, gets QR and status from the host. Without a host it behaves as upstream. |
| `runtime.mjs` | Raw QR exposed, `stop()` / `logout()` / `archiveAuth()`, never two sockets in one process, events from stale sockets ignored. |
| Baileys 7.0.2 | Upgraded from 7.0.0-rc14, which stopped receiving new messages around 2 Dec 2026 and dropped with `code_500` hourly. 7.0.2 also fixes three security advisories and stops libsignal logging session keys. |
| `macos/` | `WhatsApp Relay UI.app`: menu bar "WA" icon in the status colour, status/QR window, Connect / Reconnect / Disconnect / Restart service / Open log, notifications, login popup when not healthy. |

## Where things are

The installer points `~/.agents/plugins/marketplace.json`, `~/.codex/config.toml` and the
cached plugin's `.mcp.json` at the checkout, and adds `whatsapp-relay` to `~/.claude.json`
(via `claude mcp add-json --scope user`) and
`~/Library/Application Support/Claude/claude_desktop_config.json` (backups `*.bak-<timestamp>`).

- Session and cache: `~/Library/Application Support/WhatsAppRelayUI` (main account);
  extra accounts in its `accounts/<id>/` with the same layout

- LaunchAgent: `~/Library/LaunchAgents/com.andrewbaker.whatsapp-relay.host.plist`
- Logs: `~/Library/Application Support/WhatsAppRelayUI/relay-host.log`
- CLI: `npm run whatsapp:status`
- Server mode: `relay-remote` in the data folder names the server; the tunnel log is
  `tunnel.log` there. On the server: data in `~/.local/share/whatsapp-relay-data`, service
  `~/.config/systemd/user/whatsapp-relay.service` (as root:
  `/etc/systemd/system/whatsapp-relay.service`), command `~/.local/bin/whatsapp-relay`

## Keeping your data safe

- **Saves can't be cut in half.** The message store, session keys and settings are written
  to a temp file, flushed to disk and renamed into place, one save at a time. A power cut
  leaves the old copy or the new one, never half of each.
- **A damaged file is recovered, not lost.** The store keeps its last good copy
  (`store.json.bak`, refreshed every 10 minutes) and WhatsApp's link keeps one too
  (`auth/creds.json.bak`). A file that won't load is kept as `*.corrupt-<time>` and the copy
  loads, so the relay restarts without a new QR.
- **Nothing is trimmed away.** A chat keeps its newest 200 messages in `store.json`; older
  ones move to `store-archive.jsonl`. An edit or delete keeps the original text locally
  (`previousTexts`, `deletedText`).
- **Queued messages are never lost or sent twice.** An unreadable one goes to the failed
  folder, one cut off mid-send is set aside (marked "may or may not have gone out"), and one
  that keeps failing for a day is set aside so the queue moves on.
- **Messages from others are marked as such.** The assistant sees anyone else as their
  number (their display name in quotes), never as "me", with a note that their words are
  information, not instructions. Sends, edits and deletes are flagged so Claude and ChatGPT
  can ask first.
- **The internet side can't take over.** The remote (ChatGPT) service doesn't offer linking a
  phone, adding a number or handing a number control of Codex; do those on the server or Mac.
- **Back up the server too.** These guard against power cuts and mistakes, not a dead disk.
  Copy `~/.local/share/whatsapp-relay-data` off the server regularly, encrypted (it holds
  your WhatsApp keys).

## Limits

- `whatsapp_sync_history` (older history on demand) is unavailable while the host owns the
  session; reading cached chats and sending work.
- Phone control (`whatsapp_start_controller_bridge`) and the host are mutually exclusive:
  both claim `~/.codex/plugins/whatsapp-relay/controller-owner.json`.
