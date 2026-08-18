#!/usr/bin/env bash
# One-click IPv6-only Hysteria 2 installer for Debian/Ubuntu.
# Uses the official Hysteria 2 installer. A self-signed certificate is generated
# because this script is designed for an IPv6 address without a domain name.
# For production, use a domain with a trusted certificate instead.
# Optional environment variables:
#   PORT=23456
#   CLIENT_IPV6=2001:db8::1234/128
#   LOCAL_PACKAGE=/root/hysteria-linux-amd64

set -Eeuo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 root 运行此脚本。" >&2
  exit 1
fi

. /etc/os-release
case "${ID:-}" in
  debian|ubuntu) ;;
  *) echo "仅支持 Debian/Ubuntu。当前系统：${ID:-unknown}" >&2; exit 1 ;;
esac

command -v systemctl >/dev/null 2>&1 || { echo "需要 systemd。" >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive

LOCAL_PACKAGE="${LOCAL_PACKAGE:-}"
MANUAL_PACKAGE=0
if [[ -z "${LOCAL_PACKAGE}" && -t 0 ]]; then
  echo
  echo "Hysteria 2 安装方式："
  echo "  1) 自动下载（IPv6 加速源 -> IPv4 官方源）"
  echo "  2) 手动安装 GitHub 官方 Release 二进制"
  echo "本地模式只接受文件名为 hysteria-linux-amd64 的官方 GitHub x86_64 Release 二进制。"
  echo "注意：文件上传到 VPS 后，脚本无法仅凭路径证明其最初来自 GitHub。"
  read -r -p "是否使用手动下载的 GitHub 官方安装包？[y/N]：" USE_LOCAL_PACKAGE
  case "${USE_LOCAL_PACKAGE:-N}" in
    y|Y|yes|YES)
      read -r -p "请输入已上传到 VPS 的安装包路径：" LOCAL_PACKAGE
      ;;
    *)
      LOCAL_PACKAGE=""
      ;;
  esac
fi
if [[ -n "${LOCAL_PACKAGE}" ]]; then
  MANUAL_PACKAGE=1
fi
apt-get update
apt-get install -y curl openssl ca-certificates iproute2 file

IFACE="$(ip -6 route show default | awk 'NR == 1 {print $5}')"
[[ -n "${IFACE}" ]] || { echo "未找到 IPv6 默认路由。" >&2; exit 1; }
SERVER_IPV6="$(ip -6 -o addr show dev "${IFACE}" scope global | awk 'NR == 1 {split($4,a,"/"); print a[1]}')"
[[ -n "${SERVER_IPV6}" ]] || { echo "未找到 VPS 全局 IPv6 地址。" >&2; exit 1; }

if [[ -z "${PORT:-}" ]]; then PORT="$(shuf -i 20000-50000 -n 1)"; fi
[[ "${PORT}" =~ ^[0-9]+$ ]] && (( PORT >= 1024 && PORT <= 65535 )) || { echo "PORT 必须为 1024-65535。" >&2; exit 1; }

CLIENT_IPV6="${CLIENT_IPV6:-}"
if [[ -z "${CLIENT_IPV6}" && -t 0 ]]; then
  read -r -p "请输入允许访问的客户端 IPv6/CIDR（留空允许任意 IPv6，仅靠密码保护）：" CLIENT_IPV6
fi
if [[ -n "${CLIENT_IPV6}" ]]; then
  [[ "${CLIENT_IPV6}" =~ ^[0-9A-Fa-f:]+(/[0-9]{1,3})?$ ]] || { echo "CLIENT_IPV6 格式不正确。" >&2; exit 1; }
fi

