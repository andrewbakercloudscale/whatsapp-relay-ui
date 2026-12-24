#!/usr/bin/env bash
# Server mode: runs the WhatsApp Relay service on any Linux server with systemd (a
# Raspberry Pi, a VPS, a home server), so WhatsApp keeps working while the Mac sleeps,
# is locked or is away.
#
# Supported families: Debian/Ubuntu/Raspberry Pi OS (apt), Fedora/RHEL/Rocky/Alma/Amazon
# Linux (dnf/yum), openSUSE (zypper), Arch (pacman). Needs systemd, so not Alpine or a
# plain container. Run as a normal user (a systemd user service, with linger) or as
# root (a system service).
#
# On the Mac, `bash scripts/install-macos.sh --server <ssh host>` runs this over SSH and
# points Codex, Claude Code, Claude Desktop and the menu bar app at the server.
# On the server on its own:
#
#     curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/scripts/install-server.sh | bash
#
# Run it again to update.
set -euo pipefail

readonly REPO="andrewbakercloudscale/whatsapp-relay-ui"
readonly DEST="${WA_RELAY_DIR:-${HOME}/.local/share/whatsapp-relay-ui}"
readonly DATA_DIR="${WA_RELAY_DATA_DIR:-${HOME}/.local/share/whatsapp-relay-data}"
# Root gets a system service; anyone else a user service kept alive by linger.
if [[ "$(id -u)" == 0 ]]; then
  readonly UNIT_DIR="/etc/systemd/system"
  readonly SYSTEMCTL="systemctl"
  readonly WANTED_BY="multi-user.target"
else
  readonly UNIT_DIR="${HOME}/.config/systemd/user"
  readonly SYSTEMCTL="systemctl --user"
  readonly WANTED_BY="default.target"
fi
readonly UNIT="whatsapp-relay.service"
readonly MCP_UNIT="whatsapp-relay-mcp.service"
readonly MCP_PORT="47322"
readonly BIN="${HOME}/.local/bin/whatsapp-relay"
readonly PORT="47321"

usage() {
  cat <<USAGE
usage: install-server.sh [--tz Area/City] [--no-link] [--help]

Installs or updates the relay service as a systemd service (${SYSTEMCTL}):
  checkout   ${DEST}
  data       ${DATA_DIR}
  command    ${BIN} (status, link, add, logs, restart, mcp, tts)

  --tz ZONE   time zone for scheduled messages (default: the server's own)
  --no-link   do not show the QR code when WhatsApp is not linked yet
USAGE
}

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# sudo only when needed: with a terminal it may ask for the password; without one
# (an update from the Mac app) it must already be allowed.
as_root() {
  if [[ "$(id -u)" == 0 ]]; then "$@"
  elif sudo -n true 2>/dev/null || [[ -t 1 ]]; then sudo "$@"
  else
    printf 'ERROR: needs sudo for: %s (run this once from a terminal)\n' "$*" >&2
    return 1
  fi
}

node_major() { "$1" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0; }

find_node() {
  local candidate
  # nvm and fnm installs too: the service runs node by its full path, so no shell setup is needed.
  for candidate in "$(command -v node || true)" /usr/bin/node /usr/local/bin/node \
      "${HOME}"/.nvm/versions/node/*/bin/node "${HOME}"/.local/share/fnm/node-versions/*/installation/bin/node; do
    if [[ -n "${candidate}" && -x "${candidate}" ]] && (( $(node_major "${candidate}") >= 20 )); then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  return 1
}

PKG=""
detect_package_manager() {
  local manager
  for manager in apt-get dnf yum zypper pacman; do
    if command -v "${manager}" >/dev/null; then PKG="${manager}"; return 0; fi
  done
  PKG=""
}

pkg_install() {
  case "${PKG}" in
    apt-get) as_root apt-get update -qq && as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" ;;
    dnf|yum) as_root "${PKG}" install -y -q "$@" ;;
    zypper)  as_root zypper --non-interactive --quiet install "$@" ;;
    pacman)  as_root pacman -Sy --noconfirm --needed "$@" ;;
    *) die "install $* yourself first (no apt-get, dnf, yum, zypper or pacman here)" ;;
  esac
}

install_node() {
  log "Installing Node.js 22"
  case "${PKG}" in
    apt-get) curl -fsSL https://deb.nodesource.com/setup_22.x | as_root bash - >/dev/null; pkg_install nodejs ;;
    dnf|yum) curl -fsSL https://rpm.nodesource.com/setup_22.x | as_root bash - >/dev/null; pkg_install nodejs ;;
    zypper)  pkg_install nodejs22 npm22 || pkg_install nodejs npm ;;
    pacman)  pkg_install nodejs npm ;;
    *) die "Node.js 20 or later not found; install it (https://nodejs.org) and run this again" ;;
  esac
}

