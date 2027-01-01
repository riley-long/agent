#!/bin/sh
# One-click installer for the monitor-agent-install / monitor-agent-update helper.
#
#   curl -fsSL https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts/setup-helper.sh | sh
#
# Only places the helper script in /usr/local/bin; does not touch or restart a running agent.
set -eu

REPO_RAW="${HELPER_RAW_BASE:-https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts}"
DST=/usr/local/bin/monitor-agent-install
LINK=/usr/local/bin/monitor-agent-update
STAGED="$DST.new"

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }

mkdir -p /usr/local/bin
curl -fsSL --max-time 60 "$REPO_RAW/monitor-agent-install.sh" -o "$STAGED"
sh -n "$STAGED"
chmod 755 "$STAGED"
mv -f "$STAGED" "$DST"
ln -sf monitor-agent-install "$LINK"

echo "installed:"
echo "  $DST"
echo "  $LINK -> monitor-agent-install"
echo "usage:"
echo "  monitor-agent-update"
echo "  monitor-agent-install --server https://<hub-domain> <token>"
