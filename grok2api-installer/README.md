# grok2api 一键部署与管理脚本（Debian / Ubuntu 通用）

面向 **Debian / Ubuntu** 的 [`chenyme/grok2api`](https://github.com/chenyme/grok2api) 交互式部署与运维脚本。默认同时启用以下三个服务：

- **grok2api**：主服务（Go + React，官方镜像）
- **egress-quality-guard**：出口质量守护 sidecar（从源码构建，`qualityGuard.enabled: true`，默认 `hybrid` 模式）
- **flaresolverr**：Cloudflare Clearance 自动求解服务（通过 `docker-compose.override.yml` 注入，仅 Docker 内网访问 `http://flaresolverr:8191`，不暴露宿主机端口）

---

## 一、快速开始

```bash
curl -fsSL https://raw.githubusercontent.com/aichenshidelibing/za/main/grok2api-installer/install.sh -o install.sh
sudo bash install.sh
```

> 若已是 `root` 用户，直接执行 `bash install.sh` 即可；也支持 `curl ... | sudo bash` 管道交互运行。

---

## 二、脚本特性

- **随机空闲端口 + 占用检测**：默认在 `20000–59999` 随机挑选未被占用的端口，支持回车确认、输入 `r` 重新随机或手动指定；自动检测端口占用（优先 `ss`，无 `ss` 时回退 `/proc/net/tcp{,6}`），重装或改配置时自动放行 `grok2api` 自身正在使用的端口。
- **随机 25 位管理员密码**：默认生成 25 位大小写字母+数字密码（也可选择手动输入 ≥12 位密码），写入 `.install-info`（权限 `600`）并在安装后展示。
- **公开 / 仅本机自由切换**：安装时及安装后均可随时在 `0.0.0.0`（公网直连）与 `127.0.0.1`（配合 Nginx/Caddy 反代）之间切换，并可顺便修改端口，仅重建 `grok2api` 容器，不影响数据与账号。
- **幂等更新与密钥保护**：通过 `docker-compose.override.yml` 与 `.env` 管理扩展配置，不修改上游 `docker-compose.yml`；`update` 或重装时自动保留已有 `config.yaml` 的密钥、管理员与质量守护配置。
- **可选降智拦截重试**：支持一键开启 `qualityGuard.requestRetry`（请求内降智拦截换号重试 + `autoDisable` 自动停用降智账号）。
- **国内环境适配**：支持在尚未安装 Docker 时选择阿里云镜像源安装 Docker。

---

## 三、管理菜单与命令行用法

不带参数运行 `sudo bash install.sh` 进入交互菜单，也可以直接传子命令：

| 命令 | 说明 |
| :--- | :--- |
| `sudo bash install.sh` | 打开交互式管理菜单 |
| `sudo bash install.sh install` | 运行安装向导（安装 / 重新配置） |
| `sudo bash install.sh update` | 拉取最新源码与镜像并重建容器（保留密钥与数据） |
| `sudo bash install.sh start` / `stop` / `restart` | 启动 / 停止 / 重启全部服务 |
| `sudo bash install.sh status` | 查看各容器运行状态 |
| `sudo bash install.sh logs [服务名]` | 实时查看日志（`Ctrl+C` 退出查看） |
| `sudo bash install.sh info` | 显示访问地址、管理员账号信息与配置提示 |
| `sudo bash install.sh network [public\|local] [端口]` | 切换 `0.0.0.0` / `127.0.0.1` 或修改对外端口 |
| `sudo bash install.sh uninstall` | 卸载（可选仅删容器保留数据，或输入 `DELETE` 彻底清空） |

示例：
```bash
sudo bash install.sh network local          # 切换为仅本机 127.0.0.1 监听
sudo bash install.sh network public 34567   # 切换为公开 0.0.0.0 监听并改端口为 34567
```

---

## 四、安装后必做事项

1. **配置 FlareSolverr（Clearance 自动求解）**  
   登录管理端后，前往：**运行设置 → 媒体与网络 → Clearance**
   - 模式选择：**FlareSolverr**（或 **按需刷新**）
   - FlareSolverr 地址填写：`http://flaresolverr:8191`
2. **启用质量守护节点**  
   在管理端 **质量守护** 页面添加并**启用**节点后，sidecar 才会开始探测。
3. **安全与备份建议**
   - 首次登录后建议修改管理员密码，并从 `config.yaml` 中删除 `bootstrapAdmin` 段。
   - 妥善备份 `config.yaml`；账号写入后切勿更换 `credentialEncryptionKey`，否则已保存凭据无法解密。
   - 选择 `0.0.0.0` 公开访问时，Docker 发布的端口会绕过 `ufw`；如需限制访问请切换为 `127.0.0.1` 前置反代，云服务器请在安全组放行对应 TCP 端口。