ensure_dependencies() {
  [[ "$(uname -s)" == "Linux" ]] || die "Linux only (this is $(uname -s)); on a Mac use install-macos.sh"
  [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null \
    || die "systemd is not running here (Alpine, WSL without systemd, or a container?); the relay needs it to stay up"
  detect_package_manager

  local missing=()
  command -v git >/dev/null || missing+=(git)
  command -v curl >/dev/null || missing+=(curl)
  if (( ${#missing[@]} )); then
    log "Installing ${missing[*]}"
    pkg_install "${missing[@]}"
  fi

  if ! NODE="$(find_node)"; then
    install_node
    NODE="$(find_node)" || die "Node.js install failed"
  fi
  export PATH="$(dirname "${NODE}"):${PATH}"
  # Some distros package npm apart from node (Debian's own nodejs, for one).
  if ! command -v npm >/dev/null; then
    log "Installing npm"
    pkg_install npm
  fi
  # Voice notes (whatsapp_send_voice_note) turn speech into Ogg/Opus with ffmpeg. Optional:
  # Fedora/RHEL ship it only from RPM Fusion, so a failure here is a warning, not the end.
  if ! command -v ffmpeg >/dev/null; then
    log "Installing ffmpeg (for voice notes)"
    pkg_install ffmpeg || log "WARNING: could not install ffmpeg; voice notes will not work until it is installed"
  fi
  # Reading files people send (whatsapp_get_attachment): pdftotext for PDFs, unzip for Word.
  if ! command -v pdftotext >/dev/null; then
    log "Installing pdftotext (to read PDFs people send)"
    case "${PKG}" in
      apt-get) pkg_install poppler-utils ;;
      *)       pkg_install poppler-utils 2>/dev/null || pkg_install poppler ;;
    esac || log "WARNING: could not install pdftotext; PDFs people send cannot be read until it is installed"
  fi
  command -v unzip >/dev/null || pkg_install unzip || log "WARNING: could not install unzip; Word files cannot be read"
  log "Node $("${NODE}" -v) at ${NODE}"
}

fetch_source() {
  if [[ -d "${DEST}/.git" ]]; then
    log "Updating ${DEST}"
    git -C "${DEST}" pull --ff-only --quiet
  else
    log "Downloading to ${DEST}"
    mkdir -p "$(dirname "${DEST}")"
    git clone --quiet "https://github.com/${REPO}.git" "${DEST}"
  fi
  log "Installing Node packages"
  (cd "${DEST}" && npm ci --omit=dev --no-audit --no-fund --loglevel=error)
}

write_command() {
  local tz="$1"
  mkdir -p "$(dirname "${BIN}")"
  cat > "${BIN}" <<BIN_EOF
#!/usr/bin/env bash
# WhatsApp Relay on this machine. Written by install-server.sh.
export WHATSAPP_RELAY_DATA_DIR="${DATA_DIR}"
export XDG_RUNTIME_DIR="\${XDG_RUNTIME_DIR:-/run/user/\$(id -u)}"
${tz:+export TZ="${tz}"}
scripts="${DEST}/plugins/whatsapp-relay/scripts"
case "\${1:-status}" in
  mcp)      export WHATSAPP_LOG_LEVEL="\${WHATSAPP_LOG_LEVEL:-warn}"; exec "${NODE}" "\${scripts}/mcp-server.mjs" ;;
  status|link|add|token) exec "${NODE}" "\${scripts}/relay-cli.mjs" "\$@" ;;
  logs)     exec tail -n "\${2:-100}" -F "${DATA_DIR}/relay-host.log" ;;
  restart|start|stop) exec ${SYSTEMCTL} "\$1" ${UNIT} ;;
  disable)  exec ${SYSTEMCTL} disable --now ${UNIT} ;;
  enable)   exec ${SYSTEMCTL} enable --now ${UNIT} ;;
  datadir)  echo "${DATA_DIR}" ;;
  log)      exec tail -n "\${2:-300}" "${DATA_DIR}/relay-host.log" ;;
  remote)   shift
            if [[ "\${1:-}" == cloudflare ]]; then shift; exec bash "${DEST}/scripts/remote-cloudflare.sh" "\$@"; fi
            "${NODE}" "\${scripts}/remote-cli.mjs" "\$@" || exit \$?
            case "\${1:-}" in enable|disable|signout) ${SYSTEMCTL} restart ${MCP_UNIT} ;; esac ;;
  tts)      shift; exec "${NODE}" "\${scripts}/tts-cli.mjs" "\$@" ;;
  update)   git -C "${DEST}" pull --ff-only --quiet || exit \$?   # so the new installer runs, not this copy's
            exec bash "${DEST}/scripts/install-server.sh" --no-link ;;
  uninstall) shift; exec bash "${DEST}/scripts/uninstall.sh" "\$@" ;;
  *) echo "usage: whatsapp-relay status | link [account] | add <name> | logs [lines] | log [lines] | restart | stop | start | disable | enable | update | uninstall [--purge] | datadir | mcp | tts status|key|default|voice|style|say | remote enable <url>|cloudflare <host>|disable|pair|status|signout" >&2; exit 2 ;;
