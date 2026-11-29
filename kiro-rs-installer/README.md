# kiro.rs Debian / Ubuntu 一键安装脚本

面向 **Debian (10/11/12/13+)** 与 **Ubuntu (20.04/22.04/24.04+)** 的 [hank9999/kiro.rs](https://github.com/hank9999/kiro.rs) 交互式一键安装脚本，采用预编译二进制部署 + `systemd` 守护 + SOCKS5 代理实测 + 12 小时/容量上限日志轮换。

## 快速运行

```bash
curl -fsSL https://raw.githubusercontent.com/aichenshidelibing/za/main/kiro-rs-installer/install-kiro-rs.sh -o install-kiro-rs.sh
chmod +x install-kiro-rs.sh
sudo bash install-kiro-rs.sh
```

> 无 `sudo` 的精简 Debian root 终端直接执行 `bash install-kiro-rs.sh` 即可。

## 核心特性

- **Debian / Ubuntu 深度适配**：自动检测系统并通过 `apt-get` 补齐缺失基础组件（`curl`、`ca-certificates`、`jq`、`unzip`、`openssl`、`iproute2`、`xz-utils` 及按需补装 `musl`）；检测到 UFW 启用时可一键放行随机端口。
- **方式 A 预编译安装（免装 Docker）**：自动识别 `amd64 (x86_64)` / `arm64 (aarch64)` 优先查询 GitHub Releases；若 Releases 未直接挂载二进制资产，**无需安装 Docker 即可直接通过 HTTPS 从官方 `ghcr.io/hank9999/kiro-rs:latest` 镜像层提取原生二进制**，并自带动态链接器/glibc 兼容性自检与多重兜底菜单。
- **安全默认值与虚拟化兼容**：
  - 安装目录默认 `/opt/kiro-rs`（交互式可自定义）
  - 自动在 `40000-60000` 内随机挑选空闲高位端口（可自定义）
  - 自动随机生成高强度 `apiKey` 和 `adminApiKey`（配置文件权限 `600`）
  - 创建低权限系统用户 `kiro-rs` 并启用 `systemd` 沙箱加固（自动识别 LXC/OpenVZ 等受限容器并自适应降级挂载命名空间，防止 `226/NAMESPACE` 启动报错）
- **重点支持 SOCKS5 / 指定出口 IP**：
  - 支持全局 `socks5h://`（推荐，远程解析 DNS 防泄漏）、`socks5://`、`http://`、`https://` 及逗号分隔多代理池
  - 配置后立即通过 `curl` 实测连通性并回显实际出口公网 IP
  - 支持单账号在 `/admin` 后台绑定独立 SOCKS5 代理（填 `"direct"` 可跳过全局代理强制直连）
  - 可切换 `tlsBackend`（`rustls` / `native-tls`）
- **零依赖日志轮换与覆盖**：
  - 独立 `kiro-rs-logrotate.timer` 每 5 分钟巡检，配合 `systemd` `O_APPEND` 执行 `copytruncate`，不重启服务、不留文件空洞
  - 默认保留最近 **12 小时**日志，总大小默认上限 **50 MB**（均可自定义），超限自动覆盖/删除最旧日志

## 常用运维命令 (`kiro-ctl`)

安装完成后自动生成全局命令 `kiro-ctl`：

| 命令 | 说明 |
| :--- | :--- |
| `kiro-ctl status` | 查看服务状态、日志占用与轮换定时器 |
| `kiro-ctl logs` | 实时查看运行日志 (`tail -f`) |
| `kiro-ctl proxy-test` | 实测当前 `config.json` 中 SOCKS5/HTTP 代理的出口 IP |
| `kiro-ctl config` | 编辑 `config.json` 并自动校验 JSON 语法 |
| `kiro-ctl restart` / `stop` / `start` | 重启 / 停止 / 启动服务 |
| `kiro-ctl rotate` | 手动立即触发一次日志轮换 |
| `kiro-ctl uninstall` | 卸载 systemd 服务与 `kiro-ctl` 命令 |
