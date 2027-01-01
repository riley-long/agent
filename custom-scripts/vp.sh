#!/bin/sh
# vp - vproxy 通用管理脚本（兼容 Alpine/OpenRC 与 Debian/Ubuntu/systemd）
#
#   vp                            交互菜单（1 查看配置 / 2 重启 / 3 修改配置 / 4 安装或升级 / 5 卸载 / 0 退出）
#   vp status                     查看服务状态与当前配置
#   vp restart                    重启 vproxy 并校验运行状态
#   vp config                     交互修改配置（自动备份，支持失败回滚）
#   vp install                    全新安装 vproxy（已安装则转为检查升级）
#   vp update                     检查并升级 vproxy 二进制（版本相同跳过重启）
#   vp uninstall                  交互确认后卸载 vproxy
#   vp menu                       打开交互菜单
#
# 可选环境变量（用于自定义路径或无副作用测试）：
#   VP_INIT=openrc|systemd
#   VP_BIN=/usr/local/bin/vproxy
#   VP_CONF=/etc/conf.d/vproxy | /etc/default/vproxy
#   VP_SERVICE=/etc/init.d/vproxy | /etc/systemd/system/vproxy.service
#   VP_LOG=/var/log/vproxy.log
#   VP_NFT=/etc/nftables.d/allow-ports.nft
#   VP_CACHE=/var/cache/vproxy-dl
#   VP_DRYRUN=1                   仅预览变更，不写入文件、不重载/重启服务
set -u

SERVICE_NAME=vproxy
BIN_PATH=${VP_BIN:-/usr/local/bin/vproxy}
LOG_FILE=${VP_LOG:-/var/log/vproxy.log}
NFT_FILE=${VP_NFT:-/etc/nftables.d/allow-ports.nft}
NFT_MAIN=/etc/nftables.nft
CACHE_DIR=${VP_CACHE:-/var/cache/vproxy-dl}
DRYRUN=${VP_DRYRUN:-0}
REPO_API="https://api.github.com/repos/0x676e67/vproxy/releases/latest"

say() { printf '%s\n' "$*"; }
err() { printf '错误：%s\n' "$*" >&2; }

detect_init() {
	if [ -n "${VP_INIT:-}" ]; then
		echo "$VP_INIT"
	elif [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
		echo systemd
	elif command -v rc-service >/dev/null 2>&1; then
		echo openrc
	else
		echo unknown
	fi
}

INIT_SYS=$(detect_init)
case "$INIT_SYS" in
	openrc)
		SERVICE_FILE=${VP_SERVICE:-/etc/init.d/vproxy}
		CONF_FILE=${VP_CONF:-/etc/conf.d/vproxy}
		;;
	systemd)
		SERVICE_FILE=${VP_SERVICE:-/etc/systemd/system/vproxy.service}
		CONF_FILE=${VP_CONF:-/etc/default/vproxy}
		;;
	*)
		SERVICE_FILE=${VP_SERVICE:-}
		CONF_FILE=${VP_CONF:-}
		;;
esac
BAK_CONF="${CONF_FILE}.bak"
BAK_SVC="${SERVICE_FILE}.bak"

need_root() {
	[ "$DRYRUN" = 1 ] && return 0
	[ "$(id -u)" = 0 ] || { err "请用 root 运行"; exit 1; }
}

need_init() {
	case "$INIT_SYS" in
		openrc | systemd) return 0 ;;
		*) err "未识别的 init 系统（仅支持 OpenRC 与 systemd）"; return 1 ;;
	esac
}

if [ -t 1 ]; then
	GREEN=$(printf '\033[32m')
	RED=$(printf '\033[31m')
	YELLOW=$(printf '\033[33m')
	RESET=$(printf '\033[0m')
else
	GREEN=""; RED=""; YELLOW=""; RESET=""
fi

color_state() {
	case "$1" in
		started | active) printf '%s%s%s' "$GREEN" "$1" "$RESET" ;;
		*) printf '%s%s%s' "$RED" "${1:-unknown}" "$RESET" ;;
	esac
}

human_kb() {
	awk -v k="$1" 'BEGIN {
		if (k >= 1048576) printf "%.2f GB", k / 1048576
		else if (k >= 1024) printf "%.1f MB", k / 1024
		else printf "%d kB", k
	}'
}

sh_quote() {
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# systemd EnvironmentFile 双引号安全转义（\ -> \\, " -> \"）
env_dq() {
	printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
}

# systemd ExecStart 单个参数安全转义（含空格/特殊字符时用双引号包裹并转义 \ " %）
sd_arg() {
	v="$1"
	printf '"%s"' "$(printf '%s' "$v" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/%/%%/g')"
}

split_bind() {
	b="$1"
	case "$b" in
		\[*\]:*)
			h=${b#\[}
			h=${h%%\]:*}
			p=${b##*\]:}
			printf '%s\n%s\n' "[$h]" "$p"
			;;
		*:*)
			h=${b%:*}
			p=${b##*:}
			printf '%s\n%s\n' "$h" "$p"
			;;
		*)
			printf '%s\n%s\n' "$b" ""
			;;
	esac
}

valid_port() {
	case "$1" in "" | *[!0-9]*) return 1 ;; esac
	[ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

valid_pos_int() {
	case "$1" in "" | *[!0-9]*) return 1 ;; esac
	[ "$1" -ge 1 ]
}

