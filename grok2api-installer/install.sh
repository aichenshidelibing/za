#!/usr/bin/env bash
# ==============================================================================
# grok2api Linux 交互式一键安装与日常运维脚本 v2 (Bash + Docker Compose + 扩展组件)
# 上游项目: https://github.com/chenyme/grok2api (Go + React 架构)
# 脚本仓库: https://github.com/aichenshidelibing/za/tree/main/grok2api-installer
#
# 核心功能:
#   1. 基础安装向导: 校验 root 与 amd64/arm64 架构，自动安装 curl/openssl/tar 与 Docker Compose v2
#   2. 国内外双模式: 支持海外直连与中国大陆镜像加速 (Docker 安装源 / GHCR 镜像加速 / GitHub Raw 加速)
#   3. 密钥幂等保护: 自动生成 jwtSecret 与 credentialEncryptionKey；重装/升级绝不覆盖已有密钥
#   4. 最小权限挂载: 适配官方容器非 root 用户 (UID/GID 10001)，config.yaml 设为 0:10001 (0640)
#   5. 增量扩展中心 (addons): 在基础版之上按需一键开启/关闭未默认启用的高级功能:
#      • qualityGuard + quality-guard Sidecar (自动补齐构建文件并开启后台实时出口质量监控)
#      • qualityGuard.requestRetry (思考模型丢推理/降智自动拦截与换号重试)
#      • Cloudflare WARP 本地 SOCKS5 落地容器 (warp profile -> socks5://warp:1080)
#      • Cloudflare Clearance 自动求解 (flaresolverr profile -> http://flaresolverr:8191)
#      • server.trustedProxies (Nginx/Caddy 反代真实客户端 IP 透传，自动拦截 0.0.0.0/0)
#      • runtimeStore Redis 切换 & Swagger 接口文档开关
#   6. 全局 grok2api 命令: 支持 status/update/addons/enable-quality-guard/self-update/backup 等子命令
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
QG_DOCKERFILE_RAW_URL="https://raw.githubusercontent.com/chenyme/grok2api/main/tools/egress-quality-guard/Dockerfile"
QG_SCRIPT_RAW_URL="https://raw.githubusercontent.com/chenyme/grok2api/main/tools/egress-quality-guard/quality_guard.py"
QG_ROTATOR_RAW_URL="https://raw.githubusercontent.com/chenyme/grok2api/main/tools/egress-quality-guard/session_rotator.py"

META_CONF="/etc/grok2api-installer.conf"
CLI_BIN="/usr/local/bin/grok2api"
CONTAINER_NAME="grok2api"
QG_CONTAINER_NAME="grok2api-egress-quality-guard"
WARP_CONTAINER_NAME="warp"
FLARESOLVERR_CONTAINER_NAME="flaresolverr"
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

# CSV Profiles 集合辅助函数 (用于管理 .env 中的 COMPOSE_PROFILES)
csv_has_item() {
    local csv="${1:-}"
    local target="$2"
    [[ ",${csv}," == *",${target},"* ]]
}

csv_add_item() {
    local csv="${1:-}"
    local item="$2"
    if csv_has_item "${csv}" "${item}"; then
        printf '%s' "${csv}"
    elif [[ -z "${csv}" ]]; then
        printf '%s' "${item}"
    else
        printf '%s,%s' "${csv}" "${item}"
    fi
}

