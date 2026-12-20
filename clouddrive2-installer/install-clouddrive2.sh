#!/usr/bin/env bash
# ==============================================================================
# CloudDrive2 交互式安装与管理脚本 (Linux)
# 支持部署方式：
#   1. Docker Compose（推荐，环境隔离、升级方便）
#   2. Linux 原生二进制 + systemd 服务（轻量、直接宿主机挂载）
# ==============================================================================

set -euo pipefail

# ------------------------------- 常量定义 -------------------------------------
readonly SCRIPT_VERSION="1.1.0"
readonly STATE_FILE="/etc/clouddrive2-installer.conf"
readonly SYSTEMD_SERVICE="clouddrive2.service"
readonly SYSTEMD_UNIT_PATH="/etc/systemd/system/${SYSTEMD_SERVICE}"
readonly DOCKER_DROPIN_DIR="/etc/systemd/system/docker.service.d"
readonly DOCKER_DROPIN_FILE="${DOCKER_DROPIN_DIR}/clear_mount_propagation_flags.conf"
readonly GITHUB_REPO="cloud-fs/cloud-fs.github.io"
readonly DEFAULT_HTTP_PORT="19798"
readonly DEFAULT_HTTPS_PORT="19799"
readonly DEFAULT_INSTALL_DIR="/opt/clouddrive2"
readonly DEFAULT_MOUNT_DIR="/mnt/CloudNAS"

TMP_DIR=""

# ------------------------------- 颜色与日志 -----------------------------------
if [[ -t 2 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    CYAN='\033[0;36m'
    BOLD='\033[1m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' NC=''
fi

# 所有日志统一输出到 stderr，避免被 $(...) 命令替换误捕获
info()    { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
success() { echo -e "${GREEN}[OK]${NC} $*" >&2; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

cleanup() {
    if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
        rm -rf "${TMP_DIR}"
    fi
}
trap cleanup EXIT

# ------------------------------- 通用工具函数 ---------------------------------
require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        error "请使用 root 权限运行此脚本，例如：sudo bash $0"
        exit 1
    fi
}

detect_arch() {
    local machine
    machine="$(uname -m)"
    case "${machine}" in
        x86_64|amd64)   echo "x86_64" ;;
        aarch64|arm64)  echo "aarch64" ;;
        armv7l|armv7)   echo "armv7" ;;
        *)
            error "不支持的 CPU 架构: ${machine}（仅支持 x86_64 / aarch64 / armv7）"
            exit 1
            ;;
    esac
}

detect_timezone() {
    local tz=""
    if command -v timedatectl >/dev/null 2>&1; then
        tz="$(timedatectl show --property=Timezone --value 2>/dev/null || true)"
    fi
    if [[ -z "${tz}" && -f /etc/timezone ]]; then
        tz="$(tr -d '[:space:]' < /etc/timezone)"
    fi
    if [[ -z "${tz}" && -L /etc/localtime ]]; then
        tz="$(readlink -f /etc/localtime | sed -n 's|.*/zoneinfo/||p')"
    fi
    echo "${tz:-Asia/Shanghai}"
}

detect_lan_ip() {
    local ip=""
    if command -v hostname >/dev/null 2>&1; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    if [[ -z "${ip}" ]] && command -v ip >/dev/null 2>&1; then
        ip="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)"
    fi
    echo "${ip:-127.0.0.1}"
}

detect_pkg_manager() {
    if command -v apt-get >/dev/null 2>&1; then
        echo "apt"
    elif command -v dnf >/dev/null 2>&1; then
        echo "dnf"
    elif command -v yum >/dev/null 2>&1; then
        echo "yum"
    elif command -v pacman >/dev/null 2>&1; then
        echo "pacman"
    elif command -v zypper >/dev/null 2>&1; then
        echo "zypper"
    elif command -v apk >/dev/null 2>&1; then
        echo "apk"
    else
        echo "unknown"
    fi
}

detect_compose_cmd() {
    if docker compose version >/dev/null 2>&1; then
        echo "v2"
    elif command -v docker-compose >/dev/null 2>&1; then
        echo "v1"
    else
        echo "none"
    fi
}

run_compose() {
    local project_dir="$1"
    shift
    local compose_type
    compose_type="$(detect_compose_cmd)"
    if [[ "${compose_type}" == "v2" ]]; then
        (cd "${project_dir}" && docker compose "$@")
    elif [[ "${compose_type}" == "v1" ]]; then
        (cd "${project_dir}" && docker-compose "$@")
    else
        error "未检测到 docker compose 或 docker-compose。"
        return 1
    fi
}

prompt_input() {
    local prompt_text="$1"
    local default_val="${2:-}"
    local default_label="${3:-${default_val}}"
    local input=""
    if [[ -n "${default_label}" ]]; then
        read -r -p "$(echo -e "${CYAN}?${NC} ${prompt_text} ${BOLD}[默认: ${default_label}]${NC}: ")" input
    else
        read -r -p "$(echo -e "${CYAN}?${NC} ${prompt_text}: ")" input
    fi
    if [[ -z "${input}" ]]; then
        echo "${default_val}"
    else
        echo "${input}"
    fi
}

