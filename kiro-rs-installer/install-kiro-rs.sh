#!/usr/bin/env bash
# ==============================================================================
# kiro.rs Debian / Ubuntu 交互式一键安装脚本 (Prebuilt Binary + Systemd + SOCKS5 + 日志轮换)
# 项目地址: https://github.com/hank9999/kiro.rs
# 适用系统: Debian 10/11/12/13+、Ubuntu 20.04/22.04/24.04+ (amd64 / arm64)
#
# 功能特性:
#   1. 深度适配 Debian / Ubuntu: 自动检测发行版并通过 apt-get 补齐基础依赖、jq、musl 与 CA 证书
#   2. 自动识别 CPU 架构 (amd64 / arm64) 获取官方预编译二进制:
#      • 优先查询 GitHub Releases 预编译包
#      • 若 Releases 未挂载二进制，免装 Docker 直接通过 HTTPS 从官方 GHCR 镜像层提取原生二进制
#      • 另带自定义下载 URL / 本地文件 / Docker 容器提取多重兜底
#   3. 交互式配置，默认安装目录 /opt/kiro-rs (可自定义)
#   4. 自动在 40000-60000 中随机选择未被占用的高位端口，并支持自动通过 UFW 放行
#   5. 自动随机生成高强度 apiKey 与 adminApiKey (可自定义)
#   6. 重点支持 SOCKS5h / SOCKS5 / HTTP 代理配置 (支持账密、多代理池及出口 IP 实测)
#   7. 自动创建自适应 systemd 服务 (自动兼容 KVM 与 LXC/OpenVZ 容器) + 全局命令 kiro-ctl
#   8. 自带零依赖日志轮换定时器: 自动保留/覆盖 12 小时内日志 + 硬性总大小上限覆盖
# ==============================================================================

set -euo pipefail

# ----------------------------- 颜色与输出函数 ---------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()      { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()     { echo -e "${RED}[ERROR]${NC} $*" >&2; }
section() {
    echo -e "\n${CYAN}${BOLD}============================================================${NC}"
    echo -e "${CYAN}${BOLD}  $*${NC}"
    echo -e "${CYAN}${BOLD}============================================================${NC}"
}

# ----------------------------- 全局变量与通用工具 -----------------------------
REPO="hank9999/kiro.rs"
GHCR_REPO="hank9999/kiro-rs"
SERVICE_NAME="kiro-rs"
SERVICE_USER="kiro-rs"
TMP_DIR=""
IS_DEB_UBUNTU=0
BINARY_FROM_GHCR=0

cleanup() {
    if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
        rm -rf "${TMP_DIR}"
    fi
}
trap cleanup EXIT

# 纯 Bash 去除首尾空白 (避免 xargs 遇到单双引号或反斜杠报错崩溃)
trim_ws() {
    local s="${1:-}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "${s}"
}

# 真实检测当前进程是否拥有可打开的控制终端 (避免无 PTY 时 /dev/tty 报 ENXIO 崩溃)
has_tty() {
    ( : < /dev/tty ) 2>/dev/null
}

# 兼容 curl | bash 及无 PTY 场景的交互式读取
prompt_read() {
    local prompt_msg="$1"
    local default_val="${2:-}"
    local var_name="$3"
    local input=""

    if has_tty; then
        if [[ -n "${default_val}" ]]; then
            printf "%b" "${BOLD}${prompt_msg}${NC} [默认: ${CYAN}${default_val}${NC}]: " > /dev/tty
        else
            printf "%b" "${BOLD}${prompt_msg}${NC}: " > /dev/tty
        fi
        IFS= read -r input < /dev/tty || true
    else
        if [[ -n "${default_val}" ]]; then
            printf "%b" "${BOLD}${prompt_msg}${NC} [默认: ${CYAN}${default_val}${NC}]: "
        else
            printf "%b" "${BOLD}${prompt_msg}${NC}: "
        fi
        IFS= read -r input || true
    fi

    if [[ -z "${input}" ]]; then
        input="${default_val}"
    fi
    printf -v "${var_name}" '%s' "${input}"
}

prompt_secret() {
    local prompt_msg="$1"
    local var_name="$2"
    local input=""

    if has_tty; then
        printf "%b" "${BOLD}${prompt_msg}${NC}: " > /dev/tty
        IFS= read -rs input < /dev/tty || true
        echo "" > /dev/tty
    else
        printf "%b" "${BOLD}${prompt_msg}${NC}: "
        IFS= read -rs input || true
        echo ""
    fi
    printf -v "${var_name}" '%s' "${input}"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "${s}"
}

generate_secret() {
    local prefix="$1"
    local rand_str=""
    if command -v openssl >/dev/null 2>&1; then
        rand_str="$(openssl rand -hex 24)"
    else
        rand_str="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
    fi
    printf '%s-%s' "${prefix}" "${rand_str}"
}

# set -e 安全的端口占用检测 (自适应 ss 各版本列数)
is_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        if ss -H -tuln 2>/dev/null | awk '{print $(NF-1)}' | grep -qE "(:|^|\\])${port}$"; then
            return 0
        fi
        return 1
    elif command -v netstat >/dev/null 2>&1; then
        if netstat -tuln 2>/dev/null | awk '{print $4}' | grep -qE "(:|^|\\])${port}$"; then
            return 0
        fi
        return 1
    fi
    return 1
}

pick_random_port() {
    local min_port=40000
    local max_port=60000
    local candidate=""
    local i
    for i in $(seq 1 60); do
        if command -v shuf >/dev/null 2>&1; then
            candidate="$(shuf -i "${min_port}-${max_port}" -n 1)"
        else
            candidate="$(( min_port + (RANDOM * 32768 + RANDOM) % (max_port - min_port + 1) ))"
        fi
        if ! is_port_in_use "${candidate}"; then
            printf '%s' "${candidate}"
            return 0
        fi
    done
    printf '%s' "${candidate:-48990}"
}