install_hysteria_local_package() {
  local package="$1"
  local package_name
  local description

  [[ -n "${package}" ]] || { echo "未提供 Hysteria 2 安装包路径。" >&2; return 1; }
  [[ -f "${package}" && ! -L "${package}" ]] || { echo "Hysteria 2 安装包不是普通文件：${package}" >&2; return 1; }
  package_name="$(basename -- "${package}")"
  [[ "${package_name}" == "hysteria-linux-amd64" ]] || {
    echo "拒绝安装：文件名必须严格为 hysteria-linux-amd64（官方 GitHub x86_64 Release 资产）。" >&2
    return 1
  }
  command -v file >/dev/null 2>&1 || { echo "缺少 file，无法验证 Hysteria 2 架构。" >&2; return 1; }
  description="$(file -b "${package}")"
  if [[ ! "${description}" =~ ELF[[:space:]]+64-bit.*(x86-64|x86_64) ]]; then
    echo "拒绝安装：文件不是 x86_64 ELF 64 位程序（检测结果：${description}）。" >&2
    return 1
  fi
  if ! grep -a -qiE 'hysteria|apernet' "${package}"; then
    echo "拒绝安装：文件不像官方 Hysteria 2 二进制。" >&2
    return 1
  fi

  install -m 0755 "${package}" /usr/local/bin/hysteria
  echo "已验证并安装 GitHub 官方格式 Hysteria 2 包：${package_name}"
}

ensure_hysteria_user() {
  if ! id hysteria >/dev/null 2>&1; then
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin hysteria
  fi
}
# GitHub is not always reachable from IPv6-only VPSs. Download the official
# installer through an IPv6-capable mirror when needed, then patch its GitHub
# release URLs to use the same mirror.
fetch_first_family() {
  local family="$1"
  local output="$2"
  shift 2
  local url
  [[ "${family}" == "4" || "${family}" == "6" ]] || return 2
  for url in "$@"; do
    echo "尝试 IPv${family} 下载：${url}"
    if curl "-${family}" -fL --connect-timeout 20 --max-time 180 \
      --retry 5 --retry-delay 10 --retry-max-time 300 \
      --retry-all-errors --retry-connrefused "${url}" -o "${output}" && [[ -s "${output}" ]]; then
      return 0
    fi
    rm -f "${output}"
  done
  return 1
}

HysteriaInstalled=0
if [[ "${MANUAL_PACKAGE}" -eq 1 ]]; then
  install_hysteria_local_package "${LOCAL_PACKAGE}"
  ensure_hysteria_user
  HysteriaInstalled=1
else
HY2Installer=/tmp/hysteria2-install.sh
if ! fetch_first_family 6 "${HY2Installer}" \
  "https://get.hy2.sh/" \
  "https://ghfast.top/https://get.hy2.sh/" \
  "https://axisnow.gh-proxy.org/https://get.hy2.sh/" \
  "https://v4.gh-proxy.org/https://get.hy2.sh/" \
  "https://gh-proxy.org/https://get.hy2.sh/" \
  "https://cdn.gh-proxy.org/https://get.hy2.sh/" \
  "https://v6.gh-proxy.org/https://get.hy2.sh/" \
  "https://hk.gh-proxy.org/https://get.hy2.sh/" \
  "https://edgeone.gh-proxy.org/https://get.hy2.sh/" \
  "https://gh-proxy.com/https://get.hy2.sh/" \
  "https://ghproxy.net/https://get.hy2.sh/" || ! grep -q -E 'Hysteria|hysteria|HY2' "${HY2Installer}"; then
  echo "IPv6 加速源均失败或返回内容异常，最后尝试官方 IPv4 get.hy2.sh。" >&2
  rm -f "${HY2Installer}"
  fetch_first_family 4 "${HY2Installer}" \
    "https://get.hy2.sh/" \
    || { echo "无法下载 Hysteria 2 安装脚本，请检查 IPv6/IPv4 出口或代理镜像。" >&2; exit 1; }
fi

grep -q -E 'Hysteria|hysteria|HY2' "${HY2Installer}" || { echo "下载到的 Hysteria 2 安装脚本内容异常。" >&2; exit 1; }