prompt_choice() {
    local prompt_text="$1"
    local default_val="$2"
    shift 2
    local valid_choices=("$@")
    local choice=""
    while true; do
        choice="$(prompt_input "${prompt_text}" "${default_val}")"
        for valid in "${valid_choices[@]}"; do
            if [[ "${choice}" == "${valid}" ]]; then
                echo "${choice}"
                return 0
            fi
        done
        warn "无效选项 '${choice}'，请输入有效序号: ${valid_choices[*]}"
    done
}

prompt_yes_no() {
    local prompt_text="$1"
    local default_ans="${2:-y}"
    local hint="[Y/n，默认: Y]"
    [[ "${default_ans,,}" == "n" ]] && hint="[y/N，默认: N]"

    local ans=""
    while true; do
        read -r -p "$(echo -e "${CYAN}?${NC} ${prompt_text} ${BOLD}${hint}${NC}: ")" ans
        ans="${ans:-${default_ans}}"
        case "${ans,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *)     warn "请输入 y 或 n（直接回车使用默认值）。" ;;
        esac
    done
}

prompt_abs_path() {
    local prompt_text="$1"
    local default_val="$2"
    local val=""
    while true; do
        val="$(prompt_input "${prompt_text}" "${default_val}")"
        # 去除末尾多余斜杠（保留根目录 / 以外的规范格式）
        val="${val%/}"
        if [[ -z "${val}" || "${val}" != /* || "${val}" == "/" ]]; then
            warn "请输入有效的绝对路径（不能为根目录 /），例如 ${default_val}"
            continue
        fi
        if [[ "${val}" =~ [[:space:]:] ]]; then
            warn "路径中请勿包含空格或冒号(:)，以免 Docker 卷映射或服务配置异常。"
            continue
        fi
        echo "${val}"
        return 0
    done
}

prompt_port() {
    local prompt_text="$1"
    local default_val="$2"
    local val=""
    while true; do
        val="$(prompt_input "${prompt_text}" "${default_val}")"
        if [[ "${val}" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 65535 )); then
            if is_port_in_use "${val}"; then
                warn "端口 ${val} 当前似乎已被其他进程占用。"
                if ! prompt_yes_no "仍要使用端口 ${val} 吗？" "n"; then
                    continue
                fi
            fi
            echo "${val}"
            return 0
        fi
        warn "请输入 1 到 65535 之间的有效端口号。"
    done
}

is_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -tuln 2>/dev/null | awk '{print $5}' | grep -Eq "(^|:)${port}$"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tuln 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${port}$"
    else
        return 1
    fi
}

paths_overlap() {
    local a="${1%/}"
    local b="${2%/}"
    [[ -z "${a}" || -z "${b}" ]] && return 1
    [[ "${a}" == "${b}" || "${a}" == "${b}/"* || "${b}" == "${a}/"* ]]
}

# ------------------------------- 依赖与 FUSE 配置 -----------------------------
ensure_packages() {
    local need_pkgs=()
    for bin_pkg in "fusermount3:fuse3" "curl:curl" "tar:tar"; do
        local bin="${bin_pkg%%:*}"
        local pkg="${bin_pkg##*:}"
        if ! command -v "${bin}" >/dev/null 2>&1; then
            need_pkgs+=("${pkg}")
        fi
    done

    if [[ "${#need_pkgs[@]}" -eq 0 ]]; then
        success "基础依赖 (fuse3, curl, tar) 已就绪。"
        return 0
    fi

    local pm
    pm="$(detect_pkg_manager)"
    info "正在安装缺失依赖: ${need_pkgs[*]} (包管理器: ${pm})..."
    case "${pm}" in
        apt)
            apt-get update -qq
            apt-get install -y "${need_pkgs[@]}"
            ;;
        dnf)
            dnf install -y "${need_pkgs[@]}"
            ;;
        yum)
            yum install -y "${need_pkgs[@]}"
            ;;
        pacman)
            pacman -Sy --noconfirm "${need_pkgs[@]}"
            ;;
        zypper)
            zypper --non-interactive install "${need_pkgs[@]}"
            ;;
        apk)
            apk add --no-cache "${need_pkgs[@]}"
            ;;
        *)
            warn "未能识别系统包管理器，请手动确保已安装: ${need_pkgs[*]}"
            ;;
    esac
}

ensure_fuse_ready() {
    if [[ ! -e /dev/fuse ]]; then
        warn "未检测到 /dev/fuse 设备，尝试加载 fuse 内核模块..."
        modprobe fuse 2>/dev/null || true
    fi

    if [[ ! -e /dev/fuse ]]; then
        error "当前环境缺少 /dev/fuse 设备，CloudDrive2 无法执行 FUSE 挂载（如在 LXC 容器中，请先在宿主机开启 FUSE 支持）。"
        if ! prompt_yes_no "是否仍继续安装？" "n"; then
            exit 1
        fi
    else
        success "/dev/fuse 设备正常。"
    fi

    # 自动开启 user_allow_other，方便非 root 用户或媒体服务访问挂载点
    if [[ -f /etc/fuse.conf ]]; then
        if grep -Eq '^[[:space:]]*user_allow_other' /etc/fuse.conf; then
            success "/etc/fuse.conf 已启用 user_allow_other。"
        elif grep -Eq '^[[:space:]]*#[[:space:]]*user_allow_other' /etc/fuse.conf; then
            sed -i 's/^[[:space:]]*#[[:space:]]*user_allow_other/user_allow_other/' /etc/fuse.conf
            success "已在 /etc/fuse.conf 中启用 user_allow_other。"
        else
            echo "user_allow_other" >> /etc/fuse.conf
            success "已向 /etc/fuse.conf 追加 user_allow_other。"
        fi
    else
        echo "user_allow_other" > /etc/fuse.conf
        success "已创建 /etc/fuse.conf 并启用 user_allow_other。"
    fi
}

configure_firewall() {
    local http_port="$1"
    local https_port="${2:-}"

    local fw=""
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        fw="ufw"
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        fw="firewalld"
    fi

    [[ -z "${fw}" ]] && return 0

    echo ""
    info "检测到系统防火墙 (${fw}) 处于启用状态。"
    local desc="TCP ${http_port}"
    [[ -n "${https_port}" ]] && desc="${desc} 与 TCP/UDP ${https_port}"
    if ! prompt_yes_no "是否自动放行端口 ${desc}？" "y"; then
        return 0
    fi

    if [[ "${fw}" == "ufw" ]]; then
        ufw allow "${http_port}/tcp" comment "CloudDrive2 HTTP" >/dev/null
        if [[ -n "${https_port}" ]]; then
            ufw allow "${https_port}/tcp" comment "CloudDrive2 HTTPS" >/dev/null
            ufw allow "${https_port}/udp" comment "CloudDrive2 HTTP3/QUIC" >/dev/null
        fi
        success "UFW 已放行端口: ${desc}。"
    elif [[ "${fw}" == "firewalld" ]]; then
        firewall-cmd --permanent --add-port="${http_port}/tcp" >/dev/null
        if [[ -n "${https_port}" ]]; then
            firewall-cmd --permanent --add-port="${https_port}/tcp" >/dev/null
            firewall-cmd --permanent --add-port="${https_port}/udp" >/dev/null
        fi
        firewall-cmd --reload >/dev/null
        success "firewalld 已放行端口: ${desc}。"
    fi
}

save_state() {
    cat > "${STATE_FILE}" <<EOF
# Auto-generated by install-clouddrive2.sh
DEPLOY_MODE="${DEPLOY_MODE}"
INSTALL_DIR="${INSTALL_DIR}"
CONFIG_DIR="${CONFIG_DIR}"
MOUNT_DIR="${MOUNT_DIR}"
HTTP_PORT="${HTTP_PORT}"
HTTPS_PORT="${HTTPS_PORT:-}"
NET_MODE="${NET_MODE:-host}"
IMAGE_REF="${IMAGE_REF:-}"
RUN_USER="${RUN_USER:-root}"
GH_PROXY="${GH_PROXY:-}"
EOF
    chmod 600 "${STATE_FILE}"
}

load_state() {
    if [[ -f "${STATE_FILE}" ]]; then
        # shellcheck disable=SC1090
        source "${STATE_FILE}"
        return 0
    fi
    return 1
}

# ------------------------------- Docker 部署 ----------------------------------
configure_docker_mount_propagation() {
    local mount_dir="$1"
    local mode="$2"

    if [[ "${mode}" == "systemd" ]]; then
        mkdir -p "${DOCKER_DROPIN_DIR}"
        cat > "${DOCKER_DROPIN_FILE}" <<'EOF'
[Service]
MountFlags=shared
EOF
        info "正在重新加载 systemd 并重启 Docker 服务..."
        systemctl daemon-reload
        systemctl restart docker
        success "已配置 Docker MountFlags=shared 并重启 Docker。"
    elif [[ "${mode}" == "mount_shared" ]]; then
        local target_mp
        target_mp="$(df --output=target "${mount_dir}" | tail -n1)"
        info "正在对挂载点所属分区 (${target_mp}) 执行 mount --make-shared..."
        mount --make-shared "${target_mp}"
        success "已临时设置 ${target_mp} 为 shared 挂载传播（注意：系统重启后如需持久生效，建议配置 Docker MountFlags=shared 或在开机脚本中执行）。"
    fi
}

install_docker_mode() {
    if ! command -v docker >/dev/null 2>&1; then
        error "未检测到 Docker，请先安装 Docker（例如官方脚本: curl -fsSL https://get.docker.com | sh），或重新运行本脚本选择「Linux 原生二进制」模式。"
        exit 1
    fi

    local compose_type
    compose_type="$(detect_compose_cmd)"
    if [[ "${compose_type}" == "none" ]]; then
        error "已安装 Docker，但未检测到 docker compose 插件或 docker-compose 命令。"
        exit 1
    fi

    if ! docker info >/dev/null 2>&1; then
        warn "Docker 守护进程似乎未启动，尝试启动..."
        systemctl start docker 2>/dev/null || true
        if ! docker info >/dev/null 2>&1; then
            error "无法连接到 Docker 守护进程，请检查 Docker 服务状态。"
            exit 1
        fi
    fi

    echo ""
    echo -e "${BOLD}--- Docker 部署参数配置（不想修改直接按回车即可）---${NC}"

    # 1. 镜像通道
    echo "选择镜像通道："
    echo "  1) 稳定版 cloudnas/clouddrive2:latest (推荐，默认)"
    echo "  2) 测试版 cloudnas/clouddrive2-unstable:latest"
    local channel_choice
    channel_choice="$(prompt_choice "请输入序号" "1" 1 2)"
    local base_image="cloudnas/clouddrive2:latest"
    [[ "${channel_choice}" == "2" ]] && base_image="cloudnas/clouddrive2-unstable:latest"

    # 2. 可选镜像加速前缀
    local registry_mirror
    registry_mirror="$(prompt_input "Docker 镜像加速前缀（如 docker.1ms.run）" "" "官方源直连")"
    registry_mirror="${registry_mirror#https://}"
    registry_mirror="${registry_mirror#http://}"
    registry_mirror="${registry_mirror%/}"
    if [[ -n "${registry_mirror}" && "${registry_mirror}" != "none" && "${registry_mirror}" != "-" ]]; then
        IMAGE_REF="${registry_mirror}/${base_image}"
    else
        IMAGE_REF="${base_image}"
    fi

    # 3. 路径设置
    INSTALL_DIR="$(prompt_abs_path "Compose 及配置根目录" "${DEFAULT_INSTALL_DIR}")"
    CONFIG_DIR="${INSTALL_DIR}/config"
    MOUNT_DIR="$(prompt_abs_path "云盘在宿主机的挂载目录" "${DEFAULT_MOUNT_DIR}")"

    local media_dir=""
    if prompt_yes_no "是否额外挂载本地媒体目录到容器 /media（供 Emby/Jellyfin 等共享）？" "n"; then
        media_dir="$(prompt_abs_path "本地媒体目录路径" "/mnt/media")"
    fi

    # 4. 网络模式与端口
    echo "选择容器网络模式："
    echo "  1) host 模式（推荐，默认：直接使用宿主机 19798/19799 端口，性能最佳）"
    echo "  2) bridge 桥接模式（可自定义宿主机映射端口）"
    local net_choice
    net_choice="$(prompt_choice "请输入序号" "1" 1 2)"

    HTTP_PORT="${DEFAULT_HTTP_PORT}"
    HTTPS_PORT=""
    if [[ "${net_choice}" == "2" ]]; then
        NET_MODE="bridge"
        HTTP_PORT="$(prompt_port "宿主机 HTTP 访问端口（映射到容器 19798）" "${DEFAULT_HTTP_PORT}")"
        if prompt_yes_no "是否同时映射 HTTPS / HTTP3 (QUIC) 端口？" "n"; then
            HTTPS_PORT="$(prompt_port "宿主机 HTTPS/QUIC 端口（TCP+UDP 映射到容器 19799）" "${DEFAULT_HTTPS_PORT}")"
        fi
    else
        NET_MODE="host"
        if is_port_in_use "${HTTP_PORT}"; then
            warn "检测到宿主机默认端口 ${HTTP_PORT} 已被占用，host 模式下可能会端口冲突。"
        fi
    fi

    # 5. Docker 挂载传播检查
    local prop_mode="skip"
    if [[ -f "${DOCKER_DROPIN_FILE}" ]] && grep -q "MountFlags=shared" "${DOCKER_DROPIN_FILE}"; then
        info "检测到 Docker 已配置 MountFlags=shared，无需重复设置。"
    else
        echo ""
        info "CloudDrive2 需要共享挂载传播 (shared) 才能让宿主机看到容器内挂载的云盘。"
        echo "  1) 自动写入 Docker systemd 配置 (MountFlags=shared) 并重启 Docker（推荐，默认：重启后持久生效）"
        echo "  2) 仅对宿主机挂载分区执行 mount --make-shared（不重启 Docker，但系统重启后需重新执行）"
        echo "  3) 跳过（我已自行配置）"
        local prop_choice
        prop_choice="$(prompt_choice "请选择挂载传播处理方式" "1" 1 2 3)"
        case "${prop_choice}" in
            1) prop_mode="systemd" ;;
            2) prop_mode="mount_shared" ;;
            3) prop_mode="skip" ;;
        esac
    fi

    local tz
    tz="$(detect_timezone)"

    # 6. 配置总览确认
    echo ""
    echo -e "${BOLD}================ 安装配置确认 ================${NC}"
    echo "  部署方式       : Docker Compose (${compose_type})"
    echo "  容器镜像       : ${IMAGE_REF}"
    echo "  Compose 目录   : ${INSTALL_DIR}"
    echo "  配置数据目录   : ${CONFIG_DIR}"
    echo "  云盘挂载目录   : ${MOUNT_DIR} -> /CloudNAS:shared"
    [[ -n "${media_dir}" ]] && echo "  本地媒体目录   : ${media_dir} -> /media:shared"
    echo "  网络模式       : ${NET_MODE}"
    echo "  HTTP 访问端口  : ${HTTP_PORT}"
    [[ -n "${HTTPS_PORT}" ]] && echo "  HTTPS/QUIC端口 : ${HTTPS_PORT} (TCP/UDP)"
    echo "  时区 (自动)    : ${tz}"
    echo "  挂载传播处理   : ${prop_mode}"
    echo -e "${BOLD}==============================================${NC}"

    if ! prompt_yes_no "确认以上配置并开始安装？" "y"; then
        info "已取消安装。"
        exit 0
    fi

    # 执行安装
    ensure_packages
    ensure_fuse_ready

    mkdir -p "${INSTALL_DIR}" "${CONFIG_DIR}" "${MOUNT_DIR}"
    [[ -n "${media_dir}" ]] && mkdir -p "${media_dir}"

    configure_docker_mount_propagation "${MOUNT_DIR}" "${prop_mode}"

    local compose_file="${INSTALL_DIR}/docker-compose.yml"
    {
        if [[ "${compose_type}" == "v1" ]]; then
            echo 'version: "2.1"'
        fi
        cat <<EOF
services:
  clouddrive2:
    image: ${IMAGE_REF}
    container_name: clouddrive2
    environment:
      - TZ=${tz}
      - CLOUDDRIVE_HOME=/Config
    volumes:
      - "${MOUNT_DIR}:/CloudNAS:shared"
      - "${CONFIG_DIR}:/Config"
EOF
        if [[ -n "${media_dir}" ]]; then
            echo "      - \"${media_dir}:/media:shared\""
        fi
        cat <<EOF
    devices:
      - /dev/fuse:/dev/fuse
    restart: unless-stopped
    pid: "host"
    privileged: true
EOF
        if [[ "${NET_MODE}" == "host" ]]; then
            echo '    network_mode: "host"'
        else
            echo "    ports:"
            echo "      - \"${HTTP_PORT}:19798\""
            if [[ -n "${HTTPS_PORT}" ]]; then
                echo "      - \"${HTTPS_PORT}:19799/tcp\""
                echo "      - \"${HTTPS_PORT}:19799/udp\""
            fi
        fi
    } > "${compose_file}"

    success "已生成配置文件: ${compose_file}"

    info "正在拉取镜像并启动容器..."
    run_compose "${INSTALL_DIR}" pull
    run_compose "${INSTALL_DIR}" up -d

    DEPLOY_MODE="docker"
    RUN_USER="root"
    GH_PROXY=""
    save_state

    configure_firewall "${HTTP_PORT}" "${HTTPS_PORT}"
    print_finish_banner
}

# ------------------------------- 原生二进制部署 -------------------------------
resolve_native_download_url() {
    local arch="$1"
    local version="$2"
    local gh_proxy="$3"

    local api_url
    if [[ "${version}" == "latest" ]]; then
        api_url="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
    else
        # 兼容用户输入 1.2.4 或 v1.2.4
        local tag="${version#v}"
        api_url="https://api.github.com/repos/${GITHUB_REPO}/releases/tags/v${tag}"
    fi

    info "正在查询 GitHub Release (${version})..."
    local json=""
    json="$(curl -fsSL --connect-timeout 15 --max-time 30 "${api_url}" 2>/dev/null || true)"

    if [[ -z "${json}" && "${version}" != "latest" ]]; then
        # 尝试不带 v 前缀的 tag
        local tag="${version#v}"
        api_url="https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${tag}"
        json="$(curl -fsSL --connect-timeout 15 --max-time 30 "${api_url}" 2>/dev/null || true)"
    fi

    local raw_url=""
    if [[ -n "${json}" ]]; then
        raw_url="$(echo "${json}" \
            | grep -Eo '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]+"' \
            | sed -E 's/.*"([^"]+)"/\1/' \
            | grep -E "clouddrive-2-linux-${arch}-.*\.tgz$" \
            | head -n1 || true)"
    fi

    if [[ -z "${raw_url}" ]]; then
        warn "未能从 GitHub API 自动解析到 ${arch} 架构的安装包链接（可能是网络受限或触发 API 限流）。"
        local manual_source
        manual_source="$(prompt_input "可手动输入 .tgz 下载链接或本地 .tgz 文件路径" "" "取消安装")"
        if [[ -z "${manual_source}" ]]; then
            error "已中止安装。"
            exit 1
        fi
        echo "${manual_source}"
        return 0
    fi

    if [[ -n "${gh_proxy}" ]]; then
        gh_proxy="${gh_proxy%/}"
        echo "${gh_proxy}/${raw_url}"
    else
        echo "${raw_url}"
    fi
}

download_and_extract_native() {
    local source_ref="$1"
    local install_dir="$2"

    TMP_DIR="$(mktemp -d /tmp/clouddrive2-install.XXXXXX)"
    local archive_path="${TMP_DIR}/clouddrive2.tgz"

    if [[ -f "${source_ref}" ]]; then
        info "使用本地安装包: ${source_ref}"
        cp "${source_ref}" "${archive_path}"
    else
        info "正在下载: ${source_ref}"
        curl -fL --progress-bar --connect-timeout 20 "${source_ref}" -o "${archive_path}"
    fi

    local extract_dir="${TMP_DIR}/extracted"
    mkdir -p "${extract_dir}"
    info "正在解压安装包..."
    tar -xzf "${archive_path}" -C "${extract_dir}"

    local bin_path
    bin_path="$(find "${extract_dir}" -type f -name 'clouddrive' | head -n1 || true)"
    if [[ -z "${bin_path}" ]]; then
        error "压缩包中未找到 clouddrive 可执行文件，请检查安装包是否正确。"
        exit 1
    fi

    local bin_parent
    bin_parent="$(dirname "${bin_path}")"
    mkdir -p "${install_dir}"
    cp -a "${bin_parent}/." "${install_dir}/"
    chmod +x "${install_dir}/clouddrive"
    success "已部署主程序到: ${install_dir}/clouddrive"
}

install_native_mode() {
    if ! command -v systemctl >/dev/null 2>&1; then
        error "未检测到 systemd (systemctl)，当前原生模式需要 systemd 来管理后台服务。"
        exit 1
    fi

    local arch
    arch="$(detect_arch)"

    echo ""
    echo -e "${BOLD}--- Linux 原生安装参数配置（不想修改直接按回车即可）---${NC}"

    INSTALL_DIR="$(prompt_abs_path "程序安装目录" "${DEFAULT_INSTALL_DIR}")"
    CONFIG_DIR="$(prompt_abs_path "配置与数据目录 (CLOUDDRIVE_HOME)" "${INSTALL_DIR}/config")"
    MOUNT_DIR="$(prompt_abs_path "预创建的云盘挂载目录（后续可在 Web UI 中直接选用）" "${DEFAULT_MOUNT_DIR}")"

    local version
    version="$(prompt_input "安装版本（latest 为最新版，或填指定版本号如 1.2.4）" "latest")"

    GH_PROXY="$(prompt_input "GitHub 下载加速前缀（如 https://ghfast.top）" "" "GitHub 直连")"
    [[ "${GH_PROXY}" == "none" || "${GH_PROXY}" == "-" ]] && GH_PROXY=""

    local user_hint="推荐 root 以避免 FUSE 权限问题"
    if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
        user_hint="${user_hint}；也可填已有用户如 ${SUDO_USER}"
    fi
    while true; do
        RUN_USER="$(prompt_input "服务运行用户（${user_hint}）" "root")"
        if [[ -n "${RUN_USER}" ]] && id "${RUN_USER}" >/dev/null 2>&1; then
            break
        fi
        warn "用户 '${RUN_USER}' 不存在，请重新输入（直接回车使用 root）。"
    done

    HTTP_PORT="${DEFAULT_HTTP_PORT}"
    HTTPS_PORT=""
    NET_MODE="native"
    if is_port_in_use "${HTTP_PORT}"; then
        warn "检测到默认端口 ${HTTP_PORT} 当前已被占用，安装后请检查冲突或在配置文件中调整端口。"
    fi

    local tz
    tz="$(detect_timezone)"

    echo ""
    echo -e "${BOLD}================ 安装配置确认 ================${NC}"
    echo "  部署方式       : Linux 原生二进制 + systemd"
    echo "  CPU 架构(自动) : ${arch}"
    echo "  目标版本       : ${version}"
    [[ -n "${GH_PROXY}" ]] && echo "  GitHub 加速    : ${GH_PROXY}"
    echo "  程序安装目录   : ${INSTALL_DIR}"
    echo "  配置数据目录   : ${CONFIG_DIR}"
    echo "  预建挂载目录   : ${MOUNT_DIR}"
    echo "  运行用户       : ${RUN_USER}"
    echo "  默认访问端口   : ${HTTP_PORT}（可在 Web UI 内修改）"
    echo "  时区 (自动)    : ${tz}"
    echo -e "${BOLD}==============================================${NC}"

    if ! prompt_yes_no "确认以上配置并开始安装？" "y"; then
        info "已取消安装。"
        exit 0
    fi

    ensure_packages
    ensure_fuse_ready

    # 若服务正在运行先停止，避免覆盖二进制报 Text file busy
    if systemctl is-active --quiet "${SYSTEMD_SERVICE}" 2>/dev/null; then
        info "检测到已有 ${SYSTEMD_SERVICE} 正在运行，先暂停服务..."
        systemctl stop "${SYSTEMD_SERVICE}"
    fi

    local download_src
    download_src="$(resolve_native_download_url "${arch}" "${version}" "${GH_PROXY}")"
    download_and_extract_native "${download_src}" "${INSTALL_DIR}"

    mkdir -p "${CONFIG_DIR}" "${MOUNT_DIR}"
    if [[ "${RUN_USER}" != "root" ]]; then
        chown -R "${RUN_USER}:${RUN_USER}" "${INSTALL_DIR}" "${CONFIG_DIR}" "${MOUNT_DIR}"
    fi

    cat > "${SYSTEMD_UNIT_PATH}" <<EOF
[Unit]
Description=CloudDrive2 Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${RUN_USER}
WorkingDirectory=${INSTALL_DIR}
Environment="CLOUDDRIVE_HOME=${CONFIG_DIR}"
Environment="TZ=${tz}"
ExecStart=${INSTALL_DIR}/clouddrive
KillMode=process
TimeoutStopSec=15
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

    chmod 644 "${SYSTEMD_UNIT_PATH}"
    systemctl daemon-reload
    systemctl enable --now "${SYSTEMD_SERVICE}"
    success "已注册并启动 systemd 服务: ${SYSTEMD_SERVICE}"

    DEPLOY_MODE="native"
    IMAGE_REF=""
    save_state

    configure_firewall "${HTTP_PORT}" ""
    print_finish_banner
}

# ------------------------------- 完成提示 -------------------------------------
print_finish_banner() {
    local lan_ip
    lan_ip="$(detect_lan_ip)"

    sleep 2
    echo ""
    echo -e "${GREEN}${BOLD}==============================================${NC}"
    echo -e "${GREEN}${BOLD}       CloudDrive2 安装并启动完成！           ${NC}"
    echo -e "${GREEN}${BOLD}==============================================${NC}"
    echo -e "  Web 管理界面 : ${CYAN}http://${lan_ip}:${HTTP_PORT}${NC}"
    echo -e "  配置数据目录 : ${CONFIG_DIR}"
    echo -e "  云盘挂载目录 : ${MOUNT_DIR}"
    if [[ "${DEPLOY_MODE}" == "docker" ]]; then
        echo -e "  Compose 文件 : ${INSTALL_DIR}/docker-compose.yml"
        echo -e "  查看日志     : docker logs -f clouddrive2"
        echo -e "  容器内挂载点 : 在 Web UI 添加挂载时请选择 /CloudNAS 下的子目录"
    else
        echo -e "  服务管理     : systemctl {status|restart|stop} ${SYSTEMD_SERVICE}"
        echo -e "  查看日志     : journalctl -u ${SYSTEMD_SERVICE} -f"
    fi
    echo -e "${GREEN}${BOLD}==============================================${NC}"
}

# ------------------------------- 更新 / 状态 / 卸载 ---------------------------
action_install() {
    local default_mode="1"
    local docker_tag="（推荐，默认：环境隔离、升级与回滚方便）"
    local native_tag="（轻量、无 Docker 依赖）"

    if ! command -v docker >/dev/null 2>&1 || [[ "$(detect_compose_cmd)" == "none" ]]; then
        default_mode="2"
        docker_tag="（需先安装 Docker 与 Compose）"
        native_tag="（推荐，默认：当前未检测到完整 Docker 环境）"
    fi

    echo ""
    echo "请选择部署方式："
    echo "  1) Docker Compose${docker_tag}"
    echo "  2) Linux 原生二进制 + systemd${native_tag}"

    local mode_choice
    mode_choice="$(prompt_choice "请输入序号" "${default_mode}" 1 2)"

    case "${mode_choice}" in
        1) install_docker_mode ;;
        2) install_native_mode ;;
    esac
}

action_update() {
    if ! load_state; then
        error "未找到安装记录 (${STATE_FILE})，请先使用本脚本安装 CloudDrive2。"
        exit 1
    fi

    info "检测到当前部署模式: ${DEPLOY_MODE} (目录: ${INSTALL_DIR})"
    if [[ "${DEPLOY_MODE}" == "docker" ]]; then
        info "正在拉取最新镜像并重建容器..."
        run_compose "${INSTALL_DIR}" pull
        run_compose "${INSTALL_DIR}" up -d
        success "CloudDrive2 Docker 容器更新完成！"
    elif [[ "${DEPLOY_MODE}" == "native" ]]; then
        local arch
        arch="$(detect_arch)"
        local proxy_label="${GH_PROXY:-GitHub 直连}"
        local proxy
        proxy="$(prompt_input "GitHub 下载加速前缀（填 none 可恢复直连）" "${GH_PROXY:-}" "${proxy_label}")"
        [[ "${proxy}" == "none" || "${proxy}" == "-" ]] && proxy=""
        local download_src
        download_src="$(resolve_native_download_url "${arch}" "latest" "${proxy}")"

        info "正在停止 ${SYSTEMD_SERVICE}..."
        systemctl stop "${SYSTEMD_SERVICE}" || true

        if [[ -f "${INSTALL_DIR}/clouddrive" ]]; then
            cp -f "${INSTALL_DIR}/clouddrive" "${INSTALL_DIR}/clouddrive.bak"
            info "已备份旧版程序到 ${INSTALL_DIR}/clouddrive.bak"
        fi

        download_and_extract_native "${download_src}" "${INSTALL_DIR}"
        if [[ "${RUN_USER:-root}" != "root" ]]; then
            chown -R "${RUN_USER}:${RUN_USER}" "${INSTALL_DIR}"
        fi

        systemctl start "${SYSTEMD_SERVICE}"
        GH_PROXY="${proxy}"
        save_state
        success "CloudDrive2 原生版更新并重启完成！"
    else
        error "未知部署模式: ${DEPLOY_MODE}"
        exit 1
    fi
}

action_status() {
    if ! load_state; then
        warn "未找到脚本安装记录 (${STATE_FILE})。"
        if command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' | grep -qx 'clouddrive2'; then
            info "检测到名为 clouddrive2 的 Docker 容器："
            docker ps -a --filter "name=^/clouddrive2$"
        fi
        if systemctl list-unit-files 2>/dev/null | grep -q "^${SYSTEMD_SERVICE}"; then
            systemctl status "${SYSTEMD_SERVICE}" --no-pager || true
        fi
        return 0
    fi

    local lan_ip
    lan_ip="$(detect_lan_ip)"
    echo ""
    echo -e "${BOLD}--- CloudDrive2 状态信息 ---${NC}"
    echo "  部署方式     : ${DEPLOY_MODE}"
    echo "  安装目录     : ${INSTALL_DIR}"
    echo "  配置目录     : ${CONFIG_DIR}"
    echo "  挂载目录     : ${MOUNT_DIR}"
    echo "  访问地址     : http://${lan_ip}:${HTTP_PORT}"
    echo ""

    if [[ "${DEPLOY_MODE}" == "docker" ]]; then
        docker ps -a --filter "name=^/clouddrive2$"
    else
        systemctl status "${SYSTEMD_SERVICE}" --no-pager || true
    fi
}

action_uninstall() {
    if ! load_state; then
        warn "未找到脚本安装记录 (${STATE_FILE})，将尝试自动检测清理。"
        DEPLOY_MODE=""
        INSTALL_DIR=""
        CONFIG_DIR=""
        MOUNT_DIR=""
    fi

    echo ""
    warn "即将卸载 CloudDrive2 服务。"
    if ! prompt_yes_no "确认继续卸载吗？" "n"; then
        info "已取消卸载。"
        return 0
    fi

    if [[ "${DEPLOY_MODE}" == "docker" || ( -z "${DEPLOY_MODE}" && -f "${DEFAULT_INSTALL_DIR}/docker-compose.yml" ) ]]; then
        local dir="${INSTALL_DIR:-${DEFAULT_INSTALL_DIR}}"
        if [[ -f "${dir}/docker-compose.yml" ]]; then
            info "正在停止并移除 Docker 容器..."
            run_compose "${dir}" down || true
        else
            docker rm -f clouddrive2 2>/dev/null || true
        fi
        success "已移除 CloudDrive2 容器。"
    fi

    if [[ "${DEPLOY_MODE}" == "native" || -f "${SYSTEMD_UNIT_PATH}" ]]; then
        info "正在停止并移除 systemd 服务..."
        systemctl stop "${SYSTEMD_SERVICE}" 2>/dev/null || true
        systemctl disable "${SYSTEMD_SERVICE}" 2>/dev/null || true
        rm -f "${SYSTEMD_UNIT_PATH}"
        systemctl daemon-reload
        success "已移除 systemd 服务。"
    fi

    if [[ -n "${INSTALL_DIR}" && -d "${INSTALL_DIR}" ]]; then
        if prompt_yes_no "是否同时删除程序与配置目录 (${INSTALL_DIR} 及 ${CONFIG_DIR})？" "n"; then
            # 安全保护：绝不误删可能与挂载点重叠的路径
            if paths_overlap "${INSTALL_DIR}" "${MOUNT_DIR:-}"; then
                warn "检测到安装目录与挂载目录 (${MOUNT_DIR}) 存在路径包含关系，为防止误删云盘数据，已跳过删除 ${INSTALL_DIR}。"
            else
                rm -rf "${INSTALL_DIR}"
                success "已删除程序目录: ${INSTALL_DIR}"
            fi

            if [[ -n "${CONFIG_DIR}" && -d "${CONFIG_DIR}" ]]; then
                if paths_overlap "${CONFIG_DIR}" "${MOUNT_DIR:-}"; then
                    warn "检测到配置目录与挂载目录 (${MOUNT_DIR}) 存在路径包含关系，已跳过删除 ${CONFIG_DIR}。"
                else
                    rm -rf "${CONFIG_DIR}"
                    success "已删除配置目录: ${CONFIG_DIR}"
                fi
            fi
        else
            info "已保留数据目录: ${CONFIG_DIR:-${INSTALL_DIR}}"
        fi
    fi

    if [[ -n "${MOUNT_DIR}" ]]; then
        info "安全提示：脚本不会自动删除云盘挂载目录 (${MOUNT_DIR})，以防挂载未解除时误删云端文件。"
    fi

    rm -f "${STATE_FILE}"
    success "CloudDrive2 卸载完成。"
}

# ------------------------------- 主入口 ---------------------------------------
show_banner() {
    echo -e "${CYAN}${BOLD}"
    echo "=============================================="
    echo "      CloudDrive2 交互式安装管理脚本 v${SCRIPT_VERSION}"
    echo "=============================================="
    echo -e "${NC}"
    echo -e "提示：所有交互项均已提供推荐默认值，不想修改直接按 ${BOLD}回车${NC} 即可。"
    echo ""
}

main() {
    require_root
    show_banner

    echo "请选择要执行的操作："
    echo "  1) 安装 / 重新配置 CloudDrive2 (默认)"
    echo "  2) 更新 CloudDrive2 到最新版"
    echo "  3) 查看运行状态与访问信息"
    echo "  4) 卸载 CloudDrive2"
    echo "  0) 退出"
    echo ""

    local choice
    choice="$(prompt_choice "请输入操作序号" "1" 1 2 3 4 0)"
    case "${choice}" in
        1) action_install ;;
        2) action_update ;;
        3) action_status ;;
        4) action_uninstall ;;
        0) exit 0 ;;
    esac
}

main "$@"
