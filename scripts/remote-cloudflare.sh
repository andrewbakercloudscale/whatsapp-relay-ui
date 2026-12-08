#!/usr/bin/env bash
# Publishes the remote MCP service (127.0.0.1:47322) at an https address through a
# Cloudflare tunnel of its own, then turns remote access on, so ChatGPT / Dot can reach the
# relay without the Mac:
#
#     whatsapp-relay remote cloudflare wa-mcp.example.com [--overwrite-dns]
#     whatsapp-relay remote cloudflare --remove
#
# The hostname's domain must be on a Cloudflare account. The first run opens a Cloudflare
# login (a URL to open in a browser) and installs cloudflared if needed.
#
# It only ever touches its own pieces: the tunnel named "whatsapp-relay", the config
# ~/.cloudflared/whatsapp-relay.yml and the unit whatsapp-relay-cloudflared.service. Any
# other cloudflared setup (/etc/cloudflared, other tunnels, other units) is left alone.
#
# Lines for callers (the menu bar app streams this over ssh):
#   OPEN: <url>        open this in a browser to log in to Cloudflare
#   CONNECTOR: <url>   done; add this URL in ChatGPT as a custom MCP server (OAuth)
#   ERROR: <text>      failed (exit status non-zero)
set -euo pipefail

readonly TUNNEL="whatsapp-relay"
readonly MCP_PORT="47322"
readonly CF_DIR="${HOME}/.cloudflared"
readonly CONFIG="${CF_DIR}/${TUNNEL}.yml"
readonly CF_UNIT="whatsapp-relay-cloudflared.service"
readonly BIN="${HOME}/.local/bin/whatsapp-relay"
if [[ "$(id -u)" == 0 ]]; then
  readonly UNIT_DIR="/etc/systemd/system"
  readonly SYSTEMCTL="systemctl"
  readonly WANTED_BY="multi-user.target"
else
  readonly UNIT_DIR="${HOME}/.config/systemd/user"
  readonly SYSTEMCTL="systemctl --user"
  readonly WANTED_BY="default.target"
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
fi
export PATH="${HOME}/.local/bin:${PATH}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<USAGE
usage: whatsapp-relay remote cloudflare <hostname> [--overwrite-dns]
       whatsapp-relay remote cloudflare --remove

Publishes remote access at https://<hostname> with a Cloudflare tunnel ("${TUNNEL}",
config ${CONFIG}, unit ${CF_UNIT}) and turns it on. The domain must be on your
Cloudflare account.

  --overwrite-dns   replace an existing DNS record for <hostname>
  --remove          stop and remove the tunnel service and its config (the tunnel and
                    DNS record stay in Cloudflare; how to delete them is printed)
USAGE
}

as_root() {
  if [[ "$(id -u)" == 0 ]]; then "$@"
  elif sudo -n true 2>/dev/null || [[ -t 0 ]]; then sudo "$@"
  else return 1
  fi
}

