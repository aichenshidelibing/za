#!/bin/sh
# Alpine Linux 3.21+ / OpenRC. Run interactively with: sh install.sh
set +x
set -eu
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

BASE=/etc/ss-bootstrap
CONFIG=$BASE/config.json
STATE=$BASE/state.json
SERVICE=/etc/init.d/ss-bootstrap
ROTATE=/etc/logrotate.d/ss-bootstrap
LOGDIR=/var/log/ss-bootstrap
LOCK=/run/ss-bootstrap.lock
SS_USER=ssproxy
REPOSITORIES=/etc/apk/repositories
STAGE=
BACKUP=
LOCKED=0
ROLLBACK=0
WAS_RUNNING=0
WAS_ENABLED=0

say() { printf '%s\n' "$*"; }
warn() { printf '提示：%s\n' "$*" >&2; }
die() { printf '错误：%s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'HELP'
用法：
  sh install.sh                         交互式菜单（推荐）
  sh install.sh install --server HOST   命令行模式
  sh install.sh show|status|restart

install 选项：
  --server HOST       客户端连接的公网 IP / 直连域名；IPv6 不带方括号
  --port PORT         本机监听端口，1024-65535；首次默认随机选择 20000-65535 的空闲端口
  --public-port PORT  客户端连接端口，适用于 NAT 映射，默认等于监听端口
  --listen IP         监听地址，默认 0.0.0.0；IPv6 可用 ::
  --method METHOD     默认 2022-blake3-aes-128-gcm
                      SS-2022：2022-blake3-aes-128-gcm / 2022-blake3-aes-256-gcm
                      普通 SS：aes-128-gcm / aes-256-gcm / chacha20-ietf-poly1305
  --force             备份后重新配置；未指定的设置和同算法密码沿用原值
  环境变量 SS_PASSWORD：自定义密码；SS-2022 必须是对应长度的 Base64 密钥

无须 Bash；适用于 Alpine 3.21 及更新的 3.x 稳定版 OpenRC 系统。
HELP
}

ask() {
    prompt_text=$1
    prompt_default=${2-}
    if [ -n "$prompt_default" ]; then
        printf '%s [%s]：' "$prompt_text" "$prompt_default"
    else
        printf '%s：' "$prompt_text"
    fi
    IFS= read -r prompt_answer || die "读取输入失败。"
    if [ -z "$prompt_answer" ]; then
        [ -n "$prompt_default" ] || die "此项不能为空。"
        prompt_answer=$prompt_default
    fi
    REPLY=$prompt_answer
}

ask_optional() {
    printf '%s：' "$1"
    IFS= read -r REPLY || die "读取输入失败。"
}

ask_choice() {
    choice_prompt=$1
    choice_default=$2
    shift 2
    while :; do
        printf '%s\n' "$choice_prompt"
        for choice_item in "$@"; do printf '  %s\n' "$choice_item"; done
        printf '请选择 [%s]：' "$choice_default"
        IFS= read -r choice_answer || die "读取输入失败。"
        choice_answer=${choice_answer:-$choice_default}
        choice_index=1
        for choice_item in "$@"; do
            if [ "$choice_answer" = "$choice_index" ]; then
                REPLY=$choice_answer
                return
            fi
            choice_index=$((choice_index + 1))
        done
        say "选项无效，请输入菜单编号。"
    done
}

