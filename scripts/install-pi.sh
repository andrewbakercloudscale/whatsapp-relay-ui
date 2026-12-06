#!/usr/bin/env bash
# Runs the WhatsApp Relay service on a Raspberry Pi (or any Linux box with systemd),
# so WhatsApp keeps working while the Mac sleeps, is locked or is away.
#
# On the Mac, `bash scripts/install-macos.sh --pi <ssh host>` runs this over SSH and
# points Codex, Claude Code, Claude Desktop and the menu bar app at the Pi.
# On the Pi on its own:
#
#     curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/scripts/install-pi.sh | bash
#
# Run it again to update.
set -euo pipefail

readonly REPO="andrewbakercloudscale/whatsapp-relay-ui"
readonly DEST="${WA_RELAY_DIR:-${HOME}/.local/share/whatsapp-relay-ui}"
readonly DATA_DIR="${WA_RELAY_DATA_DIR:-${HOME}/.local/share/whatsapp-relay-data}"
readonly UNIT_DIR="${HOME}/.config/systemd/user"
readonly UNIT="whatsapp-relay.service"
readonly BIN="${HOME}/.local/bin/whatsapp-relay"
readonly PORT="47321"

usage() {
  cat <<USAGE
usage: install-pi.sh [--tz Area/City] [--no-link] [--help]

Installs or updates the relay service as a systemd user service:
  checkout   ${DEST}
  data       ${DATA_DIR}
  command    ${BIN} (status, link, add, logs, restart, mcp)

  --tz ZONE   time zone for scheduled messages (default: the Pi's own)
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
  for candidate in "$(command -v node || true)" /usr/bin/node /usr/local/bin/node; do
    if [[ -n "${candidate}" && -x "${candidate}" ]] && (( $(node_major "${candidate}") >= 20 )); then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  return 1
}

ensure_dependencies() {
  [[ "$(uname -s)" == "Linux" ]] || die "Linux only (this is $(uname -s)); on a Mac use install-macos.sh"
  command -v systemctl >/dev/null || die "systemd not found"

  local missing=()
  command -v git >/dev/null || missing+=(git)
  command -v curl >/dev/null || missing+=(curl)
  if (( ${#missing[@]} )); then
    command -v apt-get >/dev/null || die "install ${missing[*]} first"
    log "Installing ${missing[*]}"
    as_root apt-get update -qq
    as_root apt-get install -y -qq "${missing[@]}"
  fi

  if ! NODE="$(find_node)"; then
    command -v apt-get >/dev/null || die "Node.js 20 or later not found"
    log "Installing Node.js 22 (NodeSource)"
    curl -fsSL https://deb.nodesource.com/setup_22.x | as_root bash - >/dev/null
    as_root apt-get install -y -qq nodejs
    NODE="$(find_node)" || die "Node.js install failed"
  fi
  export PATH="$(dirname "${NODE}"):${PATH}"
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
# WhatsApp Relay on this machine. Written by install-pi.sh.
export WHATSAPP_RELAY_DATA_DIR="${DATA_DIR}"
export XDG_RUNTIME_DIR="\${XDG_RUNTIME_DIR:-/run/user/\$(id -u)}"
${tz:+export TZ="${tz}"}
scripts="${DEST}/plugins/whatsapp-relay/scripts"
case "\${1:-status}" in
  mcp)      export WHATSAPP_LOG_LEVEL="\${WHATSAPP_LOG_LEVEL:-warn}"; exec "${NODE}" "\${scripts}/mcp-server.mjs" ;;
  status|link|add|token) exec "${NODE}" "\${scripts}/relay-cli.mjs" "\$@" ;;
  logs)     exec tail -n "\${2:-100}" -F "${DATA_DIR}/relay-host.log" ;;
  restart|start|stop) exec systemctl --user "\$1" ${UNIT} ;;
  disable)  exec systemctl --user disable --now ${UNIT} ;;
  enable)   exec systemctl --user enable --now ${UNIT} ;;
  datadir)  echo "${DATA_DIR}" ;;
  log)      exec tail -n "\${2:-300}" "${DATA_DIR}/relay-host.log" ;;
  update)   exec bash "${DEST}/scripts/install-pi.sh" --no-link ;;
  *) echo "usage: whatsapp-relay status | link [account] | add <name> | logs [lines] | log [lines] | restart | stop | start | disable | enable | update | datadir | mcp" >&2; exit 2 ;;
esac
BIN_EOF
  chmod 755 "${BIN}"
}

install_service() {
  local tz="$1"
  mkdir -p "${UNIT_DIR}" "${DATA_DIR}"
  chmod 700 "${DATA_DIR}"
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
Environment=WHATSAPP_RELAY_DATA_DIR=${DATA_DIR}
Environment=WHATSAPP_LOG_LEVEL=fatal
Environment=WHATSAPP_RELAY_HOST_PORT=${PORT}
${tz:+Environment=TZ=${tz}}
Restart=always
RestartSec=10
StandardOutput=append:${DATA_DIR}/relay-host.log
StandardError=append:${DATA_DIR}/relay-host.log

[Install]
WantedBy=default.target
UNIT_EOF

  # Keep user services running with nobody logged in, and after a reboot.
  if [[ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != "yes" ]]; then
    log "Letting the service run without a login (loginctl enable-linger)"
    as_root loginctl enable-linger "$(id -un)" \
      || log "WARNING: could not enable linger; the service stops when you log out. Run: sudo loginctl enable-linger $(id -un)"
  fi
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  systemctl --user daemon-reload
  systemctl --user enable "${UNIT}" >/dev/null 2>&1
  systemctl --user restart "${UNIT}"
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
    log "WARNING: unknown time zone ${tz}; using the Pi's own"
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