# 解析一段 CLI 参数字符串（含单/双引号与反斜杠）为 CFG_* 变量，不执行 eval/source
# 可选 $2: env 文件路径，用于替换 systemd ExecStart 中的 ${VAR} / $VAR（PORT/USERNAME/PASSWORD）
parse_cli_string() {
	raw_str="$1"
	env_path="${2:-}"

	parsed=$(RAW_ARGS="$raw_str" ENV_PATH="$env_path" awk '
	function sq(s) {
		gsub(/\047/, "\047\\\047\047", s)
		return "\047" s "\047"
	}
	function unquote(s,    n, i, ch, nx, out, in_sq, in_dq) {
		out = ""; in_sq = 0; in_dq = 0; n = length(s)
		for (i = 1; i <= n; i++) {
			ch = substr(s, i, 1)
			if (in_sq) {
				if (ch == "\047") in_sq = 0
				else out = out ch
			} else if (in_dq) {
				if (ch == "\"") in_dq = 0
				else if (ch == "\\" && i < n) {
					nx = substr(s, i + 1, 1)
					if (nx == "\"" || nx == "\\" || nx == "$" || nx == "`") {
						out = out nx; i++
					} else out = out ch
				} else out = out ch
			} else {
				if (ch == "\047") in_sq = 1
				else if (ch == "\"") in_dq = 1
				else if (ch == "\\" && i < n) {
					out = out substr(s, i + 1, 1); i++
				} else out = out ch
			}
		}
		return out
	}
	function load_env(path,    line, eq, k, v) {
		if (path == "") return
		while ((getline line < path) > 0) {
			sub(/\r$/, "", line)
			if (line ~ /^[ \t]*(#|$)/) continue
			eq = index(line, "=")
			if (eq <= 1) continue
			k = substr(line, 1, eq - 1)
			v = substr(line, eq + 1)
			sub(/^[ \t]+/, "", k); sub(/[ \t]+$/, "", k)
			sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
			env[k] = unquote(v)
		}
		close(path)
	}
	function expand_vars(s,    out, n, i, ch, j, name) {
		if (ENV_PATH == "") return s
		out = ""; n = length(s); i = 1
		while (i <= n) {
			ch = substr(s, i, 1)
			if (ch == "$" && substr(s, i + 1, 1) == "{") {
				j = index(substr(s, i + 2), "}")
				if (j > 0) {
					name = substr(s, i + 2, j - 1)
					out = out (name in env ? env[name] : "")
					i = i + 2 + j
					continue
				}
			} else if (ch == "$") {
				name = ""
				j = i + 1
				while (j <= n && substr(s, j, 1) ~ /[A-Za-z0-9_]/) {
					name = name substr(s, j, 1)
					j++
				}
				if (name != "") {
					out = out (name in env ? env[name] : "")
					i = j
					continue
				}
			}
			out = out ch; i++
		}
		return out
	}
	function tokenize(s, arr,    n, i, ch, nx, tok, has_tok, in_sq, in_dq) {
		delete arr
		cnt = 0; tok = ""; has_tok = 0; in_sq = 0; in_dq = 0; n = length(s)
		for (i = 1; i <= n; i++) {
			ch = substr(s, i, 1)
			if (in_sq) {
				if (ch == "\047") in_sq = 0
				else { tok = tok ch; has_tok = 1 }
			} else if (in_dq) {
				if (ch == "\"") in_dq = 0
				else if (ch == "\\" && i < n) {
					nx = substr(s, i + 1, 1)
					if (nx == "\"" || nx == "\\" || nx == "$" || nx == "`") {
						tok = tok nx; i++
					} else tok = tok ch
					has_tok = 1
				} else { tok = tok ch; has_tok = 1 }
			} else {
				if (ch == " " || ch == "\t") {
					if (has_tok) { arr[++cnt] = tok; tok = ""; has_tok = 0 }
				} else if (ch == "\047") { in_sq = 1; has_tok = 1 }
				else if (ch == "\"") { in_dq = 1; has_tok = 1 }
				else if (ch == "\\" && i < n) {
					tok = tok substr(s, i + 1, 1); i++; has_tok = 1
				} else { tok = tok ch; has_tok = 1 }
			}
		}
		if (has_tok) arr[++cnt] = tok
		if (in_sq || in_dq) return -1
		return cnt
	}
	function push_extra(old, t) {
		return (old == "" ? sq(t) : old " " sq(t))
	}
	BEGIN {
		ENV_PATH = ENVIRON["ENV_PATH"]
		load_env(ENV_PATH)
		raw = ENVIRON["RAW_ARGS"]
		tc = tokenize(raw, t)
		if (tc < 0) exit 3
		for (k = 1; k <= tc; k++) t[k] = expand_vars(t[k])
		mode = "auto"; bind = "127.0.0.1:1080"; fb = ""; user = ""; pass = ""
		loglv = ""; conc = ""; eg = ""; es = ""; in_sub = 0; i = 1
		# 若传入的是 systemd ExecStart（首项是可执行路径），跳过它
		if (i <= tc && t[i] ~ /vproxy$/) i++
		if (i <= tc && t[i] == "run") i++
		while (i <= tc) {
			a = t[i]
			if (!in_sub) {
				if ((a == "-b" || a == "--bind") && i < tc) { bind = t[++i] }
				else if (index(a, "--bind=") == 1) { bind = substr(a, 8) }
				else if ((a == "-f" || a == "--fallback") && i < tc) { fb = t[++i] }
				else if (index(a, "--fallback=") == 1) { fb = substr(a, 12) }
				else if ((a == "-L" || a == "--log") && i < tc) { loglv = t[++i] }
				else if (index(a, "--log=") == 1) { loglv = substr(a, 7) }
				else if ((a == "-c" || a == "--concurrent") && i < tc) { conc = t[++i] }
				else if (index(a, "--concurrent=") == 1) { conc = substr(a, 14) }
				else if (a == "auto" || a == "socks5" || a == "http" || a == "https") { mode = a; in_sub = 1 }
				else if ((a == "-w" || a == "--workers" || a == "-i" || a == "--cidr" || a == "-r" || a == "--cidr-range" || a == "-t" || a == "--connect-timeout" || a == "--tcp-user-timeout" || a == "--reuseaddr") && i < tc) {
					eg = push_extra(eg, a); eg = push_extra(eg, t[++i])
				} else {
					eg = push_extra(eg, a)
				}
			} else {
				if ((a == "-u" || a == "--username") && i < tc) { user = t[++i] }
				else if (index(a, "--username=") == 1) { user = substr(a, 12) }
				else if ((a == "-p" || a == "--password") && i < tc) { pass = t[++i] }
				else if (index(a, "--password=") == 1) { pass = substr(a, 12) }
				else if ((a == "-L" || a == "--log") && i < tc) { loglv = t[++i] }
				else if (index(a, "--log=") == 1) { loglv = substr(a, 7) }
				else if ((a == "--tls-cert" || a == "--tls-key") && i < tc) {
					es = push_extra(es, a); es = push_extra(es, t[++i])
				} else {
					es = push_extra(es, a)
				}
			}
			i++
		}
		print "CFG_MODE=" sq(mode)
		print "CFG_BIND=" sq(bind)
		print "CFG_FALLBACK=" sq(fb)
		print "CFG_USER=" sq(user)
		print "CFG_PASS=" sq(pass)
		print "CFG_LOG=" sq(loglv)
		print "CFG_CONC=" sq(conc)
		print "CFG_EXTRA_GLOBAL=" sq(eg)
		print "CFG_EXTRA_SUB=" sq(es)
	}') || { err "解析参数失败（请检查引号与格式）"; return 1; }

	eval "$parsed"
	hp=$(split_bind "$CFG_BIND")
	CFG_HOST=$(printf '%s\n' "$hp" | sed -n '1p')
	CFG_PORT=$(printf '%s\n' "$hp" | sed -n '2p')
}

load_config() {
	need_init || return 1
	CFG_MODE="auto"; CFG_BIND="127.0.0.1:1080"; CFG_HOST="127.0.0.1"; CFG_PORT="1080"
	CFG_FALLBACK=""; CFG_USER=""; CFG_PASS=""; CFG_LOG=""; CFG_CONC=""
	CFG_EXTRA_GLOBAL=""; CFG_EXTRA_SUB=""; CFG_ENV_FILE=""

	if [ "$INIT_SYS" = openrc ]; then
		[ -r "$CONF_FILE" ] || { err "尚未安装或找不到配置文件：$CONF_FILE（请先选 4 或运行 vp install）"; return 1; }
		raw=$(awk '
		function unquote(s,    n, i, ch, nx, out, in_sq, in_dq) {
			out = ""; in_sq = 0; in_dq = 0; n = length(s)
			for (i = 1; i <= n; i++) {
				ch = substr(s, i, 1)
				if (in_sq) {
					if (ch == "\047") in_sq = 0
					else out = out ch
				} else if (in_dq) {
					if (ch == "\"") in_dq = 0
					else if (ch == "\\" && i < n) {
						nx = substr(s, i + 1, 1)
						if (nx == "\"" || nx == "\\" || nx == "$" || nx == "`") { out = out nx; i++ }
						else out = out ch
					} else out = out ch
				} else {
					if (ch == "\047") in_sq = 1
					else if (ch == "\"") in_dq = 1
					else if (ch == "\\" && i < n) { out = out substr(s, i + 1, 1); i++ }
					else out = out ch
				}
			}
			return out
		}
		/^[ \t]*command_args[ \t]*=/ {
			rhs = substr($0, index($0, "=") + 1)
			sub(/^[ \t]+/, "", rhs); sub(/[ \t\r]+$/, "", rhs)
			out = unquote(rhs); found = 1
		}
		END { if (!found) exit 2; printf "%s", out }
		' "$CONF_FILE") || { err "在 $CONF_FILE 中未找到有效的 command_args"; return 1; }
		parse_cli_string "$raw" ""
	else
		[ -r "$SERVICE_FILE" ] || { err "尚未安装或找不到服务文件：$SERVICE_FILE（请先选 4 或运行 vp install）"; return 1; }
		exec_line=$(sed -n 's/^[[:space:]]*ExecStart[[:space:]]*=[[:space:]]*//p' "$SERVICE_FILE" | tail -n 1 | tr -d '\r')
		[ -n "$exec_line" ] || { err "在 $SERVICE_FILE 中未找到 ExecStart"; return 1; }
		env_ref=$(sed -n 's/^[[:space:]]*EnvironmentFile[[:space:]]*=[[:space:]]*-\{0,1\}//p' "$SERVICE_FILE" | tail -n 1 | tr -d '\r')
		if [ -n "$env_ref" ]; then
			CFG_ENV_FILE="$env_ref"
		fi
		# 优先用显式 VP_CONF（便于测试），否则按服务文件里的 EnvironmentFile
		use_env=""
		if [ -n "${VP_CONF:-}" ] && [ -r "$VP_CONF" ]; then
			use_env="$VP_CONF"
		elif [ -n "$env_ref" ] && [ -r "$env_ref" ]; then
			use_env="$env_ref"
		elif [ -r "$CONF_FILE" ]; then
			use_env="$CONF_FILE"
		fi
		parse_cli_string "$exec_line" "$use_env"
	fi
}

build_openrc_args() {
	out="run"
	[ -n "$CFG_LOG" ] && out="$out -L $(sh_quote "$CFG_LOG")"
	out="$out --bind $(sh_quote "$CFG_BIND")"
	[ -n "$CFG_CONC" ] && out="$out -c $(sh_quote "$CFG_CONC")"
	[ -n "$CFG_FALLBACK" ] && out="$out -f $(sh_quote "$CFG_FALLBACK")"
	[ -n "$CFG_EXTRA_GLOBAL" ] && out="$out $CFG_EXTRA_GLOBAL"
	out="$out $CFG_MODE"
	[ -n "$CFG_USER" ] && out="$out -u $(sh_quote "$CFG_USER")"
	[ -n "$CFG_PASS" ] && out="$out -p $(sh_quote "$CFG_PASS")"
	[ -n "$CFG_EXTRA_SUB" ] && out="$out $CFG_EXTRA_SUB"
	printf '%s' "$out"
}

# 将单引号安全字符串 list（CFG_EXTRA_*）转为 systemd ExecStart 安全参数
extra_to_sd() {
	[ -n "$1" ] || return 0
	eval "set -- $1"
	res=""
	for x in "$@"; do
		res="${res:+$res }$(sd_arg "$x")"
	done
	printf '%s' "$res"
}

# 生成 systemd ExecStart（敏感字段 USERNAME/PASSWORD 通过 EnvironmentFile 引用）
build_systemd_execstart() {
	out="$BIN_PATH run"
	[ -n "$CFG_LOG" ] && out="$out -L $(sd_arg "$CFG_LOG")"
	out="$out --bind $(sd_arg "${CFG_HOST}:\${PORT}")"
	[ -n "$CFG_CONC" ] && out="$out -c $(sd_arg "$CFG_CONC")"
	[ -n "$CFG_FALLBACK" ] && out="$out -f $(sd_arg "$CFG_FALLBACK")"
	eg_sd=$(extra_to_sd "$CFG_EXTRA_GLOBAL")
	[ -n "$eg_sd" ] && out="$out $eg_sd"
	out="$out $CFG_MODE"
	[ -n "$CFG_USER" ] && out="$out -u \"\${USERNAME}\""
	[ -n "$CFG_PASS" ] && out="$out -p \"\${PASSWORD}\""
	es_sd=$(extra_to_sd "$CFG_EXTRA_SUB")
	[ -n "$es_sd" ] && out="$out $es_sd"
	printf '%s' "$out"
}

vproxy_pid() {
	for p in /proc/[0-9]*; do
		[ -r "$p/cmdline" ] || continue
		cmd=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
		case "$cmd" in "$BIN_PATH "* | "$BIN_PATH") echo "${p#/proc/}"; return 0 ;; esac
	done
	return 1
}

service_state() {
	case "$INIT_SYS" in
		openrc)
			rc-service "$SERVICE_NAME" status 2>/dev/null | sed -n 's/.*status: *//p' | head -n 1
			;;
		systemd)
			systemctl is-active "$SERVICE_NAME" 2>/dev/null || true
			;;
		*)
			echo unknown
			;;
	esac
}

