#!/usr/bin/env bash
KOMGA_SCRIPT_ROLE=install
# Linux / Bash 4+。不依赖 Docker Compose。
set -Eeuo pipefail
umask 077
INSTALL_DIR=/opt/komga
ACTION=menu
YES=0
PORT_ARG=
EMAIL_ARG=
VERSION_ARG=
DATA_DIR_ARG=
LIBRARY_SUBDIR_ARG=
BIND_ARG=
UID_ARG=
GID_ARG=
TIMEZONE_ARG=
HEAP_ARG=
DATA_WRITE_ARG=
RUNTIME_ARGS=0
CONFIGURE_WIZARD=0
TX_KIND=
TX_OLD=
TX_BACKUP=
TX_RUNNING=false
PERMISSION_PROBE=

say() { printf '\n%s\n' "$*"; }
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
confirm() {
  local answer
  (( YES )) && return 0
  [[ -t 0 ]] || return 1
  read -r -p "$1 [y/N]：" answer
  [[ "$answer" =~ ^[yY]([eE][sS])?$ ]]
}
ask() {
  local variable=$1 prompt=$2 default=$3 answer
  if (( YES )); then printf -v "$variable" '%s' "$default"; return; fi
  [[ -t 0 ]] || die '非交互执行请加 --yes，或在终端中运行。'
  read -r -p "$prompt [$default]：" answer
  printf -v "$variable" '%s' "${answer:-$default}"
}
usage() {
  if [[ "$KOMGA_SCRIPT_ROLE" == install ]]; then
    cat <<'EOF'
Komga 安装脚本
运行：sudo bash install.sh
自定义安装位置：sudo bash install.sh --dir /opt/komga
指定下载父目录：sudo bash install.sh --data-dir /volume1/download
无人值守安装：sudo bash install.sh --yes
安装完成后，运行安装目录中的 update.sh 更新或修改设置。
EOF
    return
  elif [[ "$KOMGA_SCRIPT_ROLE" == update ]]; then
    cat <<'EOF'
Komga 更新和管理脚本
运行：sudo bash update.sh
自定义安装位置：sudo bash update.sh --dir /opt/komga
直接更新，保留现有设置：sudo bash update.sh --yes
直接修改设置：sudo bash update.sh --settings
更新并修改设置：sudo bash update.sh --configure
不需要填写子命令。更新会保留账号、数据库和漫画文件。
EOF
    return
  fi
  printf '%s\n' '这是内部维护文件，请运行 install.sh 或 update.sh。'
}

# 状态使用 JSON，不将配置作为 Shell 代码执行。Python 只依赖标准库。
helper() {
  python3 - "$@" <<'PY'
import base64, datetime, ipaddress, json, os, random, re
import secrets, socket, subprocess, sys, urllib.error, urllib.request
mode, *args = sys.argv[1:]
def read_config(path):
    with open(path, encoding='utf-8') as f:
        return json.load(f)
def atomic_json(path, data):
    tmp = path + '.tmp'
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write('\n')
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
def api(port, path='/api/v1/claim', method='GET', email=None, password=None, claim=False):
    headers = {}
    if email is not None:
        if claim:
            headers = {'X-Komga-Email': email, 'X-Komga-Password': password}
        else:
            token = base64.b64encode((email + ':' + password).encode()).decode()
            headers['Authorization'] = 'Basic ' + token
    req = urllib.request.Request('http://' + os.environ.get('KOMGA_PROBE_HOST', '127.0.0.1')
                                 + ':' + str(port) + path,
                                 data=b'' if method == 'POST' else None,
                                 headers=headers, method=method)
    # 不让本地初始化请求经过 HTTP_PROXY。
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=5) as r:
        body = r.read()
        return json.loads(body) if body else None