esac
BIN_EOF
  chmod 755 "${BIN}"
}

install_service() {
  local tz="$1"
  mkdir -p "${UNIT_DIR}" "${DATA_DIR}"
  chmod 700 "${DATA_DIR}"
  chmod -R go-rwx "${DATA_DIR}" 2>/dev/null || true # files from before UMask was set
  touch "${DATA_DIR}/relay-host.log"
  chmod 600 "${DATA_DIR}/relay-host.log"
  cat > "${UNIT_DIR}/${UNIT}" <<UNIT_EOF
[Unit]
Description=WhatsApp Relay (one WhatsApp connection for Codex and Claude)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=${NODE} ${DEST}/plugins/whatsapp-relay/scripts/relay-host.mjs
WorkingDirectory=${DEST}
# Everything it writes (messages, keys, logs) is readable by this user only.
UMask=0077
Environment=WHATSAPP_RELAY_DATA_DIR=${DATA_DIR}
Environment=WHATSAPP_LOG_LEVEL=fatal
Environment=WHATSAPP_RELAY_HOST_PORT=${PORT}
${tz:+Environment=TZ=${tz}}
Restart=always
RestartSec=10
StandardOutput=append:${DATA_DIR}/relay-host.log
StandardError=append:${DATA_DIR}/relay-host.log

[Install]
WantedBy=${WANTED_BY}
UNIT_EOF

  # Remote MCP for cloud assistants. Idle (exits) until `whatsapp-relay remote enable`.
  cat > "${UNIT_DIR}/${MCP_UNIT}" <<UNIT_EOF
[Unit]
Description=WhatsApp Relay remote MCP (for ChatGPT / Dot; off until enabled)
After=${UNIT}

[Service]
ExecStart=${NODE} ${DEST}/plugins/whatsapp-relay/scripts/mcp-http.mjs
WorkingDirectory=${DEST}
UMask=0077
Environment=WHATSAPP_RELAY_DATA_DIR=${DATA_DIR}
Environment=WHATSAPP_LOG_LEVEL=warn
Environment=WHATSAPP_RELAY_MCP_PORT=${MCP_PORT}
${tz:+Environment=TZ=${tz}}
Restart=on-failure
RestartSec=10
StandardOutput=append:${DATA_DIR}/mcp-http.log
StandardError=append:${DATA_DIR}/mcp-http.log

[Install]
WantedBy=${WANTED_BY}
UNIT_EOF

  if [[ "$(id -u)" == 0 ]]; then
    systemctl daemon-reload
    systemctl enable "${UNIT}" "${MCP_UNIT}" >/dev/null 2>&1
    systemctl restart "${UNIT}" "${MCP_UNIT}"
    return
  fi
  # Keep user services running with nobody logged in, and after a reboot.
  if [[ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != "yes" ]]; then
    log "Letting the service run without a login (loginctl enable-linger)"
    as_root loginctl enable-linger "$(id -un)" \
      || log "WARNING: could not enable linger; the service stops when you log out. Run: sudo loginctl enable-linger $(id -un)"
  fi
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  systemctl --user daemon-reload
  systemctl --user enable "${UNIT}" "${MCP_UNIT}" >/dev/null 2>&1
  systemctl --user restart "${UNIT}" "${MCP_UNIT}"
}

wait_for_host() {
  local attempt
  for attempt in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${PORT}/v1/health" >/dev/null 2>&1; then
      log "Relay service is up on 127.0.0.1:${PORT}"
      return 0
    fi
    sleep 1
  done
  die "The relay service did not start; see ${DATA_DIR}/relay-host.log"
}

main() {
  local tz="" do_link=1
  while (( $# )); do
    case "$1" in
      --tz) tz="${2:-}"; shift ;;
      --no-link) do_link=0 ;;
      -h|--help) usage; exit 0 ;;
      *) usage; die "unknown option $1" ;;
    esac
    shift
  done
  if [[ -n "${tz}" && ! -e "/usr/share/zoneinfo/${tz}" ]]; then
    log "WARNING: unknown time zone ${tz}; using the server's own"
    tz=""
  fi

  ensure_dependencies
  fetch_source
  write_command "${tz}"
  install_service "${tz}"
  wait_for_host

  if [[ ! -f "${DATA_DIR}/auth/creds.json" ]] && (( do_link )) && [[ -t 1 ]]; then
    "${BIN}" link || true
  fi
  log "Done. ${BIN} status shows the accounts; ${BIN} link shows a QR code."
}

main "$@"
