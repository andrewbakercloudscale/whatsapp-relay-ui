# Connect ChatGPT to your WhatsApp relay

This lets ChatGPT (and Dot in the ChatGPT app) read and send WhatsApp messages through your
relay **directly**, without your Mac being awake. It takes about 10 minutes the first time.

Example names are used throughout: `wa-mcp.example.com` stands for your own address.

## What you need

- The relay in **server mode** on an always-on Linux server (Raspberry Pi, VPS, home server).
  In the menu bar app: **Set up** → step 2 **Where it runs** → enter the server's ssh
  name → **Check** → **Move**. Or see [server mode](../README.md#optional-server-mode-run-it-on-a-linux-server).
- An **https address** that reaches the server. The easiest is a domain on a (free)
  Cloudflare account; step 1 sets the rest up for you.
- A ChatGPT plan that allows custom MCP servers (plugins).

## Step 1: give the relay a public https address

**With Cloudflare (recommended).** In the menu bar app: open the window → **Remote access
for ChatGPT / Dot** → type a hostname on your Cloudflare domain, e.g. `wa-mcp.example.com`
→ **Set up with Cloudflare**. Or on the server:

```
whatsapp-relay remote cloudflare wa-mcp.example.com
```

What happens:

1. cloudflared is installed on the server if it is missing.
2. A Cloudflare login opens in your browser: pick the domain and click **Authorize**.
   (If it did not open: **Open Cloudflare login again**.)
3. A tunnel named `whatsapp-relay` and a DNS record for the hostname are created, and a
   service `whatsapp-relay-cloudflared` keeps it running.
4. Remote access is turned on. The app shows the **Connector URL**,
   `https://wa-mcp.example.com/mcp`.

If the hostname already has a DNS record, add `--overwrite-dns` (command line) or delete
the record in Cloudflare first. To undo: `whatsapp-relay remote cloudflare --remove`.

**Already have an https address** that forwards to the server's `localhost:47322` (your own
tunnel, a reverse proxy)? In the app open **Already have an https address for port 47322?**,
enter it and click **Turn on**. Or: `whatsapp-relay remote enable https://wa-mcp.example.com`.

## Step 2: start the connection from the app

In **Remote access**, click **Connect ChatGPT**. The app copies the Connector URL, opens
ChatGPT's Plugins page, and will show the pairing code when ChatGPT asks for it. Keep the
app window open.

## Step 3: add the custom MCP server in ChatGPT

On [chatgpt.com/plugins](https://chatgpt.com/plugins) click **Add** (top right) →
**Add custom MCP server**.

![Plugins page, Add menu](chatgpt/01-plugins-add.jpg)

Fill in:

| Field | Value |
|---|---|
| Name | `WhatsApp Relay` |
| Description | anything, e.g. *Read and send WhatsApp messages through my relay* |
| Server URL | the Connector URL, e.g. `https://wa-mcp.example.com/mcp` (paste it, it is copied) |
| Authentication | **OAuth** |
| Advanced OAuth settings | leave alone: no client ID or secret, the relay registers ChatGPT itself |

![The custom MCP server form](chatgpt/02-form.jpg)

Scroll down, tick **I understand and want to continue** and click **Create as a plugin**.

![Risk acknowledgement and Create](chatgpt/03-create.jpg)

## Step 4: approve with the pairing code

ChatGPT opens a popup on your relay's address asking for a pairing code. Type the 8-digit
code the app shows and click **Allow**.

![The relay's approval page](chatgpt/04-pairing.jpg)

- The code is valid for 10 minutes and allows 5 tries. The app shows a new one when it runs out.
- No app at hand? On the server: `whatsapp-relay remote pair` prints a code. Making a new
  code stops the old one working (the app then says so).
- The popup did not appear? Allow popups for chatgpt.com, then in ChatGPT open the plugin
  → **Settings** → connect again.

When it works the app says **ChatGPT is connected** and the plugin is listed under
**Installed**:

![The installed plugin](chatgpt/05-plugin.jpg)

## Step 5: use it

In any chat type `@WhatsApp Relay` (or pick it under **+**) and ask, for example *is my
WhatsApp connected?* or *summarise my unread WhatsApp messages*.

![A chat using the relay](chatgpt/06-chat.jpg)

Messages ChatGPT sends follow the assistant reply
rules set in the app (which number, signature).

## Signing out and removing

- One assistant: **Sign out** next to it in Remote access (or `whatsapp-relay remote signout <client id>`).
- Everyone: **Sign out all** (or `whatsapp-relay remote signout`). They need a new pairing code.
- Turn remote access off: **Turn off** (or `whatsapp-relay remote disable`).
- In ChatGPT: Plugins → the plugin's **…** → **Uninstall**.
- The Cloudflare tunnel: `whatsapp-relay remote cloudflare --remove`, then delete the tunnel
  and DNS record in the Cloudflare dashboard if you no longer want them.
- Everything: **Set up** → Done → **Uninstall…** (on a server on its own: `whatsapp-relay uninstall`).

## Troubleshooting

| You see | Do this |
|---|---|
| *An app with this name already exists* | Use another name, or uninstall the old plugin first |
| *That code is wrong* / *used up* | Use the newest code in the app (a code expires after 10 minutes or 5 wrong tries); then connect again from the plugin's **Settings** in ChatGPT |
| ChatGPT cannot reach the server URL | Open `https://wa-mcp.example.com/.well-known/oauth-authorization-server` in a browser: it should show JSON. If not, check `systemctl --user status whatsapp-relay-mcp whatsapp-relay-cloudflared` on the server |
| Worked, then stopped | Check the server is on and the relay is connected (menu bar icon); the log is `mcp-http.log` in the server's data folder |

## Security

- Remote access uses OAuth with PKCE. Only someone who can see a pairing code (you, in the
  app or on the server) can approve a client.
- Tokens last an hour and renew themselves for up to a year of use. Sign out cuts them off at once.
- Nothing is reachable until you turn remote access on; the service listens only on the
  server's `localhost:47322`, and the tunnel is the only way in.