interactive_install() {
    current_server= current_port= current_public_port= current_listen= current_method=2022-blake3-aes-128-gcm
    if [ -f "$STATE" ] && command -v jq >/dev/null 2>&1; then
        current_server=$(jq -r '.public_server // empty' "$STATE")
        current_public_port=$(jq -r '.public_port // empty' "$STATE")
    fi
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        current_port=$(jq -r '.server_port // empty' "$CONFIG")
        current_listen=$(jq -r '.server // empty' "$CONFIG")
        current_method=$(jq -r '.method // empty' "$CONFIG")
        [ -n "$current_method" ] || current_method=2022-blake3-aes-128-gcm
        if [ "$FORCE" -ne 1 ]; then
            ask_choice "检测到已有配置，是否重新配置？" 2 "1) 是，备份后重新配置" "2) 否，返回退出"
            [ "$REPLY" = 1 ] || { say "已取消。"; return 0; }
            FORCE=1
        fi
    fi
    ask "客户端连接地址（公网 IP 或域名）" "$current_server"
    PUBLIC_SERVER=$REPLY
    if [ -n "$current_port" ]; then
        ask_optional "本机监听端口（留空沿用 $current_port）"
    else
        ask_optional "本机监听端口（留空随机选择 20000-65535 的空闲端口）"
    fi
    PORT=$REPLY
    PORT_SPECIFIED=0
    [ -z "$PORT" ] || PORT_SPECIFIED=1
    if [ -z "$PORT" ] && [ -n "$current_public_port" ]; then
        ask_optional "公网连接端口（NAT 映射时填写；留空沿用 $current_public_port）"
    else
        ask_optional "公网连接端口（NAT 映射时填写；留空使用本机端口）"
    fi
    PUBLIC_PORT=$REPLY
    ask "监听地址（0.0.0.0 为 IPv4，:: 为 IPv6）" "${current_listen:-0.0.0.0}"
    LISTEN=$REPLY
    case "$current_method" in
        2022-blake3-aes-128-gcm) method_default=1 ;;
        2022-blake3-aes-256-gcm) method_default=2 ;;
        aes-128-gcm) method_default=3 ;;
        aes-256-gcm) method_default=4 ;;
        chacha20-ietf-poly1305) method_default=5 ;;
        *) method_default=1 ;;
    esac
    ask_choice "加密方式：" "$method_default" \
        "1) SS-2022 AES-128（推荐）" \
        "2) SS-2022 AES-256" \
        "3) 普通 SS AES-128-GCM" \
        "4) 普通 SS AES-256-GCM" \
        "5) 普通 SS ChaCha20-Poly1305"
    case "$REPLY" in
        1) METHOD=2022-blake3-aes-128-gcm ;; 2) METHOD=2022-blake3-aes-256-gcm ;;
        3) METHOD=aes-128-gcm ;; 4) METHOD=aes-256-gcm ;; 5) METHOD=chacha20-ietf-poly1305 ;;
        *) die "无效的加密方式编号。" ;;
    esac
    ask_choice "开始安装并启用开机启动？" 1 "1) 是" "2) 否，取消"
    [ "$REPLY" = 1 ] || { say "已取消。"; return 0; }
    ACTION=install
    require_alpine
    preflight_options
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    acquire_lock
    install_ss
}


interactive_main() {
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    parse_args install
    say "Alpine Shadowsocks / SS-2022 管理脚本"
    ask_choice "请选择操作：" 1 \
        "1) 安装 / 重新配置 Shadowsocks" \
        "2) 显示连接信息" \
        "3) 查看服务状态" \
        "4) 重启 Shadowsocks" \
        "5) 退出"
    case "$REPLY" in
        5) say "已退出。" ;;
        1) interactive_install ;;
        2) ACTION=show; [ -f "$BASE/connection.txt" ] || die "没有连接信息，请先安装。"; cat "$BASE/connection.txt" ;;
        3) ACTION=status; require_alpine; show_status ;;
        4) ACTION=restart; require_alpine; [ -f "$CONFIG" ] || die "没有 SS 配置。"; acquire_lock; PORT=$(jq -er '.server_port' "$CONFIG"); rc-service ss-bootstrap restart; wait_healthy || die "重启后监听检查失败，请查看 $LOGDIR/server.log。"; say "服务已重启，TCP / UDP 监听正常。" ;;
    esac
}

require_value() {
    [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 缺少参数。"
    case "$2" in --*) die "$1 缺少参数。" ;; esac
}

parse_args() {
    ACTION=${1:-help}
    [ "$#" -eq 0 ] || shift
    case "$ACTION" in -h|--help|help) usage; exit 0 ;; esac
    case "$ACTION" in install|show|status|restart) ;; *) die "未知操作：$ACTION；请用 --help 查看用法。" ;; esac
    PUBLIC_SERVER= PORT= PUBLIC_PORT= LISTEN= METHOD=
    FORCE=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --server|--port|--public-port|--listen|--method)
                [ "$ACTION" = install ] || die "$1 仅适用于 install。"
                require_value "$@"
                case "$1" in
                    --server) PUBLIC_SERVER=$2 ;; --port) PORT=$2 ;;
                    --public-port) PUBLIC_PORT=$2 ;; --listen) LISTEN=$2 ;; --method) METHOD=$2 ;;
                esac
                shift 2 ;;
            --force)
                [ "$ACTION" = install ] || die "--force 仅适用于 install。"
                FORCE=1; shift ;;
            *) die "未知参数：$1" ;;
        esac
    done
}

