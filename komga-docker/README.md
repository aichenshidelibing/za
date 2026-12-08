# Komga Docker 中文安装脚本

支持随机或自选未占用端口、随机或自填管理员邮箱和密码、挂载主机现有文件夹，并提供修改配置、更新前备份、失败恢复和中文管理菜单。

**已经安装过旧版脚本？** 请先按下文“升级已有管理脚本”替换 NAS 上的文件，再运行 `configure`。GitHub 文件更新后，主机上的 `/opt/komga/komga.sh` 不会自动替换；旧版执行 `configure` 会提示“未知参数”。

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

安装完成会显示访问地址、账号、密码和更新命令。脚本默认在所选主机目录中准备 `漫画` 子目录；首次登录后，在 Komga 网页新建资料库，目录选择 `/data/漫画`。脚本不会自动在网页中创建资料库。

## 使用 download 及其全部子目录

安装向导中的主机目录可以填写 `/download`，也可用参数指定：

```bash
sudo bash komga.sh install --data-dir /download
```

整个 `/download` 会挂载为容器内的 `/data`，其中的子目录都能访问，前提是容器 UID/GID 有读取文件和进入目录的权限。例如：

| 主机上的目录 | Komga 网页中选择的目录 |
| --- | --- |
| `/download/漫画` | `/data/漫画` |
| `/download/其他漫画` | `/data/其他漫画` |
| `/download/杂志` | `/data/杂志` |

默认 `漫画` 子目录不存在时会创建，已有文件会保留。其他子目录不必逐个添加 Docker 挂载；需要分开管理时，在 Komga 网页中分别为它们新建资料库。建议选择具体的子目录，避免不同资料库的路径相互包含。

`--library-subdir 漫画` 可改为其他相对路径，例如 `--library-subdir books/comics`；填写 `--library-subdir .` 表示直接使用 `/data`。这个选项用于准备目录和显示路径提示，整个父目录仍挂载为 `/data`。默认主机目录仍是 `/opt/komga/data`，需要使用 `/download` 时请主动选择。

已安装用户可运行下面的 `configure` 修改挂载目录。更换主机目录不会移动或复制原来的书籍；容器内路径仍以 `/data` 开头，请同时检查网页中现有资料库的路径是否指向新目录中的正确位置。旧安装会保留原有设置，不会因升级脚本自动新建 `漫画` 子目录。

## 一键更新与日常管理

```bash
# 获取最新正式版，先备份再更新
sudo bash /opt/komga/komga.sh update

# 修改挂载目录、端口等配置，保留当前 Komga 版本
sudo bash /opt/komga/komga.sh configure

# 更新 Komga 时同时进入配置向导
sudo bash /opt/komga/komga.sh update --configure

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

交互运行 `update` 时，可按提示选择是否修改配置；`update --yes` 保留现有配置。`configure` 和 `update --configure` 都以现有值作为默认值，回车即可保留。管理员邮箱、密码在 Komga 网页中修改，更新或修改容器配置不会重置账号。

也可用参数直接设置，其他选项保持原值：

```bash
# 只改配置，不更新 Komga 版本
sudo bash /opt/komga/komga.sh configure --data-dir /download --port 38080 --yes

