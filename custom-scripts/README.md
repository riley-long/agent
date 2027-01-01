# custom-scripts

从 GitHub 直接安装、升级和管理 `monitor-agent` 的辅助脚本，不依赖 hub 自身的 `/install.sh` 和 `/agent/*` 下载接口。

本目录不硬编码任何面板域名或节点令牌，可以放在公开仓库里。

## 文件说明

| 文件 | 作用 |
|---|---|
| `ma.sh` | 管理脚本本体，安装为 `/usr/local/bin/ma`（兼容软链接：`magent`、`monitor-agent-update`、`monitor-agent-install`） |
| `setup-helper.sh` | 一键安装/更新 `ma`；若本机未装 agent 会直接提示输入 hub 地址、token、上报间隔（默认 5 秒），完成后自动进入 `ma` 菜单 |
| `node-install.sh` | 供 hub 反向代理把 `/install.sh` 302 重定向到这里使用：直接使用面板命令自带的参数完成安装（新装默认 5 秒，**不再重复询问**），打印状态后自动进入 `ma` 菜单 |
| `vp.sh` | 独立的 `vproxy` 通用管理脚本（与 `monitor-agent` 无关，暂存于此），安装为 `/usr/local/bin/vp`，兼容 Alpine/OpenRC 与 Debian/Ubuntu/systemd |
| `magent.sh`、`monitor-agent-install.sh` | 旧版脚本，已被 `ma.sh` 取代，仅为兼容保留 |

## 两种安装入口

### 1. 复制面板命令（推荐，免输入）

在后台节点安装弹窗点「复制」，直接粘贴到 VPS 执行（Caddy 会把 `/install.sh` 重定向到 `node-install.sh`）：
- 自动装好 `ma` 并用命令里的 hub 地址和 token 直接完成安装（无额外提示）；
- 新节点未指定 `--interval` 时默认设为 **5 秒**；已有节点保持原间隔；
- `--upgrade` 没有新版时自动跳过、不重启；
- 安装或升级完成后显示当前状态并自动进入 `ma` 菜单（非交互环境或设 `MA_NO_MENU=1` 时不进菜单）。

### 2. 从 GitHub 直接运行一键脚本

```sh
curl -fsSL https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts/setup-helper.sh | sh
```

- 本机未安装 agent 时，自动提示输入 hub 地址、节点 token 和上报间隔（回车默认 5 秒）；
- 本机已安装 agent 时，只更新 `ma` 不动 agent，并直接进入 `ma` 菜单。

## 常用操作

运行 `ma` 进入菜单：

```
======== monitor-agent 管理 (ma) ========
  1) 查看状态
  2) 重启
  3) 升级
  4) 卸载
  5) 安装 / 重装（更换 hub 或 token）
  6) 修改上报间隔
  0) 退出
```

在已安装机器上选 `5` 重装时，会自动带入当前 `/opt/monitor/agent.env` 里的 hub 地址、token（脱敏显示）及当前上报间隔，直接回车即可沿用。

| 命令 | 作用 |
|---|---|
| `ma status` | 服务状态（运行中绿色，其他红色）、开机自启、hub 地址、进程 PID、内存（自动换算 kB / MB / GB）、上报间隔和连接 |
| `ma restart` | 重启 agent 服务 |
| `ma update` | 下载最新 agent 与本机逐字节比对，**相同则不重启**；有新版才升级并沿用原配置 |
| `ma uninstall` | 输入 `yes` 确认后调用官方 `install.sh --uninstall` 卸载 |
| `ma interval <秒>` | 修改已安装 agent 的上报间隔（1-3600），沿用现有程序、不换版本 |
| `ma install [--server URL] [--interval 5] [token]` | 安装或重装节点 |
| `ma official <install.sh参数>` | 供 `node-install.sh` 调用（设 `MAGENT_DRYRUN=1` 仅打印最终命令） |

## 说明

- 支持 `x86_64`（`amd64`）与 `aarch64`（`arm64`）架构的 Linux，systemd（Debian、Ubuntu）和 OpenRC（Alpine）均可。
- 目标机器需要能访问 GitHub。
- 官方 `install.sh` 托管在 `monitor-probe/monitor` 仓库；脚本仅在需要时下载它，不会安装 hub。

## 附：vproxy 通用管理脚本（`vp.sh`）

```sh
curl -fsSL https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts/vp.sh -o /usr/local/bin/vp && chmod 755 /usr/local/bin/vp && vp
```

- 兼容 Alpine/OpenRC（`/etc/conf.d/vproxy`）与 Debian/Ubuntu/systemd（兼容 `PORT`/`USERNAME`/`PASSWORD` 分离式 `EnvironmentFile` 与内联 `ExecStart=`）。
- 菜单：`1) 查看当前配置`、`2) 重启`、`3) 修改配置`（自动备份、保留额外参数、改端口可提示联动 `nftables`/`ufw`、重启失败可一键回滚）、`4) 安装 / 升级`（未安装时从 `0x676e67/vproxy` GitHub Release 自动下载安装、支持随机生成密码、开机自启与日志定期清空；已安装时比对版本并跳过同版重启）、`5) 卸载`、`0) 退出`。
- 也支持子命令：`vp status`、`vp restart`、`vp config`、`vp install`、`vp update`、`vp uninstall`。
- 测试用环境变量：`VP_INIT`、`VP_BIN`、`VP_CONF`、`VP_SERVICE`、`VP_LOG`、`VP_NFT`、`VP_CACHE`、`VP_DRYRUN=1`。