validate_port() {
    case "$1" in ''|*[!0-9]*|0*) die "端口必须是 $2-65535 的十进制整数。" ;; esac
    [ "${#1}" -le 5 ] && [ "$1" -ge "$2" ] && [ "$1" -le 65535 ] || die "端口超出 $2-65535 范围。"
}

validate_host() {
    case "$1" in ''|-*|*[!A-Za-z0-9.:-]*) die "服务器地址只接受不带协议、路径或方括号的 IP / 域名。" ;; esac
    [ "${#1}" -le 253 ] || die "服务器地址过长。"
}

validate_method() {
    case "$METHOD" in
        2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|aes-128-gcm|aes-256-gcm|chacha20-ietf-poly1305) ;;
        *) die "不支持的加密方法：$METHOD" ;;
    esac
}

preflight_options() {
    if [ "$ACTION" = install ]; then
        [ -z "$PORT" ] || validate_port "$PORT" 1024
        [ -z "$PUBLIC_PORT" ] || validate_port "$PUBLIC_PORT" 1
        [ -z "$PUBLIC_SERVER" ] || validate_host "$PUBLIC_SERVER"
        [ -z "$METHOD" ] || validate_method
        case "$LISTEN" in *[!0-9A-Fa-f.:]*) die "--listen 只能是本机 IPv4 / IPv6 地址。" ;; esac
        if [ -e "$CONFIG" ] && [ "$FORCE" -ne 1 ]; then
            die "已有配置；使用 show 查看，或 install --force 备份后重新配置。"
        fi
        [ -n "$PUBLIC_SERVER" ] || [ -f "$STATE" ] || die "首次安装必须用 --server 指定公网 IP 或域名。"

    fi
}

require_alpine() {
    [ "$(id -u)" -eq 0 ] || die "请以 root 身份运行。"
    [ -r /etc/alpine-release ] && command -v apk >/dev/null 2>&1 || die "脚本仅适用于 Alpine Linux。"
    ALPINE_RELEASE=$(cat /etc/alpine-release)
    SERIES=$(printf '%s' "$ALPINE_RELEASE" | cut -d. -f1,2)
    major=${SERIES%%.*}
    minor=${SERIES#*.}
    case "$minor" in ''|*[!0-9]*) die "无法识别 Alpine 版本：$ALPINE_RELEASE" ;; esac
    [ "$major" = 3 ] && [ "$minor" -ge 21 ] || die "请使用 Alpine 3.21 或更新的 3.x 稳定版；不使用 edge 混源。"
    case "$ACTION" in
        install|restart)
            command -v rc-service >/dev/null 2>&1 && [ -f /run/openrc/softlevel ] ||
                die "需要正常启动的 OpenRC 系统；普通 Docker 容器不适用。"
            ;;
    esac
}

acquire_lock() {
    mkdir "$LOCK" 2>/dev/null || die "已有操作正在进行：$LOCK。若进程异常退出，请确认没有安装任务后删除该锁目录。"
    LOCKED=1
    printf '%s\n' "$$" > "$LOCK/pid"
}

snapshot_one() {
    if [ -e "$1" ]; then
        [ -f "$1" ] && [ ! -L "$1" ] || die "拒绝覆盖非普通文件：$1"
        cp -p "$1" "$BACKUP/$2"
    fi
}

restore_one() {
    if [ -f "$BACKUP/$2" ]; then
        cp -p "$BACKUP/$2" "$1"
    else
        rm -f "$1"
    fi
}

