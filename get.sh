#!/usr/bin/env bash
# Installs or updates WhatsApp Relay (always running service and menu bar app) in one go:
#
#     curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/get.sh | bash
#
# Run the same line again to update. Options after `bash -s --` are passed on,
# e.g. `... | bash -s -- --no-codex`.
set -euo pipefail

readonly REPO="andrewbakercloudscale/whatsapp-relay-ui"
readonly DEST="${WA_RELAY_DIR:-${HOME}/.local/share/whatsapp-relay-ui}"
# Where installs kept the checkout before the project was renamed.
readonly OLD_DEST="${HOME}/.local/share/whatsapp-relay-admin-ui"

usage() {
  cat <<USAGE
Installs or updates WhatsApp Relay into ${DEST}

usage: get.sh [--no-codex] [--no-claude] [--no-migrate] [--server <ssh host> [--fresh] | --local] [--help]

  --no-codex    do not point Codex's whatsapp-relay plugin at this install
  --no-claude   do not add it to Claude Code and Claude Desktop
  --no-migrate  do not copy the WhatsApp session from an earlier install
  --server HOST run the service on a Linux server (an ssh host: a Pi, a VPS...) instead of this Mac
  --fresh       with --server: link the server with a new QR code instead of copying the session
  --local       move the service back from the server to this Mac

environment:
  WA_RELAY_DIR  where to keep the checkout (default ~/.local/share/whatsapp-relay-ui)

Needs macOS 14+, git, Node.js 20+ and the Xcode command line tools.
USAGE
}

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

find_node() {
  local candidate
  for candidate in /opt/homebrew/opt/node@20/bin/node /opt/homebrew/bin/node /usr/local/bin/node "$(command -v node || true)"; do
    if [[ -n "${candidate}" && -x "${candidate}" ]]; then
      local major
      major="$("${candidate}" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
      if (( major >= 20 )); then
        printf '%s' "${candidate}"
        return 0
      fi
    fi
  done
  return 1
}

check_dependencies() {
  [[ "$(uname -s)" == "Darwin" ]] || die "macOS only"
  local major
  major="$(sw_vers -productVersion | cut -d. -f1)"
  (( major >= 14 )) || die "needs macOS 14 or later (this is $(sw_vers -productVersion))"
  command -v git >/dev/null || die "git not found: run xcode-select --install"
  xcode-select -p >/dev/null 2>&1 && command -v swift >/dev/null \
    || die "Xcode command line tools not found: run xcode-select --install"
  NODE="$(find_node)" || die "Node.js 20 or later not found: brew install node@20"
  export PATH="$(dirname "${NODE}"):${PATH}"
}

fetch_source() {
  if [[ ! -e "${DEST}" && -d "${OLD_DEST}/.git" && -z "${WA_RELAY_DIR:-}" ]]; then
    log "Moving ${OLD_DEST} to ${DEST} (project renamed)"
    mv "${OLD_DEST}" "${DEST}"
    git -C "${DEST}" remote set-url origin "https://github.com/${REPO}.git"
  fi
  if [[ -d "${DEST}/.git" ]]; then
    log "Updating ${DEST}"
    git -C "${DEST}" pull --ff-only --quiet
  else
    log "Downloading to ${DEST}"
    mkdir -p "$(dirname "${DEST}")"
    git clone --quiet "https://github.com/${REPO}.git" "${DEST}"
  fi
}

main() {
  local arg
  for arg in "$@"; do
    case "${arg}" in
      -h|--help) usage; exit 0 ;;
    esac
  done
  # Options are checked by install-macos.sh.

  check_dependencies
  fetch_source
  log "Installing Node packages"
  (cd "${DEST}" && npm ci --no-audit --no-fund --loglevel=error)
  bash "${DEST}/scripts/install-macos.sh" "$@"
}

main "$@"
