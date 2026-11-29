#!/usr/bin/env bash
# ==============================================================================
# grok2api Linux 交互式一键安装与日常运维脚本 (Bash + Docker Compose)
# 上游项目: https://github.com/chenyme/grok2api (Go + React 架构)
# 脚本仓库: https://github.com/aichenshidelibing/za/tree/main/grok2api-installer
#
# 核心功能:
#   1. 环境自检与补齐: 校验 root 权限与 amd64/arm64 架构，自动补装 curl/openssl/tar 与 Docker Compose v2
#   2. 国内外双模式: 支持海外直连与中国大陆镜像加速 (Docker 安装源 / GHCR 镜像加速 / GitHub Raw 加速)
#   3. 安全密钥幂等生成: 自动生成 jwtSecret 与 credentialEncryptionKey；重装/升级绝不覆盖已有密钥
#   4. 最小权限挂载: 适配官方容器非 root 用户 (UID/GID 10001)，config.yaml 设为 0:10001 (0640)
#   5. 数据库与反代引导: 默认单机 SQLite，可选外部 PostgreSQL (自动拦截旧版 +asyncpg 错误格式) 及 HTTPS Cookie 开关
#   6. 全局 grok2api 命令: 支持交互式运维菜单与 status/update/logs/restart/config/backup/uninstall 子命令
# ==============================================================================

set -Eeuo pipefail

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

# ----------------------------- 全局常量与清理钩子 -----------------------------
UPSTREAM_REPO="chenyme/grok2api"
DEFAULT_IMAGE="ghcr.io/chenyme/grok2api:latest"
SCRIPT_RAW_URL="https://raw.githubusercontent.com/aichenshidelibing/za/main/grok2api-installer/install.sh"
COMPOSE_RAW_URL="https://raw.githubusercontent.com/chenyme/grok2api/main/docker-compose.yml"
CONFIG_EXAMPLE_RAW_URL="https://raw.githubusercontent.com/chenyme/grok2api/main/config.example.yaml"

META_CONF="/etc/grok2api-installer.conf"
CLI_BIN="/usr/local/bin/grok2api"
CONTAINER_NAME="grok2api"
CONTAINER_UID="10001"
CONTAINER_GID="10001"

DEFAULT_INSTALL_DIR="/opt/grok2api"
INSTALL_DIR="${INSTALL_DIR:-}"
CN_MODE="0"
GH_PROXY_PREFIX=""
TMP_DIR=""

cleanup() {
    if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
        rm -rf "${TMP_DIR}"
    fi
}

on_err() {
    local exit_code=$?
    local line_no="${1:-unknown}"
    err "脚本在第 ${line_no} 行异常中止 (退出码: ${exit_code})。"
    exit "${exit_code}"
}

trap cleanup EXIT
trap 'on_err ${LINENO}' ERR

# ----------------------------- 终端与字符串工具 -------------------------------
trim_ws() {
    local s="${1:-}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "${s}"
}

has_tty() {
    ( : < /dev/tty ) 2>/dev/null
}

prompt_read() {
    local prompt_msg="$1"
    local default_val="${2:-}"
    local var_name="$3"
    local input=""

    if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
        printf -v "${var_name}" '%s' "${default_val}"
        return 0
    fi

    if has_tty; then
        if [[ -n "${default_val}" ]]; then
            printf "%b" "${BOLD}${prompt_msg}${NC} [默认: ${CYAN}${default_val}${NC}]: " > /dev/tty
        else
            printf "%b" "${BOLD}${prompt_msg}${NC}: " > /dev/tty
        fi
        IFS= read -r input < /dev/tty || true
    else
        input="${default_val}"
    fi

    input="$(trim_ws "${input}")"
    if [[ -z "${input}" ]]; then
        input="${default_val}"
    fi
    printf -v "${var_name}" '%s' "${input}"
}

prompt_yn() {
    local prompt_msg="$1"
    local default_yn="${2:-N}"
    local hint="y/N"
    local ans=""

    if [[ "${default_yn^^}" == "Y" ]]; then
        hint="Y/n"
    fi

    if [[ "${NON_INTERACTIVE:-0}" == "1" ]] || ! has_tty; then
        [[ "${default_yn^^}" == "Y" ]]
        return $?
    fi

    printf "%b" "${BOLD}${prompt_msg}${NC} [${CYAN}${hint}${NC}]: " > /dev/tty
    IFS= read -r ans < /dev/tty || true
    ans="$(trim_ws "${ans}")"
    if [[ -z "${ans}" ]]; then
        ans="${default_yn}"
    fi
    [[ "${ans^^}" == "Y" || "${ans^^}" == "YES" ]]
}

yaml_escape_dq() {
    local s="${1:-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\r'/}"
    s="${s//$'\n'/}"
    printf '%s' "${s}"
}

normalize_prefix() {
    local p
    p="$(trim_ws "${1:-}")"
    if [[ -n "${p}" && "${p}" != */ ]]; then
        p="${p}/"
    fi
    printf '%s' "${p}"
}

# ----------------------------- 元数据读写 -------------------------------------
load_meta() {
    if [[ -f "${META_CONF}" ]]; then
        # shellcheck disable=SC1090
        source "${META_CONF}" || true
    fi
    if [[ -z "${INSTALL_DIR}" ]]; then
        INSTALL_DIR="${SAVED_INSTALL_DIR:-${DEFAULT_INSTALL_DIR}}"
    fi
    GH_PROXY_PREFIX="${SAVED_GH_PROXY_PREFIX:-${GH_PROXY_PREFIX}}"
    CN_MODE="${SAVED_CN_MODE:-${CN_MODE}}"
}

save_meta() {
    cat > "${META_CONF}" <<EOF
SAVED_INSTALL_DIR='${INSTALL_DIR}'
SAVED_CN_MODE='${CN_MODE}'
SAVED_GH_PROXY_PREFIX='${GH_PROXY_PREFIX}'
EOF
    chmod 0600 "${META_CONF}"
}

# ----------------------------- 环境与依赖预检 ---------------------------------
require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        err "请使用 root 权限运行本脚本，例如: sudo bash install.sh 或 sudo grok2api"
        exit 1
    fi
}

check_arch() {
    local machine
    machine="$(uname -m)"
    case "${machine}" in
        x86_64|amd64)
            ARCH="amd64"
            ;;
        aarch64|arm64)
            ARCH="arm64"
            ;;
        *)
            err "当前系统架构 (${machine}) 不受官方容器镜像支持 (仅支持 x86_64/amd64 与 aarch64/arm64)。"
            exit 1
            ;;
    esac
    info "检测到系统架构: ${ARCH} (${machine})"
}