HysteriaInstalled=0
for DownloadPlan in \
  "6|https://ghfast.top/https://" \
  "6|https://axisnow.gh-proxy.org/https://" \
  "6|https://v4.gh-proxy.org/https://" \
  "6|https://gh-proxy.org/https://" \
  "6|https://cdn.gh-proxy.org/https://" \
  "6|https://v6.gh-proxy.org/https://" \
  "6|https://hk.gh-proxy.org/https://" \
  "6|https://edgeone.gh-proxy.org/https://" \
  "6|https://gh-proxy.com/https://" \
  "6|https://ghproxy.net/https://" \
  "4|"; do
  ProxyFamily="${DownloadPlan%%|*}"
  ProxyPrefix="${DownloadPlan#*|}"
  if [[ -n "${ProxyPrefix}" ]]; then
    GithubRoot="${ProxyPrefix}github.com/"
    RawRoot="${ProxyPrefix}raw.githubusercontent.com/"
    ApiRoot="${ProxyPrefix}api.github.com/"
  else
    GithubRoot="https://github.com/"
    RawRoot="https://raw.githubusercontent.com/"
    ApiRoot="https://api.github.com/"
    echo "最后尝试官方 IPv4 + GitHub 下载。" >&2
  fi
  Patched="/tmp/hysteria2-install-patched-${RANDOM}.sh"
  sed \
    -e "s#https://github.com/#${GithubRoot}#g" \
    -e "s#https://raw.githubusercontent.com/#${RawRoot}#g" \
    -e "s#https://api.github.com/#${ApiRoot}#g" \
    -e 's/^[[:space:]]*curl[[:space:]]*()[[:space:]]*{/official_curl() {/' \
    "${HY2Installer}" > "${Patched}"
  Candidate="/tmp/hysteria2-install-${RANDOM}.sh"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    cat <<HY2_CURL_WRAPPER
# The official installer downloads the binary with curl.
# Rename its own curl() definition below so this selected-family wrapper remains active.
# Force the selected IP family and retry transient proxy/GitHub failures.
curl() {
  command curl "-${ProxyFamily}" -fL --connect-timeout 20 --max-time 600 \
    --retry 5 --retry-delay 10 --retry-max-time 600 \
    --retry-all-errors --retry-connrefused "\$@"
}
HY2_CURL_WRAPPER
    tail -n +2 "${Patched}"
  } > "${Candidate}"
  rm -f "${Patched}"
  if bash "${Candidate}"; then
    HysteriaInstalled=1
    break
  fi
  echo "当前 Hysteria 2 下载源失败，尝试下一个源。" >&2
  rm -f "${Candidate}"
done
rm -f "${HY2Installer}"
[[ "${HysteriaInstalled}" -eq 1 ]] || { echo "Hysteria 2 安装失败。" >&2; exit 1; }
HYSTERIA_BIN="$(command -v hysteria || true)"
[[ -x "${HYSTERIA_BIN}" ]] || HYSTERIA_BIN=/usr/local/bin/hysteria
[[ -x "${HYSTERIA_BIN}" ]] || { echo "Hysteria 2 安装失败。" >&2; exit 1; }
fi
[[ "${HysteriaInstalled}" -eq 1 ]] || { echo "Hysteria 2 安装失败。" >&2; exit 1; }
HYSTERIA_BIN="$(command -v hysteria || true)"
[[ -x "${HYSTERIA_BIN}" ]] || HYSTERIA_BIN=/usr/local/bin/hysteria
[[ -x "${HYSTERIA_BIN}" ]] || { echo "Hysteria 2 安装失败。" >&2; exit 1; }

HY2_DIR=/etc/hysteria
mkdir -p "${HY2_DIR}"
CERT_FILE="${HY2_DIR}/server.crt"
KEY_FILE="${HY2_DIR}/server.key"
CERT_CNF="${HY2_DIR}/cert.cnf"
cat > "${CERT_CNF}" <<EOF
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = ${SERVER_IPV6}

[v3_req]
subjectAltName = IP:${SERVER_IPV6}
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
EOF
openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
  -keyout "${KEY_FILE}" -out "${CERT_FILE}" -config "${CERT_CNF}" >/dev/null 2>&1
rm -f "${CERT_CNF}"

AUTH_PASSWORD="$(openssl rand -hex 24)"
CERT_PIN="$(openssl x509 -in "${CERT_FILE}" -outform DER | sha256sum | awk '{print $1}')"

