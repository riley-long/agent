#!/bin/sh
# ma - monitor-agent manager (status / restart / update / uninstall / install / interval).
# Downloads only from GitHub (monitor-probe); the hub's own /install.sh and /agent/* are not needed.
#
#   ma                                  interactive menu
#   ma status | restart | update | uninstall | menu
#   ma interval <seconds>               change the report interval of the installed agent
#   ma install [--server URL] [--interval N] [token]
#   ma official <install.sh args...>    run the official install.sh with agent binary from GitHub
#                                       (used by node-install.sh; MAGENT_DRYRUN=1 only prints command)
#
# Compatibility symlinks: magent -> ma, monitor-agent-update -> ma, monitor-agent-install -> ma.
set -u

ROOT=/opt/monitor
BIN_PATH=$ROOT/monitor-agent
ENV_FILE=$ROOT/agent.env
CACHE=/var/cache/monitor-agent-dl
SERVICE=monitor-agent
DEFAULT_INTERVAL=5   # report interval (seconds) for new installs without --interval

say() { printf '%s\n' "$*"; }
err() { printf '错误：%s\n' "$*" >&2; }

need_root() { [ "$(id -u)" = 0 ] || { err "请用 root 运行"; exit 1; }; }

init_system() {
	if [ -d /run/systemd/system ]; then echo systemd
	elif command -v rc-service >/dev/null 2>&1; then echo openrc
	else echo unknown; fi
}

arch_name() {
	case "$(uname -m)" in
		x86_64 | amd64) echo x86_64 ;;
		aarch64 | arm64) echo aarch64 ;;
		*) return 1 ;;
	esac
}

installed() { [ -f "$ENV_FILE" ] && [ -x "$BIN_PATH" ]; }
agent_present() { installed || [ -f /etc/systemd/system/$SERVICE.service ] || [ -f /etc/init.d/$SERVICE ]; }

# colors only when writing to a terminal
if [ -t 1 ]; then GREEN=$(printf '\033[32m'); RED=$(printf '\033[31m'); RESET=$(printf '\033[0m')
else GREEN=""; RED=""; RESET=""; fi

# running states are green, anything else red
color_state() {
	case "$1" in
		started | active) printf '%s%s%s' "$GREEN" "$1" "$RESET" ;;
		*) printf '%s%s%s' "$RED" "${1:-unknown}" "$RESET" ;;
	esac
}

# kB -> kB / MB / GB
human_kb() {
	awk -v k="$1" 'BEGIN {
		if (k >= 1048576) printf "%.2f GB", k / 1048576
		else if (k >= 1024) printf "%.1f MB", k / 1024
		else printf "%d kB", k
	}'
}

valid_interval() {
	case "$1" in "" | *[!0-9]*) return 1 ;; esac
	[ "$1" -ge 1 ] && [ "$1" -le 3600 ]
}

current_interval() {
	cat /etc/systemd/system/$SERVICE.service /etc/init.d/$SERVICE 2>/dev/null |
		sed -n 's/.*--interval \([0-9][0-9]*\).*/\1/p' | tail -n 1
}

read_env() { # $1 = key
	[ -f "$ENV_FILE" ] || return 0
	sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1
}

mask_token() {
	t="$1"
	if [ "${#t}" -ge 12 ]; then
		printf '%s...%s' "$(printf '%s' "$t" | cut -c1-4)" "$(printf '%s' "$t" | awk '{print substr($0, length($0)-3)}')"
	elif [ -n "$t" ]; then
		printf '****'
	fi
}

agent_pid() {
	# the supervised process is /opt/monitor/monitor-agent; match the start of its argv
	for p in /proc/[0-9]*; do
		[ -r "$p/cmdline" ] || continue
		cmd=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
		case "$cmd" in "$BIN_PATH "* | "$BIN_PATH") echo "${p#/proc/}"; return 0 ;; esac
	done
	return 1
}

# ---- downloads (GitHub only) ----
fetch_binary() {   # -> $CACHE/<asset>, prints path
	a=$(arch_name) || { err "不支持的 CPU 架构：$(uname -m)"; return 1; }
	asset="monitor-agent-$a-unknown-linux-musl"
	mkdir -p "$CACHE"
	curl -fsSL --max-time 300 "https://github.com/monitor-probe/agent/releases/latest/download/$asset" -o "$CACHE/$asset" ||
		{ err "从 GitHub 下载 agent 失败"; return 1; }
	chmod 755 "$CACHE/$asset"
	echo "$CACHE/$asset"
}

