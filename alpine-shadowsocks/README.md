# Alpine Shadowsocks / SS-2022

交互式安装 Shadowsocks Rust，适用于 Alpine Linux 3.21 及更新的 3.x 稳定版（OpenRC）。默认使用 SS-2022 AES-128，同时支持普通 Shadowsocks AEAD。

## 安装

以 root 在 Alpine 服务器运行：

```sh
sh install.sh
```

按提示填写客户端连接地址、监听端口和加密方式。首次端口留空时，会在 `20000–65535` 中随机选择本机空闲端口；重新配置时留空沿用原端口。公网端口只在使用 NAT 映射时填写。密码自动生成，安装结束会显示连接参数和 `ss://` 链接。

在云安全组及防火墙放行选定端口的 **TCP 和 UDP**。脚本不会修改防火墙规则。域名应直接解析到服务器；普通网页 CDN 代理不承载原生 SS 流量。

## 管理

再次运行 `sh install.sh` 可显示连接信息、查看状态或重启服务。也可使用：

```sh
rc-service ss-bootstrap status
rc-service ss-bootstrap restart
```

配置保存在 `/etc/ss-bootstrap/`，日志位于 `/var/log/ss-bootstrap/server.log`。连接信息及备份包含密钥，应限制访问。

安装时脚本通过当前 Alpine 软件源补齐 Shadowsocks Rust、OpenRC、JSON、网络检查、时间同步和日志轮转所需组件。服务以非 root 用户运行，配置 TCP/UDP 双栈模式，并启用开机启动。

## 本地检查

```sh
/bin/sh -n install.sh
busybox ash -n install.sh
python3 tests/test_install.py
```