csv_remove_item() {
    local csv="${1:-}"
    local target="$2"
    local out=""
    local part
    IFS=',' read -ra parts <<< "${csv}"
    for part in "${parts[@]}"; do
        part="$(trim_ws "${part}")"
        if [[ -n "${part}" && "${part}" != "${target}" ]]; then
            out="$( [[ -z "${out}" ]] && printf '%s' "${part}" || printf '%s,%s' "${out}" "${part}" )"
        fi
    done
    printf '%s' "${out}"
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
    local ignore_container="${2:-${CONTAINER_NAME}}"
    if command -v docker >/dev/null 2>&1; then
        local own_ports
        own_ports="$(docker ps --filter "name=^/${ignore_container}$" --format '{{.Ports}}' 2>/dev/null || true)"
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

# ----------------------------- 内置完整兜底模板 -------------------------------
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
    healthcheck:
      test: ["CMD", "wget", "-qO-", "http://127.0.0.1:8000/healthz"]
      interval: 30s
      timeout: 5s
      start_period: 15s
      retries: 3
    restart: unless-stopped
    init: true
    stop_grace_period: 30s
    security_opt:
      - no-new-privileges:true

  # ================================ WARP ================================
  # 如果出口 IP 不干净，可启用 warp profile 作为本地 SOCKS5 落地代理 (socks5://warp:1080)
  # warp:
  #   container_name: warp
  #   image: caomingjun/warp:latest
  #   profiles: ["warp"]
  #   restart: unless-stopped
  #   ports:
  #     - "127.0.0.1:1080:1080"
  #   environment:
  #     - WARP_SLEEP=2
  #   cap_add:
  #     - NET_ADMIN

  # ================================ CLOUDFLARE CLEARANCE ================================
  # FlareSolverr 仅在启用 flaresolverr profile 后启动。Grok2API 后台中将 Clearance 地址设为
  # http://flaresolverr:8191，并选择 flaresolverr 或 on_demand 模式后才会使用它。
  flaresolverr:
    container_name: flaresolverr
    image: ghcr.io/flaresolverr/flaresolverr:latest
    profiles: ["flaresolverr"]
    environment:
      LOG_LEVEL: info
      TZ: "${TZ:-Asia/Shanghai}"
    restart: unless-stopped

  # ================================ EGRESS QUALITY GUARD ================================
  egress-quality-guard:
    container_name: grok2api-egress-quality-guard
    profiles: ["quality-guard"]
    build:
      context: .
      dockerfile: tools/egress-quality-guard/Dockerfile
    environment:
      GROK2API_BASE_URL: ${GROK2API_BASE_URL:-http://grok2api:8000}
    depends_on:
      grok2api:
        condition: service_healthy
    volumes:
      - quality_guard_state:/var/lib/grok2api-quality-guard
    restart: "on-failure:5"
    init: true
    stop_grace_period: 30s
    security_opt:
      - no-new-privileges:true

volumes:
  grok2api-data:
  quality_guard_state:
EOF
}

write_fallback_qg_dockerfile() {
    local target="$1"
    cat > "${target}" <<'EOF'
FROM python:3.12-alpine

RUN addgroup -S -g 10001 quality-guard && \
    adduser -S -D -H -u 10001 -G quality-guard quality-guard && \
    mkdir -p /var/lib/grok2api-quality-guard && \
    chown -R quality-guard:quality-guard /var/lib/grok2api-quality-guard && \
    chmod 0700 /var/lib/grok2api-quality-guard

COPY tools/egress-quality-guard/quality_guard.py /usr/local/bin/grok2api-egress-quality-guard
RUN chmod 0755 /usr/local/bin/grok2api-egress-quality-guard

USER quality-guard
VOLUME ["/var/lib/grok2api-quality-guard"]
ENTRYPOINT ["/usr/local/bin/grok2api-egress-quality-guard"]
EOF
}

write_quality_guard_yaml_section() {
    local qg_enabled="${1:-false}"
    local rr_enabled="${2:-false}"
    local rr_autodisable="${3:-false}"
    cat <<EOF

# [按需启用] Grok Build 出口质量守护。配合 quality-guard Compose profile 使用。
qualityGuard:
  enabled: ${qg_enabled}
  model: "grok-4.6"
  mode: hybrid # passive | active | hybrid
  activeInterval: 30m
  passivePollInterval: 5s
  softTPS: 500
  hardTPS: 1000
  consecutiveSoft: 2
  consecutiveErrors: 2
  quarantineDuration: 5m
  noAccountBackoff: 5m
  minimumHealthyNodes: 3
  maxOutputTokens: 384
  failClosed: false
  minimumGenerationWindow: 1s
  rotationURL: ""
  rotationToken: ""
  rotationTimeout: 45s
  nodeIDs: []
  rotatableNodeIDs: []
  requestRetry:
    enabled: ${rr_enabled}
    maxAttempts: 6
    holdTimeout: 30s
    minOutputTokens: 8
    onExhausted: fail_closed # fail_open | fail_closed
    autoDisable: ${rr_autodisable}
    accountCooldown: 12h
    idleAccountCooldown: 15m
    minEncryptedBytes: 256
    encryptedBytesPerReasoningToken: 4
EOF
}

write_fallback_config_example() {
    local target="$1"
    cat > "${target}" <<'EOF'
server:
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
  jwtSecret: "replace-with-at-least-32-characters"
  credentialEncryptionKey: "replace-with-base64-key"

bootstrapAdmin:
  username: "admin"
  password: "replace-with-a-strong-password"

frontend:
  staticPath: "./frontend/dist"

database:
  driver: sqlite # sqlite | postgres
  sqlite:
    path: "./data/backend.db"
  postgres:
    dsn: "postgres://user:password@127.0.0.1:5432/grok2api?sslmode=disable"
    maxOpenConns: 50
    maxIdleConns: 10

runtimeStore:
  driver: memory # memory | redis
  redis:
    address: "127.0.0.1:6379"
    username: ""
    password: ""
    database: 0
    keyPrefix: "grok2api:"
    tls: false

deployment:
  replicas: 1
  instanceID: ""
  clusterID: "grok2api"
  sharedMedia: false

media:
  driver: local
  local:
    path: "./data/media"

routing:
  reasoningReplayEnabled: true
  reasoningReplayTTL: 1h
  reasoningReplayMaxEntries: 10240
  accountIsolatedConnections: false
  segmentedSelectorEnabled: true
  segmentedSelectorMinCandidates: 3000
  segmentedSelectorWindowSize: 64
  autoAssignMaxNodeShare: 0
  autoAssignMaxMigrationShare: 0

audit:
  bufferSize: 16384
  batchSize: 256
  flushInterval: 250ms
  commitDelay: 5ms
  retentionDays: 7
  ledgerMode: enforce # observe | enforce
  ledgerFailureThreshold: 1
  ledgerUnhealthyGrace: 10s
  ledgerQueueHighWatermarkPercent: 90
EOF
    write_quality_guard_yaml_section "false" "false" "false" >> "${target}"
}

fetch_or_fallback() {
    local raw_url="$1"
    local dest="$2"
    local fallback_fn="${3:-}"
    local final_url="${GH_PROXY_PREFIX}${raw_url}"

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local tmp_file="${TMP_DIR}/$(basename "${dest}").$$.$RANDOM.dl"

    if curl -fsSL --connect-timeout 8 --max-time 25 "${final_url}" -o "${tmp_file}" 2>/dev/null && [[ -s "${tmp_file}" ]]; then
        tr -d '\r' < "${tmp_file}" > "${dest}"
        ok "已从上游同步最新 $(basename "${dest}")"
        return 0
    fi

    if [[ -n "${fallback_fn}" ]]; then
        warn "无法从 ${final_url} 拉取文件，自动启用脚本内置标准模板: $(basename "${dest}")"
        "${fallback_fn}" "${dest}"
        return 0
    fi

    err "无法下载必需文件: ${final_url}"
    return 1
}

# ----------------------------- YAML 解析与安全渲染 ----------------------------
# 支持二级键 (extract_yaml_field file "qualityGuard" "enabled")
# 与三级键   (extract_yaml_sub_field file "qualityGuard" "requestRetry" "enabled")
extract_yaml_field() {
    local file="$1"
    local section="$2"
    local key="$3"

    [[ -f "${file}" ]] || return 0
    awk -v target_sec="${section}" -v target_key="${key}" '
        /^[^[:space:]#]+:/ {
            sec = $1
            sub(/:.*/, "", sec)
            subsec = ""
            next
        }
        sec == target_sec && /^[[:space:]]{2}[^[:space:]#]+:[[:space:]]*(#.*)?$/ {
            subsec = $1
            sub(/:.*/, "", subsec)
            next
        }
        sec == target_sec && subsec == "" && /^[[:space:]]{2}[^[:space:]#]+:/ && $1 == (target_key ":") {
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

extract_yaml_sub_field() {
    local file="$1"
    local section="$2"
    local sub_section="$3"
    local key="$4"

    [[ -f "${file}" ]] || return 0
    awk -v t_sec="${section}" -v t_sub="${sub_section}" -v t_key="${key}" '
        /^[^[:space:]#]+:/ {
            sec = $1
            sub(/:.*/, "", sec)
            subsec = ""
            next
        }
        sec == t_sec && /^[[:space:]]{2}[^[:space:]#]+:/ {
            k = $1
            sub(/:.*/, "", k)
            if ($0 ~ /^[[:space:]]{2}[^[:space:]#]+:[[:space:]]*(#.*)?$/) {
                subsec = k
                next
            } else {
                subsec = ""
            }
        }
        sec == t_sec && subsec == t_sub && /^[[:space:]]{4}[^[:space:]#]+:/ && $1 == (t_key ":") {
            line = $0
            sub(/^[[:space:]]*[^:]+:[[:space:]]*/, "", line)
            sub(/[[:space:]]*(#.*)?$/, "", line)
            gsub(/^["\x27]|["\x27]$/, "", line)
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

apply_config_permissions() {
    local cfg="$1"
    if chown "0:${CONTAINER_GID}" "${cfg}" 2>/dev/null; then
        chmod 0640 "${cfg}"
    else
        chmod 0644 "${cfg}"
    fi
}

render_config_yaml() {
    local template_file="$1"
    local output_file="$2"
    local jwt_secret="$3"
    local cred_key="$4"
    local admin_user="$5"
    local admin_pass="$6"
    local secure_cookies="$7"
    local qg_enabled="${8:-false}"
    local rr_enabled="${9:-false}"
    local rr_autodisable="${10:-false}"

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local rendered="${TMP_DIR}/config.rendered.yaml"

    JWT_VAL="$(yaml_escape_dq "${jwt_secret}")" \
    CRED_VAL="$(yaml_escape_dq "${cred_key}")" \
    USER_VAL="$(yaml_escape_dq "${admin_user}")" \
    PASS_VAL="$(yaml_escape_dq "${admin_pass}")" \
    SECURE_VAL="${secure_cookies}" \
    QG_VAL="${qg_enabled}" \
    RR_VAL="${rr_enabled}" \
    RR_AUTO_VAL="${rr_autodisable}" \
    awk '
        /^[^[:space:]#]+:/ {
            sec = $1
            sub(/:.*/, "", sec)
            subsec = ""
        }
        sec == "qualityGuard" && /^[[:space:]]{2}[^[:space:]#]+:[[:space:]]*(#.*)?$/ {
            subsec = $1
            sub(/:.*/, "", subsec)
        }
        sec == "secrets" && /^[[:space:]]{2}jwtSecret:/ {
            print "  jwtSecret: \"" ENVIRON["JWT_VAL"] "\""
            next
        }
        sec == "secrets" && /^[[:space:]]{2}credentialEncryptionKey:/ {
            print "  credentialEncryptionKey: \"" ENVIRON["CRED_VAL"] "\""
            next
        }
        sec == "bootstrapAdmin" && /^[[:space:]]{2}username:/ {
            print "  username: \"" ENVIRON["USER_VAL"] "\""
            next
        }
        sec == "bootstrapAdmin" && /^[[:space:]]{2}password:/ {
            print "  password: \"" ENVIRON["PASS_VAL"] "\""
            next
        }
        sec == "auth" && /^[[:space:]]{2}secureCookies:/ {
            print "  secureCookies: " ENVIRON["SECURE_VAL"]
            next
        }
        sec == "qualityGuard" && subsec == "" && /^[[:space:]]{2}enabled:/ {
            print "  enabled: " ENVIRON["QG_VAL"]
            next
        }
        sec == "qualityGuard" && subsec == "requestRetry" && /^[[:space:]]{4}enabled:/ {
            print "    enabled: " ENVIRON["RR_VAL"]
            next
        }
        sec == "qualityGuard" && subsec == "requestRetry" && /^[[:space:]]{4}autoDisable:/ {
            print "    autoDisable: " ENVIRON["RR_AUTO_VAL"]
            next
        }
        { print $0 }
    ' "${template_file}" > "${rendered}"

    if ! grep -q '^qualityGuard:' "${rendered}"; then
        write_quality_guard_yaml_section "${qg_enabled}" "${rr_enabled}" "${rr_autodisable}" >> "${rendered}"
    fi

    mv -f "${rendered}" "${output_file}"
    apply_config_permissions "${output_file}"
}

update_single_yaml_scalar() {
    local file="$1"
    local section="$2"
    local key="$3"
    local raw_val="$4"

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local tmp_out="${TMP_DIR}/config.scalar.yaml"

    RAW_VAL="${raw_val}" awk -v t_sec="${section}" -v t_key="${key}" '
        /^[^[:space:]#]+:/ {
            sec = $1
            sub(/:.*/, "", sec)
            subsec = ""
        }
        sec == t_sec && /^[[:space:]]{2}[^[:space:]#]+:[[:space:]]*(#.*)?$/ {
            k = $1
            sub(/:.*/, "", k)
            if (k != t_key) {
                subsec = k
            }
        }
        sec == t_sec && subsec == "" && /^[[:space:]]{2}[^[:space:]#]+:/ && $1 == (t_key ":") {
            print "  " t_key ": " ENVIRON["RAW_VAL"]
            next
        }
        { print $0 }
    ' "${file}" > "${tmp_out}"

    mv -f "${tmp_out}" "${file}"
    apply_config_permissions "${file}"
}

update_nested_yaml_scalar() {
    local file="$1"
    local section="$2"
    local sub_section="$3"
    local key="$4"
    local raw_val="$5"

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local tmp_out="${TMP_DIR}/config.nested.yaml"

    RAW_VAL="${raw_val}" awk -v t_sec="${section}" -v t_sub="${sub_section}" -v t_key="${key}" '
        /^[^[:space:]#]+:/ {
            sec = $1
            sub(/:.*/, "", sec)
            subsec = ""
        }
        sec == t_sec && /^[[:space:]]{2}[^[:space:]#]+:/ {
            k = $1
            sub(/:.*/, "", k)
            if ($0 ~ /^[[:space:]]{2}[^[:space:]#]+:[[:space:]]*(#.*)?$/) {
                subsec = k
                print $0
                next
            } else {
                subsec = ""
            }
        }
        sec == t_sec && subsec == t_sub && /^[[:space:]]{4}[^[:space:]#]+:/ && $1 == (t_key ":") {
            print "    " t_key ": " ENVIRON["RAW_VAL"]
            next
        }
        { print $0 }
    ' "${file}" > "${tmp_out}"

    mv -f "${tmp_out}" "${file}"
    apply_config_permissions "${file}"
}

ensure_quality_guard_section_in_yaml() {
    local cfg_file="$1"
    if ! grep -q '^qualityGuard:' "${cfg_file}"; then
        info "检测到旧版 config.yaml 缺少 qualityGuard 段落，正在自动补齐默认配置块..."
        write_quality_guard_yaml_section "false" "false" "false" >> "${cfg_file}"
        apply_config_permissions "${cfg_file}"
    fi
}

ensure_runtime_store_section_in_yaml() {
    local cfg_file="$1"
    if ! grep -q '^runtimeStore:' "${cfg_file}"; then
        cat >> "${cfg_file}" <<'EOF'

runtimeStore:
  driver: memory # memory | redis
  redis:
    address: "127.0.0.1:6379"
    username: ""
    password: ""
    database: 0
    keyPrefix: "grok2api:"
    tls: false
EOF
        apply_config_permissions "${cfg_file}"
    fi
}

update_trusted_proxies_yaml() {
    local cfg_file="$1"
    local csv_list="$2"

    # 转换逗号分隔 IP/CIDR 为行内 YAML 数组: ["127.0.0.1", "172.16.0.0/12"]
    local yaml_arr="[]"
    if [[ -n "${csv_list}" ]]; then
        local items=()
        local raw_item
        IFS=',' read -ra raw_arr <<< "${csv_list}"
        for raw_item in "${raw_arr[@]}"; do
            raw_item="$(trim_ws "${raw_item}")"
            [[ -z "${raw_item}" ]] && continue
            if [[ "${raw_item}" == "0.0.0.0/0" || "${raw_item}" == "::/0" || "${raw_item}" == "*" ]]; then
                err "禁止将 ${raw_item} 设为 trustedProxies (grok2api 会拒绝全通网段以防止伪造 X-Forwarded-For)！"
                return 1
            fi
            items+=("\"$(yaml_escape_dq "${raw_item}")\"")
        done
        if [[ ${#items[@]} -gt 0 ]]; then
            local joined=""
            local it
            for it in "${items[@]}"; do
                joined="$( [[ -z "${joined}" ]] && printf '%s' "${it}" || printf '%s, %s' "${joined}" "${it}" )"
            done
            yaml_arr="[${joined}]"
        fi
    fi

    # 如果原来是多行列表形式，也安全收敛为单行数组
    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local tmp_out="${TMP_DIR}/config.tp.yaml"
    TP_ARR="${yaml_arr}" awk '
        /^[^[:space:]#]+:/ {
            sec = $1
            sub(/:.*/, "", sec)
        }
        skip_tp_items == 1 {
            if ($0 ~ /^[[:space:]]{4}-[[:space:]]/) {
                next
            } else {
                skip_tp_items = 0
            }
        }
        sec == "server" && /^[[:space:]]{2}trustedProxies:/ {
            print "  trustedProxies: " ENVIRON["TP_ARR"]
            skip_tp_items = 1
            next
        }
        { print $0 }
    ' "${cfg_file}" > "${tmp_out}"

    mv -f "${tmp_out}" "${cfg_file}"
    apply_config_permissions "${cfg_file}"
}

write_env_file() {
    local env_file="$1"
    local port="$2"
    local image="$3"
    local tz="$4"
    local db_url="$5"
    local profiles="${6:-}"

    local safe_db_url="${db_url//\'/}"
    cat > "${env_file}" <<EOF
GROK2API_PORT=${port}
GROK2API_IMAGE='${image}'
TZ=${tz}
GROK2API_CONFIG=./config.yaml
GROK2API_DATABASE_URL='${safe_db_url}'
COMPOSE_PROFILES=${profiles}
EOF
    chmod 0600 "${env_file}"
}

update_env_profiles() {
    local env_file="$1"
    local new_profiles="$2"

    local port img tz db
    port="$(extract_env_field "${env_file}" "GROK2API_PORT")"
    img="$(extract_env_field "${env_file}" "GROK2API_IMAGE")"
    tz="$(extract_env_field "${env_file}" "TZ")"
    db="$(extract_env_field "${env_file}" "GROK2API_DATABASE_URL")"

    write_env_file "${env_file}" "${port:-8000}" "${img:-${DEFAULT_IMAGE}}" "${tz:-Asia/Shanghai}" "${db}" "${new_profiles}"
}

# ----------------------------- 扩展组件构建与编排保障 -------------------------
ensure_compose_has_quality_guard() {
    local compose_file="${INSTALL_DIR}/docker-compose.yml"
    if ! grep -q 'egress-quality-guard:' "${compose_file}" 2>/dev/null; then
        info "当前 docker-compose.yml 缺少 egress-quality-guard 服务定义，正在自动升级编排文件..."
        fetch_or_fallback "${COMPOSE_RAW_URL}" "${compose_file}" write_fallback_compose
        chmod 0644 "${compose_file}"
        local profiles
        profiles="$(extract_env_field "${INSTALL_DIR}/.env" "COMPOSE_PROFILES")"
        if csv_has_item "${profiles}" "flaresolverr"; then
            ensure_compose_has_flaresolverr
        fi
    fi
}

ensure_quality_guard_build_files() {
    local qg_dir="${INSTALL_DIR}/tools/egress-quality-guard"
    mkdir -p "${qg_dir}"
    chmod 0755 "${INSTALL_DIR}/tools" "${qg_dir}"

    fetch_or_fallback "${QG_DOCKERFILE_RAW_URL}" "${qg_dir}/Dockerfile" write_fallback_qg_dockerfile
    chmod 0644 "${qg_dir}/Dockerfile"

    if ! fetch_or_fallback "${QG_SCRIPT_RAW_URL}" "${qg_dir}/quality_guard.py" ""; then
        err "拉取 tools/egress-quality-guard/quality_guard.py 失败！"
        err "若服务器在国内无法连接 raw.githubusercontent.com，可在 grok2api config 中设置 GitHub 加速前缀后重试。"
        return 1
    fi
    chmod 0755 "${qg_dir}/quality_guard.py"

    # 可选同步 session_rotator.py (若上游 Dockerfile 或脚本依赖它时直接就绪)
    if fetch_or_fallback "${QG_ROTATOR_RAW_URL}" "${qg_dir}/session_rotator.py" "" 2>/dev/null; then
        chmod 0755 "${qg_dir}/session_rotator.py"
    fi
    ok "Quality Guard 构建上下文已就绪 (${qg_dir})"
}

quality_guard_image_name() {
    printf '%s-egress-quality-guard' "${COMPOSE_PROJECT_NAME:-grok2api}"
}

build_and_start_quality_guard() {
    if compose_cmd up -d --build egress-quality-guard; then
        return 0
    fi

    warn "Docker Compose 的 Buildx 版本不满足当前构建要求，正在切换兼容构建模式..."
    local image_name
    image_name="$(quality_guard_image_name)"
    if ! DOCKER_BUILDKIT=0 docker build \
        --tag "${image_name}" \
        --file "${INSTALL_DIR}/tools/egress-quality-guard/Dockerfile" \
        "${INSTALL_DIR}"; then
        err "Quality Guard 兼容构建仍然失败，请升级 Docker Buildx 至 0.17.0 或更高版本后重试。"
        return 1
    fi

    info "兼容镜像已构建，正在启动 egress-quality-guard..."
    compose_cmd up -d egress-quality-guard
}

ensure_compose_has_uncommented_warp() {
    local compose_file="${INSTALL_DIR}/docker-compose.yml"
    if grep -Eq '^[[:space:]]{2}warp:' "${compose_file}" 2>/dev/null; then
        return 0
    fi

    # 如果存在注释版的 warp 段落，将其解注；否则在 volumes: 之前插入标准 warp 服务定义
    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local tmp_c="${TMP_DIR}/compose.warp.yml"
    awk '
        /^volumes:/ && inserted == 0 {
            print "  warp:"
            print "    container_name: warp"
            print "    image: caomingjun/warp:latest"
            print "    profiles: [\"warp\"]"
            print "    restart: unless-stopped"
            print "    ports:"
            print "      - \"127.0.0.1:1080:1080\""
            print "    environment:"
            print "      - WARP_SLEEP=2"
            print "    cap_add:"
            print "      - NET_ADMIN"
            print ""
            inserted = 1
        }
        { print $0 }
    ' "${compose_file}" > "${tmp_c}"

    mv -f "${tmp_c}" "${compose_file}"
    chmod 0644 "${compose_file}"
    ok "已在 docker-compose.yml 中激活 warp (profiles: [\"warp\"]) 服务定义"
}

ensure_compose_has_flaresolverr() {
    local compose_file="${INSTALL_DIR}/docker-compose.yml"
    if grep -Eq '^[[:space:]]{2}flaresolverr:' "${compose_file}" 2>/dev/null; then
        return 0
    fi
    if ! grep -Eq '^services:[[:space:]]*$' "${compose_file}" 2>/dev/null; then
        err "无法在 ${compose_file} 中定位 Compose services 节点，未能补齐 FlareSolverr。"
        return 1
    fi

    info "当前 docker-compose.yml 缺少 FlareSolverr 服务定义，正在补齐 flaresolverr profile..."
    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local tmp_c="${TMP_DIR}/compose.flaresolverr.yml"
    awk '
        function print_flaresolverr() {
            print "  flaresolverr:"
            print "    container_name: flaresolverr"
            print "    image: ghcr.io/flaresolverr/flaresolverr:latest"
            print "    profiles: [\"flaresolverr\"]"
            print "    environment:"
            print "      LOG_LEVEL: info"
            print "      TZ: \"${TZ:-Asia/Shanghai}\""
            print "    restart: unless-stopped"
            print ""
        }
        /^services:/ { in_services = 1 }
        in_services == 1 && /^[^[:space:]][^:]*:/ && $0 !~ /^services:/ && inserted == 0 {
            print_flaresolverr()
            inserted = 1
        }
        { print $0 }
        END {
            if (in_services == 1 && inserted == 0) print_flaresolverr()
        }
    ' "${compose_file}" > "${tmp_c}"

    mv -f "${tmp_c}" "${compose_file}"
    chmod 0644 "${compose_file}"
    ok "已在 docker-compose.yml 中补齐 flaresolverr (profiles: [\"flaresolverr\"]) 服务定义"
}

# ----------------------------- 服务控制与健康探活 -----------------------------
compose_cmd() {
    docker compose --project-directory "${INSTALL_DIR}" -f "${INSTALL_DIR}/docker-compose.yml" "$@"
}

wait_for_healthy() {
    local port="$1"
    local max_wait=40
    local elapsed=0
    local code=""

    info "正在等待 grok2api 主服务就绪 (端口: ${port}，最长等待 ${max_wait}s)..."
    while (( elapsed < max_wait )); do
        local status
        status="$(docker inspect -f '{{.State.Status}}' "${CONTAINER_NAME}" 2>/dev/null || true)"
        if [[ "${status}" == "exited" || "${status}" == "dead" ]]; then
            err "容器异常退出 (状态: ${status})，最近 40 行日志如下："
            compose_cmd logs --tail=40 "${CONTAINER_NAME}" || true
            return 1
        fi

        code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${port}/readyz" 2>/dev/null || true)"
        if [[ "${code}" != "200" ]]; then
            code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
        fi
        if [[ "${code}" =~ ^[234][0-9][0-9]$ ]]; then
            ok "grok2api 主服务探活通过 (HTTP ${code})"
            local profiles
            profiles="$(extract_env_field "${INSTALL_DIR}/.env" "COMPOSE_PROFILES")"
            if csv_has_item "${profiles}" "quality-guard"; then
                local qg_state
                qg_state="$(docker inspect -f '{{.State.Status}}' "${QG_CONTAINER_NAME}" 2>/dev/null || echo "starting")"
                info "Quality Guard Sidecar 容器状态: ${qg_state}"
            fi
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

# ----------------------------- 注册与自更新全局命令 ---------------------------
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

sync_cli_if_from_local_file() {
    local src_path="${BASH_SOURCE[0]:-}"
    if [[ -n "${src_path}" && -f "${src_path}" ]]; then
        local real_src real_dst
        real_src="$(readlink -f "${src_path}" 2>/dev/null || echo "${src_path}")"
        real_dst="$(readlink -f "${CLI_BIN}" 2>/dev/null || echo "${CLI_BIN}")"
        if [[ "${real_src}" != "${real_dst}" ]]; then
            cp -f "${src_path}" "${CLI_BIN}"
            sed -i 's/\r$//' "${CLI_BIN}"
            chmod 0755 "${CLI_BIN}"
            ok "已自动同步最新管理脚本至全局命令: ${CLI_BIN}"
        fi
    fi
}

cmd_self_update() {
    require_root
    load_meta
    section "更新 grok2api 安装运维脚本自身"
    local dl_url="${GH_PROXY_PREFIX}${SCRIPT_RAW_URL}"
    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local new_bin="${TMP_DIR}/grok2api.new"

    if curl -fsSL --connect-timeout 8 --max-time 25 "${dl_url}" -o "${new_bin}" && [[ -s "${new_bin}" ]]; then
        sed -i 's/\r$//' "${new_bin}"
        if ! bash -n "${new_bin}" 2>/dev/null; then
            err "下载的新脚本未通过 bash -n 语法校验 (可能被加速代理返回了异常页面)，已放弃覆盖。"
            return 1
        fi
        cp -f "${new_bin}" "${CLI_BIN}"
        chmod 0755 "${CLI_BIN}"
        ok "全局命令 ${CLI_BIN} 已更新至最新版本！"
    else
        err "从 ${dl_url} 下载最新脚本失败，请检查网络连接或 GitHub 加速前缀设置。"
        return 1
    fi
}

# ----------------------------- 增量开关 Quality Guard -------------------------
enable_quality_guard_action() {
    local ask_retry="${1:-1}"
    ensure_installed
    sync_cli_if_from_local_file

    local cfg_file="${INSTALL_DIR}/config.yaml"
    local env_file="${INSTALL_DIR}/.env"
    local backup_cfg="${cfg_file}.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "${cfg_file}" "${backup_cfg}"
    chmod 0600 "${backup_cfg}"

    ensure_compose_has_quality_guard
    ensure_quality_guard_build_files
    ensure_quality_guard_section_in_yaml "${cfg_file}"

    update_single_yaml_scalar "${cfg_file}" "qualityGuard" "enabled" "true"

    if [[ "${ask_retry}" == "1" ]]; then
        local cur_mode cur_min_nodes cur_rr
        cur_mode="$(extract_yaml_field "${cfg_file}" "qualityGuard" "mode")"
        cur_min_nodes="$(extract_yaml_field "${cfg_file}" "qualityGuard" "minimumHealthyNodes")"
        cur_rr="$(extract_yaml_sub_field "${cfg_file}" "qualityGuard" "requestRetry" "enabled")"

        echo -e "\n${YELLOW}[出口代理提示]${NC} qualityGuard 容器通过 Docker 内网访问 http://grok2api:8000，无需额外给容器配代理。"
        echo -e "  如果你只在后台配置了 ${BOLD}1~2 个出口代理节点${NC}，建议把 minimumHealthyNodes 设为 ${CYAN}1${NC}（官方默认 3），"
        echo -e "  并保持 failClosed: false，避免节点数低于保护下限时拒绝触发隔离或误熔断。"

        local qg_mode="" qg_min_nodes=""
        prompt_read "Quality Guard 探测模式 (hybrid=被动+主动推荐 / passive / active)" "${cur_mode:-hybrid}" qg_mode
        prompt_read "最低健康节点保护数 minimumHealthyNodes (1-2个代理建议填 1，3个及以上填 3)" "${cur_min_nodes:-1}" qg_min_nodes
        if [[ "${qg_min_nodes}" =~ ^[0-9]+$ ]] && (( qg_min_nodes >= 1 )); then
            update_single_yaml_scalar "${cfg_file}" "qualityGuard" "minimumHealthyNodes" "${qg_min_nodes}"
        fi
        if [[ -n "${qg_mode}" ]]; then
            update_single_yaml_scalar "${cfg_file}" "qualityGuard" "mode" "${qg_mode}"
        fi

        if prompt_yn "是否同步开启思考模型防降智/丢推理自动换号重试 (qualityGuard.requestRetry)？" "$( [[ "${cur_rr}" == "true" ]] && echo "Y" || echo "Y" )"; then
            update_nested_yaml_scalar "${cfg_file}" "qualityGuard" "requestRetry" "enabled" "true"
            if prompt_yn "是否在首次确认丢推理/严重降速时立即自动停用问题账号 (autoDisable)？" "N"; then
                update_nested_yaml_scalar "${cfg_file}" "qualityGuard" "requestRetry" "autoDisable" "true"
            fi
        fi
    fi

    local cur_profiles next_profiles
    cur_profiles="$(extract_env_field "${env_file}" "COMPOSE_PROFILES")"
    next_profiles="$(csv_add_item "${cur_profiles}" "quality-guard")"
    update_env_profiles "${env_file}" "${next_profiles}"

    local port
    port="$(extract_env_field "${env_file}" "GROK2API_PORT")"

    info "正在重建/重启主程序以加载新配置并生成内部探测凭证 (bootstrap.json)..."
    compose_cmd up -d --force-recreate "${CONTAINER_NAME}"
    wait_for_healthy "${port:-8000}"

    info "正在构建并启动 egress-quality-guard Sidecar 容器..."
    build_and_start_quality_guard
    sleep 2

    local qg_state
    qg_state="$(docker inspect -f '{{.State.Status}}' "${QG_CONTAINER_NAME}" 2>/dev/null || echo "unknown")"
    if [[ "${qg_state}" == "running" ]]; then
        ok "Quality Guard 已成功开启并运行中！现在刷新管理后台即可看到实时探测状态。"
    else
        warn "egress-quality-guard 当前状态: ${qg_state}，最近 25 行日志如下："
        compose_cmd logs --tail=25 egress-quality-guard || true
    fi
}

disable_quality_guard_action() {
    ensure_installed
    local cfg_file="${INSTALL_DIR}/config.yaml"
    local env_file="${INSTALL_DIR}/.env"

    ensure_quality_guard_section_in_yaml "${cfg_file}"
    update_single_yaml_scalar "${cfg_file}" "qualityGuard" "enabled" "false"

    local cur_profiles next_profiles
    cur_profiles="$(extract_env_field "${env_file}" "COMPOSE_PROFILES")"
    next_profiles="$(csv_remove_item "${cur_profiles}" "quality-guard")"
    update_env_profiles "${env_file}" "${next_profiles}"

    docker rm -f "${QG_CONTAINER_NAME}" >/dev/null 2>&1 || true
    compose_cmd restart "${CONTAINER_NAME}" || compose_cmd up -d

    local port
    port="$(extract_env_field "${env_file}" "GROK2API_PORT")"
    wait_for_healthy "${port:-8000}"
    ok "Quality Guard 及 Sidecar 容器已关闭。"
}

# ----------------------------- 扩展组件中心 (addons) --------------------------
cmd_addons() {
    require_root
    ensure_installed
    sync_cli_if_from_local_file

    while true; do
        local cfg_file="${INSTALL_DIR}/config.yaml"
        local env_file="${INSTALL_DIR}/.env"
        ensure_quality_guard_section_in_yaml "${cfg_file}"
        ensure_runtime_store_section_in_yaml "${cfg_file}"

        local profiles qg_cfg qg_running clearance_running rr_cfg rr_auto tp_val rs_driver sw_val db_url sec_val
        profiles="$(extract_env_field "${env_file}" "COMPOSE_PROFILES")"
        qg_cfg="$(extract_yaml_field "${cfg_file}" "qualityGuard" "enabled")"
        qg_running="$(docker inspect -f '{{.State.Running}}' "${QG_CONTAINER_NAME}" 2>/dev/null || echo "false")"
        clearance_running="$(docker inspect -f '{{.State.Running}}' "${FLARESOLVERR_CONTAINER_NAME}" 2>/dev/null || echo "false")"
        rr_cfg="$(extract_yaml_sub_field "${cfg_file}" "qualityGuard" "requestRetry" "enabled")"
        rr_auto="$(extract_yaml_sub_field "${cfg_file}" "qualityGuard" "requestRetry" "autoDisable")"
        tp_val="$(extract_yaml_field "${cfg_file}" "server" "trustedProxies")"
        rs_driver="$(extract_yaml_field "${cfg_file}" "runtimeStore" "driver")"
        sw_val="$(extract_yaml_field "${cfg_file}" "server" "swaggerEnabled")"
        db_url="$(extract_env_field "${env_file}" "GROK2API_DATABASE_URL")"
        sec_val="$(extract_yaml_field "${cfg_file}" "auth" "secureCookies")"

        local qg_badge="${YELLOW}未启用${NC}"
        if [[ "${qg_cfg}" == "true" && "${qg_running}" == "true" ]]; then
            qg_badge="${GREEN}已开启 (Sidecar 运行中)${NC}"
        elif [[ "${qg_cfg}" == "true" ]] && csv_has_item "${profiles}" "quality-guard"; then
            qg_badge="${YELLOW}已配置但 Sidecar 未运行 (可重新拉起)${NC}"
        elif [[ "${qg_cfg}" == "true" ]]; then
            qg_badge="${YELLOW}仅 YAML 开启，Sidecar 未启动${NC}"
        fi

        local rr_badge="${YELLOW}关闭${NC}"
        if [[ "${rr_cfg}" == "true" || "${rr_auto}" == "true" ]]; then
            rr_badge="${GREEN}已开启 (enabled=${rr_cfg:-false}, autoDisable=${rr_auto:-false})${NC}"
        fi

        local warp_badge="${YELLOW}未启用${NC}"
        if csv_has_item "${profiles}" "warp"; then
            warp_badge="${GREEN}已开启 (socks5://warp:1080)${NC}"
        fi

        local clearance_badge="${YELLOW}未启用${NC}"
        if csv_has_item "${profiles}" "flaresolverr" && [[ "${clearance_running}" == "true" ]]; then
            clearance_badge="${GREEN}已开启 (http://flaresolverr:8191)${NC}"
        elif csv_has_item "${profiles}" "flaresolverr"; then
            clearance_badge="${YELLOW}已配置但容器未运行${NC}"
        fi

        local pg_badge="${YELLOW}未启用 (当前 SQLite)${NC}"
        if [[ -n "${db_url}" ]]; then
            pg_badge="${GREEN}已开启 (PostgreSQL)${NC}"
        fi

        section "扩展组件与未默认启用功能巡检 (在基础版上增量开关)"
        echo -e "  ${CYAN}1)${NC} 出口质量守卫 (qualityGuard + quality-guard 容器)  [${qg_badge}]"
        echo -e "  ${CYAN}2)${NC} 思考模型防降智/丢推理自动重试 (requestRetry)      [${rr_badge}]"
        echo -e "  ${CYAN}3)${NC} Cloudflare WARP 容器落地代理 (warp profile)       [${warp_badge}]"
        echo -e "  ${CYAN}4)${NC} 反向代理真实 IP 透传 (server.trustedProxies)      [当前: ${CYAN}${tp_val:-[]}${NC}]"
        echo -e "  ${CYAN}5)${NC} 运行时存储驱动切换 (runtimeStore: memory/redis)   [当前: ${CYAN}${rs_driver:-memory}${NC}]"
        echo -e "  ${CYAN}6)${NC} Swagger 在线调试文档开关 (server.swaggerEnabled)  [当前: ${CYAN}${sw_val:-false}${NC}]"
        echo -e "  ${CYAN}7)${NC} 外部 PostgreSQL 数据库 (GROK2API_DATABASE_URL)    [${pg_badge}]"
        echo -e "  ${CYAN}8)${NC} HTTPS 反代登录 Cookie 保护 (auth.secureCookies)   [当前: ${CYAN}${sec_val:-false}${NC}]"
        echo -e "  ${CYAN}9)${NC} Cloudflare Clearance 自动求解 (FlareSolverr)     [${clearance_badge}]"
        echo -e "  ${CYAN}0)${NC} 返回上级菜单"
        echo -e "${CYAN}${BOLD}============================================================${NC}"

        local pick=""
        prompt_read "请选择要开启/调整的功能项 [0-9]" "0" pick
        case "${pick}" in
            1)
                if [[ "${qg_cfg}" == "true" ]] && csv_has_item "${profiles}" "quality-guard"; then
                    if prompt_yn "Quality Guard 当前已开启，是否关闭它？" "N"; then
                        disable_quality_guard_action
                    else
                        info "重新同步并重启 Quality Guard ..."
                        enable_quality_guard_action "0"
                    fi
                else
                    enable_quality_guard_action "1"
                fi
                ;;
            2)
                if [[ "${rr_cfg}" == "true" || "${rr_auto}" == "true" ]]; then
                    if prompt_yn "是否关闭思考模型丢推理自动拦截与重试 (requestRetry)？" "Y"; then
                        update_nested_yaml_scalar "${cfg_file}" "qualityGuard" "requestRetry" "enabled" "false"
                        update_nested_yaml_scalar "${cfg_file}" "qualityGuard" "requestRetry" "autoDisable" "false"
                        cmd_restart
                        ok "requestRetry 已关闭"
                    fi
                else
                    update_nested_yaml_scalar "${cfg_file}" "qualityGuard" "requestRetry" "enabled" "true"
                    if prompt_yn "是否在首次命中丢推理/严重降速时自动禁用问题账号 (autoDisable)？" "N"; then
                        update_nested_yaml_scalar "${cfg_file}" "qualityGuard" "requestRetry" "autoDisable" "true"
                    else
                        update_nested_yaml_scalar "${cfg_file}" "qualityGuard" "requestRetry" "autoDisable" "false"
                    fi
                    cmd_restart
                    ok "requestRetry 已开启并生效"
                fi
                ;;
            3)
                if csv_has_item "${profiles}" "warp"; then
                    if prompt_yn "是否停止并关闭 Cloudflare WARP 容器出口代理？" "Y"; then
                        local np
                        np="$(csv_remove_item "${profiles}" "warp")"
                        update_env_profiles "${env_file}" "${np}"
                        docker rm -f "${WARP_CONTAINER_NAME}" >/dev/null 2>&1 || true
                        ok "WARP 容器已停止移除（请记得在 Web 后台移除 socks5://warp:1080 出口节点）。"
                    fi
                else
                    ensure_compose_has_uncommented_warp
                    local np
                    np="$(csv_add_item "${profiles}" "warp")"
                    update_env_profiles "${env_file}" "${np}"
                    compose_cmd up -d
                    ok "WARP 容器已启动！请在 Web 后台「出口代理」中添加节点: socks5://warp:1080"
                fi
                ;;
            4)
                echo -e "说明: 若前面套了 Nginx / Caddy 反代，请填入反代 IP 或 Docker 网段 (逗号分隔，例如 127.0.0.1, 172.16.0.0/12)。"
                echo -e "      留空则清空为 []；严禁填 0.0.0.0/0。"
                local tp_input=""
                prompt_read "请输入可信反向代理列表 (留空重置为 [])" "" tp_input
                if update_trusted_proxies_yaml "${cfg_file}" "${tp_input}"; then
                    cmd_restart
                    ok "server.trustedProxies 已更新"
                fi
                ;;
            5)
                if [[ "${rs_driver}" == "redis" ]]; then
                    if prompt_yn "当前使用 Redis，是否切回单机内存模式 (memory)？" "Y"; then
                        update_single_yaml_scalar "${cfg_file}" "runtimeStore" "driver" "memory"
                        cmd_restart
                        ok "runtimeStore 已切回 memory"
                    fi
                else
                    local r_addr="" r_pass="" r_tls="false"
                    prompt_read "请输入 Redis 地址 (host:port)" "127.0.0.1:6379" r_addr
                    prompt_read "请输入 Redis 密码 (无密码直接回车)" "" r_pass
                    if prompt_yn "Redis 是否启用了 TLS？" "N"; then
                        r_tls="true"
                    fi
                    update_single_yaml_scalar "${cfg_file}" "runtimeStore" "driver" "redis"
                    update_nested_yaml_scalar "${cfg_file}" "runtimeStore" "redis" "address" "\"$(yaml_escape_dq "${r_addr}")\""
                    update_nested_yaml_scalar "${cfg_file}" "runtimeStore" "redis" "password" "\"$(yaml_escape_dq "${r_pass}")\""
                    update_nested_yaml_scalar "${cfg_file}" "runtimeStore" "redis" "tls" "${r_tls}"
                    cmd_restart
                    ok "runtimeStore 已切换至 Redis (${r_addr})"
                fi
                ;;
            6)
                local next_sw="true"
                [[ "${sw_val}" == "true" ]] && next_sw="false"
                update_single_yaml_scalar "${cfg_file}" "server" "swaggerEnabled" "${next_sw}"
                cmd_restart
                ok "server.swaggerEnabled 已切换为 ${next_sw}"
                ;;
            7)
                local cur_port cur_img cur_tz
                cur_port="$(extract_env_field "${env_file}" "GROK2API_PORT")"
                cur_img="$(extract_env_field "${env_file}" "GROK2API_IMAGE")"
                cur_tz="$(extract_env_field "${env_file}" "TZ")"
                if [[ -n "${db_url}" ]]; then
                    if prompt_yn "当前已启用外部 PostgreSQL，是否切回单机内置 SQLite？" "N"; then
                        write_env_file "${env_file}" "${cur_port:-8000}" "${cur_img:-${DEFAULT_IMAGE}}" "${cur_tz:-Asia/Shanghai}" "" "${profiles}"
                        compose_cmd up -d
                        wait_for_healthy "${cur_port:-8000}"
                        ok "已切回 SQLite 单机模式"
                    fi
                else
                    local new_dsn=""
                    while true; do
                        prompt_read "请输入 PostgreSQL 连接串 (postgres://user:pass@host:5432/db?sslmode=disable，留空取消)" "" new_dsn
                        [[ -z "${new_dsn}" ]] && break
                        if validate_postgres_dsn "${new_dsn}"; then
                            write_env_file "${env_file}" "${cur_port:-8000}" "${cur_img:-${DEFAULT_IMAGE}}" "${cur_tz:-Asia/Shanghai}" "${new_dsn}" "${profiles}"
                            compose_cmd up -d
                            wait_for_healthy "${cur_port:-8000}"
                            ok "外部 PostgreSQL 已启用"
                            break
                        fi
                    done
                fi
                ;;
            8)
                local next_sec="true"
                [[ "${sec_val}" == "true" ]] && next_sec="false"
                update_single_yaml_scalar "${cfg_file}" "auth" "secureCookies" "${next_sec}"
                cmd_restart
                ok "auth.secureCookies 已切换为 ${next_sec}"
                ;;
            9)
                if csv_has_item "${profiles}" "flaresolverr"; then
                    if prompt_yn "是否停止并关闭 FlareSolverr？已有的 cf_clearance Cookie 不会被脚本读取或删除。" "Y"; then
                        local np
                        np="$(csv_remove_item "${profiles}" "flaresolverr")"
                        update_env_profiles "${env_file}" "${np}"
                        docker rm -f "${FLARESOLVERR_CONTAINER_NAME}" >/dev/null 2>&1 || true
                        ok "FlareSolverr 已停止。"
                    fi
                else
                    ensure_compose_has_flaresolverr
                    local np
                    np="$(csv_add_item "${profiles}" "flaresolverr")"
                    update_env_profiles "${env_file}" "${np}"
                    compose_cmd up -d "${FLARESOLVERR_CONTAINER_NAME}"
                    sleep 2
                    local cf_state
                    cf_state="$(docker inspect -f '{{.State.Status}}' "${FLARESOLVERR_CONTAINER_NAME}" 2>/dev/null || echo "unknown")"
                    if [[ "${cf_state}" == "running" ]]; then
                        ok "FlareSolverr 已启动。请在 Grok2API 后台设置 Clearance 地址 http://flaresolverr:8191，并选择 flaresolverr 或 on_demand 模式。"
                    else
                        warn "FlareSolverr 当前状态: ${cf_state}，可执行 grok2api logs 或 docker compose logs flaresolverr 检查。"
                    fi
                fi
                ;;
            0|"")
                return 0
                ;;
            *)
                warn "无效选项: ${pick}"
                ;;
        esac
    done
}

# ----------------------------- 核心流程 1: 安装向导 ---------------------------
run_install_wizard() {
    require_root
    load_meta
    section "grok2api 一键安装向导 (基础版 + 可选扩展增强)"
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

    local prev_port prev_img prev_tz prev_db prev_profiles
    prev_port="$(extract_env_field "${env_file}" "GROK2API_PORT")"
    prev_img="$(extract_env_field "${env_file}" "GROK2API_IMAGE")"
    prev_tz="$(extract_env_field "${env_file}" "TZ")"
    prev_db="$(extract_env_field "${env_file}" "GROK2API_DATABASE_URL")"
    prev_profiles="$(extract_env_field "${env_file}" "COMPOSE_PROFILES")"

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

    # 7. 可选增强组件 (在基础版之上按需开启)
    echo -e "\n--- 可选增强组件 (安装后也可随时用 grok2api addons 开启/关闭) ---"
    local prev_qg prev_rr prev_rr_auto
    prev_qg="$(extract_yaml_field "${cfg_file}" "qualityGuard" "enabled")"
    prev_rr="$(extract_yaml_sub_field "${cfg_file}" "qualityGuard" "requestRetry" "enabled")"
    prev_rr_auto="$(extract_yaml_sub_field "${cfg_file}" "qualityGuard" "requestRetry" "autoDisable")"

    local qg_enabled="false"
    local rr_enabled="${prev_rr:-false}"
    local rr_autodisable="${prev_rr_auto:-false}"
    local profiles_val="${prev_profiles}"

    local default_qg_yn="Y"
    [[ "${ENABLE_QUALITY_GUARD:-}" == "0" ]] && default_qg_yn="N"
    if [[ -n "${prev_qg}" ]]; then
        [[ "${prev_qg}" == "true" ]] && default_qg_yn="Y" || default_qg_yn="N"
    fi

    if prompt_yn "是否开启 Quality Guard 出口质量守卫 (启动 quality-guard profile 在后台显示实时状态)？" "${default_qg_yn}"; then
        qg_enabled="true"
        profiles_val="$(csv_add_item "${profiles_val}" "quality-guard")"
        if prompt_yn "是否同步开启思考模型防降智/丢推理自动换号重试 (qualityGuard.requestRetry)？" "$( [[ "${rr_enabled}" == "true" ]] && echo "Y" || echo "Y" )"; then
            rr_enabled="true"
        else
            rr_enabled="false"
        fi
    else
        qg_enabled="false"
        profiles_val="$(csv_remove_item "${profiles_val}" "quality-guard")"
    fi

    local clearance_enabled="false"
    local default_clearance_yn="N"
    if csv_has_item "${prev_profiles}" "flaresolverr"; then
        default_clearance_yn="Y"
    fi
    if prompt_yn "是否启用 Cloudflare Clearance 自动求解组件 FlareSolverr？(后台 Clearance 地址使用 http://flaresolverr:8191)" "${default_clearance_yn}"; then
        clearance_enabled="true"
        profiles_val="$(csv_add_item "${profiles_val}" "flaresolverr")"
    else
        profiles_val="$(csv_remove_item "${profiles_val}" "flaresolverr")"
    fi

    # 8. 密钥与初始管理员幂等处理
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

    # 9. 获取模板并渲染文件
    section "生成编排与安全配置文件"
    fetch_or_fallback "${COMPOSE_RAW_URL}" "${compose_file}" write_fallback_compose
    chmod 0644 "${compose_file}"

    if [[ "${qg_enabled}" == "true" ]]; then
        ensure_compose_has_quality_guard
        if ! ensure_quality_guard_build_files; then
            warn "Quality Guard 构建文件未能下载，本次先降级启动基础版服务，稍后可通过 grok2api addons 重新开启。"
            qg_enabled="false"
            profiles_val="$(csv_remove_item "${profiles_val}" "quality-guard")"
        fi
    fi

    if [[ "${clearance_enabled}" == "true" ]]; then
        ensure_compose_has_flaresolverr
    fi

    TMP_DIR="${TMP_DIR:-$(mktemp -d)}"
    local cfg_tpl="${TMP_DIR}/config.example.yaml"
    fetch_or_fallback "${CONFIG_EXAMPLE_RAW_URL}" "${cfg_tpl}" write_fallback_config_example

    render_config_yaml "${cfg_tpl}" "${cfg_file}" "${jwt_secret}" "${cred_key}" "${admin_user}" "${admin_pass}" "${secure_cookies}" "${qg_enabled}" "${rr_enabled}" "${rr_autodisable}"
    write_env_file "${env_file}" "${port_val}" "${image_val}" "${tz_val}" "${db_url}" "${profiles_val}"
    save_meta
    ok "配置文件已生成: ${cfg_file} (权限 0640) 与 ${env_file} (权限 0600)"

    # 10. 拉取镜像并启动容器
    section "拉取/构建容器镜像并启动服务"
    compose_cmd pull "${CONTAINER_NAME}"
    if csv_has_item "${profiles_val}" "quality-guard"; then
        if docker inspect "${CONTAINER_NAME}" >/dev/null 2>&1; then
            compose_cmd restart "${CONTAINER_NAME}" || true
        fi
        compose_cmd up -d "${CONTAINER_NAME}"
        if csv_has_item "${profiles_val}" "flaresolverr"; then
            compose_cmd up -d "${FLARESOLVERR_CONTAINER_NAME}"
        fi
        build_and_start_quality_guard
    else
        compose_cmd up -d
    fi

    # 11. 注册全局 CLI 与防火墙检测
    register_cli
    check_firewall_hint "${port_val}"

    # 12. 健康检查与交付输出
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
    echo -e "  已启用扩展容器 : ${profiles_val:-无 (纯基础版)}"
    if csv_has_item "${profiles_val}" "flaresolverr"; then
        echo -e "  Clearance 服务 : ${GREEN}FlareSolverr 已启用${NC}，后台地址填写 ${CYAN}http://flaresolverr:8191${NC}，模式选择 flaresolverr 或 on_demand"
    fi
    echo -e "  日常运维命令   : 任意目录输入 ${CYAN}${BOLD}grok2api${NC} 打开面板 (扩展开关: ${CYAN}grok2api addons${NC})"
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

    local port img db_url secure_val profiles qg_cfg rr_cfg clearance_state server_ip
    port="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_PORT")"
    img="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_IMAGE")"
    db_url="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_DATABASE_URL")"
    profiles="$(extract_env_field "${INSTALL_DIR}/.env" "COMPOSE_PROFILES")"
    secure_val="$(extract_yaml_field "${INSTALL_DIR}/config.yaml" "auth" "secureCookies")"
    qg_cfg="$(extract_yaml_field "${INSTALL_DIR}/config.yaml" "qualityGuard" "enabled")"
    rr_cfg="$(extract_yaml_sub_field "${INSTALL_DIR}/config.yaml" "qualityGuard" "requestRetry" "enabled")"
    clearance_state="$(docker inspect -f '{{.State.Status}}' "${FLARESOLVERR_CONTAINER_NAME}" 2>/dev/null || echo "未创建")"
    server_ip="$(detect_server_ip)"

    compose_cmd ps || true
    echo ""
    echo -e "  工作目录       : ${INSTALL_DIR}"
    echo -e "  使用镜像       : ${img:-${DEFAULT_IMAGE}}"
    echo -e "  监听端口       : ${port:-8000}"
    echo -e "  访问地址       : ${CYAN}http://${server_ip}:${port:-8000}${NC}"
    echo -e "  数据库模式     : $( [[ -n "${db_url}" ]] && echo "PostgreSQL" || echo "SQLite (内置卷)" )"
    echo -e "  secureCookies  : ${secure_val:-false}"
    echo -e "  Quality Guard  : ${qg_cfg:-false} (激活 Profiles: ${profiles:-无})"
    echo -e "  requestRetry   : ${rr_cfg:-false}"
    echo -e "  cf_clearance   : FlareSolverr ${clearance_state} (地址: http://flaresolverr:8191，需在后台选择 flaresolverr/on_demand)"
}