cleanup() {
    result=$?
    trap - EXIT HUP INT TERM
    set +e
    if [ "$ROLLBACK" -eq 1 ]; then
        warn "安装未完成，正在恢复原有服务配置。备份：$BACKUP"
        rc-service ss-bootstrap stop >/dev/null 2>&1
        restore_one "$CONFIG" config.json
        restore_one "$STATE" state.json
        restore_one "$SERVICE" service
        restore_one "$ROTATE" logrotate
        restore_one "$BASE/connection.txt" connection.txt
        restore_one "$BASE/client.json" client.json
        if [ "$WAS_ENABLED" -eq 0 ]; then rc-update del ss-bootstrap default >/dev/null 2>&1; fi
        if [ "$WAS_RUNNING" -eq 1 ]; then
            rc-service ss-bootstrap start || warn "旧服务未能恢复启动，请查看 $LOGDIR/server.log。"
        fi
    fi
    [ -z "$STAGE" ] || rm -rf "$STAGE"
    if [ "$LOCKED" -eq 1 ]; then rm -f "$LOCK/pid"; rmdir "$LOCK"; fi
    exit "$result"
}

prepare_repositories() {
    # Only derive community from an enabled main repository of this exact series.
    # Refuse edge/other stable branches: apk may otherwise select incompatible libraries.
    awk -v series="$SERIES" '
        /^[ \t]*#/ || /^[ \t]*$/ {next}
        /\/edge\// {bad=1}
        match($0,/\/v[0-9]+\.[0-9]+\//) {
            branch=substr($0,RSTART+2,RLENGTH-3)
            if (branch != series) bad=1
        }
        END {exit bad ? 1 : 0}
    ' "$REPOSITORIES" || die "软件源混入 edge / 其他 Alpine 分支，请先修正 /etc/apk/repositories。"
    if ! awk -v suffix="/v$SERIES/community" '
        /^[ \t]*#/ {next} {sub(/[ \t]+$/, ""); sub(/\/$/, "")}
        index($0,suffix)==length($0)-length(suffix)+1 && length($0)>=length(suffix) {found=1}
        END {exit found ? 0 : 1}
    ' "$REPOSITORIES"; then
        community=$(awk -v suffix="/v$SERIES/main" '
            /^[ \t]*#/ {next} {sub(/[ \t]+$/, ""); sub(/\/$/, "")}
            index($0,suffix)==length($0)-length(suffix)+1 && length($0)>=length(suffix) {
                sub(/\/main$/, "/community"); print; exit
            }
        ' "$REPOSITORIES")
        [ -n "$community" ] || die "没有找到当前版本的 main 软件源；请先配置 Alpine 官方镜像。"
        repo_backup=$REPOSITORIES.ss-bootstrap.$(date -u +%Y%m%dT%H%M%SZ).$$.bak
        cp -p "$REPOSITORIES" "$repo_backup"
        # A leading newline also handles files without a final newline.
        printf '\n%s\n' "$community" >> "$REPOSITORIES"
        say "已启用同版本 community：$community"
    fi
    apk update || die "apk update 失败；请检查 DNS、系统日期和镜像连接。"
}

install_components() {
    prepare_repositories
    apk add --no-cache openrc openssl jq iproute2 bind-tools tzdata chrony logrotate
    if apk search -x shadowsocks-rust-ssserver | grep -q '^shadowsocks-rust-ssserver-'; then
        apk add --no-cache shadowsocks-rust-ssserver
    else
        apk add --no-cache shadowsocks-rust
    fi
    [ -x /usr/bin/ssserver ] || die "当前版本/架构的软件源未提供 ssserver。"
    /usr/bin/ssserver --version
    # Cron is also needed for Alpine's packaged daily logrotate job.
    rc-update add crond default
    if ! rc-service crond status >/dev/null 2>&1; then rc-service crond start; fi
    setup_time
}

setup_time() {
    for ntp_service in ntpd openntpd; do
        if rc-service "$ntp_service" status >/dev/null 2>&1; then
            say "沿用现有时间同步服务：$ntp_service"
            return
        fi
    done
    rc-update add chronyd default
    if ! rc-service chronyd status >/dev/null 2>&1; then
        if ! rc-service chronyd start; then
            warn "chronyd 启动失败。若为受限容器，请由宿主机保持准确时间；SS-2022 对时钟偏差敏感。"
            return
        fi
    fi
    if ! chronyc waitsync 5 1 0 1 >/dev/null 2>&1; then
        warn "尚未确认 NTP 同步。检查 chronyc tracking、chronyc sources -v 以及出站 UDP 123。"
    fi
}

select_random_port() {
    port_tries=0
    while [ "$port_tries" -lt 128 ]; do
        random_hex=$(openssl rand -hex 2) || die "无法生成随机端口。"
        case "$random_hex" in ''|*[!0-9a-fA-F]*) die "随机数格式异常。" ;; esac
        [ "${#random_hex}" -eq 4 ] || die "随机数长度异常。"
        candidate=$((20000 + 0x$random_hex % 45536))
        # Check all local TCP/UDP sockets, including active connections.
        if port_sockets=$(ss -H -antu "sport = :$candidate"); then
            if [ -z "$port_sockets" ]; then
                PORT=$candidate
                return 0
            fi
        else
            die "无法检查端口占用，请检查 ss 命令。"
        fi
        port_tries=$((port_tries + 1))
    done
    die "尝试 128 次仍未找到空闲端口，请用 --port 手动指定。"
}