try:
    if mode == 'random':
        print('admin-' + secrets.token_hex(4) + '@komga.local')
        print(secrets.token_urlsafe(24))
    elif mode == 'email':
        value = args[0]
        if not (len(value) <= 254 and value.isascii() and
                re.fullmatch(r'[^\s@:\x00-\x1f\x7f]+@(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', value)):
            raise ValueError('账号必须是 ASCII 邮箱格式，例如 admin@example.com')
    elif mode == 'path':
        value = os.path.realpath(os.path.expanduser(args[0]))
        if value == '/' or any(ord(c) < 32 or ord(c) == 127 or c in ',:"' for c in value):
            raise ValueError('目录不能为 /，也不能包含控制字符、逗号、冒号或双引号')
        print(value)
    elif mode == 'install-dir':
        # 不对用户主目录或已有无关文件的目录执行 chmod。
        if os.path.isdir(args[0]):
            allowed = {'komga.sh', 'install.sh', 'update.sh', '.komga.lock', 'data', 'backups', 'config',
                       'install.json', 'credentials.json'}
            if set(os.listdir(args[0])) - allowed:
                raise ValueError('安装目录包含其他文件，请选择独立的空目录，例如 /opt/komga')
    elif mode == 'library-path':
        root = os.path.realpath(args[0])
        sub = args[1] or '.'
        if os.path.isabs(sub) or any(ord(c) < 32 or ord(c) == 127 or c in ',:"' for c in sub):
            raise ValueError('默认子目录须是共享父目录内的相对路径，例如 漫画；. 表示父目录')
        target = os.path.realpath(os.path.join(root, sub))
        if os.path.commonpath([root, target]) != root:
            raise ValueError('默认子目录不能通过 .. 或符号链接超出共享父目录')
        if os.path.exists(target) and not os.path.isdir(target):
            raise ValueError('默认子目录不是文件夹')
        print(os.path.relpath(target, root))
    elif mode == 'prepare-data':
        # 只调整本次新建目录，不改动已有目录或书籍的权限。
        root, sub, uid, gid = args
        def create(path):
            missing = []
            while not os.path.exists(path):
                missing.append(path)
                path = os.path.dirname(path)
            for path in reversed(missing):
                os.mkdir(path, 0o755)
                os.chmod(path, 0o755)
                if os.geteuid() == 0:
                    os.chown(path, int(uid), int(gid))
            if not os.path.isdir(path):
                raise ValueError('共享路径或默认子目录不是文件夹')
        create(root)
        create(os.path.join(root, sub))
    elif mode == 'scripts':
        import tempfile
        with open(args[0], encoding='utf-8') as f:
            source = f.read()
        lines = source.splitlines(keepends=True)
        markers = [i for i, line in enumerate(lines) if line.startswith('KOMGA_SCRIPT_ROLE=')]
        if len(markers) != 1 or not source.startswith('#!/usr/bin/env bash\n'):
            raise ValueError('管理脚本入口标记不正确，停止替换本机脚本')
        for role in ('install', 'update'):
            generated = list(lines)
            generated[markers[0]] = 'KOMGA_SCRIPT_ROLE=' + role + '\n'
            fd, temporary = tempfile.mkstemp(prefix='.' + role + '-', dir=args[1])
            try:
                with os.fdopen(fd, 'w', encoding='utf-8') as f:
                    f.write(''.join(generated))
                    f.flush()
                    os.fsync(f.fileno())
                os.chmod(temporary, 0o700)
                os.replace(temporary, os.path.join(args[1], role + '.sh'))
            finally:
                if os.path.exists(temporary):
                    os.unlink(temporary)
    elif mode == 'ip':
        if ipaddress.ip_address(args[0]).version != 4:
            raise ValueError('请填写 IPv4 地址，例如 0.0.0.0 或 127.0.0.1')
    elif mode == 'version':
        value = args[0][1:] if args[0].startswith('v') else args[0]
        if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', value):
            raise ValueError('版本必须是正式版 x.y.z')
        print(value)
    elif mode == 'release-json':
        value = json.loads(args[0])
        if value.get('prerelease') or value.get('draft'):
            raise ValueError('返回的版本不是正式版')
        print(value['tag_name'])
    elif mode == 'port':
        # 同时检测系统监听与 Docker 端口发布（包括关闭 userland-proxy 的主机）。
        ids = subprocess.check_output(['docker', 'ps', '-q'], text=True).split()
        reserved = set()
        if ids:
            containers = json.loads(subprocess.check_output(['docker', 'inspect', *ids], text=True))
            for c in containers:
                for bindings in (c.get('NetworkSettings', {}).get('Ports') or {}).values():
                    for b in bindings or []:
                        reserved.add(int(b['HostPort']))
        def free(port):
            if port in reserved:
                return False
            sockets = []
            try:
                for family, host in [(socket.AF_INET, '0.0.0.0'), (socket.AF_INET6, '::')]:
                    try:
                        s = socket.socket(family, socket.SOCK_STREAM)
                    except OSError:
                        if family == socket.AF_INET6:
                            continue
                        raise
                    sockets.append(s)
                    if family == socket.AF_INET6:
                        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                    try:
                        s.bind((host, port))
                    except OSError as e:
                        if family == socket.AF_INET6 and e.errno in (97, 99):
                            continue
                        return False
                return True
            finally:
                for s in sockets:
                    s.close()
        requested = args[0]
        if requested == 'random':
            candidates = list(range(20000, 60001))
            random.SystemRandom().shuffle(candidates)
        else:
            if not requested.isdigit() or not 1024 <= int(requested) <= 65535:
                raise ValueError('端口必须为 1024–65535 的整数')
            candidates = [int(requested)]
        for p in candidates:
            if free(p):
                print(p)
                break
        else:
            raise ValueError('端口已占用，或找不到可用端口')
    elif mode == 'save':
        keys = ('container', 'port', 'bind', 'data_dir', 'uid', 'gid', 'timezone',
                'heap', 'repository', 'version', 'image_id', 'data_write', 'library_subdir')
        data = dict(zip(keys, args[1:]))
        data.update(schema=1, initialized=False,
                    created_at=datetime.datetime.now(datetime.timezone.utc).isoformat())
        atomic_json(args[0], data)
    elif mode == 'load':
        data = read_config(args[0])
        keys = ('container', 'port', 'bind', 'data_dir', 'uid', 'gid', 'timezone',
                'heap', 'repository', 'version', 'image_id', 'data_write', 'initialized', 'library_subdir')
        if data.get('schema') != 1:
            raise ValueError('配置版本不受支持')
        for key in keys:
            raw = data.get(key, '.') if key == 'library_subdir' else data[key]
            value = str(raw).lower() if isinstance(raw, bool) else str(raw)
            if '\n' in value or '\r' in value:
                raise ValueError('配置包含非法换行')
            print(value)
    elif mode == 'set':
        data = read_config(args[0])
        for key, value in zip(args[1::2], args[2::2]):
            data[key] = (value == 'true') if key == 'initialized' else value
        atomic_json(args[0], data)
    elif mode == 'credentials':
        # 短生命周期进程的环境传入，避免密码出现在命令行参数里。
        atomic_json(args[0], {'email': os.environ['KOMGA_SETUP_EMAIL'],
                             'password': os.environ['KOMGA_SETUP_PASSWORD']})
    elif mode == 'claim':
        creds = read_config(args[0])
        state = api(args[1])
        if not state['isClaimed']:
            api(args[1], method='POST', email=creds['email'], password=creds['password'], claim=True)
        # v2 为当前正式版接口；v1 兼容早期正式版本。
        try:
            me = api(args[1], path='/api/v2/users/me', email=creds['email'], password=creds['password'])
        except urllib.error.HTTPError as e:
            if e.code != 404:
                raise
            me = api(args[1], path='/api/v1/users/me', email=creds['email'], password=creds['password'])
        if me.get('email', '').lower() != creds['email'].lower():
            raise ValueError('管理员登录验证失败')
    elif mode == 'ready':
        if api(args[0], path='/actuator/health').get('status') != 'UP':
            raise ValueError('健康状态不是 UP')
    elif mode == 'info':
        data = read_config(args[0])
        print('管理员邮箱：' + data['email'])
        print('初始密码：' + data['password'])
        print('（网页修改密码后，此文件中的初始密码不会自动同步。）')
except (Exception, KeyboardInterrupt) as e:
    if mode != 'ready':
        print('错误：' + str(e), file=sys.stderr)
    sys.exit(1)
PY
}

