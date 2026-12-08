#!/usr/bin/env bash
# Renamed to install-server.sh (server mode runs on any Linux server, not only a Pi).
# Kept so older installs' `whatsapp-relay update` and old curl lines keep working.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
if [[ -n "${here}" && -f "${here}/install-server.sh" ]]; then
  exec bash "${here}/install-server.sh" "$@"
fi
exec bash <(curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/whatsapp-relay-ui/main/scripts/install-server.sh) "$@"