cmd_update() {
    require_root
    ensure_installed
    section "更新 grok2api 与已启用扩展组件至最新版本"

    local backup_cfg="${INSTALL_DIR}/config.yaml.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "${INSTALL_DIR}/config.yaml" "${backup_cfg}"
    chmod 0600 "${backup_cfg}"
    info "更新前已备份配置文件: ${backup_cfg}"

    local profiles
    profiles="$(extract_env_field "${INSTALL_DIR}/.env" "COMPOSE_PROFILES")"

    if csv_has_item "${profiles}" "flaresolverr"; then
        ensure_compose_has_flaresolverr
    fi

    info "正在拉取最新主程序镜像 (全程保留现有密钥与数据卷)..."
    compose_cmd pull "${CONTAINER_NAME}"

    if csv_has_item "${profiles}" "flaresolverr"; then
        info "正在拉取 FlareSolverr 最新镜像..."
        compose_cmd pull "${FLARESOLVERR_CONTAINER_NAME}" || warn "FlareSolverr 镜像拉取失败，主服务仍会继续升级。"
    fi

    if csv_has_item "${profiles}" "quality-guard"; then
        info "同步更新 tools/egress-quality-guard 脚本并重新构建 Sidecar..."
        ensure_quality_guard_build_files || true
        compose_cmd up -d "${CONTAINER_NAME}"
        if csv_has_item "${profiles}" "flaresolverr"; then
            compose_cmd up -d "${FLARESOLVERR_CONTAINER_NAME}"
        fi
        build_and_start_quality_guard
    else
        compose_cmd up -d
    fi

    if csv_has_item "${profiles}" "flaresolverr"; then
        local clearance_state
        clearance_state="$(docker inspect -f '{{.State.Status}}' "${FLARESOLVERR_CONTAINER_NAME}" 2>/dev/null || echo "unknown")"
        if [[ "${clearance_state}" != "running" ]]; then
            warn "FlareSolverr 升级后状态为 ${clearance_state}，可执行 docker compose logs flaresolverr 检查。"
        fi
    fi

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
    local profiles
    profiles="$(extract_env_field "${INSTALL_DIR}/.env" "COMPOSE_PROFILES")"
    if csv_has_item "${profiles}" "flaresolverr"; then
        ensure_compose_has_flaresolverr
    fi
    if csv_has_item "${profiles}" "quality-guard"; then
        compose_cmd up -d "${CONTAINER_NAME}"
        if csv_has_item "${profiles}" "flaresolverr"; then
            compose_cmd up -d "${FLARESOLVERR_CONTAINER_NAME}"
        fi
        build_and_start_quality_guard
    else
        compose_cmd up -d
    fi
    local port
    port="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_PORT")"
    wait_for_healthy "${port:-8000}"
}

