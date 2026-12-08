# Komga Docker 中文安装脚本

支持随机或自选未占用端口、随机或自填管理员邮箱和密码，并提供更新前备份、失败恢复和中文管理菜单。

## 下载并安装

在 Linux 服务器运行以下命令，下载脚本成功后进入安装向导：

```bash
curl -fL --retry 3 https://raw.githubusercontent.com/aichenshidelibing/za/main/komga-docker/komga.sh -o komga.sh && sudo bash komga.sh install
```

如果已经下载 `komga.sh`，直接执行：

```bash
sudo bash komga.sh install
```

已经是 root 用户时，可去掉 `sudo`。首次下载命令需要系统有 `curl`；脚本会按需安装其他依赖。不加命令运行 `sudo bash komga.sh` 可打开管理菜单。

安装默认放在 `/opt/komga`。按提示选择端口、管理员邮箱和密码；回车可以随机生成。Komga 的登录账号是**邮箱格式**，例如 `admin@example.com`。随机邮箱用于登录，不要求有对应的真实邮箱。

安装完成会显示访问地址、账号、密码和更新命令。首次登录后，在 Komga 网页新建资料库，目录选择 `/data`。

## 一键更新与日常管理

```bash
# 获取最新正式版，先备份再更新
sudo bash /opt/komga/komga.sh update

# 管理菜单
sudo bash /opt/komga/komga.sh

# 状态、最近 100 行日志并持续跟踪（Ctrl+C 退出）、备份、初始登录信息
sudo bash /opt/komga/komga.sh status
sudo bash /opt/komga/komga.sh logs
sudo bash /opt/komga/komga.sh backup
sudo bash /opt/komga/komga.sh info

# 启停；start 也可重建被误删的容器，或重试未完成的首次初始化
sudo bash /opt/komga/komga.sh start
sudo bash /opt/komga/komga.sh stop
sudo bash /opt/komga/komga.sh restart
```

更新使用 GitHub 最新**正式版**的明确版本标签，不使用 `latest`：Komga 官方将 `latest` 定义为最新提交。也可指定版本：

```bash
sudo bash /opt/komga/komga.sh update --version 1.30.2
```

先拉取镜像，成功后再停机、备份及切换。如果新容器创建、启动或健康检查失败，会尝试同时恢复**更新前数据库和旧容器**。运行中的旧版本会恢复启动；原本停止的服务更新后仍保持停止。相同镜像不会重复停机。更新不会清理其他容器或旧镜像。

备份自动保留，不自动删减。备份包含管理员信息，请按私人数据保管；留意磁盘空间。自动恢复适用于脚本捕获的错误和中断信号，强制杀进程、断电、磁盘故障时仍需检查容器及备份。

`update` 更新 Komga 镜像，不会自动更新本管理脚本。需要升级管理脚本时，从本目录重新下载 `komga.sh` 并替换安装目录中的同名文件，保留 `install.json`、`credentials.json`、`config/` 和其他数据。自定义安装目录的用户应相应替换管理命令中的 `/opt/komga`。

## 可选用法

全随机账号密码、随机未占用端口，采用默认配置：

```bash
sudo bash komga.sh install --yes
```

自选端口和账号，密码在终端中隐藏输入：

```bash
sudo bash komga.sh install --port 38080 --email admin@example.com
```

端口支持 `1024–65535`，随机范围 `20000–60000`。检测 IPv4/IPv6 系统监听及 Docker 已发布端口；指定端口被占用会退出。检测与实际绑定之间仍可能被其他进程抢占，绑定失败会报错，保留数据供重试。

自定义安装目录：

```bash
sudo bash komga.sh install --dir /srv/komga
sudo bash /srv/komga/komga.sh update
```

安装目录应为独立空目录，脚本会拒绝包含无关文件的目录。安装后的脚本会自动识别同目录 `install.json`，也可显式传 `--dir`。已有 Docker 权限的普通用户可安装到自己的可写目录，无需 sudo：

```bash
bash komga.sh install --dir "$HOME/komga" --yes
```

## 已处理的细节

