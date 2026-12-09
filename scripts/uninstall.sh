#!/usr/bin/env bash
# Removes WhatsApp Relay UI from this Mac (and from the server, in server mode), or, run
# on a Linux server, the server install (services, Cloudflare tunnel service, command, code):
#
#     curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/scripts/uninstall.sh | bash
#
# By default the WhatsApp session and message cache are kept, so reinstalling needs no
# new QR scan. --purge unlinks WhatsApp (the device disappears from the phone's Linked
# Devices) and deletes that data too.
set -euo pipefail

readonly LABEL="com.andrewbaker.whatsapp-relay.host"
readonly TUNNEL_LABEL="com.andrewbaker.whatsapp-relay.tunnel"
readonly AGENTS="${HOME}/Library/LaunchAgents"
readonly CHECKOUT="${WA_RELAY_DIR:-${HOME}/.local/share/whatsapp-relay-ui}"
readonly DATA_DIR="${WA_RELAY_DATA_DIR:-${HOME}/Library/Application Support/WhatsAppRelayUI}"
readonly APPS=("${HOME}/Applications/WhatsApp Relay UI.app" "${HOME}/Applications/WhatsApp Relay.app")
readonly CODEX_CONFIG="${HOME}/.codex/config.toml"
readonly MARKETPLACE="${HOME}/.agents/plugins/marketplace.json"
readonly CLAUDE_DESKTOP="${HOME}/Library/Application Support/Claude/claude_desktop_config.json"
readonly PORT="47321"
readonly SSH_PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
readonly STAMP="$(date +%Y%m%d-%H%M%S)"

log() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<USAGE
On a Mac: removes the service, the server service (in server mode), the menu bar app, the
checkout and its registration with Codex (and so the ChatGPT app), Claude Code and Claude Desktop.
On a Linux server: removes the services (relay, remote MCP, Cloudflare tunnel), the
whatsapp-relay command and the checkout.

usage: uninstall.sh [--purge] [--yes]

  --purge   also unlink WhatsApp and delete the session and message cache
            (the Mac's data folder, and the server's ~/.local/share/whatsapp-relay-data);
            asks first unless --yes
  --yes     do not ask before --purge
USAGE
}

find_node() {
  local c
  for c in /opt/homebrew/opt/node@20/bin/node /opt/homebrew/bin/node /usr/local/bin/node "$(command -v node || true)"; do
    if [[ -n "${c}" && -x "${c}" ]]; then printf '%s' "${c}"; return 0; fi
  done
  return 1
}

backup() { if [[ -f "$1" ]]; then cp -p "$1" "$1.bak-${STAMP}"; fi; }

# Under `curl ... | bash` stdin is this script: keep it away from ssh.
remote_ssh() { PATH="${SSH_PATH}" ssh -o BatchMode=yes -o ConnectTimeout=30 "$1" "$2" </dev/null; }

unlink_accounts() {
  local token node ids id
  token="$(cat "${DATA_DIR}/relay-host.token" 2>/dev/null || true)"
  node="$(find_node || true)"
  [[ -n "${token}" && -n "${node}" ]] || { warn "Cannot reach the service to unlink; remove the device on your phone (Settings → Linked Devices)."; return 0; }
  ids="$(curl -fsS -m 10 -H "Authorization: Bearer ${token}" "http://127.0.0.1:${PORT}/v1/status" 2>/dev/null \
    | "${node}" -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{for(const a of JSON.parse(s).accounts??[])if(a.hasCreds)console.log(a.id)}catch{}})' || true)"
  if [[ -z "${ids}" ]]; then
    warn "No linked accounts answered; if the device is still on your phone, remove it in Settings → Linked Devices."
    return 0
  fi
  for id in ${ids}; do
    log "Unlinking WhatsApp account ${id}"
    curl -fsS -m 30 -X POST -H "Authorization: Bearer ${token}" "http://127.0.0.1:${PORT}/v1/accounts/${id}/disconnect" >/dev/null \
      || warn "Could not unlink ${id}; remove it on your phone (Settings → Linked Devices)."
  done
}

