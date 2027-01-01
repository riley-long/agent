#!/bin/sh
# One-click installer for the ma manager (plus compatibility links magent / monitor-agent-*).
#
#   curl -fsSL https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts/setup-helper.sh | sh
#
# When run in an interactive terminal:
#   - if no agent is installed yet, prompts for hub URL / token / interval (default 5s) and installs it
#   - then opens the ma management menu automatically (set MA_NO_MENU=1 to skip)
set -eu

RAW="${HELPER_RAW_BASE:-https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts}"
DST=/usr/local/bin/ma

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }

mkdir -p /usr/local/bin
curl -fsSL --max-time 60 "$RAW/ma.sh" -o "$DST.new"
sh -n "$DST.new"
chmod 755 "$DST.new"
mv -f "$DST.new" "$DST"
ln -sf ma /usr/local/bin/magent
ln -sf ma /usr/local/bin/monitor-agent-update
ln -sf ma /usr/local/bin/monitor-agent-install

echo "installed: $DST (compat links: magent, monitor-agent-update, monitor-agent-install)"

if [ -z "${MA_NO_MENU:-}" ] && ( : </dev/tty ) 2>/dev/null; then
	if [ ! -f /opt/monitor/agent.env ] || [ ! -x /opt/monitor/monitor-agent ]; then
		"$DST" install </dev/tty
	fi
	exec "$DST" menu </dev/tty
fi

echo "run: ma                # menu: 1 status, 2 restart, 3 update, 4 uninstall, 5 install, 6 interval, 0 exit"
