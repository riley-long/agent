# custom-scripts

从 GitHub 直接安装、升级和管理 `monitor-agent` 的辅助脚本，不依赖 hub 自身的 `/install.sh` 和 `/agent/*` 下载接口。

本目录不硬编码任何面板域名或节点令牌，可以放在公开仓库里。

## 文件说明

| 文件 | 作用 |
|---|---|
| `setup-helper.sh` | 一键把 `magent` 装到 `/usr/local/bin/magent`，并建立兼容命令 `monitor-agent-update`、`monitor-agent-install`；不会改动或重启正在运行的 agent |
| `magent.sh` | 管理脚本本体：菜单式查看状态、重启、升级、卸载、安装 |
| `node-install.sh` | 供 hub 反向代理把 `/install.sh` 302 重定向到这里使用：装好/刷新 `magent` 后，按原参数调用 GitHub 上的官方 `install.sh` 与 agent 二进制；新装未指定 `--interval` 时默认 5 秒 |
| `monitor-agent-install.sh` | 旧版脚本，已被 `magent.sh` 取代，仅为兼容保留 |

## 一键安装管理脚本（在目标 VPS 上以 root 执行）

```sh
curl -fsSL https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts/setup-helper.sh | sh
```

重复运行即可把 `magent` 更新到仓库里的最新版。

## 使用方法

### 菜单方式

```sh
magent
```

```
======== monitor-agent 管理 ========
  1) 查看状态
  2) 重启
  3) 升级
  4) 卸载
  5) 安装（新节点）
  6) 修改上报间隔
  0) 退出
```

### 命令方式

| 命令 | 作用 |
|---|---|
| `magent status` | 服务状态（运行中绿色，其他红色）、开机自启、hub 地址、进程 PID、内存（自动换算 kB / MB / GB）、上报间隔和连接 |
| `magent restart` | 重启 agent 服务 |
| `magent update` | 下载最新 agent 与本机程序逐字节比对，**相同则不重启**；有新版才用官方 `install.sh --upgrade` 升级，沿用原有 hub 地址、token 和上报间隔 |
| `magent uninstall` | 输入 `yes` 确认后调用官方 `install.sh --uninstall` 卸载；面板中的节点记录需手动删除 |
| `magent interval <秒>` | 修改已安装 agent 的上报间隔（1-3600），沿用本机现有程序、不换版本，只重启一次服务 |
| `magent install --server https://<面板域名> [--interval 5] <节点token>` | 安装新节点；不写 `--interval` 时菜单会询问，回车默认 **5 秒**（官方脚本默认是 1 秒）。也可用 `MONITOR_SERVER=https://<面板域名> magent install <节点token>`，或在菜单里按提示输入 |
| `magent official <install.sh参数>` | 供 `node-install.sh` 调用，使面板生成的新增/升级/卸载命令无需改动即可从 GitHub 拉取文件；设置 `MAGENT_DRYRUN=1` 时只打印最终命令 |

兼容旧用法：`monitor-agent-update` 等同于 `magent update`，`monitor-agent-install` 等同于 `magent install`。

## 说明

- 支持 `x86_64`（`amd64`）与 `aarch64`（`arm64`）架构的 Linux，systemd（Debian、Ubuntu）和 OpenRC（Alpine）均可。
- 目标机器需要能访问 GitHub。
- 官方 `install.sh` 托管在 `monitor-probe/monitor` 仓库；脚本只在安装、升级（检测到新版时）或卸载时下载它，不会安装 hub。