iface_ip() {
	name="$1"
	[ -n "$name" ] || return 0
	if command -v ip >/dev/null 2>&1; then
		ip -br addr show dev "$name" 2>/dev/null | awk '{for(i=3;i<=NF;i++) if($i !~ /^fe80:/) {printf "%s ", $i}}' | sed 's/ $//'
	fi
}

firewall_port_status() {
	p="$1"
	[ -n "$p" ] || { echo "未知"; return 0; }
	if [ -r "$NFT_FILE" ]; then
		if grep -Eq "tcp[[:space:]]+dport[[:space:]]+${p}([[:space:];}]|$)" "$NFT_FILE"; then
			printf '%s已放行%s（%s）' "$GREEN" "$RESET" "$NFT_FILE"
		else
			printf '%s未放行%s（%s 中未见 tcp dport %s）' "$YELLOW" "$RESET" "$NFT_FILE" "$p"
		fi
		return 0
	fi
	if command -v ufw >/dev/null 2>&1; then
		ufw_out=$(ufw status 2>/dev/null || true)
		case "$ufw_out" in
			*"Status: active"*)
				if printf '%s\n' "$ufw_out" | grep -Eq "(^|[[:space:]])${p}/tcp[[:space:]]+ALLOW|(^|[[:space:]])${p}[[:space:]]+ALLOW"; then
					printf '%s已放行%s（ufw）' "$GREEN" "$RESET"
				else
					printf '%s未放行%s（ufw 中未见 %s/tcp）' "$YELLOW" "$RESET" "$p"
				fi
				return 0
				;;
		esac
	fi
	echo "未检测到受管防火墙规则（请自行确认安全组/防火墙）"
}

show_recent_log_masked() {
	if [ -r "$LOG_FILE" ] && [ -s "$LOG_FILE" ]; then
		say "--- 最近日志（$LOG_FILE，已脱敏）---"
		tail -n 10 "$LOG_FILE" 2>/dev/null |
			sed -E 's/(-[pP][[:space:]]+)[^[:space:]"]+/\1<REDACTED>/g; s/(password|pass)[=:][^[:space:],"]+/\1=<REDACTED>/Ig'
	elif [ "$INIT_SYS" = systemd ] && command -v journalctl >/dev/null 2>&1; then
		say "--- 最近日志（journalctl -u $SERVICE_NAME，已脱敏）---"
		journalctl -u "$SERVICE_NAME" -n 10 --no-pager 2>/dev/null |
			sed -E 's/(-[pP][[:space:]]+)[^[:space:]"]+/\1<REDACTED>/g; s/(password|pass)[=:][^[:space:],"]+/\1=<REDACTED>/Ig'
	fi
}

do_status() {
	load_config || return 1

	st=$(service_state)
	[ -n "$st" ] || st=unknown
	ver=$("$BIN_PATH" -V 2>/dev/null || "$BIN_PATH" --version 2>/dev/null || echo "未知")

	say "=== vproxy 当前状态与配置 ==="
	say "运行环境  ：$INIT_SYS"
	say "服务状态  ：$(color_state "$st")（$ver）"
	if pid=$(vproxy_pid); then
		rss=$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status" 2>/dev/null || true)
		[ -n "$rss" ] && say "进程/内存 ：PID $pid，$(human_kb "$rss")" || say "进程      ：PID $pid"
	else
		say "进程      ：未运行"
	fi

	say "协议模式  ：$CFG_MODE"
	say "监听地址  ：$CFG_BIND"
	if [ -n "$CFG_FALLBACK" ]; then
		ip_info=$(iface_ip "$CFG_FALLBACK")
		[ -n "$ip_info" ] && say "出口绑定  ：$CFG_FALLBACK（$ip_info）" || say "出口绑定  ：$CFG_FALLBACK"
	else
		say "出口绑定  ：（系统默认）"
	fi

	[ -n "$CFG_USER" ] && say "用户名    ：$CFG_USER" || say "用户名    ：（无认证）"
	[ -n "$CFG_PASS" ] && say "密码      ：$CFG_PASS" || say "密码      ：（未设置）"

	say "日志级别  ：${CFG_LOG:-info（默认）}"
	say "最大并发  ：${CFG_CONC:-1024（默认）}"
	[ -n "$CFG_EXTRA_GLOBAL$CFG_EXTRA_SUB" ] && say "保留参数  ：$CFG_EXTRA_GLOBAL $CFG_EXTRA_SUB"
	say "防火墙    ：$(firewall_port_status "$CFG_PORT")"
	if [ "$INIT_SYS" = openrc ]; then
		say "配置文件  ：$CONF_FILE"
	else
		say "服务文件  ：$SERVICE_FILE"
		say "环境文件  ：$CONF_FILE"
	fi
}

