#!/usr/bin/env bash
# =============================================================================
#  grok2api 交互式部署 / 管理脚本 (Debian / Ubuntu 通用)
#  项目: https://github.com/chenyme/grok2api
#  额外启用: 出口质量守护 (quality-guard sidecar) + FlareSolverr (Clearance 自动求解)
#
#  交互菜单:  sudo bash install.sh
#  直接命令:  sudo bash install.sh {install|update|start|stop|restart|status|logs [服务]|info|network|uninstall}
# =============================================================================
set -Eeuo pipefail

REPO_URL="https://github.com/chenyme/grok2api.git"
STATE_FILE="/etc/grok2api-deploy.conf"     # 记住安装目录, 供后续管理命令使用
DEFAULT_DIR="/opt/grok2api"
PROFILES=(--profile quality-guard --profile flaresolverr)

# ---- 默认值 (可被环境变量 / 已有安装覆盖) ----
INSTALL_DIR="${INSTALL_DIR:-}"
GROK2API_PORT="${GROK2API_PORT:-}"      # 留空 = 随机选一个未占用端口 (已安装则沿用原端口)
GROK2API_PORT_ENV="$GROK2API_PORT"       # 用户通过环境变量指定的端口
BIND_ADDR="${BIND_ADDR:-0.0.0.0}"
PASS_LEN=25
ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
QG_MODEL="${QG_MODEL:-grok-4.6}"
REQUEST_RETRY="${REQUEST_RETRY:-n}"
CN_MIRROR="${CN_MIRROR:-n}"
TZ_VAL="${TZ:-Asia/Shanghai}"

c_g='\033[32m'; c_y='\033[33m'; c_r='\033[31m'; c_b='\033[36m'; c_0='\033[0m'
info() { echo -e "${c_g}[INFO]${c_0} $*"; }
warn() { echo -e "${c_y}[WARN]${c_0} $*"; }
die()  { echo -e "${c_r}[ERR ]${c_0} $*" >&2; exit 1; }
trap 'echo -e "${c_r}[ERR ]${c_0} 第 $LINENO 行执行失败: $BASH_COMMAND" >&2' ERR

# ---------------------------------------------------------------- 交互工具
HAS_TTY=0; { : </dev/tty; } 2>/dev/null && HAS_TTY=1   # 兼容 curl | bash

