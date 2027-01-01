#!/bin/sh
# Served to nodes in place of the hub's own /install.sh: Caddy on the hub answers
# /install.sh with a redirect to this file. The panel's commands therefore keep working
# unchanged, but everything is fetched from GitHub:
#
#   curl -fsSL https://<hub>/install.sh | sh -s -- --server https://<hub> --token <token> [--interval N]
#   curl -fsSL https://<hub>/install.sh | sh -s -- --upgrade
#   curl -fsSL https://<hub>/install.sh | sh -s -- --uninstall
#
# It installs or refreshes the magent manager, then runs the official install.sh
# (monitor-probe/monitor, latest release) with the same arguments and the agent binary
# from monitor-probe/agent. A fresh install without --interval gets 5 seconds.
set -eu

RAW="${HELPER_RAW_BASE:-https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts}"
DST=/usr/local/bin/magent

[ "$(id -u)" = 0 ] || { echo "run as root (| sudo sh -s -- ...)" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }

mkdir -p /usr/local/bin
curl -fsSL --max-time 60 "$RAW/magent.sh" -o "$DST.new"
sh -n "$DST.new"
chmod 755 "$DST.new"
mv -f "$DST.new" "$DST"
ln -sf magent /usr/local/bin/monitor-agent-update
ln -sf magent /usr/local/bin/monitor-agent-install
echo "magent manager installed: $DST"

exec "$DST" official "$@"
