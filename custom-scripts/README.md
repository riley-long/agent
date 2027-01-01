# custom-scripts

用于从 GitHub 直接拉取并安装或升级 `monitor-agent` 的辅助脚本（不依赖 hub 自身的 `/install.sh` 和 `/agent/*` 下载接口）。

本目录不硬编码任何面板域名或节点令牌，可安全存放于公开 fork 中。

## 文件说明

| 文件 | 作用 |
|---|---|
| `setup-helper.sh` | 一键将辅助脚本安装到 `/usr/local/bin/monitor-agent-install`，并创建 `monitor-agent-update` 软链接；不会改动或重启正在运行的 agent |
| `monitor-agent-install.sh` | 辅助脚本本体，支持安装新节点和升级已有节点 |

## 一键安装辅助脚本（在目标 VPS 上以 root 执行）

```sh
curl -fsSL https://raw.githubusercontent.com/riley-long/agent/main/custom-scripts/setup-helper.sh | sh
```

如果目标机器已将仓库 clone 到本地，也可直接把 `monitor-agent-install.sh` 复制到 `/usr/local/bin/monitor-agent-install`，加可执行权限后建立同名软链接 `monitor-agent-update`。

## 使用方法

### 1. 升级已有节点

```sh
monitor-agent-update
```

- 从 GitHub 下载最新的 `monitor-agent` 二进制到 `/var/cache/monitor-agent-dl/`。
- 通过 `cmp -s` 与已安装的 `/opt/monitor/monitor-agent` 逐字节对比：**一致则直接退出，不重启服务**。
- 有新版时才从 `monitor-probe/monitor` 最新正式版获取官方 `install.sh` 并以 `--upgrade --binary` 完成升级，沿用原有的地址和令牌。

### 2. 安装新节点

```sh
monitor-agent-install --server https://<面板域名> <节点token>
```

也可以通过环境变量传入面板地址：

```sh
MONITOR_SERVER=https://<面板域名> monitor-agent-install <节点token>
```

## 说明

- 支持 `x86_64`（`amd64`）与 `aarch64`（`arm64`）架构的 Linux（Debian、Ubuntu、Alpine）。
- 目标机器需要能访问 GitHub。
- 官方 `install.sh` 托管在 `monitor-probe/monitor` 仓库，而不是本仓库；脚本仅在安装或检测到新版 agent 时下载它，不会安装 hub。