do_restart() {
	need_root
	need_init || return 1
	if [ "$DRYRUN" = 1 ]; then
		if [ "$INIT_SYS" = openrc ]; then
			say "[DRYRUN] rc-service $SERVICE_NAME restart"
		else
			say "[DRYRUN] systemctl daemon-reload && systemctl restart $SERVICE_NAME"
		fi
		return 0
	fi
	say "正在重启 $SERVICE_NAME ..."
	if [ "$INIT_SYS" = openrc ]; then
		rc-service "$SERVICE_NAME" restart || {
			err "$SERVICE_NAME 重启命令返回失败"
			show_recent_log_masked
			return 1
		}
		sleep 1
		st=$(service_state)
		say "当前状态  ：$(color_state "$st")"
		[ "$st" = "started" ] || { err "$SERVICE_NAME 未处于 started 状态"; show_recent_log_masked; return 1; }
	else
		systemctl daemon-reload || { err "systemctl daemon-reload 失败"; return 1; }
		systemctl restart "$SERVICE_NAME" || {
			err "$SERVICE_NAME 重启命令返回失败"
			show_recent_log_masked
			return 1
		}
		sleep 1
		st=$(service_state)
		say "当前状态  ：$(color_state "$st")"
		[ "$st" = "active" ] || { err "$SERVICE_NAME 未处于 active 状态"; show_recent_log_masked; return 1; }
	fi
	if pid=$(vproxy_pid); then
		rss=$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status" 2>/dev/null || true)
		[ -n "$rss" ] && say "进程/内存 ：PID $pid，$(human_kb "$rss")" || say "进程      ：PID $pid"
	fi
}

update_firewall_port() {
	old_port="$1"
	new_port="$2"
	[ "$old_port" = "$new_port" ] && return 0
	valid_port "$new_port" || return 0

	if [ -r "$NFT_FILE" ]; then
		printf '检测到 %s，是否将防火墙中的 vproxy 端口从 %s 改为 %s 并重载？[y/N] ' "$NFT_FILE" "$old_port" "$new_port"
		read -r ans || return 0
		case "$ans" in y | Y | yes | YES) ;; *) say "已跳过防火墙修改（请自行确认端口 $new_port 已放行）。"; return 0 ;; esac
		if [ "$DRYRUN" = 1 ]; then
			say "[DRYRUN] 更新 $NFT_FILE: tcp dport $old_port -> $new_port；nft -c -f $NFT_MAIN；重载 nftables 并按需重启 fail2ban"
			return 0
		fi
		nft_bak="${NFT_FILE}.bak"
		cp -p "$NFT_FILE" "$nft_bak" || { err "备份 $NFT_FILE 失败"; return 1; }
		if grep -Eq "tcp[[:space:]]+dport[[:space:]]+${old_port}[[:space:]]+accept[[:space:]]+comment[[:space:]]+\"vproxy\"" "$NFT_FILE"; then
			sed -i -E "s|(tcp[[:space:]]+dport[[:space:]]+)${old_port}([[:space:]]+accept[[:space:]]+comment[[:space:]]+\"vproxy\")|\1${new_port}\2|" "$NFT_FILE"
		elif grep -Eq "tcp[[:space:]]+dport[[:space:]]+${new_port}([[:space:];}]|$)" "$NFT_FILE"; then
			say "$NFT_FILE 中已放行端口 $new_port。"
		else
			awk -v np="$new_port" '
				!done && /chain[[:space:]]+input[[:space:]]*\{/ { print; print "\t\ttcp dport " np " accept comment \"vproxy\""; done=1; next }
				{ print }
			' "$nft_bak" > "$NFT_FILE"
		fi
		if command -v nft >/dev/null 2>&1 && [ -r "$NFT_MAIN" ]; then
			if ! nft -c -f "$NFT_MAIN"; then
				err "nftables 语法校验失败，已回滚 $NFT_FILE"
				cp -p "$nft_bak" "$NFT_FILE"
				return 1
			fi
		fi
		if [ "$INIT_SYS" = openrc ]; then
			rc-service nftables reload || { err "nftables 重载失败，已回滚 $NFT_FILE"; cp -p "$nft_bak" "$NFT_FILE"; return 1; }
			rc-service fail2ban status >/dev/null 2>&1 && { rc-service fail2ban restart || err "警告：fail2ban 重启失败，请手动检查"; }
		else
			systemctl reload nftables 2>/dev/null || systemctl restart nftables || { err "nftables 重载失败，已回滚 $NFT_FILE"; cp -p "$nft_bak" "$NFT_FILE"; return 1; }
			systemctl is-active --quiet fail2ban 2>/dev/null && { systemctl restart fail2ban || err "警告：fail2ban 重启失败，请手动检查"; }
		fi
		say "nftables 防火墙已更新并重载（端口 $new_port）。"
		return 0
	fi

	if command -v ufw >/dev/null 2>&1; then
		ufw_out=$(ufw status 2>/dev/null || true)
		case "$ufw_out" in
			*"Status: active"*)
				printf '检测到 ufw 已启用，是否放行新端口 %s/tcp？（旧端口 %s 需按需手动删除）[y/N] ' "$new_port" "$old_port"
				read -r ans || return 0
				case "$ans" in y | Y | yes | YES) ;; *) say "已跳过 ufw 修改。"; return 0 ;; esac
				if [ "$DRYRUN" = 1 ]; then
					say "[DRYRUN] ufw allow ${new_port}/tcp"
				else
					ufw allow "${new_port}/tcp" || err "警告：ufw allow 失败，请手动检查"
				fi
				return 0
				;;
		esac
	fi

	say "提示：端口已从 $old_port 改为 $new_port，请确认服务商安全组 / NAT 映射与系统防火墙已放行 $new_port/tcp。"
}

