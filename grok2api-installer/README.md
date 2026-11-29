# grok2api Linux 一键安装与运维脚本

面向主流 Linux 发行版（Debian / Ubuntu / CentOS / Rocky / AlmaLinux / Alpine 等，`amd64` / `arm64`）的 [`chenyme/grok2api`](https://github.com/chenyme/grok2api)（Go + React 架构）交互式一键部署与日常运维脚本。

## 一键安装命令

```bash
curl -fsSL https://raw.githubusercontent.com/aichenshidelibing/za/main/grok2api-installer/install.sh -o install.sh
chmod +x install.sh
sudo bash install.sh
```

> 若本身已是 `root` 用户登录，直接运行 `bash install.sh` 即可；也支持静默无人值守安装：
> ```bash
> sudo NON_INTERACTIVE=1 PORT=8000 bash install.sh install
> ```

## 核心特性

- **零仓库克隆轻量部署**：无需安装 `git` 拉取完整前后端源码，自动获取官方最新 `docker-compose.yml` 与 `config.example.yaml`（网络受阻时自动回退脚本内置标准模板）。
- **国内外双网络模式**：
  - 海外服务器默认直连 GitHub / GHCR；
  - 中国大陆服务器可选阿里云源自动安装 Docker，并支持自定义 GitHub Raw 加速前缀与 GHCR 镜像加速地址。
- **环境与依赖自动就绪**：自动校验架构（`x86_64` / `aarch64`），缺失 `curl`、`openssl`、`tar` 或 `Docker` + `Docker Compose v2` 时自动补装并设为开机自启。
- **安全密钥自动生成与幂等防呆**：
  - 自动生成 `secrets.jwtSecret`（Hex 32B）与 `secrets.credentialEncryptionKey`（Base64 32B）；
  - 首次安装支持自定义初始管理员密码或直接回车生成 16 位随机强密码；
  - **重复运行或升级时自动提取并保留已有加密密钥**，并在修改前自动生成带时间戳的 `.bak` 备份，防止已保存的 Grok 账号凭据无法解密。
- **容器最小权限适配**：针对官方镜像内非 root 运行用户（`grok2api`, UID/GID `10001`），将宿主机 `config.yaml` 设为 `0:10001` + `0640`、`.env` 设为 `0600`，兼顾容器只读挂载与宿主机密钥隔离。
- **数据库与反代细节防坑**：
  - 支持默认单机 **SQLite**（Docker 命名卷持久化）与外部 **PostgreSQL**（自动校验 `postgres://` / `postgresql://`，拦截旧版 Python 遗留的 `+asyncpg` 格式）；
  - 引导设置 `auth.secureCookies`（HTTP + IP 直连默认关闭 `false`，防止浏览器因 `Secure` 标记丢弃后台登录态）。
- **健康自检与防火墙联动**：容器启动后自动轮询 HTTP 状态码探活（失败自动打印最近 40 行容器日志），检测到 `UFW` / `firewalld` 开启时支持一键放行监听端口。

## 日常运维命令 (`grok2api`)

安装完成后会自动注册全局管理命令 `/usr/local/bin/grok2api`。在任意目录直接输入 `sudo grok2api`（root 用户直接输入 `grok2api`）即可打开交互式管理面板，也支持子命令直接调用：

| 命令 | 说明 |
| :--- | :--- |
| `grok2api` | 打开交互式数字运维管理面板 |
| `grok2api status` | 查看容器运行状态、监听端口与访问地址摘要 |
| `grok2api update` | 自动备份配置、拉取最新镜像滚动更新并清理悬空旧镜像 |
| `grok2api restart` / `start` / `stop` | 重启 / 启动 / 停止服务 |
| `grok2api logs` | 查看容器实时日志（`Ctrl+C` 退出查看） |
| `grok2api config` | 修改监听端口、切换镜像加速源、切换 `secureCookies` 或编辑 `config.yaml` |
| `grok2api backup` | 一键将 `config.yaml`、`.env` 与容器 `/app/data` 数据卷打包备份至 `/opt/grok2api/backups/` |
| `grok2api install` | 重新运行安装/重配向导（自动保留现有加密密钥） |
| `grok2api uninstall` | 卸载服务（支持「仅删容器保留数据」或输入 `DELETE` 彻底清除全部数据） |