# ask 提示 默认值  -> 输出用户输入或默认值
ask() {
  local ans=""
  if [[ $HAS_TTY == 1 ]]; then read -rp "$(echo -e "${c_b}?${c_0} $1 [${2}]: ")" ans </dev/tty || true; fi
  printf '%s' "${ans:-$2}"
}
# ask_secret 提示  -> 隐藏输入 (可为空)
ask_secret() {
  local ans=""
  if [[ $HAS_TTY == 1 ]]; then read -rsp "$(echo -e "${c_b}?${c_0} $1: ")" ans </dev/tty || true; echo >&2; fi
  printf '%s' "$ans"
}
# yes_no 提示 默认(y/n) -> 返回 0=是
yes_no() {
  local a; a=$(ask "$1 (y/n)" "$2")
  [[ "$a" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ---------------------------------------------------------------- 环境检查
need_root() { [[ $EUID -eq 0 ]] || die "请使用 root 运行: sudo bash $0"; }

check_os() {
  [[ -f /etc/os-release ]] || die "无法识别系统"
  # shellcheck disable=SC1091
  . /etc/os-release
  case " ${ID:-} ${ID_LIKE:-} " in
    *" debian "*|*" ubuntu "*) info "系统: ${PRETTY_NAME:-$ID}" ;;
    *) die "仅支持 Debian / Ubuntu, 当前: ${PRETTY_NAME:-unknown}" ;;
  esac
}

load_state() {
  if [[ -z "$INSTALL_DIR" && -f "$STATE_FILE" ]]; then
    INSTALL_DIR=$(sed -n '/^INSTALL_DIR=/{s///;p;q}' "$STATE_FILE")
  fi
  INSTALL_DIR="${INSTALL_DIR:-$DEFAULT_DIR}"
  # 读取已有 .env 作为默认值, 避免 update 时把端口改回 8000
  local envf="$INSTALL_DIR/.env" p
  if [[ -f "$envf" ]]; then
    p=$(sed -n '/^GROK2API_PORT=/{s///;p;q}' "$envf")
    if [[ "$p" == *:* ]]; then BIND_ADDR="${p%:*}"; GROK2API_PORT="${p##*:}"; elif [[ -n "$p" ]]; then BIND_ADDR="0.0.0.0"; GROK2API_PORT="$p"; fi
    p=$(sed -n '/^TZ=/{s///;p;q}' "$envf"); [[ -n "$p" ]] && TZ_VAL="$p"
  fi
  # 读取已有 config.yaml 中的质量守护设置作为默认值, 避免 update/重装时被重置
  local cfg="$INSTALL_DIR/config.yaml" qg
  if [[ -f "$cfg" ]]; then
    qg=$(sed -n '/^qualityGuard:/,/^[^ #]/p' "$cfg")
    p=$(sed -n '/^  model:/{s/^  model: *"\{0,1\}\([^"#]*[^" #]\)"\{0,1\}.*/\1/p;q}' <<<"$qg")
    [[ -n "$p" ]] && QG_MODEL="$p"
    if grep -q '^    autoDisable: *true' <<<"$qg"; then REQUEST_RETRY=y; else REQUEST_RETRY=n; fi
  fi
  return 0
}

is_installed() { [[ -f "$INSTALL_DIR/docker-compose.yml" && -f "$INSTALL_DIR/config.yaml" ]]; }

dc() {
  [[ -f "$INSTALL_DIR/docker-compose.yml" ]] || die "未找到 $INSTALL_DIR/docker-compose.yml, 请先安装"
  (cd "$INSTALL_DIR" && docker compose "${PROFILES[@]}" "$@")
}

# 端口是否被监听 (TCP). 优先 ss, 没有 ss 时读 /proc/net/tcp{,6}
# 注意: 不用 grep -q 接管道, 避免 pipefail 下 SIGPIPE 误判
port_in_use() {
  local p=$1
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | awk -v p="$p" '{n=split($4,a,":"); if (a[n]==p) f=1} END{exit !f}'
  else
    awk -v h="$(printf '%04X' "$p")" '$4=="0A" {split($2,a,":"); if (a[2]==h) f=1} END{exit !f}' \
      /proc/net/tcp /proc/net/tcp6 2>/dev/null
  fi
}

# 随机选一个 20000-59999 之间未占用的端口
random_free_port() {
  local p i
  for i in $(seq 1 100); do
    p=$(( ((RANDOM << 15) | RANDOM) % 40000 + 20000 ))
    port_in_use "$p" || { printf '%s' "$p"; return 0; }
  done
  die "找不到空闲端口"
}

# 随机密码 (大小写字母+数字, 默认 25 位). 不依赖 openssl, 也不用 head -c 截断管道
gen_password() {
  local s=""
  while (( ${#s} < PASS_LEN )); do
    s+=$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
  done
  printf '%s' "${s:0:PASS_LEN}"
}

# 当前 grok2api 容器是否正在占用该端口 (重装/改配置时不算冲突)
port_owned_by_us() {
  command -v docker >/dev/null 2>&1 || return 1
  local out; out=$(docker port grok2api 8000/tcp 2>/dev/null || true)
  [[ -n "$out" ]] && awk -v p="$1" '{n=split($0,a,":"); if (a[n]==p) f=1} END{exit !f}' <<<"$out"
}

# 交互选择端口: 回车用默认, 输入 r 重新随机, 并检测占用
choose_port() {
  local def="${1:-}" p
  [[ -n "$def" ]] || def=$(random_free_port)
  while :; do
    p=$(ask "对外端口 (回车使用默认, 输入 r 重新随机)" "$def")
    if [[ "$p" == [rR] ]]; then def=$(random_free_port); continue; fi
    if [[ ! "$p" =~ ^[0-9]{1,5}$ ]] || (( 10#$p < 1 || 10#$p > 65535 )); then warn "端口无效: $p"; continue; fi
    p=$((10#$p))
    if port_in_use "$p" && ! port_owned_by_us "$p"; then
      warn "端口 $p 已被其他程序占用, 请换一个"; def=$(random_free_port); continue
    fi
    GROK2API_PORT="$p"; info "端口 $p 可用"; return 0
  done
}

# 交互选择监听地址
choose_bind() {
  echo "  1) 公开访问  0.0.0.0    (直接用 IP:端口 访问)"
  echo "  2) 仅本机    127.0.0.1  (配合 Nginx/Caddy 反代或 SSH 隧道)"
  case "$(ask "监听方式" "$([[ $BIND_ADDR == 127.0.0.1 ]] && echo 2 || echo 1)")" in
    2) BIND_ADDR=127.0.0.1 ;;
    *) BIND_ADDR=0.0.0.0 ;;
  esac
}

# ---------------------------------------------------------------- 交互收集配置
collect_install_options() {
  echo; echo -e "${c_b}======== grok2api 安装向导 ========${c_0}"
  INSTALL_DIR=$(ask "安装目录" "$INSTALL_DIR")
  [[ "$INSTALL_DIR" == /* ]] || die "安装目录必须是绝对路径"
  [[ -f "$INSTALL_DIR/.env" ]] || GROK2API_PORT="${GROK2API_PORT_ENV:-}"   # 新目录不沿用上一个目录的端口
  load_state   # 目录变化后重新读取已有 .env

  choose_port "$GROK2API_PORT"
  choose_bind

  if [[ -f "$INSTALL_DIR/config.yaml" ]]; then
    info "检测到已有 config.yaml, 将保留现有密钥与管理员 (不再询问账号密码)"
  else
    ADMIN_USER=$(ask "初始管理员用户名" "$ADMIN_USER")
    [[ "$ADMIN_USER" =~ ^[A-Za-z0-9_.@-]+$ ]] || die "用户名仅允许字母数字及 _ . @ -"
    if [[ -z "$ADMIN_PASSWORD" ]]; then
      if yes_no "使用随机 ${PASS_LEN} 位管理员密码? (选 n 自己输入)" y; then
        ADMIN_PASSWORD=$(gen_password)
      else
        while :; do
          ADMIN_PASSWORD=$(ask_secret "管理员密码 (至少 12 位)")
          (( ${#ADMIN_PASSWORD} >= 12 )) || { warn "密码至少 12 位"; continue; }
          [[ "$(ask_secret "再次输入密码")" == "$ADMIN_PASSWORD" ]] && break
          warn "两次输入不一致"
        done
      fi
    fi
  fi

  QG_MODEL=$(ask "质量守护探测模型" "$QG_MODEL")
  [[ "$QG_MODEL" =~ ^[A-Za-z0-9._:/-]+$ ]] || die "模型名非法"
  if yes_no "同时开启『请求内降智拦截重试 + 自动停用降智账号』?" "$REQUEST_RETRY"; then REQUEST_RETRY=y; else REQUEST_RETRY=n; fi
  if ! command -v docker >/dev/null 2>&1; then
    if yes_no "服务器在国内, 使用阿里云镜像安装 Docker?" "$CN_MIRROR"; then CN_MIRROR=y; else CN_MIRROR=n; fi
  fi
  TZ_VAL=$(ask "时区" "$TZ_VAL")

  echo
  echo -e "${c_b}---------------- 确认配置 ----------------${c_0}"
  echo "  安装目录     : $INSTALL_DIR"
  echo "  监听         : ${BIND_ADDR}:${GROK2API_PORT}"
  [[ -f "$INSTALL_DIR/config.yaml" ]] || echo "  管理员       : $ADMIN_USER (密码安装完成后显示)"
  echo "  质量守护     : 开启 (模型 $QG_MODEL, hybrid 模式)"
  echo "  降智拦截重试 : $([[ $REQUEST_RETRY == y ]] && echo 开启 || echo 关闭)"
  echo "  FlareSolverr : 开启"
  echo "  时区         : $TZ_VAL"
  echo -e "${c_b}------------------------------------------${c_0}"
  yes_no "确认开始安装?" y || die "已取消"
}

# ---------------------------------------------------------------- 安装步骤
install_deps() {
  info "安装基础依赖..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y curl git openssl ca-certificates iproute2
}

install_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    info "安装 Docker + Compose 插件..."
    if [[ "$CN_MIRROR" == y ]]; then
      curl -fsSL https://get.docker.com | sh -s -- --mirror Aliyun
    else
      curl -fsSL https://get.docker.com | sh
    fi
  fi
  systemctl enable --now docker >/dev/null 2>&1 || service docker start >/dev/null 2>&1 || true
  if ! docker compose version >/dev/null 2>&1; then
    warn "缺少 docker compose 插件, 尝试安装..."
    apt-get install -y docker-compose-plugin >/dev/null 2>&1 \
      || apt-get install -y docker-compose-v2 >/dev/null 2>&1 \
      || die "无法安装 docker compose 插件, 请手动安装后重试"
  fi
  info "$(docker --version) / $(docker compose version --short 2>/dev/null || echo compose)"
}

fetch_source() {
  # quality-guard sidecar 需要从源码构建, 因此必须 clone 仓库
  if [[ -d "$INSTALL_DIR/.git" ]]; then
    info "更新源码: $INSTALL_DIR"
    git -C "$INSTALL_DIR" pull --ff-only || warn "git pull 失败, 继续使用现有源码"
  elif [[ -d "$INSTALL_DIR" && -n "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ]]; then
    die "$INSTALL_DIR 非空且不是 git 仓库, 请换一个目录"
  else
    info "克隆源码到 $INSTALL_DIR"
    mkdir -p "$(dirname "$INSTALL_DIR")"
    git clone --depth 1 "$REPO_URL" "$INSTALL_DIR"
  fi
  printf 'INSTALL_DIR=%s\n' "$INSTALL_DIR" > "$STATE_FILE"
}

# sed 替换值转义 (先 YAML 双引号转义, 再 sed 分隔符 | 转义)
esc() { printf '%s' "$1" | sed -e 's/[\\"]/\\&/g' -e 's/[|&\\]/\\&/g'; }

QG_DEFAULT_BLOCK='
qualityGuard:
  enabled: true
  model: "grok-4.6"
  mode: hybrid
  requestRetry:
    enabled: false
    maxAttempts: 6
    holdTimeout: 30s
    minOutputTokens: 8
    onExhausted: fail_closed
    autoDisable: false
    accountCooldown: 12h
    idleAccountCooldown: 15m'

gen_config() {
  local cfg="$INSTALL_DIR/config.yaml"
  if [[ -f "$cfg" ]]; then
    info "保留现有 config.yaml 的密钥, 仅调整 qualityGuard"
  else
    info "生成 config.yaml ..."
    local jwt key old_umask
    jwt=$(openssl rand -hex 32 | tr -d '\r\n')
    key=$(openssl rand -base64 32 | tr -d '\r\n')
    [[ -n "$ADMIN_PASSWORD" ]] || ADMIN_PASSWORD=$(gen_password)
    old_umask=$(umask); umask 077
    cp "$INSTALL_DIR/config.example.yaml" "$cfg"
    sed -i \
      -e "s|replace-with-at-least-32-characters|${jwt}|" \
      -e "s|replace-with-base64-key|$(esc "$key")|" \
      -e "s|replace-with-a-strong-password|$(esc "$ADMIN_PASSWORD")|" \
      -e "/^bootstrapAdmin:/,/^[^ ]/ s|^\(  username:\).*|\1 \"$(esc "$ADMIN_USER")\"|" \
      "$cfg"
    cat > "$INSTALL_DIR/.install-info" <<EOF
管理员   : ${ADMIN_USER}
密码     : ${ADMIN_PASSWORD}
(首次登录后请修改密码, 并从 config.yaml 删除 bootstrapAdmin 段)
(credentialEncryptionKey 写入账号后切勿更换, 请备份 config.yaml)
EOF
    umask "$old_umask"
    chmod 600 "$cfg" "$INSTALL_DIR/.install-info"
    grep -q 'replace-with-' "$cfg" && die "config.yaml 占位符替换失败, 请检查上游 config.example.yaml 是否变动"
  fi

  # 老配置没有 qualityGuard 段时补上
  grep -q '^qualityGuard:' "$cfg" || { warn "config.yaml 缺少 qualityGuard 段, 自动追加"; printf '%s\n' "$QG_DEFAULT_BLOCK" >> "$cfg"; }

  local rr=0; [[ "$REQUEST_RETRY" == y ]] && rr=1
  awk -v model="$QG_MODEL" -v rr="$rr" '
    /^qualityGuard:/ {qg=1; rrsec=0; print; next}
    qg && /^[^ #]/   {qg=0; rrsec=0}
    qg && /^  [A-Za-z]/ {rrsec=($0 ~ /^  requestRetry:/)}
    qg && !rrsec && /^  enabled:/ {sub(/enabled:.*/, "enabled: true")}
    qg && !rrsec && /^  model:/   {sub(/model:.*/, "model: \"" model "\"")}
    qg && rrsec && /^    enabled:/     {sub(/enabled:.*/,     "enabled: "     (rr ? "true" : "false"))}
    qg && rrsec && /^    autoDisable:/ {sub(/autoDisable:.*/, "autoDisable: " (rr ? "true" : "false"))}
    {print}' "$cfg" > "$cfg.tmp"
  cat "$cfg.tmp" > "$cfg"; rm -f "$cfg.tmp"
}

gen_override() {
  info "写入 docker-compose.override.yml (FlareSolverr) 与 .env"
  cat > "$INSTALL_DIR/docker-compose.override.yml" <<EOF
# 由 grok2api.sh 生成: 启用 FlareSolverr (上游 compose 中默认注释)
services:
  flaresolverr:
    container_name: flaresolverr
    image: ghcr.io/flaresolverr/flaresolverr:latest
    profiles: ["flaresolverr"]
    environment:
      TZ: "${TZ_VAL}"
      LOG_LEVEL: info
    restart: unless-stopped
EOF
  [[ -n "$GROK2API_PORT" ]] || GROK2API_PORT=$(random_free_port)
  local port_spec="$GROK2API_PORT"
  if [[ "$BIND_ADDR" == 127.0.0.1 ]]; then port_spec="127.0.0.1:$GROK2API_PORT"; fi
  cat > "$INSTALL_DIR/.env" <<EOF
GROK2API_PORT=${port_spec}
TZ=${TZ_VAL}
COMPOSE_PROFILES=quality-guard,flaresolverr
EOF
}

wait_healthy() {
  info "等待 grok2api 就绪 (最长 3 分钟)..."
  local i
  for i in $(seq 1 60); do
    if curl -fsS -o /dev/null "http://127.0.0.1:${GROK2API_PORT}/healthz" 2>/dev/null; then
      info "grok2api 已启动"; return 0
    fi
    sleep 3
  done
  warn "等待超时, 请在菜单中查看日志"
  return 0
}

has_modern_buildx() {
  local v
  v=$(docker buildx version 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -n1 | tr -d 'v' || true)
  [[ -n "$v" ]] && dpkg --compare-versions "$v" ge "0.17.0"
}

do_up() {
  info "拉取镜像..."
  dc pull grok2api flaresolverr
  info "构建并启动 (grok2api + egress-quality-guard + flaresolverr), 首次构建需要几分钟..."
  if has_modern_buildx; then
    dc up -d --build --remove-orphans
  else
    warn "未检测到 buildx >= 0.17.0, 改用传统 docker build 构建 quality-guard 镜像..."
    DOCKER_BUILDKIT=0 docker build -t grok2api-egress-quality-guard \
      -f "$INSTALL_DIR/tools/egress-quality-guard/Dockerfile" "$INSTALL_DIR"
    dc up -d --remove-orphans
  fi
  wait_healthy
  dc ps
}

server_ip() {
  local ip
  ip=$(curl -fsS4 --max-time 3 https://api.ipify.org 2>/dev/null || true)
  [[ -n "$ip" ]] || ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  printf '%s' "${ip:-<服务器IP>}"
}

show_info() {
  local host
  [[ "$BIND_ADDR" == 127.0.0.1 ]] && host=127.0.0.1 || host=$(server_ip)
  echo
  echo "================================================================"
  echo "访问地址 : http://${host}:${GROK2API_PORT}"
  echo "监听方式 : $([[ $BIND_ADDR == 127.0.0.1 ]] && echo '仅本机 127.0.0.1' || echo '公开 0.0.0.0')"
  if [[ -f "$INSTALL_DIR/.install-info" ]]; then cat "$INSTALL_DIR/.install-info"; fi
  if [[ "$BIND_ADDR" == 0.0.0.0 ]]; then
    echo "提示     : Docker 发布的端口会绕过 ufw, 想限制访问请切到 127.0.0.1;"
    echo "           云服务器需在安全组放行 TCP ${GROK2API_PORT}"
  fi
  cat <<EOF
----------------------------------------------------------------
已启用: 质量守护 sidecar (grok2api-egress-quality-guard)
        FlareSolverr      (flaresolverr:8191)
还需在管理端手动完成一次:
  运行设置 → 媒体与网络 → Clearance
    模式选择 [FlareSolverr] (或 按需刷新)
    FlareSolverr 地址填:  http://flaresolverr:8191
质量守护: 管理端 → 质量守护, 节点需"启用"后才会被探测
再次运行 sudo bash $0 打开管理菜单
================================================================
EOF
}

# ---------------------------------------------------------------- 命令
cmd_install() {
  need_root; check_os
  collect_install_options
  install_deps; install_docker
  fetch_source; gen_config; gen_override; do_up; show_info
}

cmd_update() {
  need_root; is_installed || die "未安装, 请先安装"
  if [[ $HAS_TTY == 1 ]]; then   # 默认值来自现有配置 (load_state)
    if yes_no "开启『请求内降智拦截重试 + 自动停用降智账号』?" "$REQUEST_RETRY"; then REQUEST_RETRY=y; else REQUEST_RETRY=n; fi
    QG_MODEL=$(ask "质量守护探测模型" "$QG_MODEL")
  fi
  fetch_source; gen_config; gen_override; do_up
}

# 切换 0.0.0.0 / 127.0.0.1, 可顺便改端口, 只重建 grok2api 容器
cmd_network() {
  need_root; is_installed || die "未安装, 请先安装"
  local mode="${1:-}" port="${2:-}" old_bind="$BIND_ADDR" old_port="$GROK2API_PORT"
  info "当前: ${BIND_ADDR}:${GROK2API_PORT}"
  case "$mode" in
    public) BIND_ADDR=0.0.0.0 ;;
    local)  BIND_ADDR=127.0.0.1 ;;
    "")     choose_bind ;;
    *)      die "用法: $0 network [public|local] [端口]" ;;
  esac
  if [[ -n "$port" ]]; then
    [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || die "端口无效: $port"
    port=$((10#$port))
    if port_in_use "$port" && ! port_owned_by_us "$port"; then die "端口 $port 已被占用"; fi
    GROK2API_PORT="$port"
  elif [[ -z "$mode" ]]; then
    choose_port "$GROK2API_PORT"
  fi
  if [[ "$BIND_ADDR" == "$old_bind" && "$GROK2API_PORT" == "$old_port" ]]; then info "配置未变化"; return 0; fi
  gen_override
  info "重建 grok2api 容器: ${BIND_ADDR}:${GROK2API_PORT}"
  dc up -d grok2api
  dc up -d          # 确保 sidecar / flaresolverr 也在运行
  wait_healthy
  show_info
}

cmd_uninstall() {
  need_root; is_installed || die "未安装"
  echo "  1) 仅删除容器 (保留数据卷和 $INSTALL_DIR)"
  echo "  2) 完全卸载 (删除容器、数据卷、$INSTALL_DIR, 数据不可恢复!)"
  echo "  0) 取消"
  case "$(ask "请选择" 0)" in
    1) dc down; info "容器已删除" ;;
    2) [[ "$(ask "输入 DELETE 确认完全卸载" "")" == DELETE ]] || die "已取消"
       dc down -v --rmi local || true
       rm -rf "$INSTALL_DIR" "$STATE_FILE"; info "已完全卸载" ;;
    *) info "已取消" ;;
  esac
}

cmd_logs() {
  local svc="${1:-}"
  if [[ -z "$svc" && $HAS_TTY == 1 ]]; then
    echo "  1) grok2api   2) egress-quality-guard   3) flaresolverr   4) 全部"
    case "$(ask "查看哪个服务日志 (Ctrl+C 退出)" 1)" in
      1) svc=grok2api ;; 2) svc=egress-quality-guard ;; 3) svc=flaresolverr ;; *) svc="" ;;
    esac
  fi
  # Ctrl+C 只结束日志查看, 不退出菜单 (用空处理函数而非忽略, 子进程仍可被中断)
  trap ':' INT
  # shellcheck disable=SC2086
  dc logs -f --tail 200 $svc || true
  trap - INT
}

