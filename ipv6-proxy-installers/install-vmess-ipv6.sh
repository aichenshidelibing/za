#!/usr/bin/env bash
# One-click IPv6-only VMess + WebSocket + TLS installer for Debian/Ubuntu.
# Uses the official Xray-install script. A self-signed certificate is generated
# because this script is designed for an IPv6 address without a domain name.
# For production, use a domain with a trusted certificate instead.
# Optional environment variables:
#   PORT=23456
#   CLIENT_IPV6=2001:db8::1234/128
#   LOCAL_PACKAGE=/root/Xray-linux-64.zip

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
  echo "VMess/Xray 安装方式："
  echo "  1) 自动下载（IPv6 加速源 -> IPv4 官方源）"
  echo "  2) 手动安装 GitHub 官方 Release 安装包"
  echo "本地模式只接受文件名为 Xray-linux-64.zip 的官方 GitHub x86_64 安装包。"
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
apt-get install -y curl openssl ca-certificates jq iproute2 unzip file

IFACE="$(ip -6 route show default | awk 'NR == 1 {print $5}')"
[[ -n "${IFACE}" ]] || { echo "未找到 IPv6 默认路由。" >&2; exit 1; }
SERVER_IPV6="$(ip -6 -o addr show dev "${IFACE}" scope global | awk 'NR == 1 {split($4,a,"/"); print a[1]}')"
[[ -n "${SERVER_IPV6}" ]] || { echo "未找到 VPS 全局 IPv6 地址。" >&2; exit 1; }

if [[ -z "${PORT:-}" ]]; then PORT="$(shuf -i 20000-50000 -n 1)"; fi
[[ "${PORT}" =~ ^[0-9]+$ ]] && (( PORT >= 1024 && PORT <= 65535 )) || { echo "PORT 必须为 1024-65535。" >&2; exit 1; }

CLIENT_IPV6="${CLIENT_IPV6:-}"
if [[ -z "${CLIENT_IPV6}" && -t 0 ]]; then
  read -r -p "请输入允许访问的客户端 IPv6/CIDR（留空允许任意 IPv6，仅靠 VMess UUID）：" CLIENT_IPV6
fi
if [[ -n "${CLIENT_IPV6}" ]]; then
  [[ "${CLIENT_IPV6}" =~ ^[0-9A-Fa-f:]+(/[0-9]{1,3})?$ ]] || { echo "CLIENT_IPV6 格式不正确。" >&2; exit 1; }
fi