write_systemd_files() {
	exec_start=$(build_systemd_execstart)
	if [ "$DRYRUN" = 1 ]; then
		say "[DRYRUN] 写入 $CONF_FILE（0600，密码已脱敏）："
		say "[DRYRUN]   PORT=$(env_dq "$CFG_PORT")"
		[ -n "$CFG_USER" ] && say "[DRYRUN]   USERNAME=$(env_dq "$CFG_USER")"
		[ -n "$CFG_PASS" ] && say "[DRYRUN]   PASSWORD=\"<REDACTED>\""
		say "[DRYRUN] 更新 $SERVICE_FILE 的 EnvironmentFile 与 ExecStart："
		say "[DRYRUN]   EnvironmentFile=$CONF_FILE"
		say "[DRYRUN]   ExecStart=$exec_start"
		return 0
	fi

	umask 077
	[ -f "$CONF_FILE" ] && cp -p "$CONF_FILE" "$BAK_CONF"
	cp -p "$SERVICE_FILE" "$BAK_SVC" || { err "备份 $SERVICE_FILE 失败"; return 1; }

	tmp_env="${CONF_FILE}.tmp.$$"
	{
		printf 'PORT=%s\n' "$(env_dq "$CFG_PORT")"
		[ -n "$CFG_USER" ] && printf 'USERNAME=%s\n' "$(env_dq "$CFG_USER")"
		[ -n "$CFG_PASS" ] && printf 'PASSWORD=%s\n' "$(env_dq "$CFG_PASS")"
	} > "$tmp_env" || { err "写入临时环境文件失败"; return 1; }
	chmod 600 "$tmp_env"
	mv "$tmp_env" "$CONF_FILE" || { err "替换 $CONF_FILE 失败"; return 1; }

	tmp_svc="${SERVICE_FILE}.tmp.$$"
	ENV_LINE="EnvironmentFile=$CONF_FILE" EXEC_LINE="ExecStart=$exec_start" awk '
		BEGIN { has_env = 0; has_exec = 0; in_svc = 0 }
		/^\[Service\][[:space:]]*$/ { in_svc = 1; print; next }
		/^\[/ {
			if (in_svc && !has_env) print ENVIRON["ENV_LINE"]
			in_svc = 0; print; next
		}
		in_svc && /^[[:space:]]*EnvironmentFile[[:space:]]*=/ {
			if (!has_env) { print ENVIRON["ENV_LINE"]; has_env = 1 }
			next
		}
		in_svc && /^[[:space:]]*ExecStart[[:space:]]*=/ {
			if (!has_env) { print ENVIRON["ENV_LINE"]; has_env = 1 }
			print ENVIRON["EXEC_LINE"]; has_exec = 1
			next
		}
		{ print }
		END {
			if (in_svc && !has_env) print ENVIRON["ENV_LINE"]
			if (!has_exec) exit 2
		}
	' "$SERVICE_FILE" > "$tmp_svc" || { err "更新 $SERVICE_FILE 失败"; return 1; }
	chmod 644 "$tmp_svc"
	mv "$tmp_svc" "$SERVICE_FILE" || { err "替换 $SERVICE_FILE 失败"; return 1; }
	say "已写入 $CONF_FILE 与 $SERVICE_FILE（备份在 $BAK_CONF / $BAK_SVC）"
}

restore_backup() {
	if [ "$INIT_SYS" = openrc ]; then
		[ -f "$BAK_CONF" ] || { err "找不到备份文件：$BAK_CONF"; return 1; }
		cp -p "$BAK_CONF" "$CONF_FILE"
		chmod 600 "$CONF_FILE"
	else
		[ -f "$BAK_SVC" ] && { cp -p "$BAK_SVC" "$SERVICE_FILE"; chmod 644 "$SERVICE_FILE"; }
		[ -f "$BAK_CONF" ] && { cp -p "$BAK_CONF" "$CONF_FILE"; chmod 600 "$CONF_FILE"; }
	fi
}

read_secret_twice() {
	if [ -t 0 ]; then
		old_tty=$(stty -g 2>/dev/null || true)
		stty -echo 2>/dev/null || true
	else
		old_tty=""
	fi
	printf '请输入新密码（直接回车取消；输入 none 清空密码）：' >/dev/tty 2>/dev/null || true
	IFS= read -r p1 || { [ -n "$old_tty" ] && stty "$old_tty" 2>/dev/null || true; printf '\n' >/dev/tty 2>/dev/null || true; return 1; }
	printf '\n' >/dev/tty 2>/dev/null || true
	if [ -z "$p1" ] || [ "$p1" = "none" ]; then
		[ -n "$old_tty" ] && stty "$old_tty" 2>/dev/null || true
		printf '%s' "$p1"
		return 0
	fi
	printf '请再次输入新密码：' >/dev/tty 2>/dev/null || true
	IFS= read -r p2 || { [ -n "$old_tty" ] && stty "$old_tty" 2>/dev/null || true; printf '\n' >/dev/tty 2>/dev/null || true; return 1; }
	printf '\n' >/dev/tty 2>/dev/null || true
	[ -n "$old_tty" ] && stty "$old_tty" 2>/dev/null || true
	if [ "$p1" != "$p2" ]; then
		err "两次输入的密码不一致"
		return 1
	fi
	printf '%s' "$p1"
}

do_config() {
	need_root
	load_config || return 1

	old_port="$CFG_PORT"
	new_mode="$CFG_MODE"
	new_host="$CFG_HOST"
	new_port="$CFG_PORT"
	new_fb="$CFG_FALLBACK"
	new_user="$CFG_USER"
	new_pass="$CFG_PASS"
	new_log="$CFG_LOG"
	new_conc="$CFG_CONC"

	say "=== 修改 vproxy 配置（$INIT_SYS，直接回车保持原值）==="

	printf '协议模式 auto/socks5/http/https [%s]: ' "$new_mode"
	IFS= read -r ans || return 1
	if [ -n "$ans" ]; then
		case "$ans" in
			auto | socks5 | http | https) new_mode="$ans" ;;
			*) err "不支持的协议模式：$ans"; return 1 ;;
		esac
	fi

	printf '监听地址（如 0.0.0.0 或 127.0.0.1）[%s]: ' "$new_host"
	IFS= read -r ans || return 1
	[ -n "$ans" ] && new_host="$ans"

	printf '监听端口 1-65535 [%s]: ' "$new_port"
	IFS= read -r ans || return 1
	if [ -n "$ans" ]; then
		valid_port "$ans" || { err "端口无效：$ans"; return 1; }
		new_port="$ans"
	fi

	if command -v ip >/dev/null 2>&1; then
		say "当前网卡：$(ip -br addr 2>/dev/null | awk '$1!="lo" {printf "%s(%s) ", $1, $3}' | sed 's/ $//')"
	fi
	printf '出口绑定 -f（网卡名或 IP，输入 none 清空）[%s]: ' "${new_fb:-默认}"
	IFS= read -r ans || return 1
	if [ "$ans" = "none" ]; then
		new_fb=""
	elif [ -n "$ans" ]; then
		new_fb="$ans"
	fi

	printf '认证用户名（输入 none 清空认证）[%s]: ' "${new_user:-无}"
	IFS= read -r ans || return 1
	if [ "$ans" = "none" ]; then
		new_user=""
		new_pass=""
	elif [ -n "$ans" ]; then
		new_user="$ans"
	fi

	if [ -n "$new_user" ]; then
		printf '是否修改密码？[y/N]: '
		IFS= read -r ans || return 1
		case "$ans" in
			y | Y | yes | YES)
				np=$(read_secret_twice) || return 1
				if [ "$np" = "none" ]; then
					new_pass=""
				elif [ -n "$np" ]; then
					new_pass="$np"
				fi
				;;
		esac
	fi

	printf '日志级别 trace/debug/info/warn/error [%s]: ' "${new_log:-info}"
	IFS= read -r ans || return 1
	if [ -n "$ans" ]; then
		case "$ans" in
			trace | debug | info | warn | error) new_log="$ans" ;;
			*) err "不支持的日志级别：$ans"; return 1 ;;
		esac
	fi

	printf '最大并发数 [%s]: ' "${new_conc:-1024}"
	IFS= read -r ans || return 1
	if [ -n "$ans" ]; then
		valid_pos_int "$ans" || { err "并发数无效：$ans"; return 1; }
		new_conc="$ans"
	fi

	CFG_MODE="$new_mode"
	CFG_BIND="${new_host}:${new_port}"
	CFG_HOST="$new_host"
	CFG_PORT="$new_port"
	CFG_FALLBACK="$new_fb"
	CFG_USER="$new_user"
	CFG_PASS="$new_pass"
	CFG_LOG="$new_log"
	CFG_CONC="$new_conc"

	say ""
	say "--- 即将应用的新配置 ---"
	say "运行环境  ：$INIT_SYS"
	say "协议模式  ：$CFG_MODE"
	say "监听地址  ：$CFG_BIND"
	say "出口绑定  ：${CFG_FALLBACK:-（系统默认）}"
	say "用户名    ：${CFG_USER:-（无认证）}"
	say "密码      ：${CFG_PASS:-（未设置）}"
	say "日志级别  ：${CFG_LOG:-info（默认）}"
	say "最大并发  ：${CFG_CONC:-1024（默认）}"
	[ -z "$CFG_USER" ] && say "${YELLOW}提醒：当前为无认证模式，公网暴露监听端口存在被滥用风险！${RESET}"

	printf '确认写入并重启 vproxy？[y/N]: '
	IFS= read -r ans || return 1
	case "$ans" in y | Y | yes | YES) ;; *) say "已取消，未做任何修改。"; return 0 ;; esac

	if [ "$INIT_SYS" = openrc ]; then
		if [ "$DRYRUN" = 1 ]; then
			CFG_PASS="<REDACTED>"
			args_safe=$(build_openrc_args)
			say "[DRYRUN] 写入 $CONF_FILE（密码已脱敏）："
			say "[DRYRUN] command_args=$(sh_quote "$args_safe")"
			[ "$old_port" != "$new_port" ] && say "[DRYRUN] 提示：端口由 $old_port 改为 $new_port，可联动更新防火墙"
			return 0
		fi
		args=$(build_openrc_args)
		line="command_args=$(sh_quote "$args")"
		umask 077
		cp -p "$CONF_FILE" "$BAK_CONF" || { err "备份 $CONF_FILE 失败"; return 1; }
		tmp="${CONF_FILE}.tmp.$$"
		printf '%s\n' "$line" > "$tmp" || { err "写入临时文件失败"; return 1; }
		chmod 600 "$tmp"
		mv "$tmp" "$CONF_FILE" || { err "替换 $CONF_FILE 失败"; return 1; }
		say "已写入 $CONF_FILE（旧配置备份在 $BAK_CONF）"
	else
		write_systemd_files || return 1
		[ "$DRYRUN" = 1 ] && {
			[ "$old_port" != "$new_port" ] && say "[DRYRUN] 提示：端口由 $old_port 改为 $new_port，可联动更新防火墙"
			return 0
		}
	fi

	[ "$old_port" != "$new_port" ] && update_firewall_port "$old_port" "$new_port"

	if ! do_restart; then
		printf '启动失败，是否回滚到旧配置并重试重启？[Y/n]: '
		IFS= read -r ans || return 1
		case "$ans" in
			n | N | no | NO) return 1 ;;
			*) restore_backup && do_restart ;;
		esac
	fi
}