ensure_dependencies() {
  local missing=() cmd
  for cmd in python3 curl tar flock; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  ((${#missing[@]} == 0)) && return 0
  [[ $EUID == 0 ]] || die "缺少依赖 ${missing[*]}，请安装 python3 curl tar util-linux，或使用 sudo 执行。"
  confirm "需要安装依赖 ${missing[*]}，是否继续？" || die '缺少运行依赖。'
  if command -v apt-get >/dev/null; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y python3 curl ca-certificates tar util-linux
  elif command -v dnf >/dev/null; then
    dnf install -y python3 curl ca-certificates tar util-linux
  elif command -v yum >/dev/null; then
    yum install -y python3 curl ca-certificates tar util-linux
  elif command -v apk >/dev/null; then
    apk add --no-cache python3 curl ca-certificates tar util-linux
  else
    die '请手动安装 python3 curl tar util-linux 后重试。'
  fi
}
ensure_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    [[ "$ACTION" == install ]] || die '未找到 Docker，请先安装 Docker。'
    [[ $EUID == 0 ]] || die '尚未安装 Docker，请使用 sudo 执行安装。'
    confirm '未找到 Docker，是否运行 Docker 官方安装脚本？' || die '请先安装 Docker。'
    local installer
    installer=$(mktemp)
    if ! curl -fsSL --connect-timeout 15 --max-time 120 https://get.docker.com -o "$installer"; then
      rm -f -- "$installer"
      die 'Docker 官方安装脚本下载失败，请检查网络。'
    fi
    if ! sh "$installer"; then
      rm -f -- "$installer"
      die 'Docker 安装失败，请按官方文档安装后重试。'
    fi
    rm -f -- "$installer"
    if command -v systemctl >/dev/null 2>&1; then systemctl enable --now docker || true; fi
  fi
  docker info >/dev/null 2>&1 || die 'Docker 服务未运行或当前用户无权访问。请启动 Docker，再用 sudo 执行，或使用已有 Docker 权限的用户。'
  local endpoint context
  context=$(docker context show)
  endpoint=${DOCKER_HOST:-$(docker context inspect "$context" --format '{{.Endpoints.docker.Host}}')}
  [[ "$endpoint" == unix://* ]] || die '脚本需要本机 Unix socket Docker，不能对远程 Docker 主机进行目录挂载和端口检测。'
}
resolve_version() {
  if [[ -n "$VERSION_ARG" ]]; then helper version "$VERSION_ARG"; return; fi
  local response tag url
  say '查询 Komga 最新正式版……' >&2
  if response=$(curl -fsSL --connect-timeout 10 --max-time 30 \
    -H 'Accept: application/vnd.github+json' https://api.github.com/repos/gotson/komga/releases/latest 2>/dev/null) &&
    tag=$(helper release-json "$response" 2>/dev/null); then
    helper version "$tag"
    return
  fi
  if url=$(curl -fsSL --connect-timeout 10 --max-time 45 -o /dev/null \
    -w '%{url_effective}' https://github.com/gotson/komga/releases/latest) &&
    [[ "$url" == https://github.com/gotson/komga/releases/tag/* ]]; then
    helper version "${url##*/}"
    return
  fi
  die '无法查询正式版。请检查 GitHub 连通性，或加 --version x.y.z 指定版本。'
}

container_exists() { docker container inspect "$1" >/dev/null 2>&1; }
owned() {
  [[ "$(docker inspect -f '{{index .Config.Labels "io.komga.installer.path"}}' "$1")" == "$INSTALL_DIR" ]]
}
assert_owned() { owned "$1" || die "容器 $1 不是本安装目录创建的，已停止操作。"; }
running() { [[ "$(docker inspect -f '{{.State.Running}}' "$1")" == true ]]; }
load_config() {
  [[ -f "$CONFIG" ]] || die "未找到安装配置：$CONFIG，请先运行 install.sh。"
  local values
  values=$(helper load "$CONFIG") || die '读取安装配置失败。'
  mapfile -t values <<< "$values"
  ((${#values[@]} == 14)) || die '安装配置字段不完整。'
  NAME=${values[0]} PORT=${values[1]} BIND=${values[2]} DATA_DIR=${values[3]}
  RUN_UID=${values[4]} RUN_GID=${values[5]} TIMEZONE=${values[6]} HEAP=${values[7]}
  REPOSITORY=${values[8]} VERSION=${values[9]} IMAGE_ID=${values[10]}
  DATA_WRITE=${values[11]} INITIALIZED=${values[12]}
  LIBRARY_SUBDIR=${values[13]}
  set_probe_host
}
set_probe_host() {
  PROBE_HOST=$BIND
  [[ "$BIND" != 0.0.0.0 ]] || PROBE_HOST=127.0.0.1
}
setting() {
  local variable=$1 prompt=$2 current=$3 supplied=$4
  if [[ -n "$supplied" ]]; then printf -v "$variable" '%s' "$supplied"
  elif [[ "$ACTION" == install || "$CONFIGURE_WIZARD" == 1 ]]; then ask "$variable" "$prompt" "$current"
  else printf -v "$variable" '%s' "$current"; fi
}
runtime_settings() {
  local previous_port=${PORT:-} writable
  setting PORT '宿主机端口，random 表示随机' "${PORT:-random}" "$PORT_ARG"
  # 保留自己正在使用的端口；更换监听地址后的冲突由容器实际启动检查。
  if [[ "$ACTION" == install || "$PORT" != "$previous_port" ]]; then PORT=$(helper port "$PORT"); fi
  setting BIND '监听 IPv4（0.0.0.0 所有网卡，127.0.0.1 仅本机）' "${BIND:-0.0.0.0}" "$BIND_ARG"
  helper ip "$BIND"
  setting DATA_DIR '下载文件夹在主机上的完整路径（如 /volume1/download）' "${DATA_DIR:-$INSTALL_DIR/data}" "$DATA_DIR_ARG"
  DATA_DIR=$(helper path "$DATA_DIR")
  case "$DATA_DIR/" in "$INSTALL_DIR/"|"$INSTALL_DIR/config/"*|"$INSTALL_DIR/backups/"*) die '共享目录不能覆盖安装目录、配置或备份目录。';; esac
  case "$INSTALL_DIR/" in "$DATA_DIR/"*) die '安装目录不能位于共享目录内部。';; esac
  setting LIBRARY_SUBDIR '默认漫画子目录（相对路径，. 表示共享父目录本身）' "${LIBRARY_SUBDIR:-漫画}" "$LIBRARY_SUBDIR_ARG"
  LIBRARY_SUBDIR=$(helper library-path "$DATA_DIR" "$LIBRARY_SUBDIR")
  [[ "${DATA_WRITE:-false}" != true ]] && writable=no || writable=yes
  setting writable '允许 Komga 写入共享目录？yes/no' "$writable" "$DATA_WRITE_ARG"
  case "$writable" in yes|y|Y|true) DATA_WRITE=true;; no|n|N|false) DATA_WRITE=false;; *) die '请填写 yes 或 no。';; esac
  local uid_default=${SUDO_UID:-$(id -u)} gid_default=${SUDO_GID:-$(id -g)}
  [[ "$uid_default" != 0 ]] || uid_default=1000
  [[ "$gid_default" != 0 ]] || gid_default=1000
  setting RUN_UID '容器 UID（需能读取共享目录及所需子目录）' "${RUN_UID:-$uid_default}" "$UID_ARG"
  setting RUN_GID '容器 GID' "${RUN_GID:-$gid_default}" "$GID_ARG"
  [[ "$RUN_UID" =~ ^[1-9][0-9]{0,8}$ && "$RUN_GID" =~ ^[1-9][0-9]{0,8}$ ]] || die 'UID/GID 必须为非零整数。'
  if [[ $EUID != 0 && ( "$RUN_UID" != "$(id -u)" || "$RUN_GID" != "$(id -g)" ) ]]; then die '普通用户请使用自己的 UID/GID，或用 sudo 运行。'; fi
  setting TIMEZONE '时区' "${TIMEZONE:-Asia/Shanghai}" "$TIMEZONE_ARG"
  [[ "$TIMEZONE" =~ ^[a-zA-Z0-9_+/-]+$ && "$TIMEZONE" != *..* ]] || die '时区格式不正确。'
  [[ ! -d /usr/share/zoneinfo || -f "/usr/share/zoneinfo/$TIMEZONE" ]] || die '系统中找不到该时区。'
  setting HEAP 'Java 最大堆内存（建议主机至少预留 2GB 可用内存）' "${HEAP:-1g}" "$HEAP_ARG"
  [[ "$HEAP" =~ ^[1-9][0-9]*[mMgG]$ ]] || die '内存格式应为 1024m、2g 等。'
  set_probe_host
}
settings_key() {
  printf '%s\n' "$PORT" "$BIND" "$DATA_DIR" "$LIBRARY_SUBDIR" "$DATA_WRITE" "$RUN_UID" "$RUN_GID" "$TIMEZONE" "$HEAP"
}
prepare_data() { helper prepare-data "$DATA_DIR" "$LIBRARY_SUBDIR" "$RUN_UID" "$RUN_GID"; }
permission_check() {
  local config_path=$1 image=$2 data_mount="type=bind,source=$DATA_DIR,target=/data" library_path=/data
  [[ "$LIBRARY_SUBDIR" == . ]] || library_path+=/"$LIBRARY_SUBDIR"
  [[ "$DATA_WRITE" == true ]] || data_mount+=,readonly
  docker run --rm --network none --user "$RUN_UID:$RUN_GID" \
    --cap-drop ALL --security-opt no-new-privileges:true \
    --mount "type=bind,source=$config_path,target=/config" \
    --mount "$data_mount" --env "KOMGA_DATA_WRITE=$DATA_WRITE" --env "KOMGA_LIBRARY_PATH=$library_path" \
    --entrypoint /bin/sh "$image" -ec \
    'test -w /config && test -r /data && test -x /data && test -r "$KOMGA_LIBRARY_PATH" && test -x "$KOMGA_LIBRARY_PATH" && { [ "$KOMGA_DATA_WRITE" != true ] || { test -w /data && test -w "$KOMGA_LIBRARY_PATH"; }; }'
}
cleanup_probe() {
  if [[ -n "$PERMISSION_PROBE" ]]; then rmdir -- "$PERMISSION_PROBE" || true; PERMISSION_PROBE=; fi
}
preflight_settings() {
  local image=$1
  prepare_data
  PERMISSION_PROBE=$(mktemp -d "$INSTALL_DIR/.permission-check.XXXXXX")
  chmod 755 "$PERMISSION_PROBE"
  if [[ $EUID == 0 ]]; then chown "$RUN_UID:$RUN_GID" "$PERMISSION_PROBE"; fi
  if ! permission_check "$PERMISSION_PROBE" "$image"; then
    cleanup_probe
    die '新 UID/GID 无法访问共享父目录或默认子目录；请检查目录权限或 SELinux 挂载策略。旧服务尚未停止。'
  fi
  cleanup_probe
}
create_container() {
  local name=$1 image=$2 bind=$3 port=$4 phase=$5 data_mount
  data_mount="type=bind,source=$DATA_DIR,target=/data"
  [[ "$DATA_WRITE" == true ]] || data_mount+=,readonly
  docker create --name "$name" \
    --label "io.komga.installer.path=$INSTALL_DIR" --label "io.komga.installer.phase=$phase" \
    --user "$RUN_UID:$RUN_GID" --publish "$bind:$port:25600/tcp" \
    --mount "type=bind,source=$INSTALL_DIR/config,target=/config" --mount "$data_mount" \
    --env "TZ=$TIMEZONE" --env "JAVA_TOOL_OPTIONS=-Xmx$HEAP" \
    --restart unless-stopped --init --stop-timeout 60 \
    --cap-drop ALL --security-opt no-new-privileges:true --pids-limit 512 \
    --log-driver json-file --log-opt max-size=10m --log-opt max-file=3 \
    --health-cmd 'curl -fsS http://127.0.0.1:25600/actuator/health || exit 1' \
    --health-interval 30s --health-timeout 10s --health-start-period 120s --health-retries 5 \
    "$image" >/dev/null
}
wait_ready() {
  local name=$1 port=$2 host=${3:-127.0.0.1} started=$SECONDS notice=$SECONDS
  while (( SECONDS - started < 240 )); do
    running "$name" || return 1
    KOMGA_PROBE_HOST="$host" helper ready "$port" && return 0
    if (( SECONDS >= notice )); then
      printf '等待 Komga 启动（%s/约 240 秒）……\n' "$((SECONDS - started))"
      notice=$((SECONDS + 20))
    fi
    sleep 2
  done
  return 1
}
diagnostics() {
  printf '查看日志：运行 bash %q，选择“查看日志”。\n' "$INSTALL_DIR/update.sh" >&2
}
save_management_scripts() { helper scripts "$SELF_PATH" "$INSTALL_DIR"; }

# 更新与配置变更共用事务；配置备份在停机后制作。
rollback() {
  local failed=0
  trap - ERR INT TERM
  set +e
  case "$TX_KIND" in
    update)
      say '变更未完成，正在恢复旧容器、原配置和数据库……' >&2
      if container_exists "$NAME"; then
        owned "$NAME" && docker rm -f "$NAME" >/dev/null || failed=1
      fi
      if [[ -n "$TX_BACKUP" && -s "$TX_BACKUP" && "$failed" == 0 ]]; then
        if mv -- "$INSTALL_DIR/config" "$INSTALL_DIR/backups/failed-config-$(date -u +%Y%m%dT%H%M%SZ)-$$"; then
          tar -xzpf "$TX_BACKUP" -C "$INSTALL_DIR" || failed=1
        else failed=1; fi
      else
        failed=1
      fi
      if container_exists "$TX_OLD"; then docker rename "$TX_OLD" "$NAME" || failed=1; fi
      if [[ "$TX_RUNNING" == true && "$failed" == 0 ]]; then docker start "$NAME" >/dev/null || failed=1; fi
      ((failed == 0)) && say '已恢复原配置、旧版本及数据库。' >&2
      ;;
    stopped)
      if [[ -n "$TX_OLD" ]] && container_exists "$TX_OLD" && ! container_exists "$NAME"; then
        docker rename "$TX_OLD" "$NAME" || failed=1
      fi
      if [[ "$TX_RUNNING" == true ]]; then docker start "$NAME" >/dev/null || failed=1; fi
      ;;
    setup)
      # 保留未公开的失败容器，便于读取日志，start 重试时会清理。
      if container_exists "$NAME-setup"; then
        owned "$NAME-setup" && docker stop -t 60 "$NAME-setup" >/dev/null || failed=1
      fi
      ;;
  esac
  cleanup_probe
  TX_KIND=
  if ((failed)); then printf '自动恢复未全部完成，请保留 %s 中的备份并检查容器状态。\n' "$INSTALL_DIR/backups" >&2; fi
  return 0
}
on_error() {
  local code=$1
  rollback
  printf '操作失败（退出码 %s）。\n' "$code" >&2
  exit "$code"
}
snapshot() {
  local suffix=$1 tmp
  mkdir -p -- "$INSTALL_DIR/backups"
  TX_BACKUP="$INSTALL_DIR/backups/$(date -u +%Y%m%dT%H%M%SZ)-$$-$suffix.tar.gz"
  tmp="$TX_BACKUP.partial"
  tar -czpf "$tmp" -C "$INSTALL_DIR" config install.json credentials.json
  mv -- "$tmp" "$TX_BACKUP"
  printf '备份已保存：%s\n' "$TX_BACKUP"
}
bootstrap() {
  local setup_port
  if container_exists "$NAME-setup"; then
    assert_owned "$NAME-setup"
    docker rm -f "$NAME-setup" >/dev/null
  fi
  setup_port=$(helper port random)
  TX_KIND=setup
  say '先在本机临时端口启动，创建并验证管理员账号……'
  create_container "$NAME-setup" "$IMAGE_ID" 127.0.0.1 "$setup_port" setup
  docker start "$NAME-setup" >/dev/null
  if ! wait_ready "$NAME-setup" "$setup_port"; then
    rollback; diagnostics; die '首次启动失败。处理日志中的原因后运行 update.sh，选择“启动/重试初始化”。'
  fi
  if ! KOMGA_PROBE_HOST=127.0.0.1 helper claim "$INSTALL_DIR/credentials.json" "$setup_port"; then
    rollback; die '管理员初始化/登录验证失败。保留配置及凭据文件，排查后运行 update.sh，选择“启动/重试初始化”。'
  fi
  docker stop -t 60 "$NAME-setup" >/dev/null
  docker rm "$NAME-setup" >/dev/null
  helper set "$CONFIG" initialized true
  INITIALIZED=true
  TX_KIND=
}
install_service() {
  [[ ! -e "$CONFIG" ]] || die '该目录已经安装过，请运行 update.sh；首次安装失败时选择“启动/重试初始化”。'
  [[ ! -e "$INSTALL_DIR/config" ]] || die 'config 目录已存在但无安装状态，停止以保护旧数据库；请换安装目录。'
  local generated email password password_again name_default
  VERSION=$(resolve_version)
  say "将安装 Komga 正式版 $VERSION。"
  ask REPOSITORY '镜像仓库（gotson/komga 或 ghcr.io/gotson/komga）' gotson/komga
  [[ "$REPOSITORY" == gotson/komga || "$REPOSITORY" == ghcr.io/gotson/komga ]] || die '只支持 Komga 官方仓库。'
  runtime_settings
  name_default="komga-$PORT"
  ask NAME '容器名称' "$name_default"
  [[ "$NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$ ]] || die '容器名称格式不正确。'
  ! container_exists "$NAME" || die "容器名 $NAME 已被使用。"
  ! container_exists "$NAME-setup" || die "容器名 $NAME-setup 已被使用。"
  generated=$(helper random)
  email=${EMAIL_ARG:-}
  [[ -n "$email" ]] || ask email '管理员邮箱，random 表示随机' random
  [[ "$email" != random ]] || email=${generated%%$'\n'*}
  helper email "$email"
  if (( YES )); then password=${generated#*$'\n'}
  else
    read -r -s -p '管理员密码（回车随机生成，至少 12 个 ASCII 字符）：' password
    printf '\n'
    if [[ -z "$password" ]]; then password=${generated#*$'\n'}
    else
      read -r -s -p '再次输入密码：' password_again
      printf '\n'
      [[ "$password" == "$password_again" ]] || die '两次密码不一致。'
    fi
  fi
  local LC_ALL=C
  [[ ${#password} -ge 12 && ${#password} -le 128 && "$password" != *[!\ -~]* ]] || die '密码需为 12–128 个可打印 ASCII 字符。'
  [[ "$password" != ' '* && "$password" != *' ' ]] || die '密码首尾不能包含空格。'
  say "拉取官方镜像 $REPOSITORY:$VERSION……"
  docker pull "$REPOSITORY:$VERSION"
  IMAGE_ID=$(docker image inspect --format '{{.Id}}' "$REPOSITORY:$VERSION")
  local fs_type
  fs_type=$(stat -f -c %T "$INSTALL_DIR")
  case "$fs_type" in nfs*|cifs|smb*|fuse.sshfs|9p|ceph|glusterfs)
    die 'Komga 配置和数据库需要本地文件系统，不能放在网络挂载中；请更换 --dir。';;
  esac
  prepare_data
  mkdir -p -- "$INSTALL_DIR/config" "$INSTALL_DIR/backups"
  chmod 755 "$INSTALL_DIR/config"
  if [[ $EUID == 0 ]]; then chown "$RUN_UID:$RUN_GID" "$INSTALL_DIR/config"; fi
  if ! permission_check "$INSTALL_DIR/config" "$IMAGE_ID"; then
    rmdir -- "$INSTALL_DIR/config" || true
    die '容器 UID/GID 无法写入配置或访问共享父目录及默认子目录。请调整 UID/GID、目录权限或 SELinux 挂载策略后重试。'
  fi
  save_management_scripts
  KOMGA_SETUP_EMAIL="$email" KOMGA_SETUP_PASSWORD="$password" helper credentials "$INSTALL_DIR/credentials.json"
  unset password password_again generated
  helper save "$CONFIG" "$NAME" "$PORT" "$BIND" "$DATA_DIR" "$RUN_UID" "$RUN_GID" \
    "$TIMEZONE" "$HEAP" "$REPOSITORY" "$VERSION" "$IMAGE_ID" "$DATA_WRITE" "$LIBRARY_SUBDIR"
  start_service
  show_info
}
start_service() {
  load_config
  if [[ "$INITIALIZED" != true ]]; then
    if container_exists "$NAME"; then die '未初始化的安装存在正式容器，请先排查容器来源。'; fi
    bootstrap
  fi
  if container_exists "$NAME"; then
    assert_owned "$NAME"
    running "$NAME" || docker start "$NAME" >/dev/null
  else
    helper port "$PORT" >/dev/null
    create_container "$NAME" "$IMAGE_ID" "$BIND" "$PORT" service
    docker start "$NAME" >/dev/null
  fi
  wait_ready "$NAME" "$PORT" "$PROBE_HOST" || { diagnostics; die '启动失败或超时，请检查日志。'; }
  say 'Komga 已启动。'
}
update_service() {
  load_config
  [[ "$INITIALIZED" == true ]] || die '请先运行 update.sh，选择“启动/重试初始化”。'
  container_exists "$NAME" || die '容器不存在，请运行 update.sh，选择“启动/重试初始化”。'
  assert_owned "$NAME"
  local new_version=$VERSION new_image=$IMAGE_ID old_id old_settings old_uid=$RUN_UID old_gid=$RUN_GID
  old_settings=$(settings_key)
  if [[ "$ACTION" == configure ]]; then
    CONFIGURE_WIZARD=1
  elif [[ "$KOMGA_SCRIPT_ROLE" == core ]] && (( CONFIGURE_WIZARD == 0 && RUNTIME_ARGS == 0 && YES == 0 )) && [[ -t 0 ]]; then
    if confirm '更新前是否同时修改共享目录、端口等配置？'; then CONFIGURE_WIZARD=1; fi
  fi
  if [[ "$ACTION" == configure || "$CONFIGURE_WIZARD" == 1 || "$RUNTIME_ARGS" == 1 ]]; then runtime_settings; fi
  if [[ "$ACTION" == update ]]; then
    new_version=$(resolve_version)
    say "拉取 Komga 正式版 $new_version……"
    docker pull "$REPOSITORY:$new_version"
    new_image=$(docker image inspect --format '{{.Id}}' "$REPOSITORY:$new_version")
  fi
  old_id=$(docker inspect -f '{{.Image}}' "$NAME")
  if [[ "$new_image" == "$old_id" && "$(settings_key)" == "$old_settings" ]]; then
    say '版本及配置未改变，无需重建容器。'
    return
  fi
  preflight_settings "$new_image"
  TX_RUNNING=false
  running "$NAME" && TX_RUNNING=true
  TX_KIND=stopped
  docker stop -t 60 "$NAME" >/dev/null
  snapshot "before-$ACTION-$new_version"
  TX_OLD="$NAME-rollback-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  docker rename "$NAME" "$TX_OLD"
  TX_KIND=update
  if [[ "$RUN_UID:$RUN_GID" != "$old_uid:$old_gid" && $EUID == 0 ]]; then
    # 仅变更本安装的配置树，不跟随符号链接，不触碰已有漫画文件。
    chown -hR "$RUN_UID:$RUN_GID" "$INSTALL_DIR/config"
  fi
  permission_check "$INSTALL_DIR/config" "$new_image"
  create_container "$NAME" "$new_image" "$BIND" "$PORT" service
  docker start "$NAME" >/dev/null
  if ! wait_ready "$NAME" "$PORT" "$PROBE_HOST"; then
    rollback; diagnostics; die '新容器启动失败，已尝试恢复原配置、旧容器和数据库。'
  fi
  if [[ "$TX_RUNNING" != true ]]; then docker stop -t 60 "$NAME" >/dev/null; fi
  helper set "$CONFIG" version "$new_version" image_id "$new_image" port "$PORT" bind "$BIND" \
    data_dir "$DATA_DIR" library_subdir "$LIBRARY_SUBDIR" uid "$RUN_UID" gid "$RUN_GID" \
    timezone "$TIMEZONE" heap "$HEAP" data_write "$DATA_WRITE"
  TX_KIND=
  docker rm "$TX_OLD" >/dev/null || say "旧容器 $TX_OLD 未清理，可稍后手动处理。"
  say "变更成功：$VERSION → $new_version。备份保留于 $TX_BACKUP"
  show_settings
  say '共享目录改变后，请在 Komga 网页核对已有资料库的目录；账号和密码继续使用原来的设置。'
}
backup_service() {
  load_config
  TX_RUNNING=false
  if container_exists "$NAME"; then
    assert_owned "$NAME"
    running "$NAME" && TX_RUNNING=true
    TX_KIND=stopped
    docker stop -t 60 "$NAME" >/dev/null
  fi
  snapshot manual
  [[ "$TX_RUNNING" != true ]] || docker start "$NAME" >/dev/null
  TX_KIND=
  say '备份包含配置、数据库和初始凭据；漫画原文件需另行备份。'
}
show_settings() {
  load_config
  printf '\n容器：%s\n版本：%s\n端口：%s\n共享父目录：%s（容器内 /data）\n' "$NAME" "$VERSION" "$PORT" "$DATA_DIR"
  local library_path=/data
  [[ "$LIBRARY_SUBDIR" == . ]] || library_path+=/"$LIBRARY_SUBDIR"
  printf '默认漫画目录：%s\nUID/GID：%s:%s\n时区：%s\nJava 最大堆：%s\n允许写入共享目录：%s\n' \
    "$library_path" "$RUN_UID" "$RUN_GID" "$TIMEZONE" "$HEAP" "$DATA_WRITE"
  if [[ "$BIND" == 0.0.0.0 ]]; then printf '访问地址：http://服务器IP:%s\n本机访问：http://127.0.0.1:%s\n' "$PORT" "$PORT"
  else printf '访问地址：http://%s:%s\n' "$BIND" "$PORT"; fi
  printf '网页新建资料库时选择 %s，也可选择 /data 下的其他子目录。\n' "$library_path"
}
show_info() {
  show_settings
  helper info "$INSTALL_DIR/credentials.json"
  printf '凭据文件：%s/credentials.json（权限 600）\n' "$INSTALL_DIR"
  printf '更新或修改设置：sudo bash %q\n' "$INSTALL_DIR/update.sh"
  say '外网访问需配置路由/安全组，并建议使用 HTTPS 反向代理。'
}
menu() { update_menu; ACTION=$ENTRY_ACTION; CONFIGURE_WIZARD=$ENTRY_CONFIGURE; }

main() {
  [[ "$(uname -s)" == Linux ]] || die '脚本适用于 Linux Docker 主机。'
  [[ ${BASH_VERSINFO[0]} -ge 4 ]] || die '需要 Bash 4 或更新版本。'
  local action_set=0 script_dir
  script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
  [[ ! -f "$script_dir/install.json" ]] || INSTALL_DIR=$script_dir
  while (($#)); do
    case "$1" in
      install|update|configure|start|stop|restart|status|logs|backup|info|menu)
        ((action_set == 0)) || die '只能指定一个命令。'
        ACTION=$1; action_set=1; shift;;
      --dir|--port|--email|--version|--data-dir|--library-subdir|--bind|--uid|--gid|--timezone|--heap|--data-write)
        (($# >= 2)) || die "$1 缺少参数。"
        [[ -n "$2" && "$2" != --* ]] || die "$1 缺少有效参数。"
        case "$1" in
          --dir) INSTALL_DIR=$2;; --email) EMAIL_ARG=$2;; --version) VERSION_ARG=$2;;
          --port) PORT_ARG=$2; RUNTIME_ARGS=1;; --data-dir) DATA_DIR_ARG=$2; RUNTIME_ARGS=1;;
          --library-subdir) LIBRARY_SUBDIR_ARG=$2; RUNTIME_ARGS=1;;
          --bind) BIND_ARG=$2; RUNTIME_ARGS=1;; --uid) UID_ARG=$2; RUNTIME_ARGS=1;;
          --gid) GID_ARG=$2; RUNTIME_ARGS=1;; --timezone) TIMEZONE_ARG=$2; RUNTIME_ARGS=1;;
          --heap) HEAP_ARG=$2; RUNTIME_ARGS=1;; --data-write) DATA_WRITE_ARG=$2; RUNTIME_ARGS=1;;
        esac
        shift 2;;
      --configure) CONFIGURE_WIZARD=1; shift;;
      --yes) YES=1; shift;;
      -h|--help) usage; return;;
      *) die "未知参数：$1";;
    esac
  done
  ensure_dependencies
  INSTALL_DIR=$(helper path "$INSTALL_DIR")
  case "$INSTALL_DIR" in
    /opt|/etc|/usr|/var|/home|/root|/srv|/tmp|/mnt|/media|/run|/boot|/dev|/proc|/sys)
      die '请使用独立子目录，例如 /opt/komga，避免修改系统目录权限。';;
  esac
  CONFIG="$INSTALL_DIR/install.json"
  SELF_PATH=$(readlink -f -- "${BASH_SOURCE[0]}")
  [[ "$ACTION" != menu ]] || menu
  if [[ "$ACTION" != install && -n "$EMAIL_ARG" ]]; then die '--email 仅适用于首次安装；已有账号请在网页中修改。'; fi
  if [[ "$RUNTIME_ARGS" == 1 && "$ACTION" != install && "$ACTION" != configure && "$ACTION" != update ]]; then die '运行配置选项仅适用于 install/configure/update。'; fi
  if [[ "$CONFIGURE_WIZARD" == 1 && "$ACTION" != update ]]; then die '--configure 仅适用于 update。'; fi
  if [[ "$ACTION" != install && "$ACTION" != update && -n "$VERSION_ARG" ]]; then die '--version 仅适用于 install/update。'; fi
  if [[ "$ACTION" == install ]]; then
    helper install-dir "$INSTALL_DIR"
    mkdir -p -- "$INSTALL_DIR" || die '无法创建安装目录，请使用 sudo 或指定可写的 --dir。'
    [[ -w "$INSTALL_DIR" ]] || die '安装目录不可写，请使用 sudo 或更换 --dir。'
    chmod 700 "$INSTALL_DIR"
  else [[ -f "$CONFIG" ]] || die "未找到配置 $CONFIG，请指定正确的 --dir。"; fi
  exec 9>"$INSTALL_DIR/.komga.lock"
  flock -n 9 || die '同一安装目录有其他管理操作在执行，请稍后重试。'
  trap 'on_error $?' ERR
  trap 'on_error 130' INT
  trap 'on_error 143' TERM
  if [[ "$KOMGA_SCRIPT_ROLE" == update ]]; then save_management_scripts; fi
  if [[ "$ACTION" == info ]]; then show_info; return; fi
  ensure_docker
  case "$ACTION" in
    install) install_service;; update|configure) update_service;; start) start_service;; backup) backup_service;;
    status)
      show_settings
      if container_exists "$NAME"; then
        assert_owned "$NAME"
        docker inspect -f '容器：{{.Name}}  状态：{{.State.Status}}  镜像：{{.Config.Image}}' "$NAME"
      else say '容器不存在，请运行 update.sh，选择“启动/重试初始化”。'; fi;;
    logs)
      load_config
      if ! container_exists "$NAME" && container_exists "$NAME-setup"; then NAME="$NAME-setup"; fi
      assert_owned "$NAME"
      flock -u 9
      docker logs --tail 100 --follow "$NAME";;
    stop|restart)
      load_config
      assert_owned "$NAME"
      if [[ "$ACTION" == stop ]]; then docker stop -t 60 "$NAME"; else docker restart -t 60 "$NAME"; fi;;
  esac
}
update_menu() {
  local choice
  cat <<'EOF'

Komga 更新和设置
1）更新 Komga
2）修改设置（下载文件夹、端口等）
3）更新 Komga 并修改设置
4）查看状态
5）启动/重试初始化
6）停止 Komga
7）重启 Komga
8）查看日志
9）备份数据库和配置
10）查看登录信息
0）退出
EOF
  [[ -t 0 ]] || die '请在终端中运行 update.sh；无需交互的更新请加 --yes。'
  read -r -p '请选择：' choice
  case "$choice" in
    1) ENTRY_ACTION=update;;
    2) ENTRY_ACTION=configure;;
    3) ENTRY_ACTION=update; ENTRY_CONFIGURE=1;;
    4) ENTRY_ACTION=status;;
    5) ENTRY_ACTION=start;;
    6) ENTRY_ACTION=stop;;
    7) ENTRY_ACTION=restart;;
    8) ENTRY_ACTION=logs;;
    9) ENTRY_ACTION=backup;;
    10) ENTRY_ACTION=info;;
    0) exit 0;;
    *) die '请选择菜单中的数字。';;
  esac
}

