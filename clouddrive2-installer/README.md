# CloudDrive2 交互式一键安装与管理脚本

面向 Linux 系统的 [CloudDrive2](https://www.clouddrive2.com/) 交互式安装、更新与卸载脚本，同时支持 **Docker Compose** 与 **Linux 原生二进制 + systemd** 两种部署方式。

所有交互选项均内置合理默认值，不想修改时**一路回车**即可完成部署。

## 快速运行

```bash
curl -fsSL https://raw.githubusercontent.com/aichenshidelibing/za/main/clouddrive2-installer/install-clouddrive2.sh -o install-clouddrive2.sh
chmod +x install-clouddrive2.sh
sudo bash install-clouddrive2.sh
```

> 若在精简 root 终端中无 `sudo`，直接执行 `bash install-clouddrive2.sh` 即可。

## 核心特性

- **双部署模式自适应**：
  - **Docker Compose（推荐）**：自动兼容 `docker compose` (v2) 与 `docker-compose` (v1)，支持稳定版（`latest`）/测试版（`unstable`）、镜像加速前缀、`host`/`bridge` 网络模式、HTTPS/HTTP3 (QUIC) 端口映射及本地媒体目录共享挂载。
  - **Linux 原生二进制 + systemd**：自动识别 `x86_64` / `aarch64` / `armv7` 架构并从官方 GitHub Releases（`cloud-fs/cloud-fs.github.io`）拉取压缩包，自动配置 `systemd` 开机自启与崩溃拉起；网络受限时支持 GitHub 加速前缀或手动指定下载链接 / 本地 `.tgz` 离线包兜底。
  - 当前主机未检测到完整 Docker 环境时，默认推荐项自动切换为原生模式。
- **FUSE 与挂载传播防踩坑**：
  - 自动识别包管理器（`apt`/`dnf`/`yum`/`pacman`/`zypper`/`apk`）补齐 `fuse3`、`curl`、`tar`。
  - 自动检查 `/dev/fuse` 并在 `/etc/fuse.conf` 中开启 `user_allow_other`（方便 Emby / Jellyfin 或非 root 用户访问云盘挂载点）。
  - Docker 模式下主动检测并提供 `MountFlags=shared`（持久生效）或 `mount --make-shared`（不重启 Docker）两种共享挂载传播方案。
- **全流程默认最优 + 安装前总览确认**：
  - 每个交互项均标注 `[默认: ...]`，自动探测系统时区、校验路径与端口占用、检测到 `ufw` / `firewalld` 启用时可一键放行端口。
  - 写入系统前展示完整配置总览，确认后才执行安装。
- **全生命周期管理与数据安全保护**：
  - 内置 **安装 / 更新 / 查看状态 / 卸载** 菜单。
  - 卸载时默认保守（不自动删除配置），并**绝不自动删除云盘挂载目录**，防止 FUSE 未卸载时误删云端数据。

## 默认配置一览

| 配置项 | 默认值 | 说明 |
| :--- | :--- | :--- |
| 部署方式 | Docker Compose（无 Docker 时切原生） | 交互可切换 |
| Docker 镜像 | `cloudnas/clouddrive2:latest` | 可选 `unstable` 及镜像加速前缀 |
| 程序 / Compose 目录 | `/opt/clouddrive2` | Compose 文件或二进制所在目录 |
| 配置与数据目录 (`CLOUDDRIVE_HOME`) | `/opt/clouddrive2/config` | 存放账号、配置与数据库 |
| 云盘宿主机挂载目录 | `/mnt/CloudNAS` | Docker 内映射为 `/CloudNAS:shared` |
| 网络与默认端口 | `host` 模式 / HTTP `19798` | `bridge` 模式可自定义 HTTP 及 HTTPS/QUIC (`19799` TCP+UDP) 端口 |
| 原生安装版本 | `latest` | 自动查询 GitHub 最新 Release，也支持指定版本号 |
| 原生服务运行用户 | `root` | 最大限度避免 FUSE 权限问题，支持指定已有用户 |

## 常用运维命令

### Docker 模式

```bash
# 查看容器日志
docker logs -f clouddrive2

# 重启 / 停止服务（默认目录 /opt/clouddrive2）
cd /opt/clouddrive2 && docker compose restart
cd /opt/clouddrive2 && docker compose down
```

### Linux 原生 (systemd) 模式

```bash
# 查看运行状态与实时日志
systemctl status clouddrive2.service
journalctl -u clouddrive2.service -f

# 重启 / 停止服务
systemctl restart clouddrive2.service
systemctl stop clouddrive2.service
```

> 更新或卸载服务也可随时重新执行 `sudo bash install-clouddrive2.sh` 通过菜单操作。

## 访问管理界面

安装完成后在浏览器打开：

```text
http://<服务器IP>:19798
```

- **Docker 模式注意事项**：在 Web UI 中添加云盘挂载点时，请选择容器内的 `/CloudNAS` 子目录，对应文件将同步映射至宿主机的挂载目录（默认 `/mnt/CloudNAS`）。