# Shell run on the server (over ssh from the Mac, or directly on a server on its own):
# the services, their units, the Cloudflare tunnel service and config, the command and the
# checkout; with purge 1 the WhatsApp data too. The tunnel and DNS record in Cloudflare stay.
server_cleanup() {
  local cmd='if [ "$(id -u)" = 0 ]; then sc="systemctl"; unit=/etc/systemd/system/whatsapp-relay.service
else sc="systemctl --user"; unit=~/.config/systemd/user/whatsapp-relay.service
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"; fi
$sc disable --now whatsapp-relay.service whatsapp-relay-mcp.service whatsapp-relay-cloudflared.service 2>/dev/null || true
rm -f "$unit" "${unit%.service}-mcp.service" "${unit%.service}-cloudflared.service" ~/.cloudflared/whatsapp-relay.yml ~/.local/bin/whatsapp-relay
$sc daemon-reload 2>/dev/null || true
rm -rf ~/.local/share/whatsapp-relay-ui
echo "==> Removed the whatsapp-relay services, the command and the checkout"
if [ -f ~/.cloudflared/cert.pem ] && command -v cloudflared >/dev/null; then
  echo "==> The Cloudflare tunnel \"whatsapp-relay\" and its DNS record are still in Cloudflare: cloudflared tunnel delete -f whatsapp-relay, then delete the DNS record in the dashboard"
fi'
  if [[ "$1" == 1 ]]; then cmd+=$'\nrm -rf ~/.local/share/whatsapp-relay-data; echo "==> Deleted ~/.local/share/whatsapp-relay-data"'
  else cmd+=$'\necho "==> Kept the WhatsApp session in ~/.local/share/whatsapp-relay-data (reinstall needs no QR; --purge deletes it)"'; fi
  printf '%s' "${cmd}"
}

remove_server() {
  local host="$1" purge="$2"
  log "Removing the relay service from ${host}"
  remote_ssh "${host}" "$(server_cleanup "${purge}")" \
    || warn "Could not reach ${host}. On the server run: curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/scripts/uninstall.sh | bash"
}

# A Linux server on its own (installed with install-server.sh): unlink if purging, then clean up.
uninstall_linux() {
  local purge="$1" data="${WA_RELAY_DATA_DIR:-${HOME}/.local/share/whatsapp-relay-data}" token ids id
  if (( purge )); then
    token="$(cat "${data}/relay-host.token" 2>/dev/null || true)"
    ids=""
    if [[ -n "${token}" ]] && command -v node >/dev/null; then
      ids="$(curl -fsS -m 10 -H "Authorization: Bearer ${token}" "http://127.0.0.1:${PORT}/v1/status" 2>/dev/null \
        | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{for(const a of JSON.parse(s).accounts??[])if(a.hasCreds)console.log(a.id)}catch{}})' || true)"
    fi
    [[ -n "${ids}" ]] || warn "No linked accounts answered; if the device is still on your phone, remove it in Settings → Linked Devices."
    for id in ${ids}; do
      log "Unlinking WhatsApp account ${id}"
      curl -fsS -m 30 -X POST -H "Authorization: Bearer ${token}" "http://127.0.0.1:${PORT}/v1/accounts/${id}/disconnect" >/dev/null \
        || warn "Could not unlink ${id}; remove it on your phone (Settings → Linked Devices)."
    done
  fi
  bash -c "$(server_cleanup "${purge}")"
  log "Done. On the Mac, if it used this server: Set up → Done → Uninstall, or run this script there."
}

remove_app() {
  osascript -e 'tell application "WhatsApp Relay UI" to quit' >/dev/null 2>&1 || true
  pkill -x WhatsAppRelayUI 2>/dev/null || true
  local app
  for app in "${APPS[@]}"; do
    if [[ -e "${app}" ]]; then rm -rf "${app}"; log "Removed ${app}"; fi
  done
}