# 两份发布脚本各有固定入口；下载单个文件即可使用。
entry_main() {
  [[ "$KOMGA_SCRIPT_ROLE" == install || "$KOMGA_SCRIPT_ROLE" == update ]] || die '这是内部维护文件，请运行 install.sh 或 update.sh。'
  local chosen_dir=/opt/komga script_dir dir_given=0 assume_yes=0 direct=0 settings=0
  local -a forwarded=()
  ENTRY_CONFIGURE=0
  ENTRY_ACTION=$KOMGA_SCRIPT_ROLE
  script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
  [[ ! -f "$script_dir/install.json" ]] || chosen_dir=$script_dir
  while (($#)); do
    case "$1" in
      -h|--help) usage; return;;
      --dir)
        (($# >= 2)) || die '--dir 后需要填写安装目录。'
        [[ -n "$2" && "$2" != --* ]] || die '--dir 后需要填写安装目录。'
        chosen_dir=$2; dir_given=1; shift 2;;
      --yes) assume_yes=1; direct=1; forwarded+=("$1"); shift;;
      --settings)
        [[ "$KOMGA_SCRIPT_ROLE" == update ]] || die '--settings 请用于 update.sh。'
        settings=1; direct=1; shift;;
      --configure)
        [[ "$KOMGA_SCRIPT_ROLE" == update ]] || die '--configure 请用于 update.sh。'
        ENTRY_CONFIGURE=1; direct=1; shift;;
      --port|--email|--version|--data-dir|--library-subdir|--bind|--uid|--gid|--timezone|--heap|--data-write)
        (($# >= 2)) || die "$1 缺少参数。"
        [[ -n "$2" && "$2" != --* ]] || die "$1 缺少有效参数。"
        forwarded+=("$1" "$2"); direct=1; shift 2;;
      *) die "不支持的参数：$1。直接运行 $KOMGA_SCRIPT_ROLE.sh 即可，查看帮助请加 --help。";;
    esac
  done
  (( settings == 0 || ENTRY_CONFIGURE == 0 )) || die '--settings 和 --configure 请选择其中一个。'
  YES=$assume_yes
  if (( dir_given == 0 && assume_yes == 0 )) && [[ -t 0 ]]; then
    if [[ "$KOMGA_SCRIPT_ROLE" == install ]]; then
      ask chosen_dir 'Komga 管理文件安装到哪个目录' "$chosen_dir"
    else
      ask chosen_dir '原来的 Komga 安装目录（里面有 install.json）' "$chosen_dir"
    fi
  fi
  if [[ "$KOMGA_SCRIPT_ROLE" == update ]]; then
    [[ -f "$chosen_dir/install.json" ]] || die "这里没有找到原安装：$chosen_dir。请用 --dir 指定包含 install.json 的目录。"
    if (( settings )); then ENTRY_ACTION=configure
    elif (( direct == 0 )); then update_menu; fi
  fi
  (( ENTRY_CONFIGURE == 0 )) || forwarded+=(--configure)
  main "$ENTRY_ACTION" --dir "$chosen_dir" "${forwarded[@]}"
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then entry_main "$@"; fi