# ----------------------------- 1. 环境预检与 Debian/Ubuntu 依赖安装 ------------
check_environment() {
    section "1. 检查 Debian / Ubuntu 运行环境与依赖"

    if [[ "${EUID}" -ne 0 ]]; then
        err "请使用 root 权限运行此脚本 (例如: sudo bash $0)"
        exit 1
    fi

    local os_name
    os_name="$(uname -s)"
    if [[ "${os_name}" != "Linux" ]]; then
        err "此脚本仅支持 Linux 系统，当前系统为: ${os_name}"
        exit 1
    fi

    # 识别发行版
    DISTRO_ID="unknown"
    DISTRO_PRETTY="Linux"
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        source /etc/os-release
        DISTRO_ID="${ID:-unknown}"
        DISTRO_PRETTY="${PRETTY_NAME:-${ID:-Linux}}"
    fi

    case "${DISTRO_ID}" in
        debian|ubuntu)
            IS_DEB_UBUNTU=1
            ok "检测到系统: ${DISTRO_PRETTY}"
            ;;
        *)
            if [[ "${ID_LIKE:-}" == *debian* || "${ID_LIKE:-}" == *ubuntu* ]] && command -v apt-get >/dev/null 2>&1; then
                IS_DEB_UBUNTU=1
                ok "检测到 Debian/Ubuntu 系系统: ${DISTRO_PRETTY}"
            else
                warn "当前系统 (${DISTRO_PRETTY}) 不是 Debian/Ubuntu，脚本仍尝试兼容运行。"
            fi
            ;;
    esac

    if ! command -v systemctl >/dev/null 2>&1; then
        err "未检测到 systemd (systemctl)，无法自动创建 systemd 服务。"
        exit 1
    fi

    # Debian / Ubuntu 自动通过 apt-get 补齐缺失依赖 (含 ca-certificates / jq / ss / unzip / openssl 等)
    if (( IS_DEB_UBUNTU == 1 )) && command -v apt-get >/dev/null 2>&1; then
        local apt_pkgs=()
        command -v curl    >/dev/null 2>&1 || apt_pkgs+=(curl)
        command -v tar     >/dev/null 2>&1 || apt_pkgs+=(tar)
        command -v unzip   >/dev/null 2>&1 || apt_pkgs+=(unzip)
        command -v openssl >/dev/null 2>&1 || apt_pkgs+=(openssl)
        command -v jq      >/dev/null 2>&1 || apt_pkgs+=(jq)
        command -v ss      >/dev/null 2>&1 || apt_pkgs+=(iproute2)
        command -v xz      >/dev/null 2>&1 || apt_pkgs+=(xz-utils)
        command -v flock   >/dev/null 2>&1 || apt_pkgs+=(util-linux)
        if [[ ! -f /etc/ssl/certs/ca-certificates.crt ]]; then
            apt_pkgs+=(ca-certificates)
        fi

        if [[ ${#apt_pkgs[@]} -gt 0 ]]; then
            info "检测到缺失基础组件 (${apt_pkgs[*]})，正在通过 apt-get 自动安装..."
            export DEBIAN_FRONTEND=noninteractive
            if ! apt-get update -qq; then
                warn "apt-get update 返回非零状态 (可能存在失效的第三方 PPA 源)，继续尝试安装基础包..."
            fi
            if ! apt-get install -y -qq --no-install-recommends "${apt_pkgs[@]}"; then
                warn "部分组件通过 apt-get 批量安装失败，尝试逐个安装关键组件..."
                local pkg
                for pkg in "${apt_pkgs[@]}"; do
                    apt-get install -y -qq --no-install-recommends "${pkg}" 2>/dev/null || true
                done
            fi
            ok "基础依赖检查与补齐完成。"
        fi
    fi

    local missing_cmds=()
    local cmd
    for cmd in curl tar grep awk sed; do
        if ! command -v "${cmd}" >/dev/null 2>&1; then
            missing_cmds+=("${cmd}")
        fi
    done
    if [[ ${#missing_cmds[@]} -gt 0 ]]; then
        err "缺少必要基础命令: ${missing_cmds[*]}，请先手动安装后重试 (sudo apt update && sudo apt install -y ${missing_cmds[*]})。"
        exit 1
    fi

    local raw_arch
    raw_arch="$(uname -m)"
    case "${raw_arch}" in
        x86_64|amd64)
            ARCH="x86_64"
            OCI_ARCH="amd64"
            ARCH_REGEX='(x86_64|amd64|x64)'
            ;;
        aarch64|arm64)
            ARCH="aarch64"
            OCI_ARCH="arm64"
            ARCH_REGEX='(aarch64|arm64)'
            ;;
        *)
            err "暂不支持的 CPU 架构: ${raw_arch} (仅支持 amd64/x86_64 与 arm64/aarch64)"
            exit 1
            ;;
    esac

    ok "环境检查通过: ${DISTRO_PRETTY} (${ARCH}), systemd 可用"
}

# ----------------------------- 2. 二进制兼容性检查与提取 -----------------------
verify_binary_compat() {
    local bin_path="$1"

    # 若二进制源自 Alpine 编译 (动态链接 ld-musl-*.so.1)，在 Debian/Ubuntu 上自动补装轻量的 musl 运行库
    if grep -qa 'ld-musl-' "${bin_path}" 2>/dev/null; then
        if ! "${bin_path}" --help >/dev/null 2>&1; then
            if (( IS_DEB_UBUNTU == 1 )) && command -v apt-get >/dev/null 2>&1; then
                info "检测到二进制使用 musl 动态链接器，正在通过 apt-get 自动安装 musl 运行库..."
                export DEBIAN_FRONTEND=noninteractive
                apt-get update -qq 2>/dev/null || true
                apt-get install -y -qq --no-install-recommends musl || true
            fi
        fi
    fi

    if "${bin_path}" --help >/dev/null 2>&1; then
        return 0
    fi

    local rc=0
    local err_out=""
    err_out="$("${bin_path}" --help 2>&1)" || rc=$?

    if (( rc == 126 || rc == 127 )) || printf '%s' "${err_out}" | grep -qiE 'GLIBC_|CXXABI_|No such file or directory|cannot execute|Exec format error|Syntax error'; then
        err "二进制无法在当前系统上执行 (退出码 ${rc}，可能是架构或 glibc/musl 动态库不匹配):"
        echo "  ${err_out}" >&2
        return 1
    fi
    return 0
}

extract_binary_from_archive() {
    local archive_path="$1"
    local dest_bin="$2"
    local work_dir="${TMP_DIR}/unpack"
    rm -rf "${work_dir}"
    mkdir -p "${work_dir}"

    case "${archive_path}" in
        *.tar.gz|*.tgz)
            tar -xzf "${archive_path}" -C "${work_dir}"
            ;;
        *.tar.xz)
            tar -xJf "${archive_path}" -C "${work_dir}"
            ;;
        *.zip)
            if command -v unzip >/dev/null 2>&1; then
                unzip -qo "${archive_path}" -d "${work_dir}"
            elif command -v python3 >/dev/null 2>&1; then
                python3 -m zipfile -e "${archive_path}" "${work_dir}"
            else
                err "压缩包为 .zip 格式，但系统未安装 unzip 或 python3。"
                return 1
            fi
            ;;
        *)
            # 视为裸二进制文件 (先复制再原子替换，避免覆盖运行中二进制报 Text file busy)
            cp -f "${archive_path}" "${dest_bin}.new"
            chmod 755 "${dest_bin}.new"
            mv -f "${dest_bin}.new" "${dest_bin}"
            verify_binary_compat "${dest_bin}"
            return $?
            ;;
    esac

    local found_bin=""
    found_bin="$(find "${work_dir}" -type f \( -name "kiro-rs" -o -name "kiro*" \) ! -name "*.json" ! -name "*.md" ! -name "*.txt" ! -name "*.toml" ! -name "*.yaml" ! -name "*.yml" | head -n 1 || true)"
    if [[ -z "${found_bin}" ]]; then
        # 兜底：找体积最大的常规文件
        found_bin="$(find "${work_dir}" -type f -printf '%s %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2- || true)"
    fi
    if [[ -z "${found_bin}" || ! -f "${found_bin}" ]]; then
        err "解压后未能找到 kiro-rs 可执行文件。"
        return 1
    fi

    cp -f "${found_bin}" "${dest_bin}.new"
    chmod 755 "${dest_bin}.new"
    mv -f "${dest_bin}.new" "${dest_bin}"
    verify_binary_compat "${dest_bin}"
    return $?
}