install_xray_local_package() {
  local package="$1"
  local package_name
  local temp_dir
  local xray_file
  local description
  local data_file
  local data_name

  [[ -n "${package}" ]] || { echo "未提供 Xray 安装包路径。" >&2; return 1; }
  [[ -f "${package}" && ! -L "${package}" ]] || { echo "Xray 安装包不是普通文件：${package}" >&2; return 1; }
  package_name="$(basename -- "${package}")"
  [[ "${package_name}" == "Xray-linux-64.zip" ]] || {
    echo "拒绝安装：文件名必须严格为 Xray-linux-64.zip（官方 GitHub x86_64 Release 资产）。" >&2
    return 1
  }
  command -v unzip >/dev/null 2>&1 || { echo "缺少 unzip，无法验证 Xray ZIP。" >&2; return 1; }
  command -v file >/dev/null 2>&1 || { echo "缺少 file，无法验证 Xray 架构。" >&2; return 1; }
  unzip -tqq "${package}" >/dev/null || { echo "Xray ZIP 校验失败或文件已损坏。" >&2; return 1; }

  while IFS= read -r entry; do
    case "${entry}" in
      /*|../*|*/../*|..|*\\*)
        echo "拒绝安装：ZIP 包含不安全的路径：${entry}" >&2
        return 1
        ;;
    esac
  done < <(unzip -Z1 "${package}")

  temp_dir="$(mktemp -d /tmp/xray-local.XXXXXX)"
  if ! unzip -qq "${package}" -d "${temp_dir}"; then
    rm -rf "${temp_dir}"
    echo "Xray ZIP 解压失败。" >&2
    return 1
  fi
  xray_file="$(find "${temp_dir}" -type f -name xray -print -quit)"
  if [[ -z "${xray_file}" ]]; then
    rm -rf "${temp_dir}"
    echo "拒绝安装：ZIP 内没有 xray 可执行文件。" >&2
    return 1
  fi
  description="$(file -b "${xray_file}")"
  if [[ ! "${description}" =~ ELF[[:space:]]+64-bit.*(x86-64|x86_64) ]]; then
    rm -rf "${temp_dir}"
    echo "拒绝安装：xray 不是 x86_64 ELF 64 位程序（检测结果：${description}）。" >&2
    return 1
  fi

  install -m 0755 "${xray_file}" /usr/local/bin/xray
  mkdir -p /usr/local/share/xray
  for data_name in geoip.dat geosite.dat; do
    data_file="$(find "${temp_dir}" -type f -name "${data_name}" -print -quit)"
    if [[ -n "${data_file}" ]]; then
      install -m 0644 "${data_file}" "/usr/local/share/xray/${data_name}"
    fi
  done
  rm -rf "${temp_dir}"
  echo "已验证并安装 GitHub 官方格式 Xray 包：${package_name}"
}
# GitHub is not always reachable from IPv6-only VPSs. Try the IPv6 proxy
# requested by the user, then other mirrors, then direct URLs.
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

XrayInstalled=0
if [[ "${MANUAL_PACKAGE}" -eq 1 ]]; then
  install_xray_local_package "${LOCAL_PACKAGE}"
  XrayInstalled=1
else
XRayInstaller=/tmp/xray-install-release.sh
if ! fetch_first_family 6 "${XRayInstaller}" \
  "https://ghfast.top/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
  "https://ghfast.top/https://github.com/XTLS/Xray-install/raw/main/install-release.sh" \
  "https://axisnow.gh-proxy.org/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
  "https://axisnow.gh-proxy.org/https://github.com/XTLS/Xray-install/raw/main/install-release.sh" \
  "https://v4.gh-proxy.org/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
  "https://gh-proxy.org/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
  "https://v6.gh-proxy.org/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
  "https://v6.gh-proxy.org/https://github.com/XTLS/Xray-install/raw/main/install-release.sh" \
  "https://cdn.gh-proxy.org/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
  "https://edgeone.gh-proxy.org/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
  "https://hk.gh-proxy.org/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
  "https://gh-proxy.com/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
  "https://ghproxy.net/https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" || ! grep -q 'Xray' "${XRayInstaller}"; then
  echo "IPv6 加速源均失败或返回内容异常，最后尝试官方 IPv4 + raw/GitHub。" >&2
  rm -f "${XRayInstaller}"
  fetch_first_family 4 "${XRayInstaller}" \
    "https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
    "https://github.com/XTLS/Xray-install/raw/main/install-release.sh" \
    || { echo "无法下载 Xray 安装脚本，请检查 IPv6/IPv4 出口或代理镜像。" >&2; exit 1; }
fi

grep -q 'Xray' "${XRayInstaller}" || { echo "下载到的 Xray 安装脚本内容异常。" >&2; exit 1; }

# Patch GitHub URLs inside the official installer so its release download also
# uses an IPv6-capable mirror. Each mirror gets its own clean attempt.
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
    echo "最后尝试官方 IPv4 + raw/GitHub 下载。" >&2
  fi
  Patched="/tmp/xray-install-patched-${RANDOM}.sh"
  sed \
    -e "s#https://github.com/#${GithubRoot}#g" \
    -e "s#https://raw.githubusercontent.com/#${RawRoot}#g" \
    -e "s#https://api.github.com/#${ApiRoot}#g" \
    -e 's/^[[:space:]]*curl[[:space:]]*()[[:space:]]*{/official_curl() {/' \
    "${XRayInstaller}" > "${Patched}"
  Candidate="/tmp/xray-install-${RANDOM}.sh"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    cat <<XRAY_CURL_WRAPPER
# The official installer downloads release metadata and binaries with curl.
# Rename its own curl() definition below so this selected-family wrapper remains active.
# Force the selected IP family and retry transient proxy/GitHub failures.
curl() {
  command curl "-${ProxyFamily}" -fL --connect-timeout 20 --max-time 600 \
    --retry 5 --retry-delay 10 --retry-max-time 600 \
    --retry-all-errors --retry-connrefused "\$@"
}
XRAY_CURL_WRAPPER
    tail -n +2 "${Patched}"
  } > "${Candidate}"
  rm -f "${Patched}"
  if bash "${Candidate}" install; then
    XrayInstalled=1
    break
  fi
  echo "当前 Xray 下载源失败，尝试下一个源。" >&2
  rm -f "${Candidate}"
done
rm -f "${XRayInstaller}"
[[ "${XrayInstalled}" -eq 1 ]] || { echo "Xray 安装失败。" >&2; exit 1; }
command -v xray >/dev/null 2>&1 || { echo "Xray 安装失败。" >&2; exit 1; }
fi
[[ "${XrayInstalled}" -eq 1 ]] || { echo "Xray 安装失败。" >&2; exit 1; }
command -v xray >/dev/null 2>&1 || { echo "Xray 安装失败。" >&2; exit 1; }
UUID="$(xray uuid)"
WS_PATH="/$(openssl rand -hex 12)"
XRAY_DIR=/usr/local/etc/xray
CERT_DIR=/etc/xray
mkdir -p "${XRAY_DIR}" "${CERT_DIR}"

CERT_FILE="${CERT_DIR}/vmess-server.crt"
KEY_FILE="${CERT_DIR}/vmess-server.key"
CERT_CNF="${CERT_DIR}/vmess-cert.cnf"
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

# Xray's official service normally runs as nobody:nogroup.
XRAY_GROUP="$(id -gn nobody 2>/dev/null || echo nogroup)"
chown nobody:"${XRAY_GROUP}" "${CERT_FILE}" "${KEY_FILE}"
chmod 640 "${CERT_FILE}" "${KEY_FILE}"

CERT_PIN="$(openssl x509 -in "${CERT_FILE}" -outform DER | sha256sum | awk '{print $1}')"

cat > "${XRAY_DIR}/config.json" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "::",
      "port": ${PORT},
      "protocol": "vmess",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "level": 0,
            "email": "vmess-ipv6"
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "security": "tls",
        "tlsSettings": {
          "certificates": [
            {
              "certificateFile": "${CERT_FILE}",
              "keyFile": "${KEY_FILE}"
            }
          ]
        },
        "wsSettings": {
          "path": "${WS_PATH}"
        }
      },
      "sockopt": {
        "v6only": true
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "settings": {}
    }
  ]
}
EOF
chown root:"${XRAY_GROUP}" "${XRAY_DIR}/config.json"
chmod 640 "${XRAY_DIR}/config.json"

xray run -test -config "${XRAY_DIR}/config.json"
if [[ "${MANUAL_PACKAGE}" -eq 1 ]]; then
  cat > /etc/systemd/system/xray.service <<EOF
[Unit]
Description=Xray Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nobody
Group=${XRAY_GROUP}
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config.json
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
fi
systemctl daemon-reload
systemctl enable --now xray
systemctl restart xray
sleep 1
systemctl is-active --quiet xray || { journalctl -u xray -n 50 --no-pager >&2; exit 1; }

# Restrict the inbound port if UFW is already active.
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q '^Status: active'; then
  if [[ -n "${CLIENT_IPV6}" ]]; then
    ufw allow from "${CLIENT_IPV6}" to any port "${PORT}" proto tcp comment 'VMess IPv6'
  else
    ufw allow "${PORT}/tcp" comment 'VMess IPv6'
  fi
fi

CLIENT_CONFIG=/root/vmess-client.json
cat > "${CLIENT_CONFIG}" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "socks",
      "settings": {"udp": true}
    }
  ],
  "outbounds": [
    {
      "protocol": "vmess",
      "settings": {
        "vnext": [
          {
            "address": "${SERVER_IPV6}",
            "port": ${PORT},
            "users": [
              {
                "id": "${UUID}",
                "alterId": 0,
                "security": "auto"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "security": "tls",
        "tlsSettings": {
          "serverName": "[${SERVER_IPV6}]",
          "allowInsecure": false,
          "pinnedPeerCertSha256": "${CERT_PIN}"
        },
        "wsSettings": {
          "path": "${WS_PATH}"
        }
      }
    }
  ]
}
EOF
chmod 600 "${CLIENT_CONFIG}"

VMESS_URI_JSON="$(jq -cn \
  --arg add "${SERVER_IPV6}" \
  --arg port "${PORT}" \
  --arg id "${UUID}" \
  --arg path "${WS_PATH}" \
  --arg sni "[${SERVER_IPV6}]" \
  '{v:"2",ps:"VMess IPv6",add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:"ws",type:"none",host:"",path:$path,tls:"tls",sni:$sni}')"
VMESS_URI="vmess://$(printf '%s' "${VMESS_URI_JSON}" | base64 -w0)"

INFO=/root/vmess-info.txt
umask 077
cat > "${INFO}" <<EOF
protocol=vmess
server=[${SERVER_IPV6}]
port=${PORT}
uuid=${UUID}
network=ws
path=${WS_PATH}
tls=true
certificate_sha256=${CERT_PIN}
client_ipv6=${CLIENT_IPV6:-ANY_IPV6}
client_config=${CLIENT_CONFIG}
vmess_uri=${VMESS_URI}

# Recommended: use ${CLIENT_CONFIG} and keep certificate pinning enabled.
# If an app only accepts a VMess URI, it may require manual TLS certificate
# verification settings because this installation uses a self-signed certificate.
EOF
chmod 600 "${INFO}"

echo
echo "VMess IPv6 已安装并启动，且已设置开机自启动。"
echo "服务器：[${SERVER_IPV6}]"
echo "端口：${PORT}/tcp"
echo "UUID：${UUID}"
echo "WS 路径：${WS_PATH}"
echo "客户端配置：${CLIENT_CONFIG}"
echo "连接信息：${INFO}"
echo
echo "注意：这是自签名 TLS 证书。推荐使用生成的 vmess-client.json，它启用了证书指纹固定。"
