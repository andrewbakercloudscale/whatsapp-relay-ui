#!/usr/bin/env bash
# Install the WhatsApp Relay UI host (always running launchd agent) and the menu bar
# admin app, and point Codex's whatsapp-relay plugin at this checkout.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: bash scripts/install-macos.sh [--no-codex] [--no-claude] [--no-migrate]
                                    [--server <ssh host> [--fresh] | --local] [--help]

  1. Copies auth + message cache from the old Codex install
     (~/.codex/plugins/whatsapp-relay) into this checkout's data dir, once.
     The originals are left in place.
  2. Installs a LaunchAgent that runs relay-host.mjs at login and restarts it
     if it ever exits (KeepAlive).
  3. Builds "WhatsApp Relay UI.app" into ~/Applications and starts it.
  4. Points Codex's whatsapp-relay plugin at this checkout (backups: *.bak-<ts>).
     Restart Codex afterwards.
  5. Adds the same MCP server to Claude Code (user scope) and Claude Desktop,
     if they are installed. Restart them afterwards.

  --no-codex    skip step 4
  --no-claude   skip step 5
  --no-migrate  skip step 1

Optional server mode: run the service on any Linux server with systemd (a
Raspberry Pi, a VPS, a home server), so WhatsApp keeps working while this Mac
sleeps or is locked:

  --server HOST install the service on HOST (an ssh host, e.g. myserver) with systemd,
                stop it here, copy this Mac's WhatsApp session to it (no new QR
                scan), and point the menu bar app (through an ssh tunnel), Codex,
                Claude Code and Claude Desktop at it. Later runs keep this mode.
  --fresh       with --server: do not copy the session; link the server with a QR code
  --local       go back to running the service on this Mac, copying the server's
                session back (unless --fresh)
  --pi HOST     old name for --server
USAGE
}

readonly REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly PLUGIN_DIR="${REPO_ROOT}/plugins/whatsapp-relay"
# Outside the checkout and outside ~/Desktop and ~/Documents: macOS asks for folder
# access there, and asks again after every rebuild of an ad-hoc signed app.
readonly DATA_DIR="${WA_RELAY_DATA_DIR:-${HOME}/Library/Application Support/WhatsAppRelayUI}"
readonly OLD_PLUGIN_DIR="${HOME}/.codex/plugins/whatsapp-relay/plugins/whatsapp-relay"
readonly LABEL="com.andrewbaker.whatsapp-relay.host"
readonly PLIST="${HOME}/Library/LaunchAgents/${LABEL}.plist"
readonly APP_DIR="${HOME}/Applications/WhatsApp Relay UI.app"
# The app's name before it became WhatsApp Relay UI; removed on update.
readonly OLD_APP_DIR="${HOME}/Applications/WhatsApp Relay.app"
readonly PORT="47321"
readonly REPO_SLUG="andrewbakercloudscale/whatsapp-relay-ui"
# Server mode: the ssh host is kept here, so updates stay in that mode.
readonly REMOTE_FILE="${DATA_DIR}/relay-remote"
readonly TUNNEL_LABEL="com.andrewbaker.whatsapp-relay.tunnel"
readonly TUNNEL_PLIST="${HOME}/Library/LaunchAgents/${TUNNEL_LABEL}.plist"
# ssh run by launchd, the app and Claude Desktop needs Homebrew tools (cloudflared) too.
readonly SSH_PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
REMOTE=""
readonly STAMP="$(date +%Y%m%d-%H%M%S)"

log() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
remote_cmd() { printf '.local/bin/whatsapp-relay %s' "$*"; }
# stdin stays out of ssh: under `curl ... | bash` it is the script itself.
server_ssh() { PATH="${SSH_PATH}" ssh -o BatchMode=yes -o ConnectTimeout=30 "${REMOTE}" "$@" </dev/null; }
server_ssh_stdin() { PATH="${SSH_PATH}" ssh -o BatchMode=yes -o ConnectTimeout=30 "${REMOTE}" "$@"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

find_node() {
  local candidate
  for candidate in /opt/homebrew/opt/node@20/bin/node /opt/homebrew/bin/node /usr/local/bin/node "$(command -v node || true)"; do
    if [[ -n "${candidate}" && -x "${candidate}" ]]; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  return 1
}

# Where an earlier install keeps its live session: the running agent's data dir
# (another checkout of this repo), else the original Codex plugin install.
migration_source() {
  local current=""
  if [[ -f "${PLIST}" ]]; then
    current="$(/usr/libexec/PlistBuddy -c "Print :EnvironmentVariables:WHATSAPP_RELAY_DATA_DIR" "${PLIST}" 2>/dev/null || true)"
  fi
  if [[ -n "${current}" && "${current}" != "${DATA_DIR}" && -f "${current}/auth/creds.json" ]]; then
    printf '%s' "${current}"
  elif [[ -f "${OLD_PLUGIN_DIR}/data/auth/creds.json" ]]; then
    printf '%s' "${OLD_PLUGIN_DIR}/data"
  fi
}

migrate_data() {
  mkdir -p "${DATA_DIR}"
  if [[ -f "${DATA_DIR}/auth/creds.json" ]]; then
    log "Data dir already has credentials; not migrating."
    return 0
  fi
  local source
  source="$(migration_source)"
  if [[ -z "${source}" ]]; then
    log "No earlier install found; you will link with a QR code."
    return 0
  fi
  # Stop the running service first: two processes on one session fight, and its
  # files must not change while they are copied.
  launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
  log "Copying auth + cache from ${source} (originals kept)"
  # Whatever is here already is set aside, never deleted.
  if [[ -e "${DATA_DIR}/auth" ]]; then mv "${DATA_DIR}/auth" "${DATA_DIR}/auth.replaced-${STAMP}"; fi
  cp -Rp "${source}/auth" "${DATA_DIR}/auth"
  local file
  for file in store.json controller-config.json controller-state.json relay-host.token; do
    if [[ -f "${source}/${file}" ]]; then
      if [[ -f "${DATA_DIR}/${file}" ]]; then cp -p "${DATA_DIR}/${file}" "${DATA_DIR}/${file}.bak-${STAMP}"; fi
      cp -p "${source}/${file}" "${DATA_DIR}/${file}"
    fi
  done

  # A previous install of this repo: leave a link in its place, so MCP servers
  # Codex already started with the old path still find the running service
  # instead of opening a second WhatsApp connection.
  if [[ "${source}" != "${OLD_PLUGIN_DIR}/data" ]]; then
    mv "${source}" "${source}.moved-${STAMP}"
    ln -s "${DATA_DIR}" "${source}"
    log "Old data dir kept at ${source}.moved-${STAMP}; ${source} now links to ${DATA_DIR}"
  fi
}

install_agent() {
  local node="$1"
  log "Installing LaunchAgent ${LABEL}"
  mkdir -p "$(dirname "${PLIST}")"
  cat > "${PLIST}" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${node}</string>
    <string>${PLUGIN_DIR}/scripts/relay-host.mjs</string>
  </array>
  <key>WorkingDirectory</key><string>${REPO_ROOT}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>WHATSAPP_RELAY_DATA_DIR</key><string>${DATA_DIR}</string>
    <key>WHATSAPP_LOG_LEVEL</key><string>fatal</string>
    <key>WHATSAPP_RELAY_HOST_PORT</key><string>${PORT}</string>
    <key>PATH</key><string>$(dirname "${node}"):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>${DATA_DIR}/relay-host.log</string>
  <key>StandardErrorPath</key><string>${DATA_DIR}/relay-host.log</string>
</dict>
</plist>
PLIST_EOF
  plutil -lint "${PLIST}" >/dev/null
  # Same sensitivity as the auth dir beside it.
  touch "${DATA_DIR}/relay-host.log"
  chmod 600 "${DATA_DIR}/relay-host.log"
  launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
  # bootout returns before the job is gone; bootstrapping too early fails with EIO.
  local attempt
  for attempt in $(seq 1 30); do
    launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1 || break
    sleep 0.5
  done
  launchctl bootstrap "gui/$(id -u)" "${PLIST}"
}

make_icon() {
  local out="$1" work
  work="$(mktemp -d "${TMPDIR:-/tmp}/wa-relay-icon.XXXXXX")"
  if swift "${REPO_ROOT}/macos/scripts/make-icon.swift" "${work}/icon.png" 2>/dev/null; then
    mkdir -p "${work}/AppIcon.iconset"
    local size
    for size in 16 32 128 256 512; do
      sips -z "${size}" "${size}" "${work}/icon.png" --out "${work}/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
      sips -z $((size * 2)) $((size * 2)) "${work}/icon.png" --out "${work}/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "${work}/AppIcon.iconset" -o "${out}" || log "iconutil failed; app keeps the generic icon"
  else
    log "Icon render failed; app keeps the generic icon"
  fi
  rm -rf "${work}"
}

build_app() {
  log "Building menu bar app"
  (cd "${REPO_ROOT}/macos" && swift build -c release >/dev/null)
  local binary="${REPO_ROOT}/macos/.build/release/WhatsAppRelayUI"
  [[ -x "${binary}" ]] || die "Swift build produced no binary at ${binary}"

  pkill -x WhatsAppRelayUI 2>/dev/null || true
  pkill -x WhatsAppRelayBar 2>/dev/null || true
  rm -rf "${APP_DIR}" "${OLD_APP_DIR}"
  mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"
  cp "${binary}" "${APP_DIR}/Contents/MacOS/WhatsAppRelayUI"
  make_icon "${APP_DIR}/Contents/Resources/AppIcon.icns"

  local version commit
  version="1.0.$(git -C "${REPO_ROOT}" rev-list --count HEAD 2>/dev/null || echo 0)"
  commit="$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || echo local)"
  cat > "${APP_DIR}/Contents/Info.plist" <<INFO_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>WhatsApp Relay UI</string>
  <key>CFBundleDisplayName</key><string>WhatsApp Relay UI</string>
  <key>CFBundleIdentifier</key><string>com.andrewbaker.whatsapp-relay.bar</string>
  <key>CFBundleExecutable</key><string>WhatsAppRelayUI</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${version}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>WARelayCommit</key><string>${commit}</string>
  <key>WARelaySource</key><string>${REPO_ROOT}</string>
  <key>WARelayBuilt</key><string>$(date -u +%Y-%m-%dT%H:%M:%SZ)</string>
  <key>CFBundleVersion</key><string>${STAMP}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>WhatsApp Relay UI connects to your relay server over your home network when it is on the same network.</string>
  <key>NSBonjourServices</key><array><string>_ssh._tcp</string></array>
  <key>WARelayDataDir</key><string>${DATA_DIR}</string>
  <key>WARelayLaunchdLabel</key><string>${LABEL}</string>
  <key>WARelayPort</key><string>${PORT}</string>
  <key>WARelayRemote</key><string>${REMOTE}</string>
  <key>WARelayTunnelLabel</key><string>${TUNNEL_LABEL}</string>
</dict>
</plist>
INFO_EOF
  codesign --force --sign - "${APP_DIR}" >/dev/null 2>&1 || log "codesign failed (app still runs unsigned)"
  open "${APP_DIR}"
}

write_mcp_json() {
  local node="$1" target="$2"
  [[ -f "${target}" ]] && cp -p "${target}" "${target}.bak-${STAMP}"
  "${node}" -e '
    const [file, server] = process.argv.slice(1);
    const data = { mcpServers: { "whatsapp-relay": JSON.parse(server) } };
    require("fs").writeFileSync(file, JSON.stringify(data, null, 2) + "\n");
  ' "${target}" "$(mcp_server_json "${node}")"
}

repoint_codex() {
  local node="$1"
  log "Pointing Codex's whatsapp-relay plugin at ${PLUGIN_DIR}"
  write_mcp_json "${node}" "${PLUGIN_DIR}/.mcp.json"

  local cached
  for cached in "${HOME}"/.codex/plugins/cache/personal/whatsapp-relay/*/.mcp.json; do
    [[ -f "${cached}" ]] && write_mcp_json "${node}" "${cached}"
  done

  register_codex_plugin "${node}"
}

# Codex finds the plugin through a local "personal" marketplace rooted at $HOME
# (~/.agents/plugins/marketplace.json), enabled in ~/.codex/config.toml. On a new Mac
# neither exists yet: create or update both, so Codex lists the plugin after a restart.
register_codex_plugin() {
  local node="$1"
  local marketplace="${HOME}/.agents/plugins/marketplace.json"
  local config="${HOME}/.codex/config.toml"
  local rel="./${PLUGIN_DIR#"${HOME}/"}"

  mkdir -p "$(dirname "${marketplace}")"
  [[ -f "${marketplace}" ]] && cp -p "${marketplace}" "${marketplace}.bak-${STAMP}"
  "${node}" -e '
    const fs = require("fs");
    const [file, rel] = process.argv.slice(1);
    const data = fs.existsSync(file)
      ? JSON.parse(fs.readFileSync(file, "utf8"))
      : { name: "personal", interface: { displayName: "Personal" }, plugins: [] };
    data.plugins ??= [];
    let plugin = data.plugins.find((p) => p.name === "whatsapp-relay");
    if (!plugin) {
      plugin = {
        name: "whatsapp-relay",
        source: { source: "local", path: rel },
        policy: { installation: "AVAILABLE", authentication: "ON_USE" },
        category: "Productivity",
      };
      data.plugins.push(plugin);
    }
    plugin.source = { ...(plugin.source ?? {}), source: "local", path: rel };
    fs.writeFileSync(file, JSON.stringify(data, null, 2) + "\n");
  ' "${marketplace}" "${rel}"

  local market_name
  market_name="$("${node}" -p 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).name || "personal"' "${marketplace}")"

  mkdir -p "$(dirname "${config}")"
  [[ -f "${config}" ]] && cp -p "${config}" "${config}.bak-${STAMP}"
  touch "${config}"
  if ! grep -Fq "[marketplaces.${market_name}]" "${config}"; then
    log "Registering the ${market_name} plugin marketplace with Codex"
    printf '\n[marketplaces.%s]\nsource_type = "local"\nsource = "%s"\n' "${market_name}" "${HOME}" >> "${config}"
  fi
  if ! grep -Fq "[plugins.\"whatsapp-relay@${market_name}\"]" "${config}"; then
    log "Enabling the whatsapp-relay plugin in Codex"
    printf '\n[plugins."whatsapp-relay@%s"]\nenabled = true\n' "${market_name}" >> "${config}"
  fi
}

# Anthropic clients speak the same stdio MCP protocol, so they run the same server;
# it talks to the one relay host, so several clients never fight over the socket.
# In server mode the MCP server runs on the server, next to the service and its files, over ssh.
# A small local proxy sits in front of ssh so an attachment path on this Mac still works:
# it sends the file's bytes instead of a path the server cannot see. When ssh is blocked
# (Zscaler cuts ssh through a tunnel), it carries on over the server's HTTPS address with
# the device token in remote-mcp.json (fetch_device_token), if remote access is on.
mcp_server_json() {
  local node="$1"
  "${node}" -e '
    const [node, script, proxy, dataDir, remote, remoteCmd, sshPath] = process.argv.slice(1);
    const fallback = ["--fallback", dataDir + "/remote-mcp.json"];
    const ssh = ["/usr/bin/ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=30", "-o", "ServerAliveInterval=30", remote, remoteCmd];
    const server = remote
      ? { type: "stdio", command: node, args: [proxy, ...fallback, ...ssh], env: { PATH: sshPath } }
      : { type: "stdio", command: node, args: [script], env: { WHATSAPP_RELAY_DATA_DIR: dataDir } };
    process.stdout.write(JSON.stringify(server));
  ' "${node}" "${PLUGIN_DIR}/scripts/mcp-server.mjs" "${PLUGIN_DIR}/scripts/mcp-ssh-proxy.mjs" \
    "${DATA_DIR}" "${REMOTE}" "$(remote_cmd mcp)" "${SSH_PATH}"
}

register_claude() {
  local node="$1" server claude_bin
  server="$(mcp_server_json "${node}")"

  claude_bin="$(command -v claude || true)"
  [[ -z "${claude_bin}" && -x "${HOME}/.local/bin/claude" ]] && claude_bin="${HOME}/.local/bin/claude"
  if [[ -n "${claude_bin}" ]]; then
    log "Adding whatsapp-relay to Claude Code (user scope)"
    (cd / && "${claude_bin}" mcp remove --scope user whatsapp-relay >/dev/null 2>&1 || true)
    (cd / && "${claude_bin}" mcp add-json --scope user whatsapp-relay "${server}" >/dev/null) \
      || log "Could not add it to Claude Code; run: claude mcp add-json --scope user whatsapp-relay '${server}'"
  fi

  local desktop="${HOME}/Library/Application Support/Claude/claude_desktop_config.json"
  if [[ -d "$(dirname "${desktop}")" ]]; then
    log "Adding whatsapp-relay to Claude Desktop"
    [[ -f "${desktop}" ]] && cp -p "${desktop}" "${desktop}.bak-${STAMP}"
    "${node}" -e '
      const fs = require("fs");
      const [file, server] = process.argv.slice(1);
      const data = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, "utf8") || "{}") : {};
      const { type, ...entry } = JSON.parse(server);
      data.mcpServers = { ...(data.mcpServers ?? {}), "whatsapp-relay": entry };
      fs.writeFileSync(file, JSON.stringify(data, null, 2) + "\n");
    ' "${desktop}" "${server}"
  fi
}

stop_local_agent() {
  launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
  # Gone from LaunchAgents too, or it starts again at the next login.
  rm -f "${PLIST}"
}

stop_tunnel() {
  launchctl bootout "gui/$(id -u)/${TUNNEL_LABEL}" 2>/dev/null || true
  rm -f "${TUNNEL_PLIST}"
}

# Files that belong to one running service, not to the WhatsApp session.
readonly SESSION_EXCLUDES=(--exclude=./relay-host.log --exclude=./relay-host.json --exclude=./relay-host.token
  --exclude=./relay-remote --exclude=./update.log --exclude='./*.bak-*' --exclude=./relay-host.pi.log --exclude=./relay-host.server.log)

setup_server() {
  local copy_session="$1"
  log "Checking ssh to ${REMOTE}"
  server_ssh true || die "cannot ssh to ${REMOTE} without a password. Check: ssh ${REMOTE}"

  log "Installing the relay service on ${REMOTE}"
  local tz tty_flag=()
  tz="$(readlink /etc/localtime | sed 's#.*/zoneinfo/##')"
  PATH="${SSH_PATH}" scp -q -o BatchMode=yes "${REPO_ROOT}/scripts/install-server.sh" "${REMOTE}:/tmp/whatsapp-relay-install-server.sh"
  # A terminal lets the server ask for its sudo password (first install only), also when
  # this script itself came through `curl ... | bash`.
  local input=/dev/null
  if [[ -t 1 ]] && { : </dev/tty; } 2>/dev/null; then
    tty_flag=(-t)
    input=/dev/tty
  fi
  PATH="${SSH_PATH}" ssh ${tty_flag[@]+"${tty_flag[@]}"} -o ConnectTimeout=30 "${REMOTE}" \
    "bash /tmp/whatsapp-relay-install-server.sh --no-link --tz '${tz}'; rc=\$?; rm -f /tmp/whatsapp-relay-install-server.sh; exit \$rc" \
    <"${input}" || die "the install on ${REMOTE} failed (see above)"

  # Never two services on one WhatsApp session.
  stop_local_agent

  local remote_data
  remote_data="$(server_ssh "$(remote_cmd datadir)")"
  if (( copy_session )) && [[ -f "${DATA_DIR}/auth/creds.json" ]] \
      && ! server_ssh "test -f '${remote_data}/auth/creds.json'"; then
    log "Copying this Mac's WhatsApp session to ${REMOTE} (no new QR scan; the Mac keeps its copy)"
    server_ssh "$(remote_cmd stop)"
    # The server may have message history of its own (logged out, not new): keep a copy.
    server_ssh "if [ -f '${remote_data}/store.json' ]; then cp -a '${remote_data}' '${remote_data}.bak-${STAMP}'; fi"
    COPYFILE_DISABLE=1 tar -czf - --no-mac-metadata -C "${DATA_DIR}" "${SESSION_EXCLUDES[@]}" . \
      | server_ssh_stdin "tar -xzf - --warning=no-unknown-keyword -C '${remote_data}' && chmod -R go-rwx '${remote_data}'"
    server_ssh "$(remote_cmd start)"
  fi

  mkdir -p "${DATA_DIR}"
  server_ssh "$(remote_cmd token)" > "${DATA_DIR}/relay-host.token.new"
  [[ -s "${DATA_DIR}/relay-host.token.new" ]] || die "could not read the server's admin token"
  mv "${DATA_DIR}/relay-host.token.new" "${DATA_DIR}/relay-host.token"
  chmod 600 "${DATA_DIR}/relay-host.token"
  printf '%s\n' "${REMOTE}" > "${REMOTE_FILE}"
  fetch_device_token
  install_tunnel
}

# A device token for the MCP proxy's HTTPS fallback, when the server has remote access on.
fetch_device_token() {
  local name json
  name="mac-$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
  if json="$(server_ssh "$(remote_cmd remote device-token "${name}" --json)" 2>/dev/null)" \
      && [[ "${json}" == *'"token"'* ]]; then
    ( umask 077; printf '%s\n' "${json}" > "${DATA_DIR}/remote-mcp.json" )
    log "Claude keeps working over HTTPS when ssh is blocked (device token ${name})"
  elif [[ ! -f "${DATA_DIR}/remote-mcp.json" ]]; then
    log "No HTTPS fallback for Claude (remote access is off on the server); it uses ssh only"
  fi
}

# The menu bar app talks to 127.0.0.1:47321 as always; launchd keeps an ssh tunnel
# from there to the server's admin API (which itself listens on the server's 127.0.0.1 only).
install_tunnel() {
  log "Installing ssh tunnel ${TUNNEL_LABEL} to ${REMOTE}"
  cat > "${TUNNEL_PLIST}" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${TUNNEL_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/ssh</string>
    <string>-N</string>
    <string>-o</string><string>BatchMode=yes</string>
    <string>-o</string><string>ExitOnForwardFailure=yes</string>
    <string>-o</string><string>ServerAliveInterval=15</string>
    <string>-o</string><string>ServerAliveCountMax=3</string>
    <string>-o</string><string>ConnectTimeout=30</string>
    <string>-L</string><string>127.0.0.1:${PORT}:127.0.0.1:${PORT}</string>
    <string>${REMOTE}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>${SSH_PATH}</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>${DATA_DIR}/tunnel.log</string>
  <key>StandardErrorPath</key><string>${DATA_DIR}/tunnel.log</string>
</dict>
</plist>
PLIST_EOF
  plutil -lint "${TUNNEL_PLIST}" >/dev/null
  launchctl bootout "gui/$(id -u)/${TUNNEL_LABEL}" 2>/dev/null || true
  local attempt
  for attempt in $(seq 1 30); do
    launchctl print "gui/$(id -u)/${TUNNEL_LABEL}" >/dev/null 2>&1 || break
    sleep 0.5
  done
  launchctl bootstrap "gui/$(id -u)" "${TUNNEL_PLIST}"
}

# Back from the server: stop it there and bring its (newer) session home.
leave_server() {
  local old="$1" copy_session="$2"
  REMOTE="${old}"
  log "Leaving server mode (${old})"
  stop_tunnel
  if server_ssh true 2>/dev/null; then
    server_ssh "$(remote_cmd disable)" || true
    local remote_data
    remote_data="$(server_ssh "$(remote_cmd datadir)")"
    if (( copy_session )) && server_ssh "test -f '${remote_data}/auth/creds.json'"; then
      log "Copying the server's WhatsApp session back (this Mac's old copy: ${DATA_DIR}.bak-${STAMP})"
      [[ -d "${DATA_DIR}" ]] && cp -Rp "${DATA_DIR}" "${DATA_DIR}.bak-${STAMP}"
      mkdir -p "${DATA_DIR}"
      server_ssh "tar -czf - -C '${remote_data}' $(printf '%q ' "${SESSION_EXCLUDES[@]}") ." | tar -xzf - -C "${DATA_DIR}"
    fi
  else
    log "WARNING: ${old} is not reachable; stop it there yourself (whatsapp-relay disable) before it fights this Mac for the session"
  fi
  rm -f "${REMOTE_FILE}"
  REMOTE=""
}

wait_for_host() {
  local attempt
  for attempt in $(seq 1 45); do
    if curl -fsS "http://127.0.0.1:${PORT}/v1/health" >/dev/null 2>&1; then
      log "Relay host is up on 127.0.0.1:${PORT}"
      return 0
    fi
    sleep 1
  done
  if [[ -n "${REMOTE}" ]]; then
    if grep -q "Operation not permitted" "${DATA_DIR}/tunnel.log" 2>/dev/null; then
      warn "The tunnel runs as a background job, and macOS blocks those from Desktop, Documents and Downloads."
      warn "Your ssh config for ${REMOTE} reads a file there (see tunnel.log); move it elsewhere, e.g. ~/.ssh or ~/.cloudflared."
    fi
    # The background tunnel may be held up by macOS's Local Network permission; the app runs
    # its own tunnel when it opens, so carry on and let it connect.
    warn "The relay on ${REMOTE} did not answer through the background tunnel yet; the app will connect it."
    warn "If it stays down, click Grant permission in the app, or see ${DATA_DIR}/tunnel.log and: ssh ${REMOTE} $(remote_cmd logs)"
    return 0
  fi
  die "Relay host did not answer on port ${PORT}; see ${DATA_DIR}/relay-host.log"
}

main() {
  local do_codex=1 do_claude=1 do_migrate=1 copy_session=1 want_server="" want_local=0
  while (( $# )); do
    case "$1" in
      --no-codex) do_codex=0 ;;
      --no-claude) do_claude=0 ;;
      --no-migrate) do_migrate=0 ;;
      --server|--pi) want_server="${2:-}"; [[ -n "${want_server}" && "${want_server}" != -* ]] || die "$1 needs an ssh host, e.g. $1 myserver"; shift ;;
      --fresh) copy_session=0 ;;
      --local) want_local=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage; die "unknown option $1" ;;
    esac
    shift
  done
  [[ -n "${want_server}" ]] && (( want_local )) && die "--server and --local together make no sense"

  local node current_remote=""
  node="$(find_node)" || die "node not found"
  [[ -d "${REPO_ROOT}/node_modules" ]] || (cd "${REPO_ROOT}" && npm ci)
  [[ -f "${REMOTE_FILE}" ]] && current_remote="$(head -1 "${REMOTE_FILE}")"

  if (( want_local )) && [[ -n "${current_remote}" ]]; then
    leave_server "${current_remote}" "${copy_session}"
  elif [[ -n "${want_server}" ]]; then
    [[ -n "${current_remote}" && "${current_remote}" != "${want_server}" ]] && leave_server "${current_remote}" 0
    REMOTE="${want_server}"
  elif [[ -n "${current_remote}" ]]; then
    REMOTE="${current_remote}"
    copy_session=0
  fi

  if [[ -n "${REMOTE}" ]]; then
    setup_server "${copy_session}"
  else
    stop_tunnel
    (( do_migrate )) && migrate_data
    install_agent "${node}"
  fi
  wait_for_host
  build_app
  (( do_codex )) && repoint_codex "${node}"
  (( do_claude )) && register_claude "${node}"

  [[ -n "${REMOTE}" ]] && log "The relay runs on ${REMOTE}. Back to this Mac: bash scripts/install-macos.sh --local"
  log "Done. Quit and reopen the ChatGPT app (Codex, and assistants like Dot that run in it), Claude Code and Claude Desktop so they load whatsapp-relay."
}

main "$@"
