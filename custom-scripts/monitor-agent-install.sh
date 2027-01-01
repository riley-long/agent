#!/bin/sh
# DEPRECATED: superseded by magent.sh (menu + status/restart/update/uninstall/install).
# Kept only so that old links keep working; setup-helper.sh now installs magent.sh.
#
# monitor-agent helper: install or upgrade from GitHub (no hub download endpoints required).
#
#   monitor-agent-install --server https://hub.example.com <token>
#   MONITOR_SERVER=https://hub.example.com monitor-agent-install <token>
#   monitor-agent-update
#
# Install this file as /usr/local/bin/monitor-agent-install (mode 0755)
# and create symlink /usr/local/bin/monitor-agent-update -> monitor-agent-install.
set -eu

DIR=/var/cache/monitor-agent-dl

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }
command -v cmp >/dev/null 2>&1 || { echo "cmp is required" >&2; exit 1; }

case "$(uname -m)" in
	x86_64 | amd64) ARCH=x86_64 ;;
	aarch64 | arm64) ARCH=aarch64 ;;
	*) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

usage_install() {
	echo "usage: monitor-agent-install --server https://hub.example.com <token>" >&2
	echo "   or: MONITOR_SERVER=https://hub.example.com monitor-agent-install <token>" >&2
	exit 2
}

MODE=""
SERVER="${MONITOR_SERVER:-}"
TOKEN=""

case "$(basename "$0")" in
	monitor-agent-install)
		MODE=install
		while [ $# -gt 0 ]; do
			case "$1" in
				--server)
					[ $# -ge 2 ] || usage_install
					SERVER="$2"
					shift 2
					;;
				--server=*)
					SERVER="${1#--server=}"
					shift
					;;
				-h | --help)
					usage_install
					;;
				-*)
					echo "unknown option: $1" >&2
					usage_install
					;;
				*)
					[ -z "$TOKEN" ] || usage_install
					TOKEN="$1"
					shift
					;;
			esac
		done
		[ -n "$SERVER" ] || { echo "missing --server (or MONITOR_SERVER env)" >&2; usage_install; }
		[ -n "$TOKEN" ] || { echo "missing node token" >&2; usage_install; }
		set -- --server "$SERVER" --token "$TOKEN"
		;;
	monitor-agent-update)
		MODE=update
		[ -f /opt/monitor/agent.env ] || { echo "no agent installed here; use monitor-agent-install --server URL <token>" >&2; exit 1; }
		set -- --upgrade
		;;
	*)
		echo "call as monitor-agent-install or monitor-agent-update" >&2
		exit 2
		;;
esac

mkdir -p "$DIR"
BIN="monitor-agent-$ARCH-unknown-linux-musl"
curl -fsSL --max-time 300 "https://github.com/monitor-probe/agent/releases/latest/download/$BIN" -o "$DIR/$BIN"

if [ "$MODE" = update ] && [ -f /opt/monitor/monitor-agent ] && cmp -s "$DIR/$BIN" /opt/monitor/monitor-agent; then
	echo "monitor-agent is already up to date, skipping restart"
	exit 0
fi

TAG=$(curl -fsSI -o /dev/null -w '%{redirect_url}' https://github.com/monitor-probe/monitor/releases/latest | sed -n 's#.*/tag/##p' | tr -d '\r')
[ -n "$TAG" ] || { echo "could not read the latest monitor release tag from GitHub" >&2; exit 1; }

echo "install.sh from monitor $TAG; agent: latest release"
curl -fsSL --max-time 60 "https://raw.githubusercontent.com/monitor-probe/monitor/$TAG/install.sh" -o "$DIR/install.sh"
chmod 755 "$DIR/$BIN"
sh "$DIR/install.sh" "$@" --binary "$DIR/$BIN"
