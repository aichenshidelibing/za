# grok2api Linux 一键安装与运维脚本 (v2 基础版 + 增量扩展组件)

面向主流 Linux 发行版（Debian / Ubuntu / CentOS / Rocky / AlmaLinux / Alpine 等，`amd64` / `arm64`）的 [`chenyme/grok2api`](https://github.com/chenyme/grok2api)（Go + React 架构）交互式一键部署与日常运维脚本。

## 一、全新服务器一键安装

```bash
curl -fsSL https://raw.githubusercontent.com/aichenshidelibing/za/main/grok2api-installer/install.sh -o install.sh
chmod +x install.sh
sudo bash install.sh
```

> 若本身已是 `root` 用户登录，直接运行 `bash install.sh` 即可；也支持静默无人值守安装（默认自动开启 `qualityGuard`）：
> ```bash
> sudo NON_INTERACTIVE=1 PORT=8000 bash install.sh install
> ```

---

## 二、已在运行基础版的服务器：免重装一键升级并开启 `Quality Guard`

如果服务器上已经装好了基础版，**无需重装**，直接执行下面一行命令即可热更新管理脚本，并自动补齐配置与 Sidecar 开启后台实时出口质量状态：

```bash
curl -fsSL https://raw.githubusercontent.com/aichenshidelibing/za/main/grok2api-installer/install.sh -o /usr/local/bin/grok2api && chmod +x /usr/local/bin/grok2api && sudo grok2api enable-quality-guard
```

或者更新脚本后运行 `sudo grok2api addons` 打开扩展组件面板逐项按需开关。

---

## 三、核心特性与扩展组件 (`grok2api addons`)

### 基础安装保障
- **零仓库克隆轻量部署**：无需安装 `git` 拉取整套前后端源码，自动同步官方最新 `docker-compose.yml` 与 `config.example.yaml`（网络受阻时回退内置完整标准模板）。
- **国内外双网络模式**：支持阿里云源安装 Docker，支持自定义 GitHub Raw 加速前缀与 GHCR 镜像加速地址。
- **密钥幂等保护**：自动生成 `jwtSecret` 与 `credentialEncryptionKey`，重跑或升级时**自动提取并保留原密钥**（同时生成 `.bak` 备份），绝不破坏已导入的加密账号凭据。
- **最小权限挂载**：针对容器内非 root 用户（`UID/GID 10001`），将 `config.yaml` 设为 `0:10001` + `0640`、`.env` 设为 `0600`。

### 增量扩展组件（在基础版之上按需一键开启/关闭）
上游配置与编排中默认关闭的可选高级功能，均可在 `grok2api addons` 中一键切换：

1. **出口质量守卫 (`qualityGuard` + `quality-guard` Compose Profile)**
   - 自动下载 `tools/egress-quality-guard/{Dockerfile,quality_guard.py,session_rotator.py}` 构建上下文；
   - 自动开启 `config.yaml` 中的 `qualityGuard.enabled: true`（旧版配置文件缺失该段落时自动补齐），支持交互调整 `mode` 与 `minimumHealthyNodes`（**1～2 个外部出口代理建议设为 `1`**，3 个及以上保持 `3`）；
   - 先重建主容器加载新配置与 `/healthz` 健康检查并生成内部探测凭证 `bootstrap.json`，再构建并拉起 `grok2api-egress-quality-guard`，后台即可实时显示状态，并通过 `.env` 的 `COMPOSE_PROFILES` 持久化。
2. **思考模型防降智/丢推理自动换号重试 (`qualityGuard.requestRetry`)**
   - 当 `grok-4.6` 等推理模型出现流式缺失 `reasoning` 或严重降速时自动拦截并换号重试，可选开启首击自动停用问题号（`autoDisable`）。
3. **Cloudflare WARP 容器落地代理 (`warp` Compose Profile)**
   - 一键注入并启动 `caomingjun/warp` 容器，在 Web 后台出口代理中添加 `socks5://warp:1080` 即可作为本地干净落地出口。
4. **反向代理真实客户端 IP 透传 (`server.trustedProxies`)**
   - 套用 Nginx / Caddy 时一键写入可信代理 IP 或网段（自动拦截不安全的 `0.0.0.0/0` 与 `::/0`）。
5. **Redis 运行时存储切换 (`runtimeStore.driver`)**
   - 支持在默认单机内存（`memory`）与外部 `Redis` 之间一键切换。
6. **Swagger 在线接口文档开关 (`server.swaggerEnabled`)**
   - 按需开启或关闭 `/swagger` 调试页面。
7. **外部 PostgreSQL 数据库 (`GROK2API_DATABASE_URL`)**
   - 支持在单机 SQLite 与外部 PostgreSQL 之间增量切换（自动拦截旧版 `+asyncpg` 格式）。
8. **HTTPS 反代登录 Cookie 保护 (`auth.secureCookies`)**
   - HTTP + IP 直连保持 `false`，套用 HTTPS 域名反代后一键切为 `true`。
9. **Cloudflare Clearance 自动求解 (`flaresolverr` Compose Profile)**
   - 安装时或 `grok2api addons` 中按需启用 FlareSolverr，服务只加入 Docker 内网，不暴露宿主机端口；升级时会保留并更新已启用的 profile。
   - 启用后在 Grok2API 管理后台的 Web/Console 出口节点中，将 Clearance 地址设置为 `http://flaresolverr:8191`，模式选择 `flaresolverr` 或 `on_demand`。
   - `manual` 模式下由你在后台为对应出口节点配置 `cf_clearance` Cookie。Cookie 与出口节点绑定，脚本不会把 Cookie 写入 `.env`、`config.yaml`、命令行参数或日志。Grok Build 出口不使用该 Cookie。

> FlareSolverr 只是自动求解服务。Cloudflare 验证可能受目标站点、出口 IP、浏览器指纹和上游策略影响，启用容器后请在后台按出口节点选择 `manual`、`flaresolverr` 或 `on_demand`。

> **使用出口代理的注意事项**：`egress-quality-guard` 容器通过 Docker 内网访问 `http://grok2api:8000`，上游请求由 `grok2api` 走你在 Web 后台配置的出口代理发出，无需也不应给容器注入全局 `HTTP_PROXY` 环境变量；如果你只在后台配了 **1～2 个**出口代理，开启 `qualityGuard` 时将 `minimumHealthyNodes` 设为 **`1`** 并保持 `failClosed: false` 即可。

---

## 四、日常运维命令 (`grok2api`)

| 命令 | 说明 |
| :--- | :--- |
| `grok2api` | 打开交互式数字运维管理面板 |
| `grok2api addons` | 打开**扩展组件与高级功能开关中心**，包含 FlareSolverr Clearance 服务 |
| `grok2api enable-quality-guard` | 在现有基础版上一键增量开启 `qualityGuard` 与 `quality-guard` Sidecar |
| `grok2api disable-quality-guard` | 一键关闭 `qualityGuard` 并移除 Sidecar 容器 |
| `grok2api status` | 查看容器运行状态、监听端口、已启用扩展与访问地址 |
| `grok2api update` | 自动备份配置、拉取最新主镜像并同步更新已启用的 Sidecar |
| `grok2api self-update` | 从 GitHub 热更新 `/usr/local/bin/grok2api` 脚本自身 |
| `grok2api restart` / `start` / `stop` | 重启 / 启动 / 停止主服务及已启用的附属容器 |
| `grok2api logs` | 实时查看主容器与 Sidecar 日志（`Ctrl+C` 退出查看） |
| `grok2api config` | 修改监听端口、镜像源、GitHub 加速前缀、`secureCookies` 或手动编辑 `config.yaml` |
| `grok2api backup` | 一键打包备份 `config.yaml`、`.env` 与容器 `/app/data` 数据目录 |
| `grok2api uninstall` | 卸载服务（支持「仅删容器保留数据」或输入 `DELETE` 彻底清空） |