# 免 Docker 直接通过 HTTPS 从 GHCR 官方 OCI 镜像提取原生 Linux 二进制
download_binary_from_ghcr_http() {
    local dest_bin="$1"
    local image_tag="${2:-latest}"

    local curl_proxy_args=()
    if [[ -n "${DOWNLOAD_PROXY:-}" ]]; then
        curl_proxy_args=(-x "${DOWNLOAD_PROXY}")
        if [[ -n "${DOWNLOAD_PROXY_USER:-}" ]]; then
            curl_proxy_args+=(--proxy-user "${DOWNLOAD_PROXY_USER}:${DOWNLOAD_PROXY_PASS:-}")
        fi
    fi

    info "正在通过 HTTPS 免 Docker 从官方镜像仓库 (ghcr.io/${GHCR_REPO}:${image_tag}) 获取 ${OCI_ARCH} 预编译二进制..."

    local token_json="" ghcr_token=""
    token_json="$(curl -fsSL --connect-timeout 15 --max-time 30 ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} \
        "https://ghcr.io/token?service=ghcr.io&scope=repository:${GHCR_REPO}:pull" 2>/dev/null || true)"
    if [[ -z "${token_json}" ]]; then
        warn "无法连接 ghcr.io 获取匿名访问令牌。"
        return 1
    fi

    if command -v jq >/dev/null 2>&1; then
        ghcr_token="$(printf '%s' "${token_json}" | jq -r '.token // empty' 2>/dev/null || true)"
    elif command -v python3 >/dev/null 2>&1; then
        ghcr_token="$(printf '%s' "${token_json}" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("token",""))' 2>/dev/null || true)"
    else
        ghcr_token="$(printf '%s' "${token_json}" | grep -oE '"token"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n 1 | sed -E 's/.*"([^"]+)"/\1/' || true)"
    fi

    if [[ -z "${ghcr_token}" ]]; then
        warn "解析 ghcr.io 访问令牌失败。"
        return 1
    fi

    local accept_hdr="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
    local index_json=""
    index_json="$(curl -fsSL --connect-timeout 15 --max-time 30 ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} \
        -H "Authorization: Bearer ${ghcr_token}" \
        -H "Accept: ${accept_hdr}" \
        "https://ghcr.io/v2/${GHCR_REPO}/manifests/${image_tag}" 2>/dev/null || true)"

    if [[ -z "${index_json}" ]]; then
        warn "拉取 ghcr.io 镜像清单失败。"
        return 1
    fi

    local manifest_json="${index_json}"
    local plat_digest=""
    if command -v jq >/dev/null 2>&1; then
        if printf '%s' "${index_json}" | jq -e '.manifests != null' >/dev/null 2>&1; then
            plat_digest="$(printf '%s' "${index_json}" | jq -r --arg arch "${OCI_ARCH}" \
                '.manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch) | .digest' | head -n 1 || true)"
        fi
    elif command -v python3 >/dev/null 2>&1; then
        plat_digest="$(printf '%s' "${index_json}" | python3 -c "
import sys, json
d = json.load(sys.stdin)
for m in d.get('manifests', []):
    p = m.get('platform', {})
    if p.get('os') == 'linux' and p.get('architecture') == '${OCI_ARCH}':
        print(m.get('digest', ''))
        break
" 2>/dev/null || true)"
    fi

    if [[ -n "${plat_digest}" ]]; then
        manifest_json="$(curl -fsSL --connect-timeout 15 --max-time 30 ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} \
            -H "Authorization: Bearer ${ghcr_token}" \
            -H "Accept: ${accept_hdr}" \
            "https://ghcr.io/v2/${GHCR_REPO}/manifests/${plat_digest}" 2>/dev/null || true)"
        if [[ -z "${manifest_json}" ]]; then
            warn "拉取架构 (${OCI_ARCH}) 镜像层清单失败。"
            return 1
        fi
    fi

    local layer_digests=()
    if command -v jq >/dev/null 2>&1; then
        mapfile -t layer_digests < <(printf '%s' "${manifest_json}" | jq -r '.layers[]?.digest // empty' | tac)
    elif command -v python3 >/dev/null 2>&1; then
        mapfile -t layer_digests < <(printf '%s' "${manifest_json}" | python3 -c "
import sys, json
d = json.load(sys.stdin)
for l in reversed(d.get('layers', [])):
    if l.get('digest'):
        print(l['digest'])
" 2>/dev/null)
    else
        mapfile -t layer_digests < <(printf '%s\n' "${manifest_json}" | grep -oE 'sha256:[a-f0-9]{64}' | tac)
    fi

    if [[ ${#layer_digests[@]} -eq 0 ]]; then
        warn "未能从镜像清单中解析到任何镜像层。"
        return 1
    fi

    local ghcr_work="${TMP_DIR}/ghcr_layer"
    local digest layer_tar bin_entry
    for digest in "${layer_digests[@]}"; do
        [[ -z "${digest}" ]] && continue
        rm -rf "${ghcr_work}"
        mkdir -p "${ghcr_work}"
        layer_tar="${ghcr_work}/layer.blob"

        if ! curl -fL --progress-bar --connect-timeout 20 ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} \
            -H "Authorization: Bearer ${ghcr_token}" \
            -o "${layer_tar}" \
            "https://ghcr.io/v2/${GHCR_REPO}/blobs/${digest}"; then
            continue
        fi

        bin_entry="$(tar -tf "${layer_tar}" 2>/dev/null | grep -E '(^|/)kiro-rs$' | head -n 1 || true)"
        if [[ -n "${bin_entry}" ]]; then
            tar -xf "${layer_tar}" -C "${ghcr_work}" "${bin_entry}"
            cp -f "${ghcr_work}/${bin_entry}" "${dest_bin}.new"
            chmod 755 "${dest_bin}.new"
            mv -f "${dest_bin}.new" "${dest_bin}"
            rm -rf "${ghcr_work}"
            if verify_binary_compat "${dest_bin}"; then
                BINARY_FROM_GHCR=1
                ok "已成功从官方 GHCR 镜像层提取原生二进制: ${dest_bin}"
                return 0
            else
                return 1
            fi
        fi
    done

    warn "在镜像层中未找到 kiro-rs 可执行文件。"
    return 1
}

extract_binary_from_docker_image() {
    local dest_bin="$1"
    local image_ref="${2:-ghcr.io/hank9999/kiro-rs:latest}"

    if ! command -v docker >/dev/null 2>&1; then
        err "当前系统未安装 Docker，无法使用本地 Docker 客户端提取。"
        return 1
    fi

    info "正在通过 Docker 拉取镜像 ${image_ref} 并提取 kiro-rs 二进制..."
    docker pull "${image_ref}"

    local cid
    cid="$(docker create "${image_ref}")"
    local export_dir="${TMP_DIR}/docker_export"
    rm -rf "${export_dir}"
    mkdir -p "${export_dir}"

    local bin_in_tar=""
    bin_in_tar="$(docker export "${cid}" | tar -t | grep -E '(^|/)kiro-rs$' | head -n 1 || true)"
    if [[ -z "${bin_in_tar}" ]]; then
        docker rm -f "${cid}" >/dev/null 2>&1 || true
        err "在镜像 ${image_ref} 中未找到 kiro-rs 二进制文件。"
        return 1
    fi

    docker export "${cid}" | tar -x -C "${export_dir}" "${bin_in_tar}"
    docker rm -f "${cid}" >/dev/null 2>&1 || true

    cp -f "${export_dir}/${bin_in_tar}" "${dest_bin}.new"
    chmod 755 "${dest_bin}.new"
    mv -f "${dest_bin}.new" "${dest_bin}"
    verify_binary_compat "${dest_bin}" || return 1
    BINARY_FROM_GHCR=1
    ok "已从 Docker 镜像提取二进制并清理临时容器。"
    return 0
}

reconcile_ghcr_tls_backend() {
    # 官方 Dockerfile 编译时带了 --no-default-features (仅含 rustls，未编译 native-tls)
    if (( BINARY_FROM_GHCR == 1 )) && [[ "${TLS_BACKEND}" == "native-tls" ]]; then
        warn "官方 GHCR 预编译二进制仅内置 rustls 后端 (未编译 native-tls)，已自动切换 tlsBackend 为 rustls 以保证服务正常启动。"
        TLS_BACKEND="rustls"
    fi
}

download_kiro_binary() {
    local dest_bin="$1"
    section "3. 下载 kiro.rs 预编译二进制 (方式 A)"

    TMP_DIR="$(mktemp -d)"
    BINARY_FROM_GHCR=0

    local gh_mirror=""
    info "如果服务器访问 GitHub 较慢，可输入 GitHub 下载加速前缀 (例如 https://gh-proxy.com/ )，直连请直接回车。"
    prompt_read "GitHub 加速前缀 (可留空)" "" gh_mirror
    gh_mirror="$(trim_ws "${gh_mirror}")"
    if [[ -n "${gh_mirror}" && "${gh_mirror}" != */ ]]; then
        gh_mirror="${gh_mirror}/"
    fi

    local curl_proxy_args=()
    if [[ -n "${DOWNLOAD_PROXY:-}" ]]; then
        curl_proxy_args=(-x "${DOWNLOAD_PROXY}")
        if [[ -n "${DOWNLOAD_PROXY_USER:-}" ]]; then
            curl_proxy_args+=(--proxy-user "${DOWNLOAD_PROXY_USER}:${DOWNLOAD_PROXY_PASS:-}")
        fi
    fi

    info "正在查询 GitHub Releases (${REPO}) ..."
    local api_json=""
    api_json="$(curl -fsSL --connect-timeout 15 --max-time 30 ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null || true)"

    if [[ -z "${api_json}" ]]; then
        api_json="$(curl -fsSL --connect-timeout 15 --max-time 30 ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${REPO}/releases?per_page=5" 2>/dev/null || true)"
    fi

    local asset_url=""
    if [[ -n "${api_json}" ]]; then
        local all_urls=""
        if command -v jq >/dev/null 2>&1; then
            all_urls="$(printf '%s\n' "${api_json}" \
                | jq -r 'if type=="array" then .[].assets[]?.browser_download_url else .assets[]?.browser_download_url end // empty' 2>/dev/null \
                | grep -i 'linux' \
                | grep -iE "${ARCH_REGEX}" \
                | grep -ivE '\.(sha256|sha512|sig|asc|txt|deb|rpm)$' || true)"
        else
            all_urls="$(printf '%s\n' "${api_json}" \
                | grep -oE '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]+"' \
                | sed -E 's/.*"([^"]+)"/\1/' \
                | grep -i 'linux' \
                | grep -iE "${ARCH_REGEX}" \
                | grep -ivE '\.(sha256|sha512|sig|asc|txt|deb|rpm)$' || true)"
        fi

        if [[ -n "${all_urls}" ]]; then
            # 优先 musl，其次 gnu，最后任意匹配项
            asset_url="$(printf '%s\n' "${all_urls}" | grep -i 'musl' | head -n 1 || true)"
            if [[ -z "${asset_url}" ]]; then
                asset_url="$(printf '%s\n' "${all_urls}" | grep -i 'gnu' | head -n 1 || true)"
            fi
            if [[ -z "${asset_url}" ]]; then
                asset_url="$(printf '%s\n' "${all_urls}" | head -n 1 || true)"
            fi
        fi
    fi

    if [[ -n "${asset_url}" ]]; then
        local final_url="${gh_mirror}${asset_url}"
        local filename
        filename="$(basename "${asset_url%%\?*}")"
        local dl_path="${TMP_DIR}/${filename}"

        info "找到匹配架构 (${ARCH}) 的 Releases 预编译包:"
        echo -e "  ${CYAN}${final_url}${NC}"
        if curl -fL --progress-bar --connect-timeout 20 ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -o "${dl_path}" "${final_url}"; then
            if extract_binary_from_archive "${dl_path}" "${dest_bin}"; then
                ok "二进制文件已就绪: ${dest_bin}"
                return 0
            fi
        fi
        warn "从 GitHub Releases 下载或解压失败，自动切换至官方 GHCR 预编译源..."
    else
        info "当前版本 GitHub Releases 未直接挂载二进制资产，自动从官方 GHCR 仓库获取预编译二进制..."
    fi

    # 自动免 Docker 从官方 ghcr.io/hank9999/kiro-rs:latest 提取预编译二进制
    if download_binary_from_ghcr_http "${dest_bin}" "latest"; then
        reconcile_ghcr_tls_backend
        return 0
    fi

    warn "自动获取官方预编译二进制未成功，请使用下方备用获取方式。"

    # 手动兜底菜单
    while true; do
        echo ""
        echo -e "${BOLD}请选择备用获取方式:${NC}"
        echo "  [1] 重试免 Docker 从官方 GHCR 镜像提取 (可指定版本 tag，如 latest 或 v2026.3.1)"
        echo "  [2] 输入自定义下载 URL (支持裸二进制 / .tar.gz / .zip)"
        echo "  [3] 指定本机已上传的 kiro-rs 文件或压缩包路径"
        echo "  [4] 通过本机 Docker 客户端拉取镜像并提取"
        echo "  [5] 退出安装"

        local fallback_choice=""
        prompt_read "请选择 [1-5]" "1" fallback_choice
        case "${fallback_choice}" in
            1)
                local target_tag=""
                prompt_read "请输入官方镜像版本 Tag" "latest" target_tag
                target_tag="$(trim_ws "${target_tag}")"
                if download_binary_from_ghcr_http "${dest_bin}" "${target_tag:-latest}"; then
                    reconcile_ghcr_tls_backend
                    return 0
                fi
                ;;
            2)
                local custom_url=""
                prompt_read "请输入完整下载 URL" "" custom_url
                custom_url="$(trim_ws "${custom_url}")"
                if [[ -z "${custom_url}" ]]; then
                    warn "URL 不能为空。"
                    continue
                fi
                local fname
                fname="$(basename "${custom_url%%\?*}")"
                [[ -z "${fname}" || "${fname}" == "/" ]] && fname="kiro-rs"
                local dl_file="${TMP_DIR}/${fname}"
                if curl -fL --progress-bar ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -o "${dl_file}" "${custom_url}"; then
                    if extract_binary_from_archive "${dl_file}" "${dest_bin}"; then
                        ok "二进制文件已就绪: ${dest_bin}"
                        return 0
                    fi
                else
                    warn "下载失败，请检查 URL 或网络。"
                fi
                ;;
            3)
                local local_path=""
                prompt_read "请输入本地文件完整路径" "" local_path
                local_path="$(trim_ws "${local_path}")"
                if [[ ! -f "${local_path}" ]]; then
                    warn "文件不存在: ${local_path}"
                    continue
                fi
                if extract_binary_from_archive "${local_path}" "${dest_bin}"; then
                    ok "二进制文件已就绪: ${dest_bin}"
                    return 0
                fi
                ;;
            4)
                local img_tag=""
                prompt_read "请输入完整镜像地址" "ghcr.io/hank9999/kiro-rs:latest" img_tag
                img_tag="$(trim_ws "${img_tag}")"
                if extract_binary_from_docker_image "${dest_bin}" "${img_tag}"; then
                    reconcile_ghcr_tls_backend
                    ok "二进制文件已就绪: ${dest_bin}"
                    return 0
                fi
                ;;
            5)
                err "用户取消安装。"
                exit 1
                ;;
            *)
                warn "无效选项，请输入 1-5。"
                ;;
        esac
    done
}