fetch_installer() {  # official install.sh from the latest monitor release -> $CACHE/install.sh
	mkdir -p "$CACHE"
	tag=$(curl -fsSI -o /dev/null -w '%{redirect_url}' https://github.com/monitor-probe/monitor/releases/latest |
		sed -n 's#.*/tag/##p' | tr -d '\r')
	[ -n "$tag" ] || { err "读取 monitor 最新版本号失败"; return 1; }
	curl -fsSL --max-time 60 "https://raw.githubusercontent.com/monitor-probe/monitor/$tag/install.sh" -o "$CACHE/install.sh" ||
		{ err "下载官方 install.sh 失败"; return 1; }
	say "官方 install.sh：monitor $tag"
}

# ---- actions ----
do_status() {
	init=$(init_system)
	say "== monitor-agent 状态 =="
	if ! installed; then say "未安装（找不到 $ENV_FILE 或 $BIN_PATH）"; return 1; fi
	server=$(read_env MONITOR_SERVER)
	say "hub 地址：  ${server:-未知}"
	case "$init" in
		systemd)
			st=$(systemctl is-active $SERVICE 2>/dev/null)
			say "服务状态：  $(color_state "$st")（开机自启：$(systemctl is-enabled $SERVICE 2>/dev/null)）" ;;
		openrc)
			st=$(rc-service $SERVICE status 2>/dev/null | sed -n 's/.*status: *//p')
			en=$(rc-update show default 2>/dev/null | grep -q "^ *$SERVICE " && echo 是 || echo 否)
			say "服务状态：  $(color_state "$st")（开机自启：$en）" ;;
		*) say "服务状态：  无法识别 init 系统" ;;
	esac
	if pid=$(agent_pid); then
		rss_kb=$(sed -n 's/^VmRSS:[[:space:]]*\([0-9]*\).*/\1/p' /proc/$pid/status 2>/dev/null)
		rss=$( [ -n "$rss_kb" ] && human_kb "$rss_kb" )
		interval=$(tr '\0' ' ' < /proc/$pid/cmdline | sed -n 's/.*--interval \([0-9]*\).*/\1/p')
		say "进程：      PID $pid，内存 ${rss:-?}，上报间隔 ${interval:-?} 秒"
	else
		say "进程：      未运行"
	fi
	if command -v ss >/dev/null 2>&1 && [ -n "${pid:-}" ]; then
		conn=$(ss -tnp 2>/dev/null | grep "pid=$pid," | awk '{print $1, $5}' | head -n 1)
		say "连接：      ${conn:-无连接}"
	fi
	say "程序 sha256：$(sha256sum "$BIN_PATH" | cut -c1-16)"
}

do_restart() {
	installed || { err "未安装 agent"; return 1; }
	case "$(init_system)" in
		systemd) systemctl restart $SERVICE ;;
		openrc) rc-service $SERVICE restart ;;
		*) err "无法识别 init 系统"; return 1 ;;
	esac || { err "重启失败"; return 1; }
	sleep 2
	if pid=$(agent_pid); then say "已重启，PID $pid"; else err "重启后进程未运行，请查看日志"; return 1; fi
}

do_update() {
	installed || { err "本机没有安装 agent，请用 install"; return 1; }
	bin=$(fetch_binary) || return 1
	if cmp -s "$bin" "$BIN_PATH"; then
		say "已是最新版本，不重启服务"
		return 0
	fi
	fetch_installer || return 1
	sh "$CACHE/install.sh" --upgrade --binary "$bin"
}