resolve_settings() {
    if [ -f "$CONFIG" ]; then
        old_method=$(jq -er '.method' "$CONFIG")
        [ -n "$METHOD" ] || METHOD=$old_method
        [ -n "$PORT" ] || PORT=$(jq -er '.server_port' "$CONFIG")
        [ -n "$LISTEN" ] || LISTEN=$(jq -er '.server' "$CONFIG")
        if [ "${SS_PASSWORD+x}" != x ] && [ "$METHOD" = "$old_method" ]; then
            SS_PASSWORD=$(jq -er '.password' "$CONFIG")
        fi
    fi
    if [ -f "$STATE" ]; then
        [ -n "$PUBLIC_SERVER" ] || PUBLIC_SERVER=$(jq -er '.public_server' "$STATE")
        # With an explicit new local port, default public port follows the local port.
        if [ -z "$PUBLIC_PORT" ] && [ "$PORT_SPECIFIED" -eq 0 ]; then
            PUBLIC_PORT=$(jq -er '.public_port' "$STATE")
        fi
    fi
    METHOD=${METHOD:-2022-blake3-aes-128-gcm}
    [ -n "$PORT" ] || select_random_port
    PUBLIC_PORT=${PUBLIC_PORT:-$PORT}
    LISTEN=${LISTEN:-0.0.0.0}
    validate_host "$PUBLIC_SERVER"
    validate_port "$PORT" 1024
    validate_port "$PUBLIC_PORT" 1
    validate_method
    case "$LISTEN" in ''|*[!0-9A-Fa-f.:]*) die "监听地址不合法。" ;; esac
    if [ "${SS_PASSWORD+x}" != x ]; then
        case "$METHOD" in
            2022-blake3-aes-128-gcm) SS_PASSWORD=$(openssl rand -base64 16) ;;
            *) SS_PASSWORD=$(openssl rand -base64 32) ;;
        esac
    fi
    [ -n "$SS_PASSWORD" ] || die "密码不能为空。"
    case "$METHOD" in
        2022-*)
            case "$SS_PASSWORD" in *[!A-Za-z0-9+/=]*) die "SS-2022 密钥必须为标准 Base64，不能使用普通文本密码。" ;; esac
            if [ "$METHOD" = 2022-blake3-aes-128-gcm ]; then key_bytes=16; else key_bytes=32; fi
            # Keep binary data in files; shell variables cannot preserve NUL bytes.
            printf '%s' "$SS_PASSWORD" | openssl base64 -d -A > "$STAGE/key.bin"
            [ "$(wc -c < "$STAGE/key.bin" | tr -d ' ')" -eq "$key_bytes" ] || die "该 SS-2022 方法要求解码后为 $key_bytes 字节的密钥。"
            [ "$(openssl base64 -A < "$STAGE/key.bin")" = "$SS_PASSWORD" ] || die "SS-2022 密钥不是有效的规范 Base64。"
            rm -f "$STAGE/key.bin"
            ;;
    esac
}