is_installed() {
	[ -x "$BIN_PATH" ] || return 1
	if [ "$INIT_SYS" = openrc ]; then
		[ -f "$SERVICE_FILE" ] && [ -f "$CONF_FILE" ]
	elif [ "$INIT_SYS" = systemd ]; then
		[ -f "$SERVICE_FILE" ]
	else
		return 1
	fi
}

arch_target() {
	case "$(uname -m)" in
		x86_64 | amd64) echo x86_64-unknown-linux-musl ;;
		aarch64 | arm64) echo aarch64-unknown-linux-musl ;;
		armv7l) echo armv7-unknown-linux-musleabihf ;;
		armv6l) echo arm-unknown-linux-musleabihf ;;
		i386 | i686) echo i686-unknown-linux-musl ;;
		*) return 1 ;;
	esac
}

installed_version() {
	[ -x "$BIN_PATH" ] || return 0
	("$BIN_PATH" -V 2>/dev/null || "$BIN_PATH" --version 2>/dev/null || true) | awk '{print $NF}' | tr -d 'v\r' | head -n 1
}

gen_password() {
	if [ -r /dev/urandom ]; then
		tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 16
	else
		date +%s%N | sha256sum | cut -c1-16
	fi
}

port_in_use() {
	p="$1"
	if command -v ss >/dev/null 2>&1; then
		[ -n "$(ss -H -ltn "sport = :$p" 2>/dev/null || true)" ]
		return $?
	elif command -v netstat >/dev/null 2>&1; then
		netstat -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${p}$"
		return $?
	fi
	return 1
}

ensure_deps() {
	missing=""
	command -v curl >/dev/null 2>&1 || missing="$missing curl"
	command -v tar >/dev/null 2>&1 || missing="$missing tar"
	command -v ip >/dev/null 2>&1 || missing="$missing iproute2"
	[ -d /etc/ssl/certs ] || missing="$missing ca-certificates"
	[ -z "$missing" ] && return 0

	if [ "$DRYRUN" = 1 ]; then
		say "[DRYRUN] 将安装缺失依赖：$missing"
		return 0
	fi
	say "正在安装缺失依赖：$missing ..."
	if [ "$INIT_SYS" = openrc ] && command -v apk >/dev/null 2>&1; then
		# shellcheck disable=SC2086
		apk add --no-cache $missing || { err "apk 安装依赖失败"; return 1; }
	elif command -v apt-get >/dev/null 2>&1; then
		apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y $missing || { err "apt-get 安装依赖失败"; return 1; }
	else
		err "请先手动安装依赖：$missing"
		return 1
	fi
}

# 从 GitHub Release API 查询最新版本并下载解压到 $CACHE_DIR/vproxy
# 设置：REL_TAG REL_VER REL_URL FETCHED_BIN
fetch_latest_binary() {
	target=$(arch_target) || { err "不支持的 CPU 架构：$(uname -m)"; return 1; }
	REL_TAG=""; REL_VER=""; REL_URL=""; FETCHED_BIN=""

	if [ "$DRYRUN" = 1 ]; then
		say "[DRYRUN] 将从 $REPO_API 查询 $target 最新 Release 并下载至 $CACHE_DIR"
		REL_TAG="v0.0.0-dryrun"
		REL_VER="0.0.0-dryrun"
		return 0
	fi

	mkdir -p "$CACHE_DIR"
	json="$CACHE_DIR/release.json"
	curl -fsSL --connect-timeout 20 --max-time 60 "$REPO_API" -o "$json" || { err "访问 GitHub Release API 失败"; return 1; }
	REL_TAG=$(grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' "$json" | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/')
	REL_VER=$(printf '%s' "$REL_TAG" | sed 's/^v//')
	REL_URL=$(grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*'"$target"'\.tar\.gz"' "$json" | grep -o 'https://[^"]*' | head -n 1)
	[ -n "$REL_URL" ] || { err "未找到 $target 对应的 Release 压缩包"; return 1; }
	case "$REL_URL" in
		https://github.com/0x676e67/vproxy/releases/download/*) ;;
		*) err "下载地址异常：$REL_URL"; return 1 ;;
	esac

	if [ "${1:-}" = "check-only" ]; then
		return 0
	fi

	tgz="$CACHE_DIR/vproxy-$target.tar.gz"
	say "正在下载 vproxy ${REL_TAG:-latest}（$target）..."
	curl -fL --connect-timeout 20 --max-time 300 "$REL_URL" -o "$tgz" || { err "下载 vproxy 失败"; return 1; }

	member=$(tar -tzf "$tgz" | awk '/(^|\/)vproxy$/ {print; exit}')
	[ -n "$member" ] || { err "压缩包中未找到 vproxy 可执行文件"; return 1; }
	tar -xzf "$tgz" -C "$CACHE_DIR" "$member" || { err "解压 vproxy 失败"; return 1; }
	FETCHED_BIN="$CACHE_DIR/$member"
	[ -f "$FETCHED_BIN" ] || { err "解压后未找到 $FETCHED_BIN"; return 1; }
	chmod 755 "$FETCHED_BIN"
	"$FETCHED_BIN" --version >/dev/null 2>&1 || "$FETCHED_BIN" -V >/dev/null 2>&1 || { err "下载的 vproxy 无法运行"; return 1; }
}

install_service_files() {
	if [ "$INIT_SYS" = openrc ]; then
		args=$(build_openrc_args)
		line="command_args=$(sh_quote "$args")"
		if [ "$DRYRUN" = 1 ]; then
			say "[DRYRUN] 写入 $CONF_FILE（0600，密码已脱敏）与 $SERVICE_FILE（0755）"
			CFG_PASS="<REDACTED>"
			say "[DRYRUN] command_args=$(sh_quote "$(build_openrc_args)")"
			return 0
		fi
		umask 077
		mkdir -p "$(dirname "$CONF_FILE")" "$(dirname "$SERVICE_FILE")" "$(dirname "$LOG_FILE")"
		printf '%s\n' "$line" > "$CONF_FILE"
		chmod 600 "$CONF_FILE"
		cat > "$SERVICE_FILE" <<SERVICE_EOF
#!/sbin/openrc-run
description="vproxy Proxy Service"
command="$BIN_PATH"
command_background=true
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="$LOG_FILE"
error_log="$LOG_FILE"
depend() {
    need net
}
SERVICE_EOF
		chmod 755 "$SERVICE_FILE"
	else
		exec_start=$(build_systemd_execstart)
		if [ "$DRYRUN" = 1 ]; then
			say "[DRYRUN] 写入 $CONF_FILE（0600，密码已脱敏）与 $SERVICE_FILE（0644）"
			say "[DRYRUN] ExecStart=$exec_start"
			return 0
		fi
		umask 077
		mkdir -p "$(dirname "$CONF_FILE")" "$(dirname "$SERVICE_FILE")" "$(dirname "$LOG_FILE")"
		{
			printf 'PORT=%s\n' "$(env_dq "$CFG_PORT")"
			[ -n "$CFG_USER" ] && printf 'USERNAME=%s\n' "$(env_dq "$CFG_USER")"
			[ -n "$CFG_PASS" ] && printf 'PASSWORD=%s\n' "$(env_dq "$CFG_PASS")"
		} > "$CONF_FILE"
		chmod 600 "$CONF_FILE"
		cat > "$SERVICE_FILE" <<UNIT_EOF
[Unit]
Description=vproxy Proxy Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=$CONF_FILE
ExecStart=$exec_start
Restart=on-failure
RestartSec=5
UMask=0077
StandardOutput=append:$LOG_FILE
StandardError=append:$LOG_FILE

[Install]
WantedBy=multi-user.target
UNIT_EOF
		chmod 644 "$SERVICE_FILE"
	fi
	if [ ! -L "$LOG_FILE" ]; then
		touch "$LOG_FILE"
		chmod 600 "$LOG_FILE"
	fi
}