# 在子 shell 中执行菜单项: 出错/取消只返回菜单, 不退出脚本
run_sub() {
  trap - ERR; set +e
  ( set -e; trap 'echo -e "${c_r}[ERR ]${c_0} 第 $LINENO 行执行失败: $BASH_COMMAND" >&2' ERR; "$@" )
  set -e; trap 'echo -e "${c_r}[ERR ]${c_0} 第 $LINENO 行执行失败: $BASH_COMMAND" >&2' ERR
  INSTALL_DIR=""; load_state   # 安装可能更换了目录, 重新读取
}

menu() {
  while :; do
    echo
    echo -e "${c_b}================ grok2api 管理菜单 ================${c_0}"
    echo -e "  安装目录: $INSTALL_DIR   状态: $(is_installed && echo -e "${c_g}已安装${c_0}" || echo -e "${c_y}未安装${c_0}")"
    echo "  1) 安装 / 重新配置      2) 更新 (拉代码+镜像并重建)"
    echo "  3) 启动                 4) 停止"
    echo "  5) 重启                 6) 运行状态"
    echo "  7) 查看日志             8) 访问信息"
    echo "  9) 切换公开/本机 · 改端口"
    echo "  10) 卸载                0) 退出"
    is_installed && echo -e "  当前监听: ${c_g}${BIND_ADDR}:${GROK2API_PORT}${c_0}"
    case "$(ask "请选择" 0)" in
      1) run_sub cmd_install ;;
      2) run_sub cmd_update ;;
      3) run_sub eval 'need_root; dc up -d' ;;
      4) run_sub eval 'need_root; dc stop' ;;
      5) run_sub eval 'need_root; dc restart' ;;
      6) run_sub dc ps ;;
      7) run_sub cmd_logs ;;
      8) run_sub show_info ;;
      9) run_sub cmd_network ;;
      10) run_sub cmd_uninstall ;;
      0) exit 0 ;;
      *) warn "无效选择" ;;
    esac
  done
}

# ---------------------------------------------------------------- 入口
load_state
case "${1:-}" in
  "")        [[ $HAS_TTY == 1 ]] || die "无交互终端, 请使用: bash $0 install|update|..."; menu ;;
  install)   cmd_install ;;
  update)    cmd_update ;;
  start)     need_root; dc up -d ;;
  stop)      need_root; dc stop ;;
  restart)   need_root; dc restart ;;
  status)    dc ps ;;
  logs)      cmd_logs "${2:-}" ;;
  info)      show_info ;;
  network)   cmd_network "${2:-}" "${3:-}" ;;
  uninstall) cmd_uninstall ;;
  *) echo "用法: $0 [install|update|start|stop|restart|status|logs [服务]|info|network [public|local] [端口]|uninstall]"; exit 1 ;;
esac
