# Komga Docker 安装与更新

两个脚本分别使用：**`install.sh` 安装，`update.sh` 更新或修改设置。**

## 还没安装：复制这一条

在 Linux 主机或 NAS 的终端执行：

```bash
curl -fL --retry 3 https://raw.githubusercontent.com/aichenshidelibing/za/main/komga-docker/install.sh -o install.sh && sudo bash install.sh
```

按中文提示选择下载文件夹、端口和账号密码。端口可以随机选择未占用的；账号密码可以随机生成，也可以自己填写。Komga 的账号需要使用邮箱格式。

管理文件默认安装到 `/opt/komga`。安装完成后，终端会显示访问地址、账号和密码。已经是 root 用户时，可去掉命令中的 `sudo`。

## 已经安装：复制这一条

**以前用旧版 `komga.sh` 安装的，也执行这一条：**

```bash
curl -fL --retry 3 https://raw.githubusercontent.com/aichenshidelibing/za/main/komga-docker/update.sh -o update.sh && sudo bash update.sh
```

按提示确认原安装目录，再选择菜单：

```text
1）更新 Komga
2）修改设置
3）更新 Komga 并修改设置
```

修改设置时，可以调整下载文件夹、端口、运行用户、时区、内存和目录读写权限。回车保留当前值。更新和修改设置会保留账号密码。

以后可直接运行安装目录中的更新脚本：

```bash
sudo bash /opt/komga/update.sh
```

需要获取 GitHub 上的新脚本时，重新执行上面的下载命令即可。

## download 文件夹怎么填

提示“下载文件夹在主机上的完整路径”时，填写主机上的实际路径。比如 NAS 上的文件夹是 `/volume1/download`，就填写：

```text
/volume1/download
```

**不要直接照抄 `/download`，除非你的文件夹确实就在这个路径。**

脚本会把整个下载文件夹挂载到 Komga 的 `/data`。新安装默认准备一个 `漫画` 子文件夹；登录 Komga 网页后，新建资料库，选择 `/data/漫画`。旧安装会保留原来的目录设置。

| 主机上的文件夹 | Komga 网页里选择 |
| --- | --- |
| `/volume1/download/漫画` | `/data/漫画` |
| `/volume1/download/其他漫画` | `/data/其他漫画` |
| `/volume1/download/杂志` | `/data/杂志` |

这些子文件夹都能访问，不需要逐个挂载。可以在网页中分别为它们新建资料库；每个资料库选择对应的子文件夹即可。

更换下载文件夹不会移动原来的书籍，已有资料库请检查网页中选择的路径。容器运行用户需要有读取文件和进入文件夹的权限，不需要把全部权限改成 `777`。

## 安装目录不是 /opt/komga

更新时按提示填写原安装目录，也可以直接指定，例如：

```bash
sudo bash update.sh --dir /srv/komga
```

首次安装也支持 `sudo bash install.sh --dir /srv/komga`。

## 数据与备份

- 书籍目录默认只读，扫描和阅读不受影响；需要在网页中删除或修改文件时，再到更新脚本的“修改设置”中允许写入。
- 更新或修改配置前会备份；新容器启动失败时，会尝试恢复原数据库、配置和容器。备份在安装目录的 `backups` 中，**不包含书籍原文件**。
- 保留安装目录中的 `config`、`install.json` 和 `credentials.json`。脚本不会替你移动或删除原有书籍。
- 从其他设备访问，需要在主机防火墙、路由器或云安全组放行所选端口。

验证细节见 [TESTING.md](TESTING.md)。