- **Docker**：不依赖 Compose；缺少 Docker 时可运行 Docker 官方安装脚本，已有 Docker 则复用。自动安装依赖需要 root；依赖包支持 apt、dnf、yum、apk，Docker 自动安装以官方脚本支持的发行版为准。仅支持本机 Linux Docker Unix socket，不支持远程 Docker context。
- **首次初始化**：先只绑定本机临时端口，调用官方 claim API 创建管理员，再验证登录，成功后才开放所选正式端口。失败时保留配置和仅本机监听的停止容器，供 `logs` 排查和 `start` 重试。
- **密码**：随机密码为 32 字符，使用系统安全随机源；自填密码支持 12–128 个可打印 ASCII 字符，首尾不能带空格。密码不通过命令行参数发送，输入隐藏；初始凭据文件权限 `600`，安装目录 `700`。安装结果和 `info` 会显示初始密码，请保管终端输出。
- **持久化**：`config/` 保存数据库和设置，`data/` 是默认漫画目录，`backups/` 保存备份。配置必须放本地磁盘，拒绝已识别的 NFS/CIFS 等网络文件系统；漫画目录可另选现有目录。
- **权限**：容器以非 root UID/GID 运行，默认取 sudo 调用者身份或当前用户；直接 root 运行时默认 `1000:1000`。检查容器能否写配置和访问漫画目录；不递归修改已有漫画目录权限。检查只覆盖目录入口，已有书籍的具体文件也应允许所选身份读取。
- **漫画保护**：漫画目录默认只读，网页内删除、重命名等文件写操作会受到限制。安装时可明确选择允许写入。自动备份只包含配置和数据库，**不包含漫画原文件**。
- **运行**：使用 `unless-stopped` 重启策略、健康检查、每文件 10MB/最多 3 个文件的日志轮转、能力移除、禁止提权及进程数限制。Docker 服务自身仍需设置随主机启动。
- **并发和数据保护**：同一目录加锁；重复安装拒绝覆盖状态；操作前验证容器归属标签；不执行全局 prune 或删除已有书库。

默认监听 `0.0.0.0`，如仅供反向代理访问，安装时填写 `127.0.0.1`。脚本不会自动修改防火墙或云安全组；外部访问需放行所选端口。登录使用 HTTP，公网使用建议放在 HTTPS 反向代理后面。

推荐主机至少预留 2GB 可用内存及足够备份空间，默认 Java 最大堆 `1g`，可在安装中调整。大量书籍扫描可能需要更多内存。SELinux enforcing 或 rootless/userns 环境出现权限错误时，先调整所选目录的挂载标签或身份映射，再重试；脚本不会关闭 SELinux。

## 目录与恢复

```text
/opt/komga/
├── komga.sh           安装后的管理脚本
├── install.json       容器、端口、版本等管理状态
├── credentials.json   初始邮箱和密码，权限 600
├── config/            Komga 数据库与设置
├── data/              默认漫画目录（也可指定其他目录）
└── backups/           停机一致性备份与失败更新现场
```

请保留 `install.json` 和 `credentials.json`。修改网页密码后，文件中的**初始密码不会同步**，也不会用于更新时重设密码。

手动恢复备份需要同时恢复旧配置与旧镜像。先停止本安装的容器，保留当前 `config/`，从选定的 `tar.gz` 中恢复 `config/`、`install.json`、`credentials.json`；再移除已停止的本安装容器，使用恢复后的管理状态运行 `start` 重建。`install.json` 中的 `image_id` 指向原镜像，须确保该镜像仍存在。备份路径和容器名称请以本机实际结果为准，避免将其他安装的备份混用。手动降级跨数据库版本前同样应先备份。

## 验证

离线功能测试：

```bash
python3 -m unittest discover -s tests -v
```

真实容器验证结果见 [TESTING.md](TESTING.md)。测试不会安装主机 Docker，也不会访问已有书库。

## 官方依据

- Docker 安装、版本标签和目录约束：https://komga.org/docs/installation/docker/
- 正式版查询：https://github.com/gotson/komga/releases/latest
- 初始化接口：https://github.com/gotson/komga/blob/1.30.2/komga/src/main/kotlin/org/gotson/komga/interfaces/api/rest/ClaimController.kt
- 用户接口：https://github.com/gotson/komga/blob/1.30.2/komga/src/main/kotlin/org/gotson/komga/interfaces/api/rest/UserController.kt
- Docker 自动安装脚本：https://get.docker.com