setup_cron_log_cleanup() {
	[ "$DRYRUN" = 1 ] && { say "[DRYRUN] 追加每周日 00:00 清空 $LOG_FILE 的定时任务"; return 0; }
	command -v crontab >/dev/null 2>&1 || { say "提示：未检测到 crontab，跳过日志定时清理设置。"; return 0; }
	task="0 0 * * 0 : > $LOG_FILE"
	mkdir -p "$CACHE_DIR"
	cfile="$CACHE_DIR/crontab.tmp"
	cerr="$CACHE_DIR/crontab.err"
	: > "$cfile"
	if ! crontab -l > "$cfile" 2> "$cerr"; then
		if ! grep -Eqi 'no crontab|can.t open.*No such file or directory' "$cerr"; then
			say "提示：读取现有 crontab 失败，跳过日志清理定时任务。"
			return 0
		fi
		: > "$cfile"
	fi
	if ! grep -Fxq "$task" "$cfile"; then
		printf '\n%s\n' "$task" >> "$cfile"
		crontab "$cfile" || say "提示：写入 crontab 失败，跳过日志清理。"
	fi
	if [ "$INIT_SYS" = openrc ]; then
		# 若已有 crond 进程（例如 dcron），不要重复启动避免双实例
		if ! pidof crond >/dev/null 2>&1 && [ -f /etc/init.d/crond ]; then
			rc-update add crond default >/dev/null 2>&1 || true
			rc-service crond start >/dev/null 2>&1 || true
		fi
	elif command -v systemctl >/dev/null 2>&1; then
		systemctl enable --now cron >/dev/null 2>&1 || systemctl enable --now crond >/dev/null 2>&1 || true
	fi
}

enable_firewall_port() {
	p="$1"
	valid_port "$p" || return 0
	if [ -r "$NFT_FILE" ]; then
		if grep -Eq "tcp[[:space:]]+dport[[:space:]]+${p}([[:space:];}]|$)" "$NFT_FILE"; then
			say "防火墙 $NFT_FILE 已放行端口 $p。"
			return 0
		fi
		printf '检测到 %s，是否添加 tcp dport %s 放行规则并重载？[y/N] ' "$NFT_FILE" "$p"
		read -r ans || return 0
		case "$ans" in y | Y | yes | YES) ;; *) return 0 ;; esac
		[ "$DRYRUN" = 1 ] && { say "[DRYRUN] 在 $NFT_FILE 放行 $p/tcp 并重载 nftables"; return 0; }
		nft_bak="${NFT_FILE}.bak"
		cp -p "$NFT_FILE" "$nft_bak" || return 1
		awk -v np="$p" '
			!done && /chain[[:space:]]+input[[:space:]]*\{/ { print; print "\t\ttcp dport " np " accept comment \"vproxy\""; done=1; next }
			{ print }
		' "$nft_bak" > "$NFT_FILE"
		if command -v nft >/dev/null 2>&1 && [ -r "$NFT_MAIN" ] && ! nft -c -f "$NFT_MAIN"; then
			err "nftables 语法校验失败，已回滚 $NFT_FILE"
			cp -p "$nft_bak" "$NFT_FILE"
			return 1
		fi
		if [ "$INIT_SYS" = openrc ]; then
			rc-service nftables reload || { err "nftables 重载失败，已回滚 $NFT_FILE"; cp -p "$nft_bak" "$NFT_FILE"; return 1; }
			rc-service fail2ban status >/dev/null 2>&1 && rc-service fail2ban restart || true
		else
			systemctl reload nftables 2>/dev/null || systemctl restart nftables || { err "nftables 重载失败，已回滚 $NFT_FILE"; cp -p "$nft_bak" "$NFT_FILE"; return 1; }
			systemctl is-active --quiet fail2ban 2>/dev/null && systemctl restart fail2ban || true
		fi
		say "nftables 已放行端口 $p。"
		return 0
	fi
	if command -v ufw >/dev/null 2>&1; then
		ufw_out=$(ufw status 2>/dev/null || true)
		case "$ufw_out" in
			*"Status: active"*)
				printf '检测到 ufw 已启用，是否放行 %s/tcp？[y/N] ' "$p"
				read -r ans || return 0
				case "$ans" in y | Y | yes | YES) ;; *) return 0 ;; esac
				[ "$DRYRUN" = 1 ] && { say "[DRYRUN] ufw allow ${p}/tcp"; return 0; }
				ufw allow "${p}/tcp" || err "警告：ufw allow 失败"
				;;
		esac
	fi
}