# ----------------------------- 3. 代理检测工具 --------------------------------
test_proxy_egress() {
    local raw_proxy_url="$1"
    local p_user="${2:-}"
    local p_pass="${3:-}"

    # 若是多代理池(逗号分隔)，安全取第一个地址并去除首尾空白 (不使用 xargs)
    local first_proxy="${raw_proxy_url%%,*}"
    first_proxy="$(trim_ws "${first_proxy}")"

    local curl_args=(--silent --show-error --connect-timeout 8 --max-time 12 -x "${first_proxy}")
    if [[ -n "${p_user}" ]]; then
        curl_args+=(--proxy-user "${p_user}:${p_pass}")
    fi

    info "正在通过代理 (${first_proxy}) 检测连通性与出口 IP ..."
    local egress_ip=""
    egress_ip="$(curl "${curl_args[@]}" "https://api.ipify.org" 2>/dev/null || true)"
    egress_ip="$(trim_ws "${egress_ip}")"
    if [[ -z "${egress_ip}" ]]; then
        egress_ip="$(curl "${curl_args[@]}" "https://ifconfig.me/ip" 2>/dev/null || true)"
        egress_ip="$(trim_ws "${egress_ip}")"
    fi

    if [[ -n "${egress_ip}" ]]; then
        ok "代理连接成功！当前检测到的出口公网 IP: ${GREEN}${BOLD}${egress_ip}${NC}"
        PROXY_VERIFIED_IP="${egress_ip}"
        return 0
    else
        warn "代理连通性检测失败！请检查代理地址、端口、账密或本机防火墙。"
        PROXY_VERIFIED_IP=""
        return 1
    fi
}

