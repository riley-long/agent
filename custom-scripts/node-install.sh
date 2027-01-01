#!/bin/sh
# Served to nodes in place of the hub's own /install.sh: Caddy on the hub answers
# /install.sh with a redirect to this file. The panel's commands therefore keep working
# unchanged, but everything is fetched from GitHub:
#
#   curl -fsSL https://<hub>/install.sh | sh -s -- --server https://<hub> --token <token> [--interval N]
#   curl -fsSL https://<hub>/install.sh | sh -s -- --upgrade
#   curl -fsSL https://<hub>/install.sh | sh -s -- --uninstall
#
# It installs or refreshes ma, runs the official install.sh (monitor-probe/monitor, latest
# release) with the caller's arguments (no extra prompts; fresh installs default to 5s) and
# the agent binary from monitor-probe/agent, then prints status and opens the ma menu
# (skipped on --uninstall, non-interactive runs, or when MA_NO_MENU=1).
set -eu

RAW="${HELPER_RAW_BASE:-https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts}"
DST=/usr/local/bin/ma

[ "$(id -u)" = 0 ] || { echo "run as root (| sudo sh -s -- ...)" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }

mkdir -p /usr/local/bin
curl -fsSL --max-time 60 "$RAW/ma.sh" -o "$DST.new"
sh -n "$DST.new"
chmod 755 "$DST.new"
mv -f "$DST.new" "$DST"
ln -sf ma /usr/local/bin/magent
ln -sf ma /usr/local/bin/monitor-agent-update
ln -sf ma /usr/local/bin/monitor-agent-install
echo "ma manager installed: $DST"

is_uninstall=""
for a in "$@"; do
	[ "$a" = --uninstall ] && is_uninstall=1
done

rc=0
MA_FROM_INSTALLER=1 "$DST" official "$@" || rc=$?
if [ "$rc" -eq 10 ]; then
	exit 0
fi
if [ "$rc" -ne 0 ]; then
	exit "$rc"
fi

if [ -z "$is_uninstall" ] && [ -z "${MA_NO_MENU:-}" ] && ( : </dev/tty ) 2>/dev/null; then
	sleep 1
	echo ""
	"$DST" status || true
	exec "$DST" menu </dev/tty
fi