uri_userinfo() {
    case "$METHOD" in
        2022-*)
            encoded_password=$(printf '%s' "$SS_PASSWORD" | jq -sRr @uri)
            printf '%s:%s' "$METHOD" "$encoded_password"
            ;;
        *) printf '%s:%s' "$METHOD" "$SS_PASSWORD" | openssl base64 -A | tr '+/' '-_' | tr -d '=' ;;
    esac
}

write_configs() {
    # Pass passwords over stdin rather than exposing them in jq process arguments.
    printf '%s' "$SS_PASSWORD" | jq -Rs \
        --arg server "$LISTEN" --arg method "$METHOD" --argjson port "$PORT" \
        '{server:$server,server_port:$port,password:.,method:$method,mode:"tcp_and_udp",timeout:300,no_delay:true}' > "$STAGE/config.json"
    jq -n --arg server "$PUBLIC_SERVER" --argjson port "$PUBLIC_PORT" \
        '{public_server:$server,public_port:$port}' > "$STAGE/state.json"
    printf '%s' "$SS_PASSWORD" | jq -Rs \
        --arg server "$PUBLIC_SERVER" --arg method "$METHOD" --argjson port "$PUBLIC_PORT" \
        '{server:$server,server_port:$port,password:.,method:$method,local_address:"127.0.0.1",local_port:1080,mode:"tcp_and_udp"}' > "$STAGE/client.json"
    host=$PUBLIC_SERVER
    case "$host" in *:*) host="[$host]" ;; esac
    userinfo=$(uri_userinfo)
    {
        printf '服务器：%s\n连接端口：%s\n本机监听端口：%s\n加密方法：%s\n密码：%s\n' "$PUBLIC_SERVER" "$PUBLIC_PORT" "$PORT" "$METHOD" "$SS_PASSWORD"
        printf '\nss://%s@%s:%s#Alpine-SS\n' "$userinfo" "$host" "$PUBLIC_PORT"
    } > "$STAGE/connection.txt"
    cat > "$STAGE/service" <<SERVICE
#!/sbin/openrc-run
description="Shadowsocks Rust (managed by ss-bootstrap)"
supervisor="supervise-daemon"
command="/usr/bin/ssserver"
command_args="-c $CONFIG"
command_user="$SS_USER:$SS_USER"
output_log="$LOGDIR/server.log"
error_log="$LOGDIR/server.log"
respawn_delay=5
respawn_max=10
respawn_period=60

depend() {
    need net
    after firewall
}

start_pre() {
    checkpath --directory --mode 0750 --owner $SS_USER:$SS_USER $LOGDIR
    checkpath --file --mode 0640 --owner $SS_USER:$SS_USER $LOGDIR/server.log
    # Raise this service's limit only, within the host's hard limit.
    ss_hard_limit=\$(ulimit -H -n)
    case "\$ss_hard_limit" in
        unlimited) ulimit -n 65535 ;;
        *[!0-9]*) return 1 ;;
        *)
            if [ "\$ss_hard_limit" -ge 65535 ]; then
                ulimit -n 65535
            else
                ulimit -n "\$ss_hard_limit"
            fi
            ;;
    esac
}
SERVICE
    cat > "$STAGE/logrotate" <<ROTATE_CONF