# 更新 Komga，并同时调整目录、内存和只读设置
sudo bash /opt/komga/komga.sh update --data-dir /download --heap 2g --data-write no --yes
```

修改配置会检查新设置，备份后重建容器，使挂载和端口立即生效。更新版本会先拉取镜像，成功后再停机、备份及切换。如果新容器创建、启动或健康检查失败，会尝试同时恢复**原数据库、原配置和旧容器**。运行中的服务会恢复启动；原本停止的服务操作后仍保持停止。版本和配置都未变化时不会重复停机。操作不会删除书籍或清理其他容器、旧镜像。

备份自动保留，不自动删减。备份包含管理员信息，请按私人数据保管；留意磁盘空间。自动恢复适用于脚本捕获的错误和中断信号，强制杀进程、断电、磁盘故障时仍需检查容器及备份。

## 升级已有管理脚本

`update` 更新 Komga 镜像。已有安装需要先下载新版管理脚本并替换本机文件，才能使用 `configure` 等新选项：

```bash
curl -fL --retry 3 https://raw.githubusercontent.com/aichenshidelibing/za/main/komga-docker/komga.sh -o komga.sh.new &&
bash -n komga.sh.new &&
bash komga.sh.new --help | grep -q 'configure' &&
sudo cp komga.sh.new /opt/komga/komga.sh.new &&
sudo chmod 700 /opt/komga/komga.sh.new &&
sudo mv -f /opt/komga/komga.sh.new /opt/komga/komga.sh &&
sudo bash /opt/komga/komga.sh configure
```

此命令仅替换脚本，保留 `install.json`、`credentials.json`、`config/` 和其他数据。自定义安装目录的用户应相应替换命令中的 `/opt/komga`。

### 提示“未知参数：configure”

这说明当前执行的文件不包含 `configure` 命令，通常是仍在使用旧副本。先执行上方整段升级命令；下载、语法检查和新命令检查都成功后才会替换原脚本。不能只重新执行最后一行。

升级后执行 `sudo bash /opt/komga/komga.sh --help`，帮助中应出现 `configure 修改配置`。如果下载源缓存了旧内容，可将下载 URL 中的 `main` 换成已发布、支持该功能的提交 `c89b3d0` 后重试。

## 可选用法

全随机账号密码、随机未占用端口，采用默认配置：

```bash
sudo bash komga.sh install --yes
```

自选端口和账号，密码在终端中隐藏输入：

```bash
sudo bash komga.sh install --port 38080 --email admin@example.com
```

下列运行选项适用于 `install`、`configure`、`update`；在 `update` 后传入这些选项会同时修改配置，无需再加 `--configure`：

| 选项 | 用途与示例 |
| --- | --- |
| `--data-dir` | 主机上需要挂载的父目录，例如 `/download` |
| `--library-subdir` | 准备的相对子目录，例如 `漫画`；`.` 表示父目录本身 |
| `--port` | 自选端口，或 `random` 随机选择 |
| `--bind` | 监听 IPv4，例如 `0.0.0.0`、`127.0.0.1` |
| `--uid`、`--gid` | 容器运行身份，需能访问书籍文件 |
| `--timezone` | 时区，例如 `Asia/Shanghai` |
| `--heap` | Java 最大堆内存，例如 `1g`、`2048m` |
| `--data-write` | `no` 只读，`yes` 允许写入主机书籍目录 |

`--email` 仅用于首次安装；`--version` 用于安装或更新 Komga。自填密码在安装终端中隐藏输入，不接受命令行明文密码。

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
- **持久化**：`config/` 保存数据库和设置，`data/` 是默认挂载父目录，`backups/` 保存备份。配置必须放本地磁盘，拒绝已识别的 NFS/CIFS 等网络文件系统；书籍目录可另选现有目录。
- **权限**：容器以非 root UID/GID 运行，默认取 sudo 调用者身份或当前用户；直接 root 运行时默认 `1000:1000`。检查容器能否写配置和访问漫画目录；不递归修改已有漫画目录权限。检查只覆盖目录入口，已有书籍的具体文件也应允许所选身份读取。
- **漫画保护**：主机书籍目录默认只读，网页内删除、重命名等文件写操作会受到限制。安装、修改配置或更新时可明确选择允许写入。不递归修改已有书籍目录权限，也不需要全部改成 `777`。自动备份只包含配置和数据库，**不包含漫画原文件**。
- **运行**：使用 `unless-stopped` 重启策略、健康检查、每文件 10MB/最多 3 个文件的日志轮转、能力移除、禁止提权及进程数限制。Docker 服务自身仍需设置随主机启动。
- **并发和数据保护**：同一目录加锁；重复安装拒绝覆盖状态；操作前验证容器归属标签；不执行全局 prune 或删除已有书库。

默认监听 `0.0.0.0`，如仅供反向代理访问，可填写 `127.0.0.1`。修改端口后请使用新地址访问，并同步检查反向代理配置。脚本不会自动修改防火墙或云安全组；外部访问需放行所选端口。登录使用 HTTP，公网使用建议放在 HTTPS 反向代理后面。

推荐主机至少预留 2GB 可用内存及足够备份空间，默认 Java 最大堆 `1g`，可在安装中调整。大量书籍扫描可能需要更多内存。SELinux enforcing 或 rootless/userns 环境出现权限错误时，先调整所选目录的挂载标签或身份映射，再重试；脚本不会关闭 SELinux。

## 目录与恢复

```text
/opt/komga/
├── komga.sh           安装后的管理脚本
├── install.json       容器、端口、版本等管理状态
├── credentials.json   初始邮箱和密码，权限 600
├── config/            Komga 数据库与设置
├── data/              默认挂载父目录（也可指定 /download 等目录）
│   └── 漫画/          新安装默认准备的书籍子目录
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