cmd_stop() {
    require_root
    ensure_installed
    compose_cmd stop
    ok "grok2api 及已启用的附属容器已停止"
}

cmd_restart() {
    require_root
    ensure_installed
    local profiles
    profiles="$(extract_env_field "${INSTALL_DIR}/.env" "COMPOSE_PROFILES")"
    if csv_has_item "${profiles}" "flaresolverr"; then
        ensure_compose_has_flaresolverr
    fi
    compose_cmd restart
    local port
    port="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_PORT")"
    wait_for_healthy "${port:-8000}"
}

cmd_logs() {
    require_root
    ensure_installed
    info "正在输出实时日志 (包含主程序及已开启的 Sidecar，按 Ctrl+C 退出查看)..."
    compose_cmd logs -f --tail=100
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
    section "修改基础运行参数"

    local env_file="${INSTALL_DIR}/.env"
    local cfg_file="${INSTALL_DIR}/config.yaml"
    local cur_port cur_img cur_tz cur_db cur_profiles cur_secure
    cur_port="$(extract_env_field "${env_file}" "GROK2API_PORT")"
    cur_img="$(extract_env_field "${env_file}" "GROK2API_IMAGE")"
    cur_tz="$(extract_env_field "${env_file}" "TZ")"
    cur_db="$(extract_env_field "${env_file}" "GROK2API_DATABASE_URL")"
    cur_profiles="$(extract_env_field "${env_file}" "COMPOSE_PROFILES")"
    cur_secure="$(extract_yaml_field "${cfg_file}" "auth" "secureCookies")"

    echo -e "  ${CYAN}1)${NC} 修改宿主机监听端口 (当前: ${cur_port:-8000})"
    echo -e "  ${CYAN}2)${NC} 修改容器镜像源地址 (当前: ${cur_img:-${DEFAULT_IMAGE}})"
    echo -e "  ${CYAN}3)${NC} 修改 GitHub Raw 加速前缀 (当前: ${GH_PROXY_PREFIX:-直连})"
    echo -e "  ${CYAN}4)${NC} 切换 HTTPS secureCookies (当前: ${cur_secure:-false})"
    echo -e "  ${CYAN}5)${NC} 使用编辑器手动修改 config.yaml"
    echo -e "  ${CYAN}0)${NC} 返回上级"

    local sub=""
    prompt_read "请选择操作 [0-5]" "0" sub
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
            write_env_file "${env_file}" "${new_port}" "${cur_img:-${DEFAULT_IMAGE}}" "${cur_tz:-Asia/Shanghai}" "${cur_db}" "${cur_profiles}"
            compose_cmd up -d
            check_firewall_hint "${new_port}"
            wait_for_healthy "${new_port}"
            ok "监听端口已切换至 ${new_port}"
            ;;
        2)
            local new_img=""
            prompt_read "请输入容器镜像地址" "${cur_img:-${DEFAULT_IMAGE}}" new_img
            write_env_file "${env_file}" "${cur_port:-8000}" "${new_img}" "${cur_tz:-Asia/Shanghai}" "${cur_db}" "${cur_profiles}"
            compose_cmd pull "${CONTAINER_NAME}"
            compose_cmd up -d
            wait_for_healthy "${cur_port:-8000}"
            ok "容器镜像源已更新为 ${new_img}"
            ;;
        3)
            local new_gh=""
            prompt_read "请输入 GitHub Raw 加速前缀 (留空切回直连，例如 https://ghfast.top/)" "${GH_PROXY_PREFIX}" new_gh
            GH_PROXY_PREFIX="$(normalize_prefix "${new_gh}")"
            [[ -n "${GH_PROXY_PREFIX}" ]] && CN_MODE="1"
            save_meta
            ok "GitHub 加速前缀已保存: ${GH_PROXY_PREFIX:-直连}"
            ;;
        4)
            local next_secure="true"
            [[ "${cur_secure}" == "true" ]] && next_secure="false"
            update_single_yaml_scalar "${cfg_file}" "auth" "secureCookies" "${next_secure}"
            compose_cmd restart
            wait_for_healthy "${cur_port:-8000}"
            ok "auth.secureCookies 已切换为 ${next_secure}"
            ;;
        5)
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
            if prompt_yn "配置文件已保存，是否立即重启服务使配置生效？" "Y"; then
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
            docker rm -f "${QG_CONTAINER_NAME}" "${WARP_CONTAINER_NAME}" "${FLARESOLVERR_CONTAINER_NAME}" >/dev/null 2>&1 || true
            rm -f "${CLI_BIN}"
            ok "已移除 grok2api 相关容器与全局命令。配置与数据卷仍保留在 ${INSTALL_DIR}。"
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
            docker rm -f "${QG_CONTAINER_NAME}" "${WARP_CONTAINER_NAME}" "${FLARESOLVERR_CONTAINER_NAME}" >/dev/null 2>&1 || true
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
    sync_cli_if_from_local_file
    while true; do
        load_meta
        echo -e "\n${CYAN}${BOLD}============================================================${NC}"
        echo -e "${CYAN}${BOLD}  grok2api Linux 运维管理面板 v2${NC}"
        echo -e "${CYAN}${BOLD}============================================================${NC}"

        if [[ -f "${INSTALL_DIR}/docker-compose.yml" ]]; then
            local c_state port_show profiles_show
            c_state="$(docker inspect -f '{{.State.Status}}' "${CONTAINER_NAME}" 2>/dev/null || echo "未创建")"
            port_show="$(extract_env_field "${INSTALL_DIR}/.env" "GROK2API_PORT")"
            profiles_show="$(extract_env_field "${INSTALL_DIR}/.env" "COMPOSE_PROFILES")"
            echo -e "  主容器: ${GREEN}${c_state}${NC} | 端口: ${CYAN}${port_show:-8000}${NC} | 扩展: ${CYAN}${profiles_show:-无}${NC}"
            echo -e "  目录  : ${INSTALL_DIR}"
        else
            echo -e "  当前状态: ${YELLOW}尚未安装${NC}"
        fi

        echo -e "  ------------------------------------------------------------"
        echo -e "  ${CYAN}1)${NC} 查看运行状态与访问地址          (status)"
        echo -e "  ${CYAN}2)${NC} 扩展组件与高级功能开关          (addons: QualityGuard / WARP / Clearance / 重试)"
        echo -e "  ${CYAN}3)${NC} 更新镜像与扩展组件版本          (update)"
        echo -e "  ${CYAN}4)${NC} 重启服务                        (restart)"
        echo -e "  ${CYAN}5)${NC} 启动 / 停止服务                 (start / stop)"
        echo -e "  ${CYAN}6)${NC} 查看实时运行日志                (logs)"
        echo -e "  ${CYAN}7)${NC} 修改基础参数 (端口/镜像/HTTPS)  (config)"
        echo -e "  ${CYAN}8)${NC} 一键备份配置与数据              (backup)"
        echo -e "  ${CYAN}9)${NC} 更新本运维脚本自身              (self-update)"
        echo -e "  ${CYAN}10)${NC} 重新运行完整安装向导           (install)"
        echo -e "  ${CYAN}11)${NC} 卸载服务                       (uninstall)"
        echo -e "  ${CYAN}0)${NC} 退出面板"
        echo -e "${CYAN}${BOLD}============================================================${NC}"

        local choice=""
        prompt_read "请输入选项编号 [0-11]" "0" choice
        case "${choice}" in
            1) cmd_status ;;
            2) cmd_addons ;;
            3) cmd_update ;;
            4) cmd_restart ;;
            5)
                local st=""
                st="$(docker inspect -f '{{.State.Running}}' "${CONTAINER_NAME}" 2>/dev/null || echo "false")"
                if [[ "${st}" == "true" ]]; then
                    cmd_stop
                else
                    cmd_start
                fi
                ;;
            6) cmd_logs || true ;;
            7) cmd_config_menu ;;
            8) cmd_backup ;;
            9) cmd_self_update ;;
            10) run_install_wizard ;;
            11)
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
  (无参数)              首次运行时进入安装向导；已安装时打开交互式运维面板
  install               运行交互式安装/重新配置向导 (保留已有加密密钥)
  addons                打开扩展组件中心 (一键开关 Quality Guard / requestRetry / WARP / FlareSolverr / 反代等)
  enable-quality-guard  在现有基础版上一键开启 qualityGuard 配置并构建启动 quality-guard Sidecar
  disable-quality-guard 关闭 qualityGuard 及 Sidecar 容器
  status                查看容器运行状态、监听端口、扩展组件与访问地址
  update                备份配置并更新主镜像及已启用的扩展组件 (含 FlareSolverr)
  self-update           从 GitHub 更新 /usr/local/bin/grok2api 脚本自身
  start / stop / restart启动 / 停止 / 重启服务
  logs                  实时查看主容器与 Sidecar 日志 (Ctrl+C 退出)
  config                修改端口、镜像源、GitHub 加速前缀、secureCookies 或编辑 config.yaml
  backup                将配置文件与容器数据库打包备份至 backups/ 目录
  uninstall             停止并卸载服务 (支持保留数据或彻底清除)
  help                  显示本帮助说明

环境变量 (支持无人值守安装，如 NON_INTERACTIVE=1 PORT=8000 bash install.sh install):
  NON_INTERACTIVE=1      全程使用默认值静默安装
  ENABLE_QUALITY_GUARD   设为 1 (默认) 自动启用 Quality Guard，设为 0 仅装基础版
  INSTALL_DIR            指定安装目录 (默认: /opt/grok2api)
  PORT                   指定宿主机端口 (默认: 8000)
  ADMIN_USER             指定初始管理员账号 (默认: admin)
  ADMIN_PASS             指定初始管理员密码 (留空则随机生成 16 位强密码)
  GROK2API_IMAGE         指定容器镜像地址 (默认: ghcr.io/chenyme/grok2api:latest)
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
        addons|addon|extras) cmd_addons ;;
        enable-quality-guard|enable-qg)
            require_root
            enable_quality_guard_action "1"
            ;;
        disable-quality-guard|disable-qg)
            require_root
            disable_quality_guard_action
            ;;
        menu|panel) show_panel ;;
        status)    cmd_status ;;
        update|upgrade) cmd_update ;;
        self-update) cmd_self_update ;;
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