$LOGDIR/*.log {
    daily
    maxsize 10M
    rotate 7
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    su $SS_USER $SS_USER
}
ROTATE_CONF
    jq -e . "$STAGE/config.json" >/dev/null
}

service_healthy() {
    rc-service ss-bootstrap status >/dev/null 2>&1 &&
        ss -H -lntp "sport = :$PORT" | grep -q '"ssserver"' &&
        ss -H -lnup "sport = :$PORT" | grep -q '"ssserver"'
}

wait_healthy() {
    health_tries=0
    health_passes=0
    while [ "$health_tries" -lt 10 ]; do
        sleep 1
        if service_healthy; then
            health_passes=$((health_passes + 1))
            [ "$health_passes" -lt 2 ] || return 0
        else
            health_passes=0
        fi
        health_tries=$((health_tries + 1))
    done
    return 1
}

install_ss() {
    PORT_SPECIFIED=0
    [ -z "$PORT" ] || PORT_SPECIFIED=1
    install_components
    if ! id "$SS_USER" >/dev/null 2>&1; then
        if ! getent group "$SS_USER" >/dev/null 2>&1; then addgroup -S "$SS_USER"; fi
        adduser -S -D -H -s /sbin/nologin -G "$SS_USER" "$SS_USER"
    fi
    [ "$(id -u "$SS_USER")" -ne 0 ] || die "$SS_USER 不能是 root。"
    mkdir -p "$BASE" "$LOGDIR" /etc/logrotate.d
    chown root:"$SS_USER" "$BASE"
    chmod 0750 "$BASE"
    chown "$SS_USER:$SS_USER" "$LOGDIR"
    chmod 0750 "$LOGDIR"
    STAGE=$(mktemp -d "$BASE/.stage.XXXXXX")
    resolve_settings
    write_configs
    mkdir -p "$BASE/backups"
    chmod 0700 "$BASE/backups"
    BACKUP=$(mktemp -d "$BASE/backups/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
    snapshot_one "$CONFIG" config.json
    snapshot_one "$STATE" state.json
    snapshot_one "$SERVICE" service
    snapshot_one "$ROTATE" logrotate
    snapshot_one "$BASE/connection.txt" connection.txt
    snapshot_one "$BASE/client.json" client.json
    if [ -f "$SERVICE" ] && rc-service ss-bootstrap status >/dev/null 2>&1; then WAS_RUNNING=1; fi
    if [ -e /etc/runlevels/default/ss-bootstrap ]; then WAS_ENABLED=1; fi
    ROLLBACK=1
    if [ "$WAS_RUNNING" -eq 1 ]; then rc-service ss-bootstrap stop; fi
    occupied=$(ss -H -lntu "sport = :$PORT")
    [ -z "$occupied" ] || die "本机端口 $PORT 已被占用，请选择其他端口。"
    chown root:"$SS_USER" "$STAGE/config.json"
    chmod 0640 "$STAGE/config.json"
    chmod 0600 "$STAGE/state.json" "$STAGE/connection.txt" "$STAGE/client.json"
    chmod 0755 "$STAGE/service"
    chmod 0644 "$STAGE/logrotate"
    mv "$STAGE/config.json" "$CONFIG"
    mv "$STAGE/state.json" "$STATE"
    mv "$STAGE/service" "$SERVICE"
    mv "$STAGE/logrotate" "$ROTATE"
    mv "$STAGE/connection.txt" "$BASE/connection.txt"
    mv "$STAGE/client.json" "$BASE/client.json"
    rc-service ss-bootstrap start
    if ! wait_healthy; then
        warn "服务未同时建立 TCP / UDP 监听，请检查 $LOGDIR/server.log。"
        die "启动检查失败。"
    fi
    rc-update add ss-bootstrap default
    ROLLBACK=0
    say "安装成功。配置备份：$BACKUP"
    say "请在系统防火墙/云安全组放行本机 TCP 和 UDP $PORT；NAT 机器还需配置对应映射。"
    say "连接信息含密钥，请妥善保存："
    cat "$BASE/connection.txt"
}

show_status() {
    status_code=0
    rc-service ss-bootstrap status || status_code=1
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        PORT=$(jq -er '.server_port' "$CONFIG")
        say "TCP / UDP 监听："
        ss -H -lntup "sport = :$PORT"
        service_healthy || status_code=1
    else
        status_code=1
    fi
    if command -v chronyc >/dev/null 2>&1; then chronyc tracking || true; fi
    return "$status_code"
}

main() {
    if [ "$#" -eq 0 ]; then
        ACTION=menu
        require_alpine
        interactive_main
        return
    fi
    parse_args "$@"
    require_alpine
    preflight_options
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    case "$ACTION" in
        install|restart) acquire_lock ;;
    esac
    case "$ACTION" in
        install) install_ss ;;
        show) [ -f "$BASE/connection.txt" ] || die "没有连接信息，请先安装。"; cat "$BASE/connection.txt" ;;
        status) show_status ;;
        restart)
            [ -f "$CONFIG" ] || die "没有 SS 配置。"
            PORT=$(jq -er '.server_port' "$CONFIG")
            rc-service ss-bootstrap restart
            wait_healthy || die "重启后监听检查失败，请查看 $LOGDIR/server.log。"
            say "服务已重启，TCP / UDP 监听正常。"
            ;;
    esac
}

main "$@"