self_test_local() {
	[ "$DRYRUN" = 1 ] && return 0
	command -v curl >/dev/null 2>&1 || return 0
	say ""
	say "正在服务器本机回环测试 127.0.0.1:$CFG_PORT ..."
	for proto in http socks5h; do
		if [ -n "$CFG_USER" ]; then
			ip_out=$(curl -fsS --max-time 15 --noproxy "" --proxy "${proto}://127.0.0.1:${CFG_PORT}" --proxy-user "${CFG_USER}:${CFG_PASS}" https://api.ip.sb/ip 2>/dev/null || true)
		else
			ip_out=$(curl -fsS --max-time 15 --noproxy "" --proxy "${proto}://127.0.0.1:${CFG_PORT}" https://api.ip.sb/ip 2>/dev/null || true)
		fi
		if [ -n "$ip_out" ]; then
			say "  $proto 测试通过，出口 IP：$ip_out"
		else
			say "  ${YELLOW}$proto 测试未通过${RESET}（可能是测试站不可达或出口网卡配置问题，服务已保留供排查）"
		fi
	done
}

do_update() {
	need_root
	need_init || return 1
	if [ ! -x "$BIN_PATH" ]; then
		say "尚未检测到 $BIN_PATH，请先安装。"
		do_install
		return $?
	fi
	ensure_deps || return 1
	cur=$(installed_version)
	fetch_latest_binary check-only || return 1
	say "当前版本：${cur:-未知}，最新版本：${REL_VER:-未知}"
	if [ "$DRYRUN" != 1 ] && [ -n "$cur" ] && [ -n "$REL_VER" ] && [ "$cur" = "$REL_VER" ]; then
		say "已是最新版本，无需升级，未重启服务。"
		return 0
	fi
	if [ "$DRYRUN" = 1 ]; then
		say "[DRYRUN] 将下载 $REL_TAG 并替换 $BIN_PATH 后重启 $SERVICE_NAME（保留原配置）"
		return 0
	fi
	fetch_latest_binary || return 1
	mkdir -p "$(dirname "$BIN_PATH")"
	cp -f "$FETCHED_BIN" "${BIN_PATH}.new"
	chmod 755 "${BIN_PATH}.new"
	mv -f "${BIN_PATH}.new" "$BIN_PATH"
	say "已更新二进制为 $REL_TAG（保留原配置）"
	do_restart
}

do_install() {
	need_root
	need_init || return 1

	if is_installed; then
		cur=$(installed_version)
		printf '检测到已安装 vproxy（%s），是否检查并升级二进制（保留原配置）？[Y/n]: ' "${cur:-未知}"
		IFS= read -r ans || return 1
		case "$ans" in
			n | N | no | NO) say "已取消。如需改配置请选择菜单 3。"; return 0 ;;
			*) do_update; return $? ;;
		esac
	fi

	say "=== 安装 vproxy（$INIT_SYS）==="
	printf '服务器类型：1) 普通 VPS  2) NAT VPS [1]: '
	IFS= read -r vps_mode || return 1
	vps_mode=${vps_mode:-1}
	case "$vps_mode" in 1 | 2) ;; *) err "请选择 1 或 2"; return 1 ;; esac

	printf '协议模式 auto/socks5/http/https [auto]: '
	IFS= read -r new_mode || return 1
	new_mode=${new_mode:-auto}
	case "$new_mode" in auto | socks5 | http | https) ;; *) err "不支持的协议模式：$new_mode"; return 1 ;; esac

	printf '监听地址 [0.0.0.0]: '
	IFS= read -r new_host || return 1
	new_host=${new_host:-0.0.0.0}

	printf '监听端口 1-65535 [10808]: '
	IFS= read -r new_port || return 1
	new_port=${new_port:-10808}
	valid_port "$new_port" || { err "端口无效：$new_port"; return 1; }
	if port_in_use "$new_port"; then
		err "端口 $new_port 已被占用，请换一个端口"
		return 1
	fi

	if command -v ip >/dev/null 2>&1; then
		say "当前网卡：$(ip -br addr 2>/dev/null | awk '$1!="lo" {printf "%s(%s) ", $1, $3}' | sed 's/ $//')"
	fi
	printf '出口绑定 -f（网卡名或 IP，回车不绑）: '
	IFS= read -r new_fb || return 1
	[ "$new_fb" = "none" ] && new_fb=""

	printf '代理用户名（回车默认 proxy；输入 none 无认证）[proxy]: '
	IFS= read -r new_user || return 1
	if [ "$new_user" = "none" ]; then
		new_user=""
		new_pass=""
	else
		new_user=${new_user:-proxy}
		printf '代理密码（直接回车自动生成 16 位随机密码）: '
		IFS= read -r new_pass || return 1
		[ -z "$new_pass" ] && new_pass=$(gen_password)
	fi

	printf '日志级别 trace/debug/info/warn/error [info]: '
	IFS= read -r new_log || return 1
	new_log=${new_log:-info}
	case "$new_log" in trace | debug | info | warn | error) ;; *) err "不支持的日志级别：$new_log"; return 1 ;; esac

	printf '最大并发数 [1024]: '
	IFS= read -r new_conc || return 1
	new_conc=${new_conc:-1024}
	valid_pos_int "$new_conc" || { err "并发数无效：$new_conc"; return 1; }

	CFG_MODE="$new_mode"
	CFG_HOST="$new_host"
	CFG_PORT="$new_port"
	CFG_BIND="${new_host}:${new_port}"
	CFG_FALLBACK="$new_fb"
	CFG_USER="$new_user"
	CFG_PASS="$new_pass"
	CFG_LOG="$new_log"
	CFG_CONC="$new_conc"
	CFG_EXTRA_GLOBAL=""
	CFG_EXTRA_SUB=""

	say ""
	say "--- 即将安装的配置 ---"
	say "运行环境  ：$INIT_SYS"
	say "协议模式  ：$CFG_MODE"
	say "监听地址  ：$CFG_BIND"
	say "出口绑定  ：${CFG_FALLBACK:-（系统默认）}"
	say "用户名    ：${CFG_USER:-（无认证）}"
	say "密码      ：${CFG_PASS:-（未设置）}"
	say "日志级别  ：$CFG_LOG"
	say "最大并发  ：$CFG_CONC"
	[ -z "$CFG_USER" ] && say "${YELLOW}提醒：无认证模式暴露公网存在被滥用风险！${RESET}"

	printf '确认开始安装？[Y/n]: '
	IFS= read -r ans || return 1
	case "$ans" in n | N | no | NO) say "已取消。"; return 0 ;; esac

	ensure_deps || return 1
	if [ "$DRYRUN" = 1 ]; then
		fetch_latest_binary || return 1
		install_service_files || return 1
		setup_cron_log_cleanup
		say "[DRYRUN] 将启用开机自启并启动 $SERVICE_NAME，随后本机回环测试 127.0.0.1:$CFG_PORT"
		return 0
	fi

	fetch_latest_binary || return 1
	mkdir -p "$(dirname "$BIN_PATH")"
	cp -f "$FETCHED_BIN" "${BIN_PATH}.new"
	chmod 755 "${BIN_PATH}.new"
	mv -f "${BIN_PATH}.new" "$BIN_PATH"

	install_service_files || return 1
	enable_firewall_port "$CFG_PORT"

	if [ "$INIT_SYS" = openrc ]; then
		rc-service "$SERVICE_NAME" start || { err "启动失败"; show_recent_log_masked; return 1; }
		sleep 1
		st=$(service_state)
		[ "$st" = "started" ] || { err "服务未处于 started 状态（$st）"; show_recent_log_masked; return 1; }
		rc-update add "$SERVICE_NAME" default >/dev/null 2>&1 || true
	else
		systemctl daemon-reload
		systemctl enable --now "$SERVICE_NAME" || { err "启动失败"; show_recent_log_masked; return 1; }
		sleep 1
		st=$(service_state)
		[ "$st" = "active" ] || { err "服务未处于 active 状态（$st）"; show_recent_log_masked; return 1; }
	fi

	setup_cron_log_cleanup
	self_test_local

	say ""
	say "${GREEN}vproxy 安装完成！${RESET}"
	say "监听端口：$CFG_PORT（协议：$CFG_MODE）"
	say "用户名  ：${CFG_USER:-（无认证）}"
	say "密码    ：${CFG_PASS:-（未设置）}"
	if [ "$vps_mode" = 2 ]; then
		say "NAT VPS：请在商家面板确认公网 TCP 端口映射到内部端口 $CFG_PORT，客户端使用公网地址和映射端口。"
	else
		say "普通 VPS：客户端使用服务器公网 IPv4 和端口 $CFG_PORT（请确认安全组/防火墙已放行）。"
	fi
}

do_uninstall() {
	need_root
	need_init || return 1
	if [ "$DRYRUN" = 1 ]; then
		say "[DRYRUN] 将停止并禁用 $SERVICE_NAME，移除 $BIN_PATH、$SERVICE_FILE、$CONF_FILE 与日志清理 cron 行"
		return 0
	fi
	printf '确定卸载 vproxy（服务、程序、配置文件将被移除）？输入 yes 确认: '
	IFS= read -r ans || return 1
	[ "$ans" = "yes" ] || { say "已取消。"; return 0; }

	if [ "$INIT_SYS" = openrc ]; then
		rc-service "$SERVICE_NAME" stop >/dev/null 2>&1 || true
		rc-update del "$SERVICE_NAME" default >/dev/null 2>&1 || true
	else
		systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
		systemctl daemon-reload >/dev/null 2>&1 || true
	fi
	rm -f "$SERVICE_FILE" "$CONF_FILE" "$BAK_CONF" "$BAK_SVC" "$BIN_PATH"
	if command -v crontab >/dev/null 2>&1; then
		mkdir -p "$CACHE_DIR"
		if crontab -l > "$CACHE_DIR/crontab.old" 2>/dev/null; then
			grep -Fv ": > $LOG_FILE" "$CACHE_DIR/crontab.old" > "$CACHE_DIR/crontab.new" || true
			crontab "$CACHE_DIR/crontab.new" 2>/dev/null || true
		fi
	fi
	[ "$INIT_SYS" = systemd ] && systemctl daemon-reload >/dev/null 2>&1 || true
	say "vproxy 已卸载（日志文件 $LOG_FILE 与防火墙规则保留，请按需手动清理）。"
}

do_menu() {
	[ -t 0 ] || { err "当前不是交互终端，请用子命令：vp status | restart | config | install | update | uninstall"; exit 2; }
	while true; do
		say ""
		say "======== vproxy 代理管理 ========"
		if ! is_installed; then
			say "${YELLOW}提示：检测到本机尚未安装 vproxy，请输入 4 开始安装。${RESET}"
		fi
		say "  1) 查看当前配置"
		say "  2) 重启"
		say "  3) 修改配置"
		say "  4) 安装 / 升级"
		say "  5) 卸载"
		say "  0) 退出"
		printf '请选择 [0-5]: '
		IFS= read -r choice || { say ""; return 0; }
		say ""
		case "$choice" in
			1) do_status || true ;;
			2) do_restart || true ;;
			3) do_config || true ;;
			4) do_install || true ;;
			5) do_uninstall || true ;;
			0 | q | Q) return 0 ;;
			*) err "无效选项：$choice（请输入 0-5）" ;;
		esac
	done
}

cmd=${1:-menu}
[ $# -gt 0 ] && shift
case "$cmd" in
	menu) do_menu ;;
	status | show) do_status ;;
	restart) do_restart ;;
	config | edit) do_config ;;
	install) do_install ;;
	update | upgrade) do_update ;;
	uninstall | remove) do_uninstall ;;
	-h | --help | help)
		say "用法：vp [menu | status | restart | config | install | update | uninstall]"
		;;
	*)
		err "未知命令：$cmd（用法：vp [menu | status | restart | config | install | update | uninstall]）"
		exit 1
		;;
esac