# ----------------------------- 4. 交互式收集配置 ------------------------------
collect_configuration() {
    section "2. 基础路径与网络配置"

    # 安装目录 (必须是不含空格的绝对路径，符合 systemd 规范)
    while true; do
        prompt_read "安装目录" "/opt/kiro-rs" INSTALL_DIR
        INSTALL_DIR="$(trim_ws "${INSTALL_DIR}")"
        INSTALL_DIR="${INSTALL_DIR%/}"
        if [[ -z "${INSTALL_DIR}" || "${INSTALL_DIR}" == "/" ]]; then
            warn "安装目录不能为根目录，请重新输入 (如 /opt/kiro-rs)。"
            continue
        fi
        if [[ "${INSTALL_DIR}" != /* || "${INSTALL_DIR}" == *[[:space:]\"\']* ]]; then
            warn "安装目录必须是以 / 开头且不含空格或引号的绝对路径。"
            continue
        fi
        break
    done

    # 监听地址
    echo ""
    echo -e "${BOLD}选择服务监听地址 (host):${NC}"
    echo "  [1] 0.0.0.0   (允许局域网/公网客户端访问，需注意防火墙放行对应端口)"
    echo "  [2] 127.0.0.1 (仅允许本机访问，适合配合 Nginx/Caddy 反代)"
    local host_choice=""
    prompt_read "请选择监听模式 [1-2] 或直接输入指定 IP" "1" host_choice
    host_choice="$(trim_ws "${host_choice}")"
    case "${host_choice}" in
        1) LISTEN_HOST="0.0.0.0" ;;
        2) LISTEN_HOST="127.0.0.1" ;;
        *) LISTEN_HOST="${host_choice}" ;;
    esac

    # 高位随机端口 40000-60000
    local random_port
    random_port="$(pick_random_port)"
    while true; do
        prompt_read "监听端口 (已从 40000-60000 随机挑选空闲端口)" "${random_port}" LISTEN_PORT
        LISTEN_PORT="$(trim_ws "${LISTEN_PORT}")"
        if [[ "${LISTEN_PORT}" =~ ^[0-9]+$ ]] && (( 10#${LISTEN_PORT} >= 1 && 10#${LISTEN_PORT} <= 65535 )); then
            LISTEN_PORT="$(( 10#${LISTEN_PORT} ))"
            if is_port_in_use "${LISTEN_PORT}"; then
                warn "端口 ${LISTEN_PORT} 当前已被占用 (若为旧版 kiro-rs 占用，可先执行 systemctl stop kiro-rs 或换一个端口)。"
                local force_port=""
                prompt_read "是否仍强制使用端口 ${LISTEN_PORT} ? [y/N]" "N" force_port
                if [[ "${force_port}" =~ ^[Yy]$ ]]; then
                    break
                fi
                random_port="$(pick_random_port)"
            else
                break
            fi
        else
            warn "请输入 1-65535 之间的有效端口号。"
        fi
    done

    # 随机生成 API Key 与 Admin API Key
    local default_api_key default_admin_key
    default_api_key="$(generate_secret "sk-kiro")"
    default_admin_key="$(generate_secret "sk-admin")"

    echo ""
    info "以下密钥已自动随机生成，直接回车即可采用，也可手动输入自定义密钥。"
    prompt_read "客户端访问密钥 (apiKey)" "${default_api_key}" API_KEY
    prompt_read "管理后台密钥 (adminApiKey，输入 none 则关闭 /admin 后台)" "${default_admin_key}" ADMIN_API_KEY
    if [[ "${ADMIN_API_KEY}" == "none" || "${ADMIN_API_KEY}" == "NONE" ]]; then
        ADMIN_API_KEY=""
    fi

    # 区域与调度策略
    echo ""
    prompt_read "默认 AWS / Kiro 区域 (region)" "us-east-1" KIRO_REGION
    KIRO_REGION="$(trim_ws "${KIRO_REGION}")"

    echo -e "${BOLD}多账号调度模式 (loadBalancingMode):${NC}"
    echo "  [1] priority (默认，按优先级依次使用，限流/失败自动切换下一个)"
    echo "  [2] balanced (多账号之间均衡分配请求)"
    local lb_choice=""
    prompt_read "请选择调度模式 [1-2]" "1" lb_choice
    case "${lb_choice}" in
        2|balanced) LB_MODE="balanced" ;;
        *) LB_MODE="priority" ;;
    esac

    prompt_read "默认上游端点 (defaultEndpoint: ide / cli)" "ide" DEFAULT_ENDPOINT
    DEFAULT_ENDPOINT="$(trim_ws "${DEFAULT_ENDPOINT}")"

    local thinking_choice=""
    prompt_read "是否开启非流式 <thinking> 标签解析 (extractThinking) [Y/n]" "Y" thinking_choice
    if [[ "${thinking_choice}" =~ ^[Nn]$ ]]; then
        EXTRACT_THINKING="false"
    else
        EXTRACT_THINKING="true"
    fi

    # ------------------- 重点：SOCKS5 / 代理与特定出口 IP 配置 -----------------
    section "重点配置: SOCKS5 / 代理与特定出口 IP"
    echo -e "${CYAN}说明:${NC}"
    echo "  • 全局代理: 设置后，所有未单独指定代理的账号都会通过该代理的出口 IP 访问上游。"
    echo "  • 支持 socks5h:// (推荐，远程解析 DNS 防泄漏)、socks5://、http://、https://。"
    echo "  • 多代理池: 支持用英文逗号分隔多个代理地址，实现自动故障转移。"
    echo "  • 单账号独立 IP: 启动后可在 /admin 网页后台为每个账号单独绑定不同 SOCKS5 代理；"
    echo "    若某账号填 \"direct\"，则强制跳过全局代理走本机直连。"
    echo ""

    PROXY_URL=""
    PROXY_USER=""
    PROXY_PASS=""
    PROXY_VERIFIED_IP=""
    DOWNLOAD_PROXY=""
    DOWNLOAD_PROXY_USER=""
    DOWNLOAD_PROXY_PASS=""

    local enable_proxy=""
    prompt_read "是否配置全局 SOCKS5 / HTTP 出站代理? [Y/n]" "Y" enable_proxy

    if [[ ! "${enable_proxy}" =~ ^[Nn]$ ]]; then
        while true; do
            echo ""
            echo -e "${BOLD}选择代理填写方式:${NC}"
            echo "  [1] 引导填写单个代理 (按提示输入协议、IP/域名、端口、账密)"
            echo "  [2] 直接输入完整 proxyUrl (支持逗号分隔多个代理地址，如代理池)"
            local p_mode=""
            prompt_read "请选择 [1-2]" "1" p_mode

            PROXY_URL=""
            PROXY_USER=""
            PROXY_PASS=""

            if [[ "${p_mode}" == "2" ]]; then
                echo -e "  示例 (单个): ${CYAN}socks5h://1.2.3.4:1080${NC}"
                echo -e "  示例 (带账密): ${CYAN}socks5h://user:pass@1.2.3.4:1080${NC}"
                echo -e "  示例 (多代理池): ${CYAN}socks5h://1.2.3.4:1080,socks5h://5.6.7.8:1080${NC}"
                prompt_read "请输入完整 proxyUrl" "" PROXY_URL
                PROXY_URL="$(trim_ws "${PROXY_URL}")"
                if [[ -z "${PROXY_URL}" ]]; then
                    warn "proxyUrl 不能为空，请重新输入。"
                    continue
                fi
                # 若未内嵌 @ 账密，可补充统一账密
                if [[ "${PROXY_URL}" != *"@"* ]]; then
                    prompt_read "代理用户名 (无认证请直接回车)" "" PROXY_USER
                    if [[ -n "${PROXY_USER}" ]]; then
                        prompt_secret "代理密码" PROXY_PASS
                    fi
                fi
            else
                echo -e "${BOLD}选择代理协议:${NC}"
                echo "  [1] socks5h:// (强烈推荐: SOCKS5 + 远程解析 DNS，彻底走代理出口)"
                echo "  [2] socks5://  (SOCKS5 + 本地解析 DNS)"
                echo "  [3] http://    (HTTP 代理)"
                echo "  [4] https://   (HTTPS 代理)"
                local proto_choice="" proto="socks5h"
                prompt_read "请选择协议 [1-4]" "1" proto_choice
                case "${proto_choice}" in
                    2) proto="socks5" ;;
                    3) proto="http" ;;
                    4) proto="https" ;;
                    *) proto="socks5h" ;;
                esac

                local p_host="" p_port=""
                while [[ -z "${p_host}" ]]; do
                    prompt_read "代理服务器 IP 或域名 (例如 127.0.0.1 或 1.2.3.4)" "" p_host
                    p_host="$(trim_ws "${p_host}")"
                done
                while true; do
                    prompt_read "代理端口" "1080" p_port
                    p_port="$(trim_ws "${p_port}")"
                    if [[ "${p_port}" =~ ^[0-9]+$ ]] && (( 10#${p_port} >= 1 && 10#${p_port} <= 65535 )); then
                        p_port="$(( 10#${p_port} ))"
                        break
                    fi
                    warn "请输入有效的代理端口 (1-65535)。"
                done

                prompt_read "代理用户名 (无认证请直接回车)" "" PROXY_USER
                if [[ -n "${PROXY_USER}" ]]; then
                    prompt_secret "代理密码" PROXY_PASS
                fi

                # 处理 IPv6 地址自动加中括号
                if [[ "${p_host}" == *:* && "${p_host}" != \[*\] ]]; then
                    p_host="[${p_host}]"
                fi
                PROXY_URL="${proto}://${p_host}:${p_port}"
            fi

            local do_test=""
            prompt_read "是否立即测试该代理的连通性并查看实际出口 IP? [Y/n]" "Y" do_test
            if [[ ! "${do_test}" =~ ^[Nn]$ ]]; then
                if test_proxy_egress "${PROXY_URL}" "${PROXY_USER}" "${PROXY_PASS}"; then
                    local use_for_dl=""
                    prompt_read "安装时拉取 GitHub / GHCR 二进制是否也走此代理? [y/N]" "N" use_for_dl
                    if [[ "${use_for_dl}" =~ ^[Yy]$ ]]; then
                        DOWNLOAD_PROXY="$(trim_ws "${PROXY_URL%%,*}")"
                        if [[ -n "${PROXY_USER}" && "${DOWNLOAD_PROXY}" != *"@"* ]]; then
                            DOWNLOAD_PROXY_USER="${PROXY_USER}"
                            DOWNLOAD_PROXY_PASS="${PROXY_PASS}"
                        fi
                    fi
                    break
                else
                    local retry_proxy=""
                    prompt_read "代理测试未通过，是否重新填写代理配置? [Y/n]" "Y" retry_proxy
                    if [[ "${retry_proxy}" =~ ^[Nn]$ ]]; then
                        warn "已保留当前代理配置并继续安装。"
                        break
                    fi
                fi
            else
                break
            fi
        done
    fi

    # TLS 后端配置
    echo ""
    echo -e "${BOLD}选择 TLS 后端 (tlsBackend):${NC}"
    echo "  [1] rustls     (默认，纯 Rust 实现，兼容所有预编译包与官方镜像)"
    echo "  [2] native-tls (仅适用于包含 native-tls 特性的构建；若拉取自 GHCR 官方镜像将自动回退为 rustls)"
    local tls_choice=""
    prompt_read "请选择 TLS 后端 [1-2]" "1" tls_choice
    case "${tls_choice}" in
        2|native-tls) TLS_BACKEND="native-tls" ;;
        *) TLS_BACKEND="rustls" ;;
    esac

    # ------------------- 日志轮换与大小限制配置 ---------------------------------
    section "日志轮换与容量限制配置"
    info "日志将写入 ${INSTALL_DIR}/logs/kiro-rs.log，并通过独立 systemd timer 每 5 分钟自动巡检:"
    info "  • 自动按小时切分并覆盖/清理超过保留时长的历史日志 (默认 12 小时)"
    info "  • 严格限制总日志体积，超出上限时自动覆盖/清理最旧日志，永不撑爆磁盘"

    while true; do
        prompt_read "日志最大保留时长 (小时)" "12" LOG_MAX_AGE_HOURS
        LOG_MAX_AGE_HOURS="$(trim_ws "${LOG_MAX_AGE_HOURS}")"
        if [[ "${LOG_MAX_AGE_HOURS}" =~ ^[0-9]+$ ]] && (( 10#${LOG_MAX_AGE_HOURS} >= 1 )); then
            LOG_MAX_AGE_HOURS="$(( 10#${LOG_MAX_AGE_HOURS} ))"
            break
        fi
        warn "请输入大于等于 1 的正整数。"
    done

    while true; do
        prompt_read "日志目录总大小上限 (MB，超过自动覆盖最旧日志)" "50" LOG_MAX_TOTAL_MB
        LOG_MAX_TOTAL_MB="$(trim_ws "${LOG_MAX_TOTAL_MB}")"
        if [[ "${LOG_MAX_TOTAL_MB}" =~ ^[0-9]+$ ]] && (( 10#${LOG_MAX_TOTAL_MB} >= 2 )); then
            LOG_MAX_TOTAL_MB="$(( 10#${LOG_MAX_TOTAL_MB} ))"
            break
        fi
        warn "请输入大于等于 2 的整数 (MB)。"
    done
}

# ----------------------------- 5. 生成配置文件 --------------------------------
write_config_files() {
    section "4. 生成配置文件"

    mkdir -p "${INSTALL_DIR}" "${INSTALL_DIR}/logs" "${INSTALL_DIR}/scripts"

    local cfg_file="${INSTALL_DIR}/config.json"
    local cred_file="${INSTALL_DIR}/credentials.json"

    if [[ -f "${cfg_file}" ]]; then
        local bak="${cfg_file}.bak.$(date +%Y%m%d-%H%M%S)"
        cp -f "${cfg_file}" "${bak}"
        chmod 600 "${bak}"
        warn "检测到已有 config.json，已安全备份至: ${bak}"
    fi

    if command -v jq >/dev/null 2>&1; then
        jq -n \
            --arg host "${LISTEN_HOST}" \
            --argjson port "${LISTEN_PORT}" \
            --arg apiKey "${API_KEY}" \
            --arg region "${KIRO_REGION}" \
            --arg tlsBackend "${TLS_BACKEND}" \
            --arg lbMode "${LB_MODE}" \
            --arg endpoint "${DEFAULT_ENDPOINT}" \
            --arg proxyUrl "${PROXY_URL}" \
            --arg proxyUser "${PROXY_USER}" \
            --arg proxyPass "${PROXY_PASS}" \
            --arg adminKey "${ADMIN_API_KEY}" \
            --argjson extractThinking "${EXTRACT_THINKING}" \
            '{
                host: $host,
                port: $port,
                apiKey: $apiKey,
                region: $region,
                tlsBackend: $tlsBackend,
                loadBalancingMode: $lbMode,
                defaultEndpoint: $endpoint
            }
            + (if $proxyUrl != "" then {proxyUrl: $proxyUrl} else {} end)
            + (if ($proxyUrl != "" and $proxyUser != "") then {proxyUsername: $proxyUser, proxyPassword: $proxyPass} else {} end)
            + (if $adminKey != "" then {adminApiKey: $adminKey} else {} end)
            + {extractThinking: $extractThinking}' > "${cfg_file}"
    else
        {
            echo "{"
            printf '  "host": "%s",\n' "$(json_escape "${LISTEN_HOST}")"
            printf '  "port": %s,\n' "${LISTEN_PORT}"
            printf '  "apiKey": "%s",\n' "$(json_escape "${API_KEY}")"
            printf '  "region": "%s",\n' "$(json_escape "${KIRO_REGION}")"
            printf '  "tlsBackend": "%s",\n' "$(json_escape "${TLS_BACKEND}")"
            printf '  "loadBalancingMode": "%s",\n' "$(json_escape "${LB_MODE}")"
            printf '  "defaultEndpoint": "%s",\n' "$(json_escape "${DEFAULT_ENDPOINT}")"
            if [[ -n "${PROXY_URL}" ]]; then
                printf '  "proxyUrl": "%s",\n' "$(json_escape "${PROXY_URL}")"
                if [[ -n "${PROXY_USER}" ]]; then
                    printf '  "proxyUsername": "%s",\n' "$(json_escape "${PROXY_USER}")"
                    printf '  "proxyPassword": "%s",\n' "$(json_escape "${PROXY_PASS}")"
                fi
            fi
            if [[ -n "${ADMIN_API_KEY}" ]]; then
                printf '  "adminApiKey": "%s",\n' "$(json_escape "${ADMIN_API_KEY}")"
            fi
            printf '  "extractThinking": %s\n' "${EXTRACT_THINKING}"
            echo "}"
        } > "${cfg_file}"
    fi

    # 二次校验 JSON 语法
    if command -v jq >/dev/null 2>&1; then
        jq empty "${cfg_file}"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -m json.tool "${cfg_file}" >/dev/null
    fi
    ok "已生成配置文件: ${cfg_file}"

    if [[ ! -f "${cred_file}" ]]; then
        echo "[]" > "${cred_file}"
        ok "已初始化空凭据文件: ${cred_file} (启动后可直接在 /admin 网页后台添加账号和单账号独立 SOCKS5 代理)"
    else
        info "保留已有凭据文件: ${cred_file}"
    fi
}

# ----------------------------- 6. 配置日志轮换脚本与定时器 ---------------------
setup_log_rotation() {
    section "5. 配置日志 12 小时轮换与大小覆盖策略"

    local rotate_script="${INSTALL_DIR}/scripts/rotate-logs.sh"
    cat > "${rotate_script}" <<EOF
#!/usr/bin/env bash
# kiro-rs 零依赖日志轮换脚本:
#   1. 每小时按 copytruncate 方式切分活动日志 (配合 systemd O_APPEND 无空洞、不重启服务)
#   2. 自动清理超过 ${LOG_MAX_AGE_HOURS} 小时的历史日志分片
#   3. 严格限制日志目录总大小不超过 ${LOG_MAX_TOTAL_MB}MB，超限时从最旧分片开始直接覆盖删除

set -euo pipefail

LOG_DIR="${INSTALL_DIR}/logs"
ACTIVE_LOG="\${LOG_DIR}/kiro-rs.log"
STAMP_FILE="\${LOG_DIR}/.last_rotate"
LOCK_FILE="\${LOG_DIR}/.rotate.lock"

MAX_AGE_HOURS=${LOG_MAX_AGE_HOURS}
MAX_AGE_MINS=\$(( MAX_AGE_HOURS * 60 ))
MAX_TOTAL_BYTES=\$(( ${LOG_MAX_TOTAL_MB} * 1024 * 1024 ))
# 单个分片触发提前轮换的阈值 (默认总上限的 1/6，最小 1MB)
SLICE_MAX_BYTES=\$(( MAX_TOTAL_BYTES / 6 ))
if (( SLICE_MAX_BYTES < 1048576 )); then
    SLICE_MAX_BYTES=1048576
fi

mkdir -p "\${LOG_DIR}"

# 并发锁防止重叠执行
if command -v flock >/dev/null 2>&1; then
    exec 9>"\${LOCK_FILE}"
    flock -n 9 || exit 0
fi

get_size() {
    local f="\$1"
    if [[ -f "\$f" ]]; then
        stat -c '%s' "\$f" 2>/dev/null || wc -c < "\$f"
    else
        echo 0
    fi
}

get_total_bytes() {
    local sum=0 f sz
    shopt -s nullglob
    for f in "\${LOG_DIR}"/kiro-rs.log "\${LOG_DIR}"/kiro-rs.log.*; do
        sz="\$(get_size "\$f")"
        sum=\$(( sum + sz ))
    done
    shopt -u nullglob
    echo "\${sum}"
}

now_ts="\$(date +%s)"
last_ts="\${now_ts}"
if [[ -f "\${STAMP_FILE}" ]]; then
    last_ts="\$(cat "\${STAMP_FILE}" 2>/dev/null || echo "\${now_ts}")"
    [[ "\${last_ts}" =~ ^[0-9]+$ ]] || last_ts="\${now_ts}"
else
    echo "\${now_ts}" > "\${STAMP_FILE}"
fi

active_size="\$(get_size "\${ACTIVE_LOG}")"

# 步骤 1: 活动日志单文件暴增超过总上限 -> 仅保留尾部最新内容并覆盖截断
if (( active_size > MAX_TOTAL_BYTES )); then
    keep_bytes=\$(( MAX_TOTAL_BYTES / 2 ))
    ts_tag="\$(date +%Y%m%d-%H%M%S)"
    rm -f "\${LOG_DIR}"/kiro-rs.log.* 2>/dev/null || true
    tail -c "\${keep_bytes}" "\${ACTIVE_LOG}" > "\${LOG_DIR}/kiro-rs.log.\${ts_tag}" 2>/dev/null || true
    : > "\${ACTIVE_LOG}"
    echo "\${now_ts}" > "\${STAMP_FILE}"
elif (( active_size > 0 )) && ( (( now_ts - last_ts >= 3600 )) || (( active_size >= SLICE_MAX_BYTES )) ); then
    # 步骤 2: 满 1 小时或单分片超阈值 -> copytruncate 切分
    ts_tag="\$(date +%Y%m%d-%H%M%S)"
    cp -f "\${ACTIVE_LOG}" "\${LOG_DIR}/kiro-rs.log.\${ts_tag}"
    : > "\${ACTIVE_LOG}"
    echo "\${now_ts}" > "\${STAMP_FILE}"
fi

# 步骤 3: 自动覆盖/清理超过保留时长 (默认 12 小时) 的历史分片
find "\${LOG_DIR}" -maxdepth 1 -type f -name 'kiro-rs.log.*' -mmin "+\${MAX_AGE_MINS}" -delete 2>/dev/null || true

# 步骤 4: 检查日志总大小，超过上限则按时间从最旧到最新逐个覆盖删除
total_bytes="\$(get_total_bytes)"
if (( total_bytes > MAX_TOTAL_BYTES )); then
    while IFS= read -r old_file; do
        [[ -n "\${old_file}" && -f "\${old_file}" ]] || continue
        rm -f "\${old_file}"
        total_bytes="\$(get_total_bytes)"
        if (( total_bytes <= MAX_TOTAL_BYTES )); then
            break
        fi
    done < <(find "\${LOG_DIR}" -maxdepth 1 -type f -name 'kiro-rs.log.*' -printf '%T@ %p\n' 2>/dev/null | sort -n | cut -d' ' -f2-)
fi
EOF
    chmod 755 "${rotate_script}"

    # 初始化上次轮换时间戳，避免刚安装后首次定时器触发就立刻切走启动日志
    if [[ ! -f "${INSTALL_DIR}/logs/.last_rotate" ]]; then
        date +%s > "${INSTALL_DIR}/logs/.last_rotate"
    fi

    # 创建轮换 systemd service & timer
    cat > "/etc/systemd/system/${SERVICE_NAME}-logrotate.service" <<EOF
[Unit]
Description=Log rotation and size cap for ${SERVICE_NAME}

[Service]
Type=oneshot
User=${SERVICE_USER}
Group=${SERVICE_USER}
ExecStart=${rotate_script}
EOF

    cat > "/etc/systemd/system/${SERVICE_NAME}-logrotate.timer" <<EOF
[Unit]
Description=Run ${SERVICE_NAME} log rotation every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=30s
Persistent=true

[Install]
WantedBy=timers.target
EOF

    ok "日志轮换配置完成: 保留最近 ${LOG_MAX_AGE_HOURS} 小时 / 总大小上限 ${LOG_MAX_TOTAL_MB} MB (每 5 分钟巡检覆盖)"
}

# ----------------------------- 7. 创建 systemd 服务与运维工具 -----------------
write_systemd_unit() {
    local enable_mount_sandbox="$1"
    local systemd_ver="$2"
    local service_file="/etc/systemd/system/${SERVICE_NAME}.service"

    local sandbox_lines="NoNewPrivileges=true"
    if (( enable_mount_sandbox == 1 )); then
        local real_install_dir="${INSTALL_DIR}"
        if command -v readlink >/dev/null 2>&1; then
            real_install_dir="$(readlink -f "${INSTALL_DIR}" 2>/dev/null || printf '%s' "${INSTALL_DIR}")"
        fi
        local rw_paths="${INSTALL_DIR}"
        if [[ "${real_install_dir}" != "${INSTALL_DIR}" ]]; then
            rw_paths="${rw_paths} ${real_install_dir}"
        fi
        sandbox_lines="NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=${rw_paths}"
        if [[ "${INSTALL_DIR}" != /home && "${INSTALL_DIR}" != /home/* && "${INSTALL_DIR}" != /root && "${INSTALL_DIR}" != /root/* && \
              "${real_install_dir}" != /home && "${real_install_dir}" != /home/* && "${real_install_dir}" != /root && "${real_install_dir}" != /root/* ]]; then
            sandbox_lines="${sandbox_lines}
ProtectHome=true"
        fi
    fi

    if (( systemd_ver >= 240 )); then
        cat > "${service_file}" <<EOF
[Unit]
Description=Kiro.rs Anthropic-to-Kiro API Proxy Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${INSTALL_DIR}
ExecStart=${INSTALL_DIR}/kiro-rs -c ${INSTALL_DIR}/config.json --credentials ${INSTALL_DIR}/credentials.json
Restart=always
RestartSec=5
LimitNOFILE=65535
${sandbox_lines}
StandardOutput=append:${INSTALL_DIR}/logs/kiro-rs.log
StandardError=append:${INSTALL_DIR}/logs/kiro-rs.log

[Install]
WantedBy=multi-user.target
EOF
    else
        cat > "${service_file}" <<EOF
[Unit]
Description=Kiro.rs Anthropic-to-Kiro API Proxy Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${INSTALL_DIR}
ExecStart=/bin/sh -c 'exec "${INSTALL_DIR}/kiro-rs" -c "${INSTALL_DIR}/config.json" --credentials "${INSTALL_DIR}/credentials.json" >> "${INSTALL_DIR}/logs/kiro-rs.log" 2>&1'
Restart=always
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    fi
}

setup_systemd_service() {
    section "6. 创建并启动 systemd 守护服务"

    # 创建专用低权限系统用户与用户组 (兼容 Debian 精简镜像不自动建同名组的情况)
    if ! getent group "${SERVICE_USER}" >/dev/null 2>&1; then
        groupadd --system "${SERVICE_USER}"
    fi
    if ! id -u "${SERVICE_USER}" >/dev/null 2>&1; then
        local nologin_shell="/usr/sbin/nologin"
        [[ -x "${nologin_shell}" ]] || nologin_shell="/sbin/nologin"
        [[ -x "${nologin_shell}" ]] || nologin_shell="/bin/false"
        useradd --system --gid "${SERVICE_USER}" --no-create-home --shell "${nologin_shell}" "${SERVICE_USER}"
        ok "已创建专用运行用户: ${SERVICE_USER}"
    fi

    # 预先创建日志文件并规范权限
    touch "${INSTALL_DIR}/logs/kiro-rs.log"
    chown -R "${SERVICE_USER}:${SERVICE_USER}" "${INSTALL_DIR}"
    chmod 750 "${INSTALL_DIR}"
    chmod 755 "${INSTALL_DIR}/kiro-rs"
    chmod 600 "${INSTALL_DIR}/config.json" "${INSTALL_DIR}/credentials.json"

    # 检查 systemd 版本与容器虚拟化环境 (LXC/OpenVZ 等无特权容器不支持挂载命名空间隔离)
    local systemd_ver
    systemd_ver="$(systemctl --version 2>/dev/null | awk 'NR==1{print $2}' | grep -oE '^[0-9]+' || echo 0)"
    [[ "${systemd_ver}" =~ ^[0-9]+$ ]] || systemd_ver=0

    local use_mount_sandbox=1
    if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container >/dev/null 2>&1; then
        use_mount_sandbox=0
        info "检测到容器虚拟化环境 ($(systemd-detect-virt --container 2>/dev/null || echo container))，已自动跳过挂载命名空间限制以防 226/NAMESPACE 错误。"
    fi

    write_systemd_unit "${use_mount_sandbox}" "${systemd_ver}"

    # 生成全局便捷运维命令 /usr/local/bin/kiro-ctl
    cat > "/usr/local/bin/kiro-ctl" <<EOF
#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR}"
SERVICE_NAME="${SERVICE_NAME}"
SERVICE_USER="${SERVICE_USER}"
CFG_FILE="\${INSTALL_DIR}/config.json"
LOG_FILE="\${INSTALL_DIR}/logs/kiro-rs.log"

trim_ws() {
    local s="\${1:-}"
    s="\${s#"\${s%%[![:space:]]*}"}"
    s="\${s%"\${s##*[![:space:]]}"}"
    printf '%s' "\${s}"
}

cmd="\${1:-help}"
case "\${cmd}" in
    help|-h|--help)
        ;;
    *)
        if [[ "\${EUID}" -ne 0 ]]; then
            if command -v sudo >/dev/null 2>&1; then
                exec sudo "\$0" "\$@"
            else
                echo "请使用 root 权限运行: kiro-ctl \${cmd}" >&2
                exit 1
            fi
        fi
        ;;
esac

case "\${cmd}" in
    status)
        systemctl status "\${SERVICE_NAME}.service" --no-pager || true
        echo ""
        echo "=== 日志目录占用 ==="
        du -sh "\${INSTALL_DIR}/logs" 2>/dev/null || true
        ls -lh "\${INSTALL_DIR}/logs"/kiro-rs.log* 2>/dev/null || true
        echo ""
        echo "=== 日志轮换定时器 ==="
        systemctl list-timers "\${SERVICE_NAME}-logrotate.timer" --no-pager || true
        ;;
    stop)
        systemctl stop "\${SERVICE_NAME}.service"
        if ! systemctl is-active --quiet "\${SERVICE_NAME}.service"; then
            echo "[OK] \${SERVICE_NAME} 已停止"
        else
            echo "[WARN] \${SERVICE_NAME} 仍处于运行状态" >&2
            exit 1
        fi
        ;;
    start|restart)
        systemctl "\${cmd}" "\${SERVICE_NAME}.service"
        sleep 1
        if systemctl is-active --quiet "\${SERVICE_NAME}.service"; then
            echo "[OK] \${SERVICE_NAME} -> \${cmd} 完成"
        else
            echo "[FAIL] \${SERVICE_NAME} 未能正常启动，请执行 kiro-ctl logs 查看原因" >&2
            exit 1
        fi
        ;;
    logs)
        tail -n 100 -f "\${LOG_FILE}"
        ;;
    rotate)
        su -s /bin/bash "\${SERVICE_USER}" -c "\"\${INSTALL_DIR}/scripts/rotate-logs.sh\""
        echo "[OK] 已手动执行日志轮换，当前日志目录:"
        ls -lh "\${INSTALL_DIR}/logs"/kiro-rs.log* 2>/dev/null || true
        ;;
    proxy-test)
        p_url=""
        p_user=""
        p_pass=""
        if command -v jq >/dev/null 2>&1; then
            p_url="\$(jq -r '.proxyUrl // empty' "\${CFG_FILE}" 2>/dev/null || true)"
            p_user="\$(jq -r '.proxyUsername // empty' "\${CFG_FILE}" 2>/dev/null || true)"
            p_pass="\$(jq -r '.proxyPassword // empty' "\${CFG_FILE}" 2>/dev/null || true)"
        elif command -v python3 >/dev/null 2>&1; then
            eval "\$(python3 -c '
import json, shlex, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)
print("p_url=" + shlex.quote(str(d.get("proxyUrl") or "")))
print("p_user=" + shlex.quote(str(d.get("proxyUsername") or "")))
print("p_pass=" + shlex.quote(str(d.get("proxyPassword") or "")))
' "\${CFG_FILE}" 2>/dev/null || true)"
        else
            p_url="\$(grep -oE '"proxyUrl"[[:space:]]*:[[:space:]]*"[^"]+"' "\${CFG_FILE}" 2>/dev/null | sed -E 's/.*"([^"]+)"/\1/' || true)"
            p_user="\$(grep -oE '"proxyUsername"[[:space:]]*:[[:space:]]*"[^"]+"' "\${CFG_FILE}" 2>/dev/null | sed -E 's/.*"([^"]+)"/\1/' || true)"
            p_pass="\$(grep -oE '"proxyPassword"[[:space:]]*:[[:space:]]*"[^"]+"' "\${CFG_FILE}" 2>/dev/null | sed -E 's/.*"([^"]+)"/\1/' || true)"
        fi
        p_url="\$(trim_ws "\${p_url%%,*}")"
        if [[ -z "\${p_url}" ]]; then
            echo "当前 config.json 未配置全局 proxyUrl (本机直连)。"
            exit 0
        fi
        c_args=(--silent --show-error --connect-timeout 8 --max-time 12 -x "\${p_url}")
        [[ -n "\${p_user}" ]] && c_args+=(--proxy-user "\${p_user}:\${p_pass}")
        echo "测试全局代理: \${p_url}"
        ip="\$(curl "\${c_args[@]}" https://api.ipify.org 2>/dev/null || curl "\${c_args[@]}" https://ifconfig.me/ip 2>/dev/null || true)"
        ip="\$(trim_ws "\${ip}")"
        if [[ -n "\${ip}" ]]; then
            echo "[OK] 代理正常，当前出口 IP: \${ip}"
        else
            echo "[FAIL] 代理无法连通，请检查配置。"
            exit 1
        fi
        ;;
    config)
        editor="\${EDITOR:-nano}"
        command -v "\${editor}" >/dev/null 2>&1 || editor="vi"
        "\${editor}" "\${CFG_FILE}"
        chown "\${SERVICE_USER}:\${SERVICE_USER}" "\${CFG_FILE}"
        chmod 600 "\${CFG_FILE}"
        if command -v jq >/dev/null 2>&1; then
            jq empty "\${CFG_FILE}" && echo "[OK] JSON 语法校验通过，请执行 kiro-ctl restart 使修改生效。"
        elif command -v python3 >/dev/null 2>&1; then
            python3 -m json.tool "\${CFG_FILE}" >/dev/null && echo "[OK] JSON 语法校验通过，请执行 kiro-ctl restart 使修改生效。"
        fi
        ;;
    uninstall)
        bash "\${INSTALL_DIR}/uninstall.sh"
        ;;
    *)
        echo "kiro-rs 快捷管理命令 (安装目录: \${INSTALL_DIR})"
        echo "用法: kiro-ctl <命令>"
        echo "  status      查看服务状态、日志占用与轮换定时器"
        echo "  start       启动服务"
        echo "  stop        停止服务"
        echo "  restart     重启服务"
        echo "  logs        实时查看日志 (tail -f)"
        echo "  proxy-test  实测当前 config.json 中 SOCKS5/HTTP 代理出口 IP"
        echo "  rotate      立即手动触发一次日志轮换"
        echo "  config      编辑 config.json 并校验 JSON 语法"
        echo "  uninstall   卸载 systemd 服务与快捷命令"
        ;;
esac
EOF
    chmod 755 "/usr/local/bin/kiro-ctl"

    # 生成便捷卸载脚本
    cat > "${INSTALL_DIR}/uninstall.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
[[ "\${EUID}" -eq 0 ]] || { echo "请使用 sudo 运行卸载脚本"; exit 1; }
systemctl disable --now ${SERVICE_NAME}.service ${SERVICE_NAME}-logrotate.timer 2>/dev/null || true
rm -f /etc/systemd/system/${SERVICE_NAME}.service \
      /etc/systemd/system/${SERVICE_NAME}-logrotate.service \
      /etc/systemd/system/${SERVICE_NAME}-logrotate.timer \
      /usr/local/bin/kiro-ctl
systemctl daemon-reload
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    echo "提示: 如之前使用 UFW 放行过端口，可执行: sudo ufw delete allow ${LISTEN_PORT}/tcp"
fi
echo "systemd 服务与 kiro-ctl 已移除。如需彻底删除程序与配置，请手动执行: sudo rm -rf \"${INSTALL_DIR}\""
EOF
    chmod 755 "${INSTALL_DIR}/uninstall.sh"

    # Debian / Ubuntu UFW 防火墙自动放行 (仅当监听非本机且 UFW 已启用时询问)
    UFW_OPENED=0
    if [[ "${LISTEN_HOST}" != "127.0.0.1" && "${LISTEN_HOST}" != "::1" && "${LISTEN_HOST}" != "localhost" ]]; then
        if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
            echo ""
            info "检测到系统已启用 UFW 防火墙。"
            local open_ufw=""
            prompt_read "是否自动使用 UFW 放行随机端口 ${LISTEN_PORT}/tcp ? [Y/n]" "Y" open_ufw
            if [[ ! "${open_ufw}" =~ ^[Nn]$ ]]; then
                ufw allow "${LISTEN_PORT}/tcp" comment "kiro-rs" >/dev/null
                UFW_OPENED=1
                ok "已通过 UFW 放行端口 ${LISTEN_PORT}/tcp"
            fi
        fi
    fi

    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}-logrotate.timer" "${SERVICE_NAME}.service"
    systemctl restart "${SERVICE_NAME}-logrotate.timer" "${SERVICE_NAME}.service" || true

    sleep 2
    # 若因未识别出的受限虚拟化环境导致 226/NAMESPACE 失败，自动回退去除挂载命名空间限制并重启
    if ! systemctl is-active --quiet "${SERVICE_NAME}.service" && (( use_mount_sandbox == 1 )); then
        if journalctl -u "${SERVICE_NAME}.service" -n 15 --no-pager 2>/dev/null | grep -qiE 'NAMESPACE|226'; then
            warn "检测到当前内核限制 systemd 挂载命名空间 (226/NAMESPACE)，正在自动切换兼容模式重启..."
            write_systemd_unit 0 "${systemd_ver}"
            systemctl daemon-reload
            systemctl restart "${SERVICE_NAME}.service" || true
            sleep 2
        fi
    fi

    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        ok "服务 ${SERVICE_NAME} 已启动并正常运行！"
    else
        err "服务 ${SERVICE_NAME} 启动失败，最近日志如下:"
        tail -n 30 "${INSTALL_DIR}/logs/kiro-rs.log" 2>/dev/null || true
        journalctl -u "${SERVICE_NAME}.service" -n 20 --no-pager 2>/dev/null || true
        exit 1
    fi
}

# ----------------------------- 8. 打印安装摘要 --------------------------------
print_summary() {
    section "安装完成！关键信息摘要"

    local display_host="${LISTEN_HOST}"
    if [[ "${display_host}" == "0.0.0.0" ]]; then
        display_host="<你的服务器IP>"
    fi

    echo -e "${BOLD}服务访问信息:${NC}"
    echo -e "  安装目录       : ${CYAN}${INSTALL_DIR}${NC}"
    echo -e "  配置文件       : ${CYAN}${INSTALL_DIR}/config.json${NC}"
    echo -e "  凭据文件       : ${CYAN}${INSTALL_DIR}/credentials.json${NC}"
    echo -e "  监听地址       : ${GREEN}${LISTEN_HOST}:${LISTEN_PORT}${NC}"
    echo -e "  API Base URL   : ${GREEN}http://${display_host}:${LISTEN_PORT}${NC}"
    echo -e "  客户端 apiKey  : ${YELLOW}${API_KEY}${NC}"
    if [[ -n "${ADMIN_API_KEY}" ]]; then
        echo -e "  管理后台 URL   : ${GREEN}http://${display_host}:${LISTEN_PORT}/admin${NC}"
        echo -e "  adminApiKey    : ${YELLOW}${ADMIN_API_KEY}${NC}"
    else
        echo -e "  管理后台       : 已禁用"
    fi

    echo ""
    echo -e "${BOLD}网络与代理配置:${NC}"
    if [[ -n "${PROXY_URL}" ]]; then
        echo -e "  全局出站代理   : ${CYAN}${PROXY_URL}${NC}"
        if [[ -n "${PROXY_VERIFIED_IP}" ]]; then
            echo -e "  实测出口 IP    : ${GREEN}${PROXY_VERIFIED_IP}${NC}"
        fi
    else
        echo -e "  全局出站代理   : 未启用 (本机直连)"
    fi
    echo -e "  TLS 后端       : ${CYAN}${TLS_BACKEND}${NC}"
    echo -e "  调度模式/区域  : ${CYAN}${LB_MODE} / ${KIRO_REGION}${NC}"

    echo ""
    echo -e "${BOLD}日志轮换策略:${NC}"
    echo -e "  活动日志文件   : ${CYAN}${INSTALL_DIR}/logs/kiro-rs.log${NC}"
    echo -e "  轮换与上限     : 保留最近 ${GREEN}${LOG_MAX_AGE_HOURS} 小时${NC}，总上限 ${GREEN}${LOG_MAX_TOTAL_MB} MB${NC} (超出自动覆盖最旧日志)"
    echo -e "  巡检定时器     : ${SERVICE_NAME}-logrotate.timer (每 5 分钟运行一次)"

    if [[ "${LISTEN_HOST}" == "0.0.0.0" ]]; then
        echo ""
        if (( UFW_OPENED == 1 )); then
            echo -e "${GREEN}${BOLD}防火墙状态:${NC} 已自动通过 UFW 放行 TCP ${LISTEN_PORT}（如使用云服务器，请同时在云控制台安全组放行 TCP ${LISTEN_PORT}）"
        else
            echo -e "${YELLOW}${BOLD}防火墙放行提醒 (若外部无法访问，请放行随机高位端口 ${LISTEN_PORT}):${NC}"
            echo "  • UFW (Debian/Ubuntu) : sudo ufw allow ${LISTEN_PORT}/tcp"
            echo "  • 云服务器安全组       : 请在云控制台放行 TCP ${LISTEN_PORT}"
        fi
    fi

    echo ""
    echo -e "${BOLD}快捷运维命令 (已安装全局命令 kiro-ctl):${NC}"
    echo "  查看状态与日志占用 : kiro-ctl status"
    echo "  实时查看运行日志   : kiro-ctl logs"
    echo "  实测代理出口 IP    : kiro-ctl proxy-test"
    echo "  编辑配置并校验     : kiro-ctl config"
    echo "  重启 / 停止服务    : kiro-ctl restart | kiro-ctl stop"
    echo "  手动触发日志轮换   : kiro-ctl rotate"
    echo "  卸载服务与命令     : kiro-ctl uninstall"
    echo ""
    echo -e "${CYAN}提示: 如需为不同账号绑定各自独立的 SOCKS5 出口 IP，推荐直接在 /admin 网页后台添加/编辑账号时${NC}"
    echo -e "${CYAN}      单独填入该账号的代理地址 (例如 socks5h://user:pass@IP:端口，填 \"direct\" 则强制跳过全局代理直连)。${NC}"
}

# ----------------------------- 主流程 -----------------------------------------
main() {
    check_environment
    collect_configuration
    mkdir -p "${INSTALL_DIR}"
    download_kiro_binary "${INSTALL_DIR}/kiro-rs"
    write_config_files
    setup_log_rotation
    setup_systemd_service
    print_summary
}

main "$@"