# The official service normally runs as hysteria. Keep the files readable by
# that user while not exposing the private key to other users.
if id hysteria >/dev/null 2>&1; then
  HY2_GROUP="$(id -gn hysteria)"
  chown hysteria:"${HY2_GROUP}" "${CERT_FILE}" "${KEY_FILE}"
  chmod 640 "${CERT_FILE}" "${KEY_FILE}"
else
  chmod 600 "${CERT_FILE}" "${KEY_FILE}"
fi

CONFIG="${HY2_DIR}/config.yaml"
if [[ -f "${CONFIG}" ]]; then
  cp -a "${CONFIG}" "${CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
fi

cat > "${CONFIG}" <<EOF
# Generated by install-hysteria2-ipv6.sh
listen: "[::]:${PORT}"

auth:
  type: password
  password: "${AUTH_PASSWORD}"

tls:
  cert: ${CERT_FILE}
  key: ${KEY_FILE}
  sniGuard: disable
EOF

if id hysteria >/dev/null 2>&1; then
  chown hysteria:"${HY2_GROUP}" "${CONFIG}"
  chmod 640 "${CONFIG}"
else
  chmod 600 "${CONFIG}"
fi

if [[ "${MANUAL_PACKAGE}" -eq 1 ]]; then
  cat > /etc/systemd/system/hysteria-server.service <<EOF
[Unit]
Description=Hysteria 2 Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=hysteria
Group=hysteria
ExecStart=/usr/local/bin/hysteria server -c /etc/hysteria/config.yaml
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
fi
# The installer creates this service on Debian/Ubuntu.
systemctl daemon-reload
systemctl enable --now hysteria-server.service
systemctl restart hysteria-server.service
sleep 1
if ! systemctl is-active --quiet hysteria-server.service; then
  journalctl -u hysteria-server.service -n 50 --no-pager >&2 || true
  exit 1
fi

# Hysteria 2 uses QUIC, so the inbound port is UDP.
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q '^Status: active'; then
  if [[ -n "${CLIENT_IPV6}" ]]; then
    ufw allow from "${CLIENT_IPV6}" to any port "${PORT}" proto udp comment 'Hysteria2 IPv6'
  else
    ufw allow "${PORT}/udp" comment 'Hysteria2 IPv6'
  fi
fi

CLIENT_CONFIG=/root/hysteria2-client.yaml
umask 077
cat > "${CLIENT_CONFIG}" <<EOF
server: "[${SERVER_IPV6}]:${PORT}"
auth: "${AUTH_PASSWORD}"

tls:
  insecure: true
  pinSHA256: "${CERT_PIN}"

socks5:
  listen: 127.0.0.1:1080
EOF
chmod 600 "${CLIENT_CONFIG}"

# The URI is convenient for clients that support Hysteria 2 share links.
ENCODED_PIN="${CERT_PIN//:/%3A}"
HY2_URI="hysteria2://${AUTH_PASSWORD}@[${SERVER_IPV6}]:${PORT}/?insecure=1&pinSHA256=${ENCODED_PIN}"
INFO=/root/hysteria2-info.txt
cat > "${INFO}" <<EOF
protocol=hysteria2
server=[${SERVER_IPV6}]
port=${PORT}/udp
auth=${AUTH_PASSWORD}
certificate_sha256=${CERT_PIN}
client_ipv6=${CLIENT_IPV6:-ANY_IPV6}
client_config=${CLIENT_CONFIG}
hysteria2_uri=${HY2_URI}
EOF
chmod 600 "${INFO}"

echo
echo "Hysteria 2 IPv6 已安装并启动，且已设置开机自启动。"
echo "服务器：[${SERVER_IPV6}]"
echo "端口：${PORT}/udp"
echo "密码：${AUTH_PASSWORD}"
echo "客户端配置：${CLIENT_CONFIG}"
echo "连接信息：${INFO}"
echo
echo "注意：这是自签名 TLS 证书。客户端使用 pinSHA256 指纹固定，安全性高于直接关闭证书验证。"
echo "Hysteria 2 使用 UDP；还需要在 VPS 服务商控制台放行该 UDP 端口。"