do_install() {
	server="${MONITOR_SERVER:-}"; token=""; interval="${MONITOR_INTERVAL:-}"
	while [ $# -gt 0 ]; do
		case "$1" in
			--server) [ $# -ge 2 ] || { err "--server 后面要跟地址"; return 2; }; server="$2"; shift 2 ;;
			--server=*) server="${1#--server=}"; shift ;;
			--interval) [ $# -ge 2 ] || { err "--interval 后面要跟秒数"; return 2; }; interval="$2"; shift 2 ;;
			--interval=*) interval="${1#--interval=}"; shift ;;
			-*) err "未知参数：$1"; return 2 ;;
			*) token="$1"; shift ;;
		esac
	done

	cur_server=$(read_env MONITOR_SERVER)
	cur_token=$(read_env MONITOR_TOKEN)
	cur_interval=$(current_interval)
	def_interval="${cur_interval:-$DEFAULT_INTERVAL}"

	if [ -z "$server" ] && [ -t 0 ]; then
		if [ -n "$cur_server" ]; then printf 'hub 地址 [%s]：' "$cur_server"
		else printf 'hub 地址（如 https://hub.example.com）：'; fi
		read -r server
		server="${server:-$cur_server}"
	fi
	if [ -z "$token" ] && [ -t 0 ]; then
		if [ -n "$cur_token" ]; then printf '节点 token（回车沿用当前 %s）：' "$(mask_token "$cur_token")"
		else printf '节点 token（面板 > 节点 > 安装按钮）：'; fi
		read -r token
		token="${token:-$cur_token}"
	fi
	if [ -z "$interval" ] && [ -t 0 ]; then
		printf '上报间隔（秒，1-3600）[%s]：' "$def_interval"
		read -r interval
	fi
	interval="${interval:-$def_interval}"

	valid_interval "$interval" || { err "上报间隔必须是 1-3600 的整数：$interval"; return 2; }
	[ -n "$server" ] && [ -n "$token" ] || { err "需要 hub 地址和节点 token"; return 2; }
	if installed; then
		printf '本机已安装 agent，确定按以上配置覆盖安装吗？[y/N] '
		read -r ans; case "$ans" in y | Y | yes) ;; *) say "已取消"; return 0 ;; esac
	fi
	bin=$(fetch_binary) || return 1
	fetch_installer || return 1
	sh "$CACHE/install.sh" --server "$server" --token "$token" --interval "$interval" --binary "$bin" || return 1
	sleep 1
	do_status || true
}

# Prompt before overwriting an existing agent via `ma official` / `node-install.sh`.
# Returns 0 to continue, 1 to exit without modifying the installed agent.
confirm_overwrite_official() { # $1 = new hub URL from command args (optional)
	_co_new_server="${1:-}"
	_co_cur_server=$(read_env MONITOR_SERVER)
	_co_cur_token=$(read_env MONITOR_TOKEN)
	_co_cur_interval=$(current_interval)

	say "检测到本机已安装 monitor-agent："
	say "  当前 hub   : ${_co_cur_server:-未知}"
	[ -n "$_co_cur_token" ] && say "  当前 token : $(mask_token "$_co_cur_token")"
	[ -n "$_co_cur_interval" ] && say "  上报间隔   : ${_co_cur_interval} 秒"
	[ -n "$_co_new_server" ] && say "  新命令 hub : $_co_new_server"
	say "  1) 继续安装（覆盖现有配置并重启）"
	say "  0) 退出"

	if [ -t 0 ]; then
		while :; do
			printf '请选择 [0]：'
			read -r _co_ans || return 1
			_co_ans="${_co_ans:-0}"
			case "$_co_ans" in
				1) return 0 ;;
				0) return 1 ;;
				*) say "无效选项：$_co_ans（请输入 1 或 0）" ;;
			esac
		done
	elif ( : </dev/tty ) 2>/dev/null; then
		exec 3</dev/tty
		while :; do
			printf '请选择 [0]：'
			read -r _co_ans <&3 || { exec 3<&-; return 1; }
			_co_ans="${_co_ans:-0}"
			case "$_co_ans" in
				1) exec 3<&-; return 0 ;;
				0) exec 3<&-; return 1 ;;
				*) say "无效选项：$_co_ans（请输入 1 或 0）" ;;
			esac
		done
	else
		say "提示：非交互环境且本机已安装 agent，默认选择 0 退出（未覆盖）。"
		return 1
	fi
}