valid_hostname() {
  local host="$1"
  [[ ${#host} -le 253 && "${host}" == *.* ]] || return 1
  [[ "${host}" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

# True when https://<host> already serves this relay's OAuth metadata.
relay_answers() {
  local host="$1" body
  body="$(curl -fsS -m 10 "https://${host}/.well-known/oauth-authorization-server" 2>/dev/null)" || return 1
  [[ "${body}" == *"\"issuer\":\"https://${host}"* && "${body}" == *registration_endpoint* ]]
}

install_cloudflared() {
  command -v cloudflared >/dev/null && return 0
  log "Installing cloudflared"
  if command -v apt-get >/dev/null && as_root true; then
    as_root mkdir -p --mode=0755 /usr/share/keyrings
    curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg | as_root tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
      | as_root tee /etc/apt/sources.list.d/cloudflared.list >/dev/null
    as_root apt-get update -qq && as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cloudflared
  elif command -v dnf >/dev/null && as_root true; then
    curl -fsSL https://pkg.cloudflare.com/cloudflared.repo | as_root tee /etc/yum.repos.d/cloudflared.repo >/dev/null
    as_root dnf install -y -q cloudflared
  elif command -v yum >/dev/null && as_root true; then
    curl -fsSL https://pkg.cloudflare.com/cloudflared.repo | as_root tee /etc/yum.repos.d/cloudflared.repo >/dev/null
    as_root yum install -y -q cloudflared
  else
    local arch
    case "$(uname -m)" in
      x86_64|amd64) arch=amd64 ;;
      aarch64|arm64) arch=arm64 ;;
      armv7l|armv6l) arch=arm ;;
      i386|i686) arch=386 ;;
      *) die "no cloudflared build for $(uname -m); install it yourself and run this again" ;;
    esac
    mkdir -p "${HOME}/.local/bin"
    curl -fsSL -o "${HOME}/.local/bin/cloudflared.tmp" \
      "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${arch}"
    chmod 755 "${HOME}/.local/bin/cloudflared.tmp"
    mv "${HOME}/.local/bin/cloudflared.tmp" "${HOME}/.local/bin/cloudflared"
  fi
  command -v cloudflared >/dev/null || die "cloudflared install failed"
}

cloudflare_login() {
  [[ -f "${CF_DIR}/cert.pem" ]] && return 0
  log "Log in to Cloudflare and pick the domain for this hostname"
  # cloudflared prints the login URL and waits until the browser finishes. Copy its output
  # through line by line so a caller streaming it sees the URL at once.
  local line printed=0
  while IFS= read -r line; do
    printf '%s\n' "${line}"
    if (( ! printed )) && [[ "${line}" =~ (https://dash\.cloudflare\.com/[^[:space:]]+) ]]; then
      printf 'OPEN: %s\n' "${BASH_REMATCH[1]}"
      printed=1
    fi
  done < <(cloudflared tunnel login 2>&1)
  [[ -f "${CF_DIR}/cert.pem" ]] || die "Cloudflare login did not finish (no ${CF_DIR}/cert.pem)"
}

tunnel_id() {
  cloudflared tunnel list -o json -n "${TUNNEL}" 2>/dev/null \
    | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const t=(JSON.parse(s||"[]")||[]).find(x=>x.name===process.argv[1]&&!x.deleted_at);if(t)process.stdout.write(t.id)})' "${TUNNEL}" 2>/dev/null \
    || true
}

ensure_tunnel() {
  local id
  id="$(tunnel_id)"
  if [[ -z "${id}" ]]; then
    log "Creating Cloudflare tunnel ${TUNNEL}"
    cloudflared tunnel create "${TUNNEL}" >/dev/null || die "could not create tunnel ${TUNNEL}"
    id="$(tunnel_id)"
  else
    log "Using Cloudflare tunnel ${TUNNEL} (${id})"
  fi
  [[ -n "${id}" ]] || die "tunnel ${TUNNEL} not found after creating it"
  [[ -f "${CF_DIR}/${id}.json" ]] \
    || die "tunnel ${TUNNEL} exists but its credentials ${CF_DIR}/${id}.json are not on this machine. Delete it (cloudflared tunnel delete ${TUNNEL}) and run this again"
  TUNNEL_ID="${id}"
}

route_dns() {
  local host="$1" overwrite="$2" out
  log "Pointing ${host} at the tunnel"
  if out="$(cloudflared tunnel route dns ${overwrite:+--overwrite-dns} "${TUNNEL}" "${host}" 2>&1)"; then
    printf '%s\n' "${out}"
    return 0
  fi
  printf '%s\n' "${out}" >&2
  if [[ "${out}" == *"already exists"* ]]; then
    die "${host} already has a DNS record. Delete it in the Cloudflare dashboard (DNS → Records), or run again with --overwrite-dns to replace it"
  fi
  die "could not route ${host} to the tunnel"
}

write_config() {
  local host="$1"
  mkdir -p "${CF_DIR}"
  cat > "${CONFIG}" <<CONFIG_EOF
# WhatsApp Relay remote access. Written by remote-cloudflare.sh; other tunnels are separate.
tunnel: ${TUNNEL_ID}
credentials-file: ${CF_DIR}/${TUNNEL_ID}.json
ingress:
  - hostname: ${host}
    service: http://localhost:${MCP_PORT}
  - service: http_status:404
CONFIG_EOF
  chmod 600 "${CONFIG}"
}

install_unit() {
  local cf
  cf="$(command -v cloudflared)"
  mkdir -p "${UNIT_DIR}"
  cat > "${UNIT_DIR}/${CF_UNIT}" <<UNIT_EOF
[Unit]
Description=WhatsApp Relay remote access (Cloudflare tunnel ${TUNNEL})
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=${cf} --no-autoupdate --config ${CONFIG} tunnel run ${TUNNEL}
Restart=always
RestartSec=10

[Install]
WantedBy=${WANTED_BY}
UNIT_EOF
  ${SYSTEMCTL} daemon-reload
  ${SYSTEMCTL} enable "${CF_UNIT}" >/dev/null 2>&1
  ${SYSTEMCTL} restart "${CF_UNIT}"
  log "Tunnel service ${CF_UNIT} running"
}

wait_for_https() {
  local host="$1" _
  log "Waiting for https://${host} to answer"
  for _ in $(seq 1 30); do
    relay_answers "${host}" && return 0
    sleep 2
  done
  die "https://${host} does not answer yet. DNS can take a few minutes; check with: ${SYSTEMCTL} status ${CF_UNIT}, then run this again"
}

remove() {
  log "Removing the remote access tunnel service"
  ${SYSTEMCTL} disable --now "${CF_UNIT}" 2>/dev/null || true
  rm -f "${UNIT_DIR}/${CF_UNIT}" "${CONFIG}"
  ${SYSTEMCTL} daemon-reload 2>/dev/null || true
  log "Removed ${CF_UNIT} and ${CONFIG}"
  echo "The tunnel and its DNS record are still in Cloudflare. To delete them:"
  echo "  cloudflared tunnel delete ${TUNNEL}"
  echo "  then delete the hostname's CNAME record in the Cloudflare dashboard (DNS → Records)"
  echo "Remote access is still set to its old address; turn it off with: whatsapp-relay remote disable"
}

main() {
  local host="" overwrite="" do_remove=0
  while (( $# )); do
    case "$1" in
      --overwrite-dns) overwrite=1 ;;
      --remove) do_remove=1 ;;
      -h|--help) usage; exit 0 ;;
      -*) usage >&2; die "unknown option $1" ;;
      *) [[ -z "${host}" ]] || die "one hostname only"; host="$1" ;;
    esac
    shift
  done
  if (( do_remove )); then remove; return; fi

  [[ -n "${host}" ]] || { usage >&2; die "give the hostname, e.g. wa-mcp.example.com"; }
  host="${host#https://}"; host="${host#http://}"; host="${host%%/*}"
  host="$(printf '%s' "${host}" | tr '[:upper:]' '[:lower:]')"
  valid_hostname "${host}" || die "${host} is not a hostname (like wa-mcp.example.com)"
  [[ -x "${BIN}" ]] || die "${BIN} not found; install the relay first (install-server.sh)"

  if relay_answers "${host}"; then
    log "https://${host} already reaches this relay; skipping the tunnel setup"
  else
    install_cloudflared
    cloudflare_login
    ensure_tunnel
    route_dns "${host}" "${overwrite}"
    write_config "${host}"
    install_unit
  fi

  log "Turning on remote access"
  "${BIN}" remote enable "https://${host}"
  wait_for_https "${host}"
  echo "CONNECTOR: https://${host}/mcp"
}

main "$@"