install_sys_packages() {
    local pkgs=("$@")
    [[ ${#pkgs[@]} -eq 0 ]] && return 0

    info "正在安装系统基础依赖: ${pkgs[*]} ..."
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}"
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q "${pkgs[@]}"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q "${pkgs[@]}"
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache "${pkgs[@]}"
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm "${pkgs[@]}"
    elif command -v zypper >/dev/null 2>&1; then
        zypper --non-interactive install "${pkgs[@]}"
    else
        err "未识别的包管理器，请手动安装: ${pkgs[*]}"
        exit 1
    fi
}

ensure_base_tools() {
    local missing=()
    command -v curl >/dev/null 2>&1    || missing+=("curl")
    command -v openssl >/dev/null 2>&1 || missing+=("openssl")
    command -v tar >/dev/null 2>&1     || missing+=("tar")

    if [[ ! -d /etc/ssl/certs ]] && command -v apt-get >/dev/null 2>&1; then
        missing+=("ca-certificates")
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        install_sys_packages "${missing[@]}"
    fi
    ok "基础命令行工具就绪 (curl, openssl, tar)"
}

ensure_docker_service_started() {
    if docker info >/dev/null 2>&1; then
        return 0
    fi
    info "正在启动 Docker 守护进程..."
    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable --now docker >/dev/null 2>&1 || systemctl start docker
    elif command -v rc-service >/dev/null 2>&1; then
        rc-update add docker default >/dev/null 2>&1 || true
        rc-service docker start
    elif command -v service >/dev/null 2>&1; then
        service docker start
    fi

    local i
    for ((i = 1; i <= 10; i++)); do
        if docker info >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    err "Docker 守护进程未能正常启动，请检查系统环境 (如是否为未开启嵌套虚拟化的 LXC/OpenVZ 容器)。"
    exit 1
}

ensure_docker() {
    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
        ensure_docker_service_started
        ok "Docker 与 Docker Compose v2 已就绪 ($(docker --version | head -n1))"
        return 0
    fi

    if ! command -v docker >/dev/null 2>&1; then
        info "未检测到 Docker，准备自动安装..."
        TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
        local docker_script="${TMP_DIR}/get-docker.sh"

        if [[ "${CN_MODE}" == "1" ]]; then
            info "使用阿里云镜像源安装 Docker..."
            curl -fsSL https://get.docker.com -o "${docker_script}"
            sh "${docker_script}" --mirror Aliyun
        else
            curl -fsSL https://get.docker.com -o "${docker_script}"
            sh "${docker_script}"
        fi
    fi

    ensure_docker_service_started

    if ! docker compose version >/dev/null 2>&1; then
        info "检测到缺少 Docker Compose v2 插件，尝试通过包管理器补装..."
        if command -v apt-get >/dev/null 2>&1; then
            install_sys_packages docker-compose-plugin
        elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
            install_sys_packages docker-compose-plugin
        elif command -v apk >/dev/null 2>&1; then
            install_sys_packages docker-cli-compose
        fi
    fi

    if ! docker compose version >/dev/null 2>&1; then
        err "Docker Compose v2 插件不可用，请手动安装 docker-compose-plugin 后重试。"
        exit 1
    fi

    ok "Docker 与 Docker Compose v2 安装并启动成功"
}

# ----------------------------- 端口检测与密钥工具 -----------------------------
is_valid_port() {
    local p="${1:-}"
    [[ "${p}" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

is_port_occupied_by_other() {
    local port="$1"
    # 如果是我们自己的 grok2api 容器正在监听该端口，不算外部冲突
    if command -v docker >/dev/null 2>&1; then
        local own_ports
        own_ports="$(docker ps --filter "name=^/${CONTAINER_NAME}$" --format '{{.Ports}}' 2>/dev/null || true)"
        if [[ "${own_ports}" == *":${port}->"* ]]; then
            return 1
        fi
    fi

    if command -v ss >/dev/null 2>&1; then
        if ss -H -tuln 2>/dev/null | awk '{print $5}' | grep -Eq "(^|:|\\])${port}$"; then
            return 0
        fi
    elif command -v netstat >/dev/null 2>&1; then
        if netstat -tuln 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${port}$"; then
            return 0
        fi
    fi
    return 1
}

gen_hex_secret() {
    openssl rand -hex 32
}

gen_base64_key() {
    openssl rand -base64 32 | tr -d '\r\n'
}

gen_admin_password() {
    local pw=""
    while (( ${#pw} < 16 )); do
        pw="${pw}$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9')"
    done
    printf '%s' "${pw:0:16}"
}

validate_postgres_dsn() {
    local dsn="$1"
    if [[ "${dsn}" == postgresql+*://* || "${dsn}" == postgres+*://* ]]; then
        warn "检测到 SQLAlchemy 风格连接串 (${dsn%%://*}://...)。"
        warn "当前 Go 架构仅支持 postgres:// 或 postgresql:// 标准连接串，请去掉 +asyncpg 等驱动后缀！"
        return 1
    fi
    if [[ "${dsn}" != postgres://* && "${dsn}" != postgresql://* ]]; then
        warn "PostgreSQL 连接串必须以 postgres:// 或 postgresql:// 开头。"
        return 1
    fi
    return 0
}

# ----------------------------- 内置标准兜底模板 -------------------------------
write_fallback_compose() {
    local target="$1"
    cat > "${target}" <<'EOF'
name: grok2api

services:
  grok2api:
    container_name: grok2api
    image: "${GROK2API_IMAGE:-ghcr.io/chenyme/grok2api:latest}"
    ports:
      - "${GROK2API_PORT:-8000}:8000"
    environment:
      TZ: "${TZ:-Asia/Shanghai}"
      GROK2API_DATABASE_URL: "${GROK2API_DATABASE_URL:-}"
      GROK2API_QUALITY_GUARD_DIR: /var/lib/grok2api-quality-guard
    volumes:
      - "${GROK2API_CONFIG:-./config.yaml}:/run/grok2api/config.yaml:ro"
      - grok2api-data:/app/data
      - quality_guard_state:/var/lib/grok2api-quality-guard
    restart: unless-stopped
    init: true
    stop_grace_period: 30s
    security_opt:
      - no-new-privileges:true

volumes:
  grok2api-data:
  quality_guard_state:
EOF
}

write_fallback_config_example() {
    local target="$1"
    cat > "${target}" <<'EOF'
server:
  # [通常不要修改] Docker 镜像会通过启动参数覆盖为 0.0.0.0:8000
  listen: "127.0.0.1:8000"
  maxBodyBytes: 33554432
  trustedProxies: []
  readTimeout: 15m
  requestTimeout: 2h
  swaggerEnabled: false

auth:
  accessTokenTTL: 15m
  refreshTokenTTL: 720h
  secureCookies: false

secrets:
  # [必须修改] 至少 32 个字符。快速生成：openssl rand -hex 32
  jwtSecret: "replace-with-at-least-32-characters"
  # [必须修改] Base64 编码的 32 字节密钥。快速生成：openssl rand -base64 32
  credentialEncryptionKey: "replace-with-base64-key"

bootstrapAdmin:
  username: "admin"
  # [必须修改] 首次启动前替换为强密码
  password: "replace-with-a-strong-password"

frontend:
  # [通常不要修改] Go 服务同源托管的前端构建目录
  staticPath: "./frontend/dist"

database:
  # [按需修改] 单实例使用 sqlite；多实例改为 postgres
  driver: sqlite # sqlite | postgres
  sqlite:
    # [通常不要修改] 相对路径以本配置文件所在目录为基准
    path: "./data/backend.db"
  postgres:
    # [必须修改：仅 driver=postgres] 填写真实 DSN，并按需启用 sslmode
    # 也可通过 GROK2API_DATABASE_URL 注入；非空环境变量会覆盖本字段并自动选择 postgres
    dsn: "postgres://user:password@127.0.0.1:5432/grok2api?sslmode=disable"
EOF
}

fetch_or_fallback() {
    local raw_url="$1"
    local dest="$2"
    local fallback_fn="$3"
    local final_url="${GH_PROXY_PREFIX}${raw_url}"

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local tmp_file="${TMP_DIR}/$(basename "${dest}").dl"

    if curl -fsSL --connect-timeout 8 --max-time 20 "${final_url}" -o "${tmp_file}" 2>/dev/null && [[ -s "${tmp_file}" ]]; then
        tr -d '\r' < "${tmp_file}" > "${dest}"
        ok "已从上游获取最新 $(basename "${dest}")"
    else
        warn "无法从 ${final_url} 拉取文件，自动启用脚本内置标准模板: $(basename "${dest}")"
        "${fallback_fn}" "${dest}"
    fi
}

# ----------------------------- YAML 解析与安全渲染 ----------------------------
extract_yaml_field() {
    local file="$1"
    local section="$2"
    local key="$3"

    [[ -f "${file}" ]] || return 0
    awk -v target_sec="${section}" -v target_key="${key}" '
        /^[^[:space:]#]+:/ {
            sec = $1
            sub(/:.*/, "", sec)
        }
        sec == target_sec && $1 == (target_key ":") {
            line = $0
            sub(/^[[:space:]]*[^:]+:[[:space:]]*/, "", line)
            if (line ~ /^"/) {
                out = ""
                esc = 0
                for (i = 2; i <= length(line); i++) {
                    ch = substr(line, i, 1)
                    if (esc) {
                        if (ch == "t") out = out "\t"
                        else if (ch == "n") out = out "\n"
                        else out = out ch
                        esc = 0
                    } else if (ch == "\\") {
                        esc = 1
                    } else if (ch == "\"") {
                        break
                    } else {
                        out = out ch
                    }
                }
                print out
                exit
            } else if (line ~ /^\x27/) {
                sub(/^\x27/, "", line)
                sub(/\x27[[:space:]]*(#.*)?$/, "", line)
            } else {
                sub(/[[:space:]]*(#.*)?$/, "", line)
            }
            print line
            exit
        }
    ' "${file}"
}

extract_env_field() {
    local file="$1"
    local key="$2"
    [[ -f "${file}" ]] || return 0
    awk -F'=' -v k="${key}" '
        $1 == k {
            val = substr($0, index($0, "=") + 1)
            gsub(/^[\x27"]|[\x27"]$/, "", val)
            print val
            exit
        }
    ' "${file}"
}

render_config_yaml() {
    local template_file="$1"
    local output_file="$2"
    local jwt_secret="$3"
    local cred_key="$4"
    local admin_user="$5"
    local admin_pass="$6"
    local secure_cookies="$7"

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local rendered="${TMP_DIR}/config.rendered.yaml"

    JWT_VAL="$(yaml_escape_dq "${jwt_secret}")" \
    CRED_VAL="$(yaml_escape_dq "${cred_key}")" \
    USER_VAL="$(yaml_escape_dq "${admin_user}")" \
    PASS_VAL="$(yaml_escape_dq "${admin_pass}")" \
    SECURE_VAL="${secure_cookies}" \
    awk '
        /^[^[:space:]#]+:/ {
            sec = $1
            sub(/:.*/, "", sec)
        }
        sec == "secrets" && /^[[:space:]]+jwtSecret:/ {
            match($0, /^[[:space:]]+/)
            indent = substr($0, RSTART, RLENGTH)
            print indent "jwtSecret: \"" ENVIRON["JWT_VAL"] "\""
            next
        }
        sec == "secrets" && /^[[:space:]]+credentialEncryptionKey:/ {
            match($0, /^[[:space:]]+/)
            indent = substr($0, RSTART, RLENGTH)
            print indent "credentialEncryptionKey: \"" ENVIRON["CRED_VAL"] "\""
            next
        }
        sec == "bootstrapAdmin" && /^[[:space:]]+username:/ {
            match($0, /^[[:space:]]+/)
            indent = substr($0, RSTART, RLENGTH)
            print indent "username: \"" ENVIRON["USER_VAL"] "\""
            next
        }
        sec == "bootstrapAdmin" && /^[[:space:]]+password:/ {
            match($0, /^[[:space:]]+/)
            indent = substr($0, RSTART, RLENGTH)
            print indent "password: \"" ENVIRON["PASS_VAL"] "\""
            next
        }
        sec == "auth" && /^[[:space:]]+secureCookies:/ {
            match($0, /^[[:space:]]+/)
            indent = substr($0, RSTART, RLENGTH)
            print indent "secureCookies: " ENVIRON["SECURE_VAL"]
            next
        }
        { print $0 }
    ' "${template_file}" > "${rendered}"

    mv -f "${rendered}" "${output_file}"
    apply_config_permissions "${output_file}"
}

update_single_yaml_bool() {
    local file="$1"
    local section="$2"
    local key="$3"
    local bool_val="$4"

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local tmp_out="${TMP_DIR}/config.bool.yaml"

    awk -v t_sec="${section}" -v t_key="${key}" -v b_val="${bool_val}" '
        /^[^[:space:]#]+:/ {
            sec = $1
            sub(/:.*/, "", sec)
        }
        sec == t_sec && $1 == (t_key ":") {
            match($0, /^[[:space:]]+/)
            indent = substr($0, RSTART, RLENGTH)
            print indent t_key ": " b_val
            next
        }
        { print $0 }
    ' "${file}" > "${tmp_out}"

    mv -f "${tmp_out}" "${file}"
    apply_config_permissions "${file}"
}

apply_config_permissions() {
    local cfg="$1"
    # 容器内以 grok2api (UID 10001, GID 10001) 运行，宿主机设为 root:10001 + 0640 防止普通用户偷看密钥
    if chown "0:${CONTAINER_GID}" "${cfg}" 2>/dev/null; then
        chmod 0640 "${cfg}"
    else
        chmod 0644 "${cfg}"
    fi
}

write_env_file() {
    local env_file="$1"
    local port="$2"
    local image="$3"
    local tz="$4"
    local db_url="$5"

    # Docker Compose .env 对单引号包裹的值不展开 $ 变量，防止密码中带 $ 被误解析
    local safe_db_url="${db_url//\'/}"
    cat > "${env_file}" <<EOF
GROK2API_PORT=${port}
GROK2API_IMAGE='${image}'
TZ=${tz}
GROK2API_CONFIG=./config.yaml
GROK2API_DATABASE_URL='${safe_db_url}'
EOF
    chmod 0600 "${env_file}"
}

# ----------------------------- 服务控制与健康探活 -----------------------------
compose_cmd() {
    docker compose --project-directory "${INSTALL_DIR}" -f "${INSTALL_DIR}/docker-compose.yml" "$@"
}

wait_for_healthy() {
    local port="$1"
    local max_wait=35
    local elapsed=0
    local code=""

    info "正在等待 grok2api 服务就绪 (端口: ${port}，最长等待 ${max_wait}s)..."
    while (( elapsed < max_wait )); do
        local status
        status="$(docker inspect -f '{{.State.Status}}' "${CONTAINER_NAME}" 2>/dev/null || true)"
        if [[ "${status}" == "exited" || "${status}" == "dead" ]]; then
            err "容器异常退出 (状态: ${status})，最近 40 行日志如下："
            compose_cmd logs --tail=40 "${CONTAINER_NAME}" || true
            return 1
        fi

        code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
        if [[ "${code}" =~ ^[234][0-9][0-9]$ ]]; then
            ok "服务探活通过 (HTTP ${code})"
            return 0
        fi
        sleep 1
        elapsed=$(( elapsed + 1 ))
    done

    warn "等待 ${max_wait} 秒仍未收到 HTTP 响应，容器最近 40 行日志如下："
    compose_cmd logs --tail=40 "${CONTAINER_NAME}" || true
    return 1
}

detect_server_ip() {
    local ip=""
    ip="$(curl -4 -fsSL --connect-timeout 3 --max-time 4 https://api.ipify.org 2>/dev/null || true)"
    if [[ -z "${ip}" ]]; then
        ip="$(curl -4 -fsSL --connect-timeout 3 --max-time 4 https://ifconfig.me 2>/dev/null || true)"
    fi
    if [[ -z "${ip}" ]] && command -v hostname >/dev/null 2>&1; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    printf '%s' "${ip:-127.0.0.1}"
}

check_firewall_hint() {
    local port="$1"
    if command -v ufw >/dev/null 2>&1; then
        local ufw_state
        ufw_state="$(ufw status 2>/dev/null | head -n1 || true)"
        if [[ "${ufw_state}" == *"active"* && "${ufw_state}" != *"inactive"* ]]; then
            if prompt_yn "检测到 UFW 防火墙已开启，是否自动放行 ${port}/tcp 端口？" "Y"; then
                ufw allow "${port}/tcp" >/dev/null
                ok "UFW 已放行 ${port}/tcp"
            else
                warn "请记得按需手动放行端口: ufw allow ${port}/tcp"
            fi
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        if prompt_yn "检测到 firewalld 防火墙已开启，是否自动放行 ${port}/tcp 端口？" "Y"; then
            firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null
            firewall-cmd --reload >/dev/null
            ok "firewalld 已放行 ${port}/tcp"
        else
            warn "请记得按需手动放行端口: firewall-cmd --permanent --add-port=${port}/tcp && firewall-cmd --reload"
        fi
    fi
}

# ----------------------------- 注册全局 grok2api 命令 -------------------------
register_cli() {
    local src_path="${BASH_SOURCE[0]:-}"
    if [[ -n "${src_path}" && -f "${src_path}" ]]; then
        local real_src real_dst
        real_src="$(readlink -f "${src_path}" 2>/dev/null || echo "${src_path}")"
        real_dst="$(readlink -f "${CLI_BIN}" 2>/dev/null || echo "${CLI_BIN}")"
        if [[ "${real_src}" != "${real_dst}" ]]; then
            cp -f "${src_path}" "${CLI_BIN}"
            sed -i 's/\r$//' "${CLI_BIN}"
        fi
        chmod 0755 "${CLI_BIN}"
        ok "已注册全局管理命令: ${CLI_BIN} (终端输入 grok2api 即可打开管理面板)"
        return 0
    fi

    # 兼容 curl -fsSL ... | sudo bash 管道执行场景
    local dl_url="${GH_PROXY_PREFIX}${SCRIPT_RAW_URL}"
    info "检测到通过管道运行，正在将管理脚本安装至 ${CLI_BIN} ..."
    if curl -fsSL --connect-timeout 8 --max-time 20 "${dl_url}" -o "${CLI_BIN}" && [[ -s "${CLI_BIN}" ]]; then
        sed -i 's/\r$//' "${CLI_BIN}"
        chmod 0755 "${CLI_BIN}"
        ok "已注册全局管理命令: ${CLI_BIN} (终端输入 grok2api 即可打开管理面板)"
    else
        warn "自动下载全局管理命令失败，你仍可保存 install.sh 到本地随时运行。"
    fi
}

# ----------------------------- 核心流程 1: 安装向导 ---------------------------
run_install_wizard() {
    require_root
    load_meta
    section "grok2api 一键安装向导 (Go + React 容器版)"
    check_arch

    # 1. 网络区域选择
    echo -e "\n请选择当前服务器所在的网络环境："
    echo -e "  ${CYAN}1)${NC} 海外服务器直连 (默认，直接访问 GitHub / GHCR)"
    echo -e "  ${CYAN}2)${NC} 中国大陆服务器 (启用阿里云 Docker 安装源，支持自定义 GHCR / GitHub 加速)"
    local net_choice=""
    prompt_read "请输入选项 [1-2]" "$( [[ "${CN_MODE}" == "1" ]] && echo "2" || echo "1" )" net_choice

    local default_img="${GROK2API_IMAGE:-${DEFAULT_IMAGE}}"
    if [[ "${net_choice}" == "2" ]]; then
        CN_MODE="1"
        local input_gh_proxy=""
        prompt_read "GitHub 文件加速前缀 (留空则连不上时自动用内置模板，例如 https://ghfast.top/)" "${GH_PROXY_PREFIX}" input_gh_proxy
        GH_PROXY_PREFIX="$(normalize_prefix "${input_gh_proxy}")"

        prompt_read "容器镜像地址 (若有 GHCR 加速镜像请直接填写完整镜像名)" "${default_img}" default_img
    else
        CN_MODE="0"
        GH_PROXY_PREFIX=""
    fi

    # 2. 基础环境与 Docker 准备
    ensure_base_tools
    ensure_docker

    # 3. 安装目录与已有配置检测
    local target_dir=""
    prompt_read "安装工作目录" "${INSTALL_DIR:-${DEFAULT_INSTALL_DIR}}" target_dir
    INSTALL_DIR="${target_dir}"
    mkdir -p "${INSTALL_DIR}"
    chmod 0755 "${INSTALL_DIR}"

    local env_file="${INSTALL_DIR}/.env"
    local cfg_file="${INSTALL_DIR}/config.yaml"
    local compose_file="${INSTALL_DIR}/docker-compose.yml"

    local prev_port prev_img prev_tz prev_db
    prev_port="$(extract_env_field "${env_file}" "GROK2API_PORT")"
    prev_img="$(extract_env_field "${env_file}" "GROK2API_IMAGE")"
    prev_tz="$(extract_env_field "${env_file}" "TZ")"
    prev_db="$(extract_env_field "${env_file}" "GROK2API_DATABASE_URL")"

    # 4. 监听端口
    local port_val=""
    local default_port="${PORT:-${prev_port:-8000}}"
    while true; do
        prompt_read "宿主机监听端口" "${default_port}" port_val
        if ! is_valid_port "${port_val}"; then
            warn "端口号无效，请输入 1-65535 之间的整数。"
            continue
        fi
        if is_port_occupied_by_other "${port_val}"; then
            warn "端口 ${port_val} 已被其他进程占用！"
            if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
                err "非交互模式下目标端口 ${port_val} 被占用，安装中止。"
                exit 1
            fi
            default_port="$(( port_val + 1 ))"
            continue
        fi
        break
    done

    local tz_val="${TZ:-${prev_tz:-Asia/Shanghai}}"
    local image_val="${prev_img:-${default_img}}"
    if [[ "${net_choice}" == "2" ]]; then
        image_val="${default_img}"
    fi

    # 5. 数据库模式
    echo -e "\n请选择数据持久化存储方案："
    echo -e "  ${CYAN}1)${NC} SQLite 单机内置 (默认，零外部依赖，数据保存在 Docker 持久卷)"
    echo -e "  ${CYAN}2)${NC} PostgreSQL 外部数据库 (适合多实例共享账号池)"
    local db_choice=""
    prompt_read "请输入选项 [1-2]" "$( [[ -n "${prev_db}" ]] && echo "2" || echo "1" )" db_choice

    local db_url=""
    if [[ "${db_choice}" == "2" ]]; then
        while true; do
            prompt_read "请输入 PostgreSQL 连接串 (postgres://user:pass@host:5432/db?sslmode=disable)" "${prev_db}" db_url
            if validate_postgres_dsn "${db_url}"; then
                break
            fi
            if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
                err "PostgreSQL DSN 校验未通过。"
                exit 1
            fi
        done
    fi

    # 6. HTTPS secureCookies 开关
    local prev_secure
    prev_secure="$(extract_yaml_field "${cfg_file}" "auth" "secureCookies")"
    local secure_cookies="false"
    if prompt_yn "是否已配置 HTTPS 反向代理访问后台？(HTTP + IP 直连请务必选 N，否则无法保存登录态)" "$( [[ "${prev_secure}" == "true" ]] && echo "Y" || echo "N" )"; then
        secure_cookies="true"
    fi

    # 7. 密钥与初始管理员幂等处理
    local jwt_secret=""
    local cred_key=""
    local admin_user="admin"
    local admin_pass=""
    local reused_keys="0"

    if [[ -f "${cfg_file}" ]]; then
        local existing_jwt existing_cred existing_user existing_pass
        existing_jwt="$(extract_yaml_field "${cfg_file}" "secrets" "jwtSecret")"
        existing_cred="$(extract_yaml_field "${cfg_file}" "secrets" "credentialEncryptionKey")"
        existing_user="$(extract_yaml_field "${cfg_file}" "bootstrapAdmin" "username")"
        existing_pass="$(extract_yaml_field "${cfg_file}" "bootstrapAdmin" "password")"

        if [[ -n "${existing_jwt}" && "${existing_jwt}" != replace-with-* && -n "${existing_cred}" && "${existing_cred}" != replace-with-* ]]; then
            jwt_secret="${existing_jwt}"
            cred_key="${existing_cred}"
            reused_keys="1"
            ok "检测到已有 config.yaml，已自动保留原 jwtSecret 与 credentialEncryptionKey！"
        fi

        local backup_cfg="${cfg_file}.bak.$(date +%Y%m%d%H%M%S)"
        cp -a "${cfg_file}" "${backup_cfg}"
        chmod 0600 "${backup_cfg}"
        info "原配置文件已自动备份至: ${backup_cfg}"

        admin_user="${existing_user:-admin}"
        if [[ -n "${existing_pass}" && "${existing_pass}" != replace-with-* ]]; then
            if prompt_yn "是否保留现有的 bootstrapAdmin 初始管理员账号密码？" "Y"; then
                admin_pass="${existing_pass}"
            fi
        fi
    fi

    if [[ -z "${jwt_secret}" ]]; then
        jwt_secret="$(gen_hex_secret)"
    fi
    if [[ -z "${cred_key}" ]]; then
        cred_key="$(gen_base64_key)"
    fi

    local password_generated="0"
    if [[ -z "${admin_pass}" ]]; then
        prompt_read "初始管理员用户名" "${ADMIN_USER:-${admin_user}}" admin_user
        prompt_read "初始管理员密码 (直接回车将自动生成 16 位高强度随机密码)" "${ADMIN_PASS:-}" admin_pass
        if [[ -z "${admin_pass}" ]]; then
            admin_pass="$(gen_admin_password)"
            password_generated="1"
        elif (( ${#admin_pass} < 8 )); then
            warn "输入的密码长度小于 8 位，建议登录后台后尽快修改为强密码。"
        fi
    fi

    # 8. 获取模板并渲染文件
    section "生成编排与安全配置文件"
    fetch_or_fallback "${COMPOSE_RAW_URL}" "${compose_file}" write_fallback_compose
    chmod 0644 "${compose_file}"

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local cfg_tpl="${TMP_DIR}/config.example.yaml"
    fetch_or_fallback "${CONFIG_EXAMPLE_RAW_URL}" "${cfg_tpl}" write_fallback_config_example

    render_config_yaml "${cfg_tpl}" "${cfg_file}" "${jwt_secret}" "${cred_key}" "${admin_user}" "${admin_pass}" "${secure_cookies}"
    write_env_file "${env_file}" "${port_val}" "${image_val}" "${tz_val}" "${db_url}"
    save_meta
    ok "配置文件已生成: ${cfg_file} (权限 0640) 与 ${env_file} (权限 0600)"

    # 9. 拉取镜像并启动容器
    section "拉取容器镜像并启动服务"
    compose_cmd pull
    compose_cmd up -d

    # 10. 注册全局 CLI 与防火墙检测
    register_cli
    check_firewall_hint "${port_val}"

    # 11. 健康检查与交付输出
    local healthy="0"
    if wait_for_healthy "${port_val}"; then
        healthy="1"
    fi

    local server_ip
    server_ip="$(detect_server_ip)"

    section "grok2api 部署完成信息面板"
    if [[ "${healthy}" == "1" ]]; then
        echo -e "  运行状态       : ${GREEN}${BOLD}运行正常 (Running)${NC}"
    else
        echo -e "  运行状态       : ${YELLOW}${BOLD}已启动但探活超时 (请执行 grok2api logs 检查日志)${NC}"
    fi
    echo -e "  Web 管理控制台 : ${CYAN}${BOLD}http://${server_ip}:${port_val}${NC}"
    echo -e "  本机回环地址   : ${CYAN}http://127.0.0.1:${port_val}${NC}"
    echo -e "  OpenAI 兼容端  : ${CYAN}http://${server_ip}:${port_val}/v1${NC}"
    echo -e "  Anthropic 端   : ${CYAN}http://${server_ip}:${port_val}/v1/messages${NC}"
    echo -e "  ------------------------------------------------------------"
    echo -e "  初始管理员账号 : ${GREEN}${BOLD}${admin_user}${NC}"
    echo -e "  初始管理员密码 : ${GREEN}${BOLD}${admin_pass}${NC}$( [[ "${password_generated}" == "1" ]] && echo " (自动随机生成，请妥善保存)" || true )"
    if [[ "${reused_keys}" == "1" ]]; then
        echo -e "  加密密钥状态   : ${GREEN}已沿用原有 jwtSecret 与 credentialEncryptionKey${NC}"
    else
        echo -e "  加密密钥状态   : ${YELLOW}首次生成 (请备份 ${cfg_file}，丢失密钥将无法解密已导入账号)${NC}"
    fi
    echo -e "  ------------------------------------------------------------"
    echo -e "  安装工作目录   : ${INSTALL_DIR}"
    echo -e "  存储驱动模式   : $( [[ -n "${db_url}" ]] && echo "PostgreSQL (外部库)" || echo "SQLite (Docker 卷 grok2api-data)" )"
    echo -e "  日常运维命令   : 任意目录输入 ${CYAN}${BOLD}grok2api${NC} 打开管理菜单"
    echo -e "${CYAN}${BOLD}============================================================${NC}\n"
}

# ----------------------------- 运维动作实现 -----------------------------------
ensure_installed() {
    load_meta
    if [[ ! -f "${INSTALL_DIR}/docker-compose.yml" || ! -f "${INSTALL_DIR}/config.yaml" ]]; then
        err "未在 ${INSTALL_DIR} 检测到已安装的 grok2api，请先运行安装流程 (grok2api install)。"
        exit 1
    fi
}

cmd_status() {
    require_root
    ensure_installed
    section "grok2api 服务状态摘要"

    local port img db_url secure_val server_ip
    port="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_PORT")"
    img="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_IMAGE")"
    db_url="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_DATABASE_URL")"
    secure_val="$(extract_yaml_field "${INSTALL_DIR}/config.yaml" "auth" "secureCookies")"
    server_ip="$(detect_server_ip)"

    compose_cmd ps || true
    echo ""
    echo -e "  工作目录       : ${INSTALL_DIR}"
    echo -e "  使用镜像       : ${img:-${DEFAULT_IMAGE}}"
    echo -e "  监听端口       : ${port:-8000}"
    echo -e "  访问地址       : ${CYAN}http://${server_ip}:${port:-8000}${NC}"
    echo -e "  数据库模式     : $( [[ -n "${db_url}" ]] && echo "PostgreSQL" || echo "SQLite (内置卷)" )"
    echo -e "  secureCookies  : ${secure_val:-false}"
}

cmd_update() {
    require_root
    ensure_installed
    section "更新 grok2api 至最新容器镜像"

    local backup_cfg="${INSTALL_DIR}/config.yaml.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "${INSTALL_DIR}/config.yaml" "${backup_cfg}"
    chmod 0600 "${backup_cfg}"
    info "更新前已备份配置文件: ${backup_cfg}"

    info "正在拉取最新镜像 (全程保留现有密钥与数据卷)..."
    compose_cmd pull
    compose_cmd up -d

    info "清理已淘汰的悬空旧镜像..."
    docker image prune -f >/dev/null 2>&1 || true

    local port
    port="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_PORT")"
    wait_for_healthy "${port:-8000}"
    ok "grok2api 更新完成！"
}

cmd_start() {
    require_root
    ensure_installed
    compose_cmd up -d
    local port
    port="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_PORT")"
    wait_for_healthy "${port:-8000}"
}

cmd_stop() {
    require_root
    ensure_installed
    compose_cmd stop
    ok "grok2api 服务已停止"
}

cmd_restart() {
    require_root
    ensure_installed
    compose_cmd restart
    local port
    port="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_PORT")"
    wait_for_healthy "${port:-8000}"
}

cmd_logs() {
    require_root
    ensure_installed
    info "正在输出实时日志 (按 Ctrl+C 退出查看，不会停止服务)..."
    compose_cmd logs -f --tail=100 "${CONTAINER_NAME}"
}

cmd_backup() {
    require_root
    ensure_installed
    section "备份 grok2api 配置、密钥与数据"

    local backup_dir="${INSTALL_DIR}/backups"
    mkdir -p "${backup_dir}"
    chmod 0700 "${backup_dir}"

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local stage="${TMP_DIR}/grok2api-backup"
    mkdir -p "${stage}"

    cp -a "${INSTALL_DIR}/config.yaml" "${stage}/config.yaml"
    [[ -f "${INSTALL_DIR}/.env" ]] && cp -a "${INSTALL_DIR}/.env" "${stage}/.env"
    [[ -f "${INSTALL_DIR}/docker-compose.yml" ]] && cp -a "${INSTALL_DIR}/docker-compose.yml" "${stage}/docker-compose.yml"

    if docker inspect "${CONTAINER_NAME}" >/dev/null 2>&1; then
        info "正在导出容器持久化目录 /app/data ..."
        docker cp "${CONTAINER_NAME}:/app/data" "${stage}/data" 2>/dev/null || warn "未能通过 docker cp 导出 /app/data"
    else
        local vol_mount
        vol_mount="$(docker volume inspect -f '{{.Mountpoint}}' "grok2api_grok2api-data" 2>/dev/null || true)"
        if [[ -n "${vol_mount}" && -d "${vol_mount}" ]]; then
            cp -a "${vol_mount}" "${stage}/data"
        fi
    fi

    local archive="${backup_dir}/grok2api-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
    tar -czf "${archive}" -C "${TMP_DIR}" "grok2api-backup"
    chmod 0600 "${archive}"
    ok "备份已完成: ${archive}"
}

cmd_config_menu() {
    require_root
    ensure_installed
    section "修改常用配置"

    local env_file="${INSTALL_DIR}/.env"
    local cfg_file="${INSTALL_DIR}/config.yaml"
    local cur_port cur_img cur_tz cur_db cur_secure
    cur_port="$(extract_env_field "${env_file}" "GROK2API_PORT")"
    cur_img="$(extract_env_field "${env_file}" "GROK2API_IMAGE")"
    cur_tz="$(extract_env_field "${env_file}" "TZ")"
    cur_db="$(extract_env_field "${env_file}" "GROK2API_DATABASE_URL")"
    cur_secure="$(extract_yaml_field "${cfg_file}" "auth" "secureCookies")"

    echo -e "  ${CYAN}1)${NC} 修改宿主机监听端口 (当前: ${cur_port:-8000})"
    echo -e "  ${CYAN}2)${NC} 修改容器镜像源地址 (当前: ${cur_img:-${DEFAULT_IMAGE}})"
    echo -e "  ${CYAN}3)${NC} 切换 HTTPS secureCookies (当前: ${cur_secure:-false})"
    echo -e "  ${CYAN}4)${NC} 使用编辑器手动修改 config.yaml"
    echo -e "  ${CYAN}0)${NC} 返回上级"

    local sub=""
    prompt_read "请选择操作 [0-4]" "0" sub
    case "${sub}" in
        1)
            local new_port=""
            prompt_read "请输入新监听端口" "${cur_port:-8000}" new_port
            if ! is_valid_port "${new_port}"; then
                err "端口号无效。"
                return 1
            fi
            if [[ "${new_port}" != "${cur_port}" ]] && is_port_occupied_by_other "${new_port}"; then
                err "端口 ${new_port} 已被其他进程占用。"
                return 1
            fi
            write_env_file "${env_file}" "${new_port}" "${cur_img:-${DEFAULT_IMAGE}}" "${cur_tz:-Asia/Shanghai}" "${cur_db}"
            compose_cmd up -d
            check_firewall_hint "${new_port}"
            wait_for_healthy "${new_port}"
            ok "监听端口已切换至 ${new_port}"
            ;;
        2)
            local new_img=""
            prompt_read "请输入容器镜像地址" "${cur_img:-${DEFAULT_IMAGE}}" new_img
            write_env_file "${env_file}" "${cur_port:-8000}" "${new_img}" "${cur_tz:-Asia/Shanghai}" "${cur_db}"
            compose_cmd pull
            compose_cmd up -d
            wait_for_healthy "${cur_port:-8000}"
            ok "容器镜像源已更新为 ${new_img}"
            ;;
        3)
            local next_secure="true"
            [[ "${cur_secure}" == "true" ]] && next_secure="false"
            update_single_yaml_bool "${cfg_file}" "auth" "secureCookies" "${next_secure}"
            compose_cmd restart
            wait_for_healthy "${cur_port:-8000}"
            ok "auth.secureCookies 已切换为 ${next_secure}"
            ;;
        4)
            local editor="${EDITOR:-}"
            if [[ -z "${editor}" ]]; then
                if command -v nano >/dev/null 2>&1; then
                    editor="nano"
                elif command -v vi >/dev/null 2>&1; then
                    editor="vi"
                else
                    err "未找到 nano 或 vi 编辑器。"
                    return 1
                fi
            fi
            "${editor}" "${cfg_file}"
            apply_config_permissions "${cfg_file}"
            if prompt_yn "配置文件已保存，是否立即重启容器使配置生效？" "Y"; then
                cmd_restart
            fi
            ;;
        *)
            return 0
            ;;
    esac
}

cmd_uninstall() {
    require_root
    load_meta
    section "卸载 grok2api"

    echo -e "请选择卸载级别："
    echo -e "  ${CYAN}1)${NC} 仅停止并移除容器与全局命令，${GREEN}保留数据卷及 ${INSTALL_DIR} 配置文件${NC} (推荐)"
    echo -e "  ${CYAN}2)${NC} ${RED}彻底卸载并清空全部数据${NC} (删除容器、Docker 数据卷、加密密钥及 ${INSTALL_DIR} 目录)"
    echo -e "  ${CYAN}0)${NC} 取消卸载"

    local level=""
    prompt_read "请选择 [0-2]" "0" level
    case "${level}" in
        1)
            if [[ -f "${INSTALL_DIR}/docker-compose.yml" ]]; then
                compose_cmd down || true
            fi
            rm -f "${CLI_BIN}"
            ok "已移除 grok2api 容器与全局命令。配置与数据卷仍保留在 ${INSTALL_DIR}。"
            ;;
        2)
            local confirm_word=""
            prompt_read "此操作将永久删除账号数据库与密钥，输入 DELETE 确认执行" "" confirm_word
            if [[ "${confirm_word}" != "DELETE" ]]; then
                info "未输入 DELETE，已取消彻底卸载。"
                return 0
            fi
            if [[ -f "${INSTALL_DIR}/docker-compose.yml" ]]; then
                compose_cmd down -v || true
            fi
            if [[ -n "${INSTALL_DIR}" && "${INSTALL_DIR}" != "/" && "${INSTALL_DIR}" != "/opt" && "${INSTALL_DIR}" != "/root" ]]; then
                rm -rf "${INSTALL_DIR}"
            fi
            rm -f "${META_CONF}" "${CLI_BIN}"
            ok "grok2api 容器、数据卷、配置文件与管理命令已彻底清除。"
            ;;
        *)
            info "已取消卸载。"
            ;;
    esac
}

# ----------------------------- 交互式主菜单 -----------------------------------
show_panel() {
    require_root
    while true; do
        load_meta
        echo -e "\n${CYAN}${BOLD}============================================================${NC}"
        echo -e "${CYAN}${BOLD}  grok2api Linux 运维管理面板${NC}"
        echo -e "${CYAN}${BOLD}============================================================${NC}"

        if [[ -f "${INSTALL_DIR}/docker-compose.yml" ]]; then
            local c_state port_show
            c_state="$(docker inspect -f '{{.State.Status}}' "${CONTAINER_NAME}" 2>/dev/null || echo "未创建")"
            port_show="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_PORT")"
            echo -e "  当前状态: ${GREEN}${c_state}${NC}  |  端口: ${CYAN}${port_show:-8000}${NC}  |  目录: ${INSTALL_DIR}"
        else
            echo -e "  当前状态: ${YELLOW}尚未安装${NC}"
        fi

        echo -e "  ------------------------------------------------------------"
        echo -e "  ${CYAN}1)${NC} 查看运行状态与访问地址 (status)"
        echo -e "  ${CYAN}2)${NC} 更新至最新镜像版本     (update)"
        echo -e "  ${CYAN}3)${NC} 重启服务               (restart)"
        echo -e "  ${CYAN}4)${NC} 启动 / 停止服务        (start / stop)"
        echo -e "  ${CYAN}5)${NC} 查看实时运行日志       (logs)"
        echo -e "  ${CYAN}6)${NC} 修改常用配置           (config)"
        echo -e "  ${CYAN}7)${NC} 一键备份配置与数据     (backup)"
        echo -e "  ${CYAN}8)${NC} 重新运行安装/重配向导  (install)"
        echo -e "  ${CYAN}9)${NC} 卸载服务               (uninstall)"
        echo -e "  ${CYAN}0)${NC} 退出面板"
        echo -e "${CYAN}${BOLD}============================================================${NC}"

        local choice=""
        prompt_read "请输入选项编号 [0-9]" "0" choice
        case "${choice}" in
            1) cmd_status ;;
            2) cmd_update ;;
            3) cmd_restart ;;
            4)
                local st=""
                st="$(docker inspect -f '{{.State.Running}}' "${CONTAINER_NAME}" 2>/dev/null || echo "false")"
                if [[ "${st}" == "true" ]]; then
                    cmd_stop
                else
                    cmd_start
                fi
                ;;
            5) cmd_logs || true ;;
            6) cmd_config_menu ;;
            7) cmd_backup ;;
            8) run_install_wizard ;;
            9)
                cmd_uninstall
                if [[ ! -f "${CLI_BIN}" ]]; then
                    exit 0
                fi
                ;;
            0)
                exit 0
                ;;
            *)
                warn "无效选项: ${choice}"
                ;;
        esac
    done
}