# Runs the official install.sh with the caller's arguments, supplying the agent binary from GitHub.
# node-install.sh calls this so the panel's own install / upgrade / uninstall commands work unchanged.
do_official() {
	want_binary=1; upgrade=""; uninstall=""; has_interval=""; new_server=""; prev=""
	for a in "$@"; do
		if [ "$prev" = --server ]; then new_server="$a"; prev=""; continue; fi
		case "$a" in
			--server) prev=--server ;;
			--server=*) new_server="${a#--server=}" ;;
			--binary | --binary=*) want_binary="" ;;
			--upgrade) upgrade=1 ;;
			--uninstall) uninstall=1; want_binary="" ;;
			--interval | --interval=*) has_interval=1 ;;
		esac
	done
	# a bare upgrade (the panel's update page) skips the restart when nothing changed
	if [ "$#" -eq 1 ] && [ -n "$upgrade" ] && [ -z "${MAGENT_DRYRUN:-}" ]; then do_update; return; fi
	if [ -z "$upgrade$uninstall" ] && [ -z "${MAGENT_DRYRUN:-}" ] && agent_present; then
		if ! confirm_overwrite_official "$new_server"; then
			say "已退出，未修改现有 agent。"
			[ -n "${MA_FROM_INSTALLER:-}" ] && return 10
			return 0
		fi
	fi
	fetch_installer || return 1
	# a fresh install without --interval gets our default instead of the official 1 second
	if [ -z "$upgrade$uninstall$has_interval" ] && [ -z "$(current_interval)" ]; then
		set -- "$@" --interval "$DEFAULT_INTERVAL"
	fi
	if [ -n "$want_binary" ]; then bin=$(fetch_binary) || return 1; set -- "$@" --binary "$bin"; fi
	if [ -n "${MAGENT_DRYRUN:-}" ]; then say "DRYRUN: sh $CACHE/install.sh $*"; return 0; fi
	sh "$CACHE/install.sh" "$@"
}

# Rewrites the service with a new interval through the official installer,
# reusing the installed binary (copied by install.sh, so the version does not change).
do_interval() {
	installed || { err "未安装 agent"; return 1; }
	new="${1:-}"
	cur=$(current_interval)
	if [ -z "$new" ]; then
		[ -t 0 ] || { err "用法：ma interval <秒>"; return 2; }
		printf '当前上报间隔 %s 秒，改为（秒，1-3600）：' "${cur:-?}"; read -r new
	fi
	valid_interval "$new" || { err "上报间隔必须是 1-3600 的整数：$new"; return 2; }
	if [ "$new" = "$cur" ]; then say "已经是 $new 秒，无需修改"; return 0; fi
	if [ ! -f "$CACHE/install.sh" ]; then fetch_installer || return 1; fi
	sh "$CACHE/install.sh" --upgrade --interval "$new" --binary "$BIN_PATH" || return 1
	say "上报间隔已改为 $(current_interval) 秒"
}

do_uninstall() {
	installed || [ -f /etc/systemd/system/$SERVICE.service ] || [ -f /etc/init.d/$SERVICE ] ||
		{ say "本机没有安装 agent"; return 0; }
	printf '确定卸载 monitor-agent 吗？面板中的节点记录需要另外手动删除。输入 yes 确认：'
	read -r ans
	[ "$ans" = yes ] || { say "已取消"; return 0; }
	if [ ! -f "$CACHE/install.sh" ]; then fetch_installer || return 1; fi
	sh "$CACHE/install.sh" --uninstall
	say "提示：本管理脚本仍保留在 /usr/local/bin/ma，以后可用 ma install 重新安装。"
}

menu() {
	while :; do
		say ""
		say "======== monitor-agent 管理 (ma) ========"
		say "  1) 查看状态"
		say "  2) 重启"
		say "  3) 升级"
		say "  4) 卸载"
		say "  5) 安装 / 重装（更换 hub 或 token）"
		say "  6) 修改上报间隔"
		say "  0) 退出"
		printf '请选择 [0-6]：'
		read -r choice || exit 0
		say ""
		case "$choice" in
			1) do_status ;;
			2) do_restart ;;
			3) do_update ;;
			4) do_uninstall ;;
			5) do_install ;;
			6) do_interval ;;
			0 | q | Q) exit 0 ;;
			*) say "无效选项：$choice" ;;
		esac
	done
}

need_root
command -v curl >/dev/null 2>&1 || { err "需要 curl"; exit 1; }

case "$(basename "$0")" in
	monitor-agent-update) do_update; exit $? ;;
	monitor-agent-install) do_install "$@"; exit $? ;;
esac

if [ $# -eq 0 ]; then
	if [ -t 0 ]; then menu; else err "非交互环境请指定子命令：status|restart|update|uninstall|install|interval"; exit 2; fi
fi
cmd="$1"; shift
case "$cmd" in
	menu)
		if [ -t 0 ]; then menu
		elif ( : </dev/tty ) 2>/dev/null; then menu </dev/tty
		else err "当前环境没有交互终端"; exit 2; fi ;;
	status) do_status ;;
	restart) do_restart ;;
	update | upgrade) do_update ;;
	uninstall) do_uninstall ;;
	interval) do_interval "${1:-}" ;;
	install) do_install "$@" ;;
	official) do_official "$@" ;;
	-h | --help | help) sed -n '2,12p' "$0" ;;
	*) err "未知子命令：$cmd"; exit 2 ;;
esac