# Codex (and Dot / the ChatGPT app, which run Codex) load the plugin from the personal
# marketplace, enabled in config.toml. The marketplace itself may hold other plugins: keep it.
remove_codex() {
  local node="$1"
  if [[ -f "${CODEX_CONFIG}" ]] && grep -q '^\[plugins\."whatsapp-relay@' "${CODEX_CONFIG}"; then
    backup "${CODEX_CONFIG}"
    awk '
      /^\[/ { skip = ($0 ~ /^\[plugins\."whatsapp-relay@/) }
      !skip
    ' "${CODEX_CONFIG}.bak-${STAMP}" > "${CODEX_CONFIG}"
    log "Removed the whatsapp-relay plugin from Codex (${CODEX_CONFIG})"
  fi
  if [[ -f "${MARKETPLACE}" && -n "${node}" ]] && grep -q '"whatsapp-relay"' "${MARKETPLACE}"; then
    backup "${MARKETPLACE}"
    "${node}" -e '
      const fs = require("fs"); const f = process.argv[1];
      const d = JSON.parse(fs.readFileSync(f, "utf8"));
      d.plugins = (d.plugins ?? []).filter((p) => p.name !== "whatsapp-relay");
      fs.writeFileSync(f, JSON.stringify(d, null, 2) + "\n");
    ' "${MARKETPLACE}"
  fi
  rm -rf "${HOME}"/.codex/plugins/cache/*/whatsapp-relay
}

remove_claude() {
  local node="$1" claude_bin
  claude_bin="$(command -v claude || true)"
  if [[ -z "${claude_bin}" && -x "${HOME}/.local/bin/claude" ]]; then claude_bin="${HOME}/.local/bin/claude"; fi
  if [[ -n "${claude_bin}" ]] && (cd / && "${claude_bin}" mcp remove --scope user whatsapp-relay >/dev/null 2>&1); then
    log "Removed whatsapp-relay from Claude Code"
  fi
  if [[ -f "${CLAUDE_DESKTOP}" && -n "${node}" ]] && grep -q '"whatsapp-relay"' "${CLAUDE_DESKTOP}"; then
    backup "${CLAUDE_DESKTOP}"
    "${node}" -e '
      const fs = require("fs"); const f = process.argv[1];
      const d = JSON.parse(fs.readFileSync(f, "utf8"));
      if (d.mcpServers) delete d.mcpServers["whatsapp-relay"];
      fs.writeFileSync(f, JSON.stringify(d, null, 2) + "\n");
    ' "${CLAUDE_DESKTOP}"
    log "Removed whatsapp-relay from Claude Desktop"
  fi
}

main() {
  local purge=0 yes=0 arg
  for arg in "$@"; do
    case "${arg}" in
      --purge) purge=1 ;;
      --yes|-y) yes=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "unknown option ${arg}" ;;
    esac
  done
  if (( purge && !yes )); then
    [[ -r /dev/tty ]] || die "--purge deletes your WhatsApp session; add --yes to confirm"
    local answer
    read -r -p "Unlink WhatsApp and delete the session and message cache? [y/N] " answer </dev/tty
    [[ "${answer}" =~ ^[Yy] ]] || die "nothing removed"
  fi
  if [[ "$(uname -s)" != "Darwin" ]]; then uninstall_linux "${purge}"; return; fi

  local node remote=""
  node="$(find_node || true)"
  [[ -n "${node}" ]] || warn "Node.js not found: edit ${MARKETPLACE} and ${CLAUDE_DESKTOP} by hand to drop whatsapp-relay"
  remote="$(tr -d '[:space:]' < "${DATA_DIR}/relay-remote" 2>/dev/null || true)"

  if (( purge )); then unlink_accounts; fi
  if [[ -n "${remote}" ]]; then remove_server "${remote}" "${purge}"; fi
  remove_agents
  remove_app
  remove_codex "${node}"
  remove_claude "${node}"

  if [[ -d "${CHECKOUT}" ]]; then
    rm -rf "${CHECKOUT}"
    log "Removed ${CHECKOUT}"
  fi
  if (( purge )); then
    rm -rf "${DATA_DIR}"
    log "Deleted ${DATA_DIR}"
    if compgen -G "${DATA_DIR}.bak-*" >/dev/null; then log "Older backups remain: ${DATA_DIR}.bak-* (delete them by hand if you want)"; fi
  else
    rm -f "${DATA_DIR}/relay-remote"
    log "Kept the WhatsApp session in ${DATA_DIR} (reinstall needs no QR; --purge deletes it)"
  fi
  log "Done. Quit and reopen the ChatGPT app (Codex, Dot), Claude Code and Claude Desktop so they drop whatsapp-relay."
}

main "$@"
