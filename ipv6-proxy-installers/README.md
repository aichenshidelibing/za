# IPv6 VPS 安装脚本

本目录提供两个适用于 Debian/Ubuntu、纯 IPv6 VPS 的一键安装脚本：

- `install-vmess-ipv6.sh`：安装 Xray VMess + WebSocket + TLS 服务。
- `install-hysteria2-ipv6.sh`：安装 Hysteria 2 服务。

两个脚本均会生成自签名 TLS 证书，并设置 systemd 开机自启动。由于使用的是 IPv6 地址而不是域名，客户端配置中会使用证书指纹固定或 pinSHA256。生产环境建议绑定域名并使用受信任的 TLS 证书。

## 使用方式

先将脚本上传到 VPS，然后执行：

```bash
chmod +x install-vmess-ipv6.sh install-hysteria2-ipv6.sh
bash install-vmess-ipv6.sh
# 或
bash install-hysteria2-ipv6.sh
```

脚本启动后会询问安装方式：

1. **自动下载**：依次尝试 IPv6 GitHub 加速源，失败后使用官方 IPv4 源兜底。
2. **手动安装 GitHub 官方安装包**：适合 VPS 无法连接 GitHub 的情况。选择此项后，输入已经上传到 VPS 的本地文件路径。

也支持非交互环境通过 `LOCAL_PACKAGE` 指定安装包：

```bash
LOCAL_PACKAGE=/root/Xray-linux-64.zip bash install-vmess-ipv6.sh
LOCAL_PACKAGE=/root/hysteria-linux-amd64 bash install-hysteria2-ipv6.sh
```

## 手动安装包要求

### VMess/Xray

只接受官方 GitHub Release x86_64 资产：

```text
Xray-linux-64.zip
```

脚本会检查文件名、ZIP 完整性、压缩包路径安全性、是否包含 `xray` 以及是否为 x86_64 ELF 64 位程序。验证通过后安装到 `/usr/local/bin/xray`，并创建 Xray systemd 服务。

### Hysteria 2

只接受官方 GitHub Release x86_64 二进制：

```text
hysteria-linux-amd64
```

它必须是解压后的可执行文件，而不是 `.tar.gz` 压缩包。脚本会检查文件名、x86_64 ELF 架构以及 Hysteria/apernet 相关二进制标识。验证通过后安装到 `/usr/local/bin/hysteria`，并创建 Hysteria 2 systemd 服务。

## 安装完成后的文件

VMess：

- 服务端配置：`/usr/local/etc/xray/config.json`
- 客户端配置：`/root/vmess-client.json`
- 连接信息：`/root/vmess-info.txt`
- 服务：`xray.service`

Hysteria 2：

- 服务端配置：`/etc/hysteria/config.yaml`
- 客户端配置：`/root/hysteria2-client.yaml`
- 连接信息：`/root/hysteria2-info.txt`
- 服务：`hysteria-server.service`

请同时在 VPS 服务商控制台放行对应端口：VMess 使用 TCP，Hysteria 2 使用 UDP。

## 来源校验说明

本地文件复制到 VPS 后，脚本无法仅凭文件路径百分之百证明它最初来自 GitHub。因此手动模式采用严格的官方资产文件名、文件格式、内容特征和 CPU 架构校验，可以拒绝常见的 HTML 错误页、文本文件、错误架构和错误格式文件，但不能替代 GitHub 官方 SHA256 校验。

如需更强的来源保证，请从对应 GitHub Release 页面下载并自行核对官方 SHA256 后，再将文件上传到 VPS。

## 注意事项

- 两个脚本目前针对 `amd64/x86_64` VPS；ARM VPS 不适用这些手动安装包。
- 自签名证书只适合没有域名的临时或个人使用场景。
- 请妥善保管 `/root/vmess-info.txt` 和 `/root/hysteria2-info.txt`，其中包含连接凭据。
- 请确认 VPS 防火墙、安全组和服务商控制台均已放行对应 TCP/UDP 端口。