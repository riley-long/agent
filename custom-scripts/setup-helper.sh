#!/bin/sh
# One-click installer for the magent manager (and its compatibility symlinks).
#
#   curl -fsSL https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts/setup-helper.sh | sh
#
# Only places scripts in /usr/local/bin; does not touch or restart a running agent.
set -eu

REPO_RAW="${HELPER_RAW_BASE:-https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts}"
DST=/usr/local/bin/magent
STAGED="$DST.new"

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }

mkdir -p /usr/local/bin
curl -fsSL --max-time 60 "$REPO_RAW/magent.sh" -o "$STAGED"
sh -n "$STAGED"
chmod 755 "$STAGED"
mv -f "$STAGED" "$DST"
# compatibility names; existing files with these names are replaced by links to magent
ln -sf magent /usr/local/bin/monitor-agent-update
ln -sf magent /usr/local/bin/monitor-agent-install

echo "installed: $DST (+ monitor-agent-update, monitor-agent-install -> magent)"
echo "run: magent            # menu: 1 status, 2 restart, 3 update, 4 uninstall, 5 install, 6 interval, 0 exit"