print_help() {
    cat <<EOF
用法: grok2api [命令]  或  sudo bash install.sh [命令]

可用命令:
  (无参数)    首次运行时进入安装向导；已安装时打开交互式运维面板
  install     运行交互式安装/重新配置向导 (保留已有加密密钥)
  status      查看容器运行状态、监听端口与访问地址
  update      备份配置并拉取最新镜像滚动升级
  start       启动服务
  stop        停止服务
  restart     重启服务并执行健康探活
  logs        实时查看容器日志 (Ctrl+C 退出)
  config      修改端口、镜像源、secureCookies 或编辑 config.yaml
  backup      将配置文件与容器数据库打包备份至 backups/ 目录
  uninstall   停止并卸载服务 (支持保留数据或彻底清除)
  help        显示本帮助说明

环境变量 (支持无人值守安装，如 NON_INTERACTIVE=1 PORT=8000 bash install.sh install):
  NON_INTERACTIVE=1    全程使用默认值静默安装
  INSTALL_DIR          指定安装目录 (默认: /opt/grok2api)
  PORT                 指定宿主机端口 (默认: 8000)
  ADMIN_USER           指定初始管理员账号 (默认: admin)
  ADMIN_PASS           指定初始管理员密码 (留空则随机生成 16 位强密码)
  GROK2API_IMAGE       指定容器镜像地址 (默认: ghcr.io/chenyme/grok2api:latest)
EOF
}

# ----------------------------- 主入口分发 -------------------------------------
main() {
    local subcmd="${1:-}"
    load_meta

    case "${subcmd}" in
        "")
            if [[ -f "${INSTALL_DIR}/docker-compose.yml" && -f "${INSTALL_DIR}/config.yaml" ]]; then
                if [[ "${NON_INTERACTIVE:-0}" == "1" ]] || ! has_tty; then
                    cmd_status
                else
                    show_panel
                fi
            else
                run_install_wizard
            fi
            ;;
        install)   run_install_wizard ;;
        menu|panel) show_panel ;;
        status)    cmd_status ;;
        update|upgrade) cmd_update ;;
        start)     cmd_start ;;
        stop)      cmd_stop ;;
        restart)   cmd_restart ;;
        logs|log)  cmd_logs ;;
        config)    cmd_config_menu ;;
        backup)    cmd_backup ;;
        uninstall|remove) cmd_uninstall ;;
        -h|--help|help) print_help ;;
        *)
            err "未知子命令: ${subcmd}"
            print_help
            exit 1
            ;;
    esac
}

if [[ "${GROK2API_SOURCED_FOR_TEST:-0}" != "1" ]]; then
    main "$@"
fi
