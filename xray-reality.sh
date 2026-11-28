#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

readonly DEFAULT_XRAY_VERSION="v26.3.27"
readonly DEFAULT_SNI="www.bing.com"
readonly REPO_RAW_BASE="${REPO_RAW_BASE:-https://raw.githubusercontent.com/wcfbxw/xray-reality-starter/main}"
readonly SCRIPT_RAW_URL="${REPO_RAW_BASE}/xray-reality.sh"
readonly INSTALLER_COMMIT="e741a4f56d368afbb9e5be3361b40c4552d3710d"
readonly INSTALLER_SHA256="7f70c95f6b418da8b4f4883343d602964915e28748993870fd554383afdbe555"
readonly INSTALLER_URL="https://raw.githubusercontent.com/XTLS/Xray-install/${INSTALLER_COMMIT}/install-release.sh"
readonly XRAY_BIN="/usr/local/bin/xray"
readonly XRAY_CONFIG="/usr/local/etc/xray/config.json"
readonly STATE_DIR="/usr/local/etc/xray-reality"
readonly STATE_FILE="${STATE_DIR}/state.json"
readonly BACKUP_DIR="${STATE_DIR}/backups"
readonly MANAGER_BIN="/usr/local/sbin/xray-reality"
readonly BBR_SYSCTL_FILE="/etc/sysctl.d/99-xray-reality-bbr.conf"
readonly BBR_MODULE_FILE="/etc/modules-load.d/xray-reality-bbr.conf"

COMMAND="install"
PORT="${PORT:-443}"
SNI_EXPLICIT=0
[[ -n "${SNI:-}" ]] && SNI_EXPLICIT=1
SNI="${SNI:-${DEFAULT_SNI}}"
ADDRESS="${ADDRESS:-}"
LISTEN="${LISTEN:-}"
UUID="${UUID:-}"
XRAY_VERSION="${XRAY_VERSION:-${DEFAULT_XRAY_VERSION}}"
FINGERPRINT="${FINGERPRINT:-chrome}"
ASSUME_YES=0
EXPLICIT_YES=0
INTERACTIVE_MODE=0
SKIP_CHECK=0
ENABLE_BBR="${ENABLE_BBR:-1}"
PKG_MANAGER=""
BACKUP_CONFIG=""
DOWNLOADED_INSTALLER=""
PRIVATE_KEY=""
PUBLIC_KEY=""
SHORT_ID=""
TEMP_FILES=()
TEMP_PIDS=()

info() { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
  local pid path
  for pid in "${TEMP_PIDS[@]}"; do
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
    fi
  done
  for path in "${TEMP_FILES[@]}"; do
    [[ -n "${path}" && -e "${path}" ]] && rm -f -- "${path}"
  done
  return 0
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
用法：
  curl -fsSL https://raw.githubusercontent.com/wcfbxw/xray-reality-starter/main/xray-reality.sh | sudo bash
  curl -fsSL https://raw.githubusercontent.com/wcfbxw/xray-reality-starter/main/xray-reality.sh | sudo bash -s -- [选项]
  xray-reality install [选项]
  xray-reality check
  xray-reality show
  xray-reality status
  xray-reality update [--version VERSION] [--yes]
  xray-reality uninstall [--yes]

安装选项：
  --port PORT          入站端口，默认 443
  --sni DOMAIN         REALITY 伪装目标域名，默认 www.bing.com
  --address ADDRESS    客户端连接的公网 IP 或域名，默认自动探测
  --listen ADDRESS     服务端监听地址，默认根据公网地址选择 0.0.0.0 或 ::
  --uuid UUID          指定 UUID，默认随机生成
  --version VERSION    Xray 版本，默认 v26.3.27
  --fingerprint NAME   客户端指纹，默认 chrome
  --enable-bbr         启用 BBR + fq（默认开启）
  --disable-bbr        本次安装不启用 BBR
  --skip-check         安装后跳过端到端回路自检
  --interactive        即使通过管道运行也强制读取终端交互确认
  -y, --yes            非交互自动确认
  -h, --help           显示帮助

环境变量：支持 PORT、SNI、ADDRESS、LISTEN、UUID、XRAY_VERSION、FINGERPRINT、ENABLE_BBR（0 或 1）。
通过 curl | sudo bash 管道一键运行时默认自动采用非交互模式完成部署与可用性自检。
EOF
}

require_root() {
  [[ ${EUID} -eq 0 ]] || die "请使用 root 权限运行（例如添加 sudo）。"
}

detect_package_manager() {
  if command -v apt-get >/dev/null 2>&1; then
    PKG_MANAGER="apt"
  elif command -v dnf >/dev/null 2>&1; then
    PKG_MANAGER="dnf"
  elif command -v yum >/dev/null 2>&1; then
    PKG_MANAGER="yum"
  else
    die "未找到受支持的包管理器（需要 apt-get、dnf 或 yum）。"
  fi
}

require_linux_systemd() {
  [[ "$(uname -s)" == "Linux" ]] || die "仅支持在 Linux 服务器上运行。"
  [[ -r /etc/os-release ]] || die "无法识别 Linux 发行版（缺少 /etc/os-release）。"

  # shellcheck disable=SC1091
  source /etc/os-release
  local distro_family="${ID:-} ${ID_LIKE:-}"
  if [[ ! "${distro_family}" =~ (debian|ubuntu|rhel|centos|fedora|rocky|almalinux) ]]; then
    warn "未在内置发行版列表中识别到 ${ID:-unknown}，将尝试按通用 systemd 环境继续。"
  fi

  detect_package_manager
  command -v systemctl >/dev/null 2>&1 || die "当前系统未运行 systemd。"
}

can_prompt_tty() {
  if [[ -t 0 ]]; then
    return 0
  fi
  if (( INTERACTIVE_MODE == 1 )) && [[ -r /dev/tty && -w /dev/tty ]]; then
    return 0
  fi
  return 1
}

read_prompt() {
  local prompt="$1"
  local reply=""
  if [[ -t 0 ]]; then
    read -r -p "${prompt}" reply
  elif [[ -r /dev/tty && -w /dev/tty ]]; then
    read -r -p "${prompt}" reply </dev/tty
  else
    return 1
  fi
  printf '%s' "${reply}"
}

confirm() {
  local prompt="$1"
  (( ASSUME_YES == 1 )) && return 0
  if ! can_prompt_tty; then
    die "非交互环境必须添加 --yes（或 -y）。"
  fi

  local answer
  answer="$(read_prompt "${prompt} [y/N] ")" || die "无法读取终端确认输入，请添加 --yes。"
  [[ "${answer}" =~ ^[Yy]$ ]] || die "操作已取消。"
}

prompt_sni() {
  (( ASSUME_YES == 1 || SNI_EXPLICIT == 1 )) && return 0
  can_prompt_tty || return 0

  local input
  input="$(read_prompt "REALITY SNI [${SNI}]: ")" || return 0
  if [[ -n "${input}" ]]; then
    SNI="${input}"
  fi
  return 0
}

validate_port() {
  [[ "${PORT}" =~ ^[0-9]+$ ]] || die "端口必须是数字。"
  PORT=$((10#${PORT}))
  (( PORT >= 1 && PORT <= 65535 )) || die "端口必须在 1-65535 之间。"
}

validate_domain() {
  [[ ${#SNI} -le 253 && "${SNI}" != *..* ]] || die "SNI 域名格式错误。"
  local label
  local labels=()
  local old_ifs="${IFS}"
  IFS='.' read -r -a labels <<<"${SNI}"
  IFS="${old_ifs}"
  ((${#labels[@]} >= 2)) || die "SNI 必须是完整域名。"
  for label in "${labels[@]}"; do
    [[ "${label}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || \
      die "SNI 域名标签无效：${label}"
  done
}

validate_uuid() {
  [[ -z "${UUID}" ]] && return 0
  [[ "${UUID}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || \
    die "UUID 格式错误。"
}

validate_version() {
  [[ "${XRAY_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "版本格式应类似 v26.3.27。"
}

validate_address() {
  [[ -z "${ADDRESS}" ]] && return 0
  [[ "${ADDRESS}" != *[[:space:]/\?\&\#]* ]] || die "公网地址包含不允许的字符。"
}

validate_listen() {
  [[ -z "${LISTEN}" ]] && return 0
  [[ "${LISTEN}" =~ ^[0-9A-Fa-f:.]+$ ]] || die "监听地址必须是 IPv4 或 IPv6 地址。"
}

validate_fingerprint() {
  case "${FINGERPRINT}" in
    chrome|firefox|safari|edge|random|randomized) ;;
    *) die "不支持的指纹：${FINGERPRINT}" ;;
  esac
}

validate_bbr_option() {
  [[ "${ENABLE_BBR}" == "0" || "${ENABLE_BBR}" == "1" ]] || \
    die "ENABLE_BBR 只能是 0 或 1。"
}

validate_install_options() {
  validate_port
  validate_domain
  validate_uuid
  validate_version
  validate_address
  validate_listen
  validate_fingerprint
  validate_bbr_option
}

install_dependencies() {
  info "检查并安装基础依赖"
  case "${PKG_MANAGER}" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y --no-install-recommends \
        ca-certificates curl jq openssl qrencode iproute2 kmod procps unzip
      ;;
    dnf)
      dnf install -y ca-certificates curl jq openssl iproute kmod procps-ng unzip
      dnf install -y qrencode >/dev/null 2>&1 || true
      ;;
    yum)
      yum install -y ca-certificates curl jq openssl iproute kmod procps-ng unzip
      yum install -y qrencode >/dev/null 2>&1 || true
      ;;
    *)
      die "未知包管理器：${PKG_MANAGER}"
      ;;
  esac
}

download_installer() {
  local target
  target="$(mktemp)"
  TEMP_FILES+=("${target}")

  info "下载固定提交的 Xray 官方安装器并校验 SHA-256" >&2
  curl --fail --location --silent --show-error --retry 3 \
    "${INSTALLER_URL}" --output "${target}"
  printf '%s  %s\n' "${INSTALLER_SHA256}" "${target}" | sha256sum --check --status || \
    die "官方安装器 SHA-256 校验失败。"
  DOWNLOADED_INSTALLER="${target}"
}

install_xray_core() {
  download_installer
  info "安装 Xray ${XRAY_VERSION}"
  bash "${DOWNLOADED_INSTALLER}" install --version "${XRAY_VERSION}"
  [[ -x "${XRAY_BIN}" ]] || die "Xray 二进制文件安装失败。"
}

detect_public_address() {
  [[ -n "${ADDRESS}" ]] && return 0

  local endpoint
  for endpoint in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
    ADDRESS="$(curl -4 --fail --silent --max-time 6 "${endpoint}" 2>/dev/null | tr -d '[:space:]' || true)"
    [[ -n "${ADDRESS}" ]] && break
  done
  if [[ -z "${ADDRESS}" ]]; then
    for endpoint in "https://api6.ipify.org" "https://ipv6.icanhazip.com"; do
      ADDRESS="$(curl -6 --fail --silent --max-time 6 "${endpoint}" 2>/dev/null | tr -d '[:space:]' || true)"
      [[ -n "${ADDRESS}" ]] && break
    done
  fi
  [[ -n "${ADDRESS}" ]] || die "无法自动探测服务器公网地址，请通过 --address 手动指定。"
  validate_address
}

select_listen_address() {
  [[ -n "${LISTEN}" ]] && return 0
  if [[ "${ADDRESS}" == *:* ]]; then
    LISTEN="::"
  else
    LISTEN="0.0.0.0"
  fi
}

probe_sni_tls13() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 10 openssl s_client -brief -tls1_3 -alpn h2 \
      -connect "${SNI}:443" -servername "${SNI}" </dev/null >/dev/null 2>&1
  else
    openssl s_client -brief -tls1_3 -alpn h2 \
      -connect "${SNI}:443" -servername "${SNI}" </dev/null >/dev/null 2>&1
  fi
}

check_target() {
  info "检查伪装目标 ${SNI}:443 (TLS 1.3 / h2)"
  if ! probe_sni_tls13; then
    warn "目标 ${SNI}:443 的 TLS 1.3/h2 探测未通过；安装将继续，但建议改用本机可直连的域名。"
  fi
}

port_listeners() {
  local target_port="$1"
  ss -ltnpH 2>/dev/null | awk -v p=":${target_port}" '$4 ~ p"$" {print}' || true
}

warn_if_port_is_busy() {
  local listeners
  listeners="$(port_listeners "${PORT}")"
  [[ -z "${listeners}" ]] && return 0

  if grep -qi '"xray"' <<<"${listeners}"; then
    info "检测到端口 ${PORT} 当前由现有 Xray 监听，将在备份后平滑更新配置。"
    return 0
  fi

  warn "端口 ${PORT} 已被其他进程占用："
  printf '%s\n' "${listeners}" >&2
  if (( EXPLICIT_YES == 1 )); then
    warn "已指定 --yes，继续尝试写入并启动 Xray。"
    return 0
  fi
  if can_prompt_tty; then
    confirm "端口已被其他服务占用，仍然继续并尝试重启 Xray？"
  else
    die "端口 ${PORT} 已被其他服务占用。请改用 --port 8443（如 bash -s -- --port 8443）或释放端口后重试。"
  fi
}

generate_credentials() {
  if [[ -z "${UUID}" ]]; then
    UUID="$("${XRAY_BIN}" uuid)"
  fi
  validate_uuid

  local key_output
  key_output="$("${XRAY_BIN}" x25519)"
  PRIVATE_KEY="$(awk -F': *' 'tolower($1) ~ /private/ {print $NF; exit}' <<<"${key_output}" | tr -d '\r')"
  PUBLIC_KEY="$(awk -F': *' 'tolower($1) ~ /password|public/ {print $NF; exit}' <<<"${key_output}" | tr -d '\r')"
  SHORT_ID="$(openssl rand -hex 8)"

  [[ "${PRIVATE_KEY}" =~ ^[A-Za-z0-9_-]{43,44}$ ]] || die "无法解析 X25519 私钥。"
  [[ "${PUBLIC_KEY}" =~ ^[A-Za-z0-9_-]{43,44}$ ]] || die "无法解析 X25519 公钥。"
  [[ "${SHORT_ID}" =~ ^[0-9a-f]{16}$ ]] || die "Short ID 生成失败。"
}

backup_existing_config() {
  [[ -f "${XRAY_CONFIG}" ]] || return 0
  install -d -m 0700 "${BACKUP_DIR}"
  BACKUP_CONFIG="${BACKUP_DIR}/config.json.$(date -u +%Y%m%dT%H%M%SZ)"
  cp -a -- "${XRAY_CONFIG}" "${BACKUP_CONFIG}"
  info "原配置已备份到 ${BACKUP_CONFIG}"
}

build_config() {
  local target="$1"
  jq -n \
    --arg listen "${LISTEN}" \
    --argjson port "${PORT}" \
    --arg uuid "${UUID}" \
    --arg sni "${SNI}" \
    --arg private_key "${PRIVATE_KEY}" \
    --arg short_id "${SHORT_ID}" \
    '{
      log: {loglevel: "warning"},
      inbounds: [{
        listen: $listen,
        port: $port,
        protocol: "vless",
        settings: {
          clients: [{id: $uuid, flow: "xtls-rprx-vision"}],
          decryption: "none"
        },
        streamSettings: {
          network: "tcp",
          security: "reality",
          realitySettings: {
            show: false,
            dest: ($sni + ":443"),
            xver: 0,
            serverNames: [$sni],
            privateKey: $private_key,
            shortIds: [$short_id]
          }
        },
        sniffing: {
          enabled: true,
          destOverride: ["http", "tls", "quic"],
          routeOnly: true
        }
      }],
      outbounds: [
        {protocol: "freedom", tag: "direct"},
        {protocol: "blackhole", tag: "block"}
      ],
      routing: {
        domainStrategy: "IPIfNonMatch",
        rules: [{type: "field", ip: ["geoip:private"], outboundTag: "block"}]
      }
    }' >"${target}"
}

config_group() {
  local service_user
  service_user="$(systemctl show xray.service --property=User --value 2>/dev/null || true)"
  [[ -n "${service_user}" ]] || service_user="root"
  id -gn "${service_user}" 2>/dev/null || printf 'root\n'
}

activate_config() {
  local candidate group
  candidate="$(mktemp --suffix=.json)"
  TEMP_FILES+=("${candidate}")
  build_config "${candidate}"

  info "校验生成的 Xray 服务端配置"
  "${XRAY_BIN}" run -test -config "${candidate}" >/dev/null

  backup_existing_config
  install -d -m 0755 "$(dirname "${XRAY_CONFIG}")"
  group="$(config_group)"
  install -o root -g "${group}" -m 0640 "${candidate}" "${XRAY_CONFIG}"

  systemctl daemon-reload
  systemctl enable xray.service >/dev/null
  if ! systemctl restart xray.service; then
    warn "Xray 启动失败，正在自动回滚旧配置。"
    if [[ -n "${BACKUP_CONFIG}" && -f "${BACKUP_CONFIG}" ]]; then
      cp -a -- "${BACKUP_CONFIG}" "${XRAY_CONFIG}"
      systemctl restart xray.service || true
    else
      rm -f -- "${XRAY_CONFIG}"
    fi
    journalctl -u xray.service --no-pager -n 50 >&2 || true
    die "Xray 服务启动失败，已回滚。"
  fi
  systemctl is-active --quiet xray.service || die "Xray 服务未进入 active 状态。"
}

enable_bbr() {
  if (( ENABLE_BBR != 1 )); then
    info "按参数跳过 BBR 配置"
    return 0
  fi

  info "启用 BBR + fq 拥塞控制"
  if ! modprobe tcp_bbr 2>/dev/null; then
    warn "当前内核不支持加载 tcp_bbr（例如部分容器环境），已自动跳过 BBR。"
    ENABLE_BBR=0
    return 0
  fi

  install -d -m 0755 "$(dirname "${BBR_SYSCTL_FILE}")" "$(dirname "${BBR_MODULE_FILE}")"
  cat >"${BBR_SYSCTL_FILE}" <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
  printf 'tcp_bbr\n' >"${BBR_MODULE_FILE}"
  if ! sysctl -p "${BBR_SYSCTL_FILE}" >/dev/null 2>&1; then
    warn "当前环境不允许写入 sysctl 网络参数，跳过 BBR。"
    ENABLE_BBR=0
    return 0
  fi

  if [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)" == "bbr" ]]; then
    info "BBR + fq 已生效并设置为开机持久化"
  else
    warn "BBR 参数未能完全生效，但不影响 Xray 运行。"
    ENABLE_BBR=0
  fi
}

write_state() {
  local candidate
  candidate="$(mktemp)"
  TEMP_FILES+=("${candidate}")
  install -d -m 0700 "${STATE_DIR}"

  jq -n \
    --arg address "${ADDRESS}" \
    --argjson port "${PORT}" \
    --arg sni "${SNI}" \
    --arg listen "${LISTEN}" \
    --arg uuid "${UUID}" \
    --arg public_key "${PUBLIC_KEY}" \
    --arg short_id "${SHORT_ID}" \
    --arg fingerprint "${FINGERPRINT}" \
    --arg xray_version "${XRAY_VERSION}" \
    --arg installed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson bbr "$([[ ${ENABLE_BBR} -eq 1 ]] && printf true || printf false)" \
    '{address: $address, port: $port, sni: $sni, listen: $listen,
      uuid: $uuid, public_key: $public_key, short_id: $short_id,
      fingerprint: $fingerprint, xray_version: $xray_version,
      installed_at: $installed_at, bbr: $bbr}' >"${candidate}"
  install -o root -g root -m 0600 "${candidate}" "${STATE_FILE}"
}

install_manager() {
  local source_path="${BASH_SOURCE[0]:-}"
  install -d -m 0755 "$(dirname "${MANAGER_BIN}")"

  if [[ -n "${source_path}" && -f "${source_path}" && -s "${source_path}" ]]; then
    if [[ "$(readlink -f "${source_path}")" == "$(readlink -f "${MANAGER_BIN}" 2>/dev/null || true)" ]]; then
      return 0
    fi
    install -o root -g root -m 0755 "${source_path}" "${MANAGER_BIN}"
    return 0
  fi

  local downloaded_mgr
  downloaded_mgr="$(mktemp)"
  TEMP_FILES+=("${downloaded_mgr}")
  if curl --fail --location --silent --show-error --retry 2 --max-time 15 \
    "${SCRIPT_RAW_URL}" --output "${downloaded_mgr}" &&
    [[ -s "${downloaded_mgr}" ]] &&
    head -n 1 "${downloaded_mgr}" | grep -q '^#!/usr/bin/env bash' &&
    bash -n "${downloaded_mgr}" 2>/dev/null; then
    install -o root -g root -m 0755 "${downloaded_mgr}" "${MANAGER_BIN}"
    info "已安装全局管理命令：${MANAGER_BIN}"
  else
    warn "通过管道运行时未能从 ${SCRIPT_RAW_URL} 下载管理脚本，跳过安装 ${MANAGER_BIN}。"
  fi
}

state_value() {
  local key="$1"
  jq -er ".${key}" "${STATE_FILE}"
}

client_uri() {
  [[ -r "${STATE_FILE}" ]] || die "没有找到部署状态：${STATE_FILE}"
  local address port sni uuid public_key short_id fingerprint host
  address="$(state_value address)"
  port="$(state_value port)"
  sni="$(state_value sni)"
  uuid="$(state_value uuid)"
  public_key="$(state_value public_key)"
  short_id="$(state_value short_id)"
  fingerprint="$(state_value fingerprint)"
  host="${address}"
  [[ "${address}" == *:* && "${address}" != \[*\] ]] && host="[${address}]"
  printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&type=tcp&security=reality&sni=%s&fp=%s&pbk=%s&sid=%s#Xray-Reality\n' \
    "${uuid}" "${host}" "${port}" "${sni}" "${fingerprint}" "${public_key}" "${short_id}"
}

pick_free_local_port() {
  local candidate
  for candidate in $(seq 38440 38490); do
    if [[ -z "$(ss -ltnH 2>/dev/null | awk -v p=":${candidate}" '$4 ~ p"$" {print}')" ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  return 1
}

build_loopback_client_config() {
  local target="$1"
  local socks_port="$2"
  local connect_host="$3"
  local port sni uuid public_key short_id fingerprint

  port="$(state_value port)"
  sni="$(state_value sni)"
  uuid="$(state_value uuid)"
  public_key="$(state_value public_key)"
  short_id="$(state_value short_id)"
  fingerprint="$(state_value fingerprint)"
  [[ "${fingerprint}" == "random" || "${fingerprint}" == "randomized" ]] && fingerprint="chrome"

  jq -n \
    --argjson socks_port "${socks_port}" \
    --arg server_host "${connect_host}" \
    --argjson server_port "${port}" \
    --arg uuid "${uuid}" \
    --arg sni "${sni}" \
    --arg public_key "${public_key}" \
    --arg short_id "${short_id}" \
    --arg fingerprint "${fingerprint}" \
    '{
      log: {loglevel: "none"},
      inbounds: [{
        listen: "127.0.0.1",
        port: $socks_port,
        protocol: "socks",
        settings: {udp: false}
      }],
      outbounds: [{
        protocol: "vless",
        settings: {
          vnext: [{
            address: $server_host,
            port: $server_port,
            users: [{
              id: $uuid,
              encryption: "none",
              flow: "xtls-rprx-vision"
            }]
          }]
        },
        streamSettings: {
          network: "tcp",
          security: "reality",
          realitySettings: {
            serverName: $sni,
            fingerprint: $fingerprint,
            publicKey: $public_key,
            shortId: $short_id,
            spiderX: "/"
          }
        }
      }]
    }' >"${target}"
}

loopback_target_host() {
  local listen_addr
  listen_addr="$(state_value listen)"
  if [[ "${listen_addr}" == "0.0.0.0" ]]; then
    printf '127.0.0.1\n'
  elif [[ "${listen_addr}" == "::" ]]; then
    if [[ "$(sysctl -n net.ipv6.bindv6only 2>/dev/null || printf '0')" == "1" ]]; then
      printf '::1\n'
    else
      printf '127.0.0.1\n'
    fi
  else
    printf '%s\n' "${listen_addr}"
  fi
}

run_loopback_reality_probe() {
  local socks_port client_cfg connect_host sni client_pid attempt ready=0
  socks_port="$(pick_free_local_port)" || {
    warn "未找到空闲本地测试端口，跳过端到端代理回路测试。"
    return 0
  }
  connect_host="$(loopback_target_host)"
  sni="$(state_value sni)"
  client_cfg="$(mktemp --suffix=.json)"
  TEMP_FILES+=("${client_cfg}")

  build_loopback_client_config "${client_cfg}" "${socks_port}" "${connect_host}"
  "${XRAY_BIN}" run -test -config "${client_cfg}" >/dev/null

  "${XRAY_BIN}" run -config "${client_cfg}" >/dev/null 2>&1 &
  client_pid=$!
  TEMP_PIDS+=("${client_pid}")

  for attempt in $(seq 1 25); do
    if ! kill -0 "${client_pid}" 2>/dev/null; then
      break
    fi
    if [[ -n "$(ss -ltnH 2>/dev/null | awk -v p=":${socks_port}" '$4 ~ p"$" {print}')" ]]; then
      ready=1
      break
    fi
    sleep 0.1
    (( attempt == 25 )) && true
  done

  local tunnel_ok=0
  if (( ready == 1 )); then
    if curl --socks5-hostname "127.0.0.1:${socks_port}" --fail --silent --max-time 10 \
      "https://${sni}" -o /dev/null 2>/dev/null ||
      curl --socks5-hostname "127.0.0.1:${socks_port}" --fail --silent --max-time 10 \
        "https://cp.cloudflare.com/generate_204" -o /dev/null 2>/dev/null; then
      tunnel_ok=1
    fi
  fi

  kill "${client_pid}" 2>/dev/null || true
  wait "${client_pid}" 2>/dev/null || true

  (( tunnel_ok == 1 ))
}

check_firewall_hint() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1; then
    local ufw_out
    ufw_out="$(ufw status 2>/dev/null || true)"
    if grep -q "Status: active" <<<"${ufw_out}" && ! grep -Eq "(^|[[:space:]])${port}(/tcp)?([[:space:]]|$)" <<<"${ufw_out}"; then
      warn "检测到 UFW 已开启但未见 ${port}/tcp 规则，可执行：sudo ufw allow ${port}/tcp"
      return 0
    fi
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    if ! firewall-cmd --query-port="${port}/tcp" >/dev/null 2>&1; then
      warn "检测到 firewalld 未放行 ${port}/tcp，可执行：sudo firewall-cmd --permanent --add-port=${port}/tcp && sudo firewall-cmd --reload"
      return 0
    fi
  fi
  info "[5/5] 本机防火墙未发现显式拦截（如使用云服务器，请同时确认安全组已放行 TCP ${port}）"
}

run_check() {
  require_root
  command -v jq >/dev/null 2>&1 || die "缺少 jq，请先运行 install。"
  [[ -x "${XRAY_BIN}" ]] || die "未找到 Xray 可执行文件：${XRAY_BIN}"
  [[ -r "${XRAY_CONFIG}" ]] || die "未找到 Xray 配置文件：${XRAY_CONFIG}"
  [[ -r "${STATE_FILE}" ]] || die "未找到部署状态文件：${STATE_FILE}"

  local port sni
  port="$(state_value port)"
  sni="$(state_value sni)"
  SNI="${sni}"

  info "[1/5] 校验 Xray 配置文件语法..."
  "${XRAY_BIN}" run -test -config "${XRAY_CONFIG}" >/dev/null || die "配置文件语法校验失败。"

  info "[2/5] 检查 systemd 服务与端口 ${port} 监听状态..."
  systemctl is-active --quiet xray.service || die "xray.service 未处于 active 运行状态。"
  [[ -n "$(ss -ltnH 2>/dev/null | awk -v p=":${port}" '$4 ~ p"$" {print}')" ]] || \
    die "未检测到 TCP 端口 ${port} 处于监听状态。"

  info "[3/5] 探测伪装目标 ${sni}:443 TLS 1.3 握手..."
  if ! probe_sni_tls13; then
    warn "伪装目标 ${sni}:443 TLS 1.3/h2 探测未成功，客户端握手可能受影响。"
  fi

  info "[4/5] 执行 VLESS + XTLS Vision + REALITY 端到端代理回路实测..."
  if run_loopback_reality_probe; then
    info "[4/5] 端到端 REALITY 隧道实测通过（密钥对、UUID、ShortID 与出站转发均正常）"
  else
    die "端到端 REALITY 回路测试未通过，请检查伪装域名 ${sni} 连通性或 journalctl -u xray 日志。"
  fi

  check_firewall_hint "${port}"
  info "节点可用性自检全部通过！"
}

show_config() {
  require_root
  command -v jq >/dev/null 2>&1 || die "缺少 jq。"
  [[ -r "${STATE_FILE}" ]] || die "尚未安装或状态文件不存在。"
  local uri
  uri="$(client_uri)"
  printf '\n========================================\n'
  printf '  Xray REALITY 节点信息\n'
  printf '========================================\n'
  printf '地址      : %s\n' "$(state_value address)"
  printf '端口      : %s\n' "$(state_value port)"
  printf 'SNI       : %s\n' "$(state_value sni)"
  printf 'UUID      : %s\n' "$(state_value uuid)"
  printf 'PublicKey : %s\n' "$(state_value public_key)"
  printf 'Short ID  : %s\n' "$(state_value short_id)"
  printf '指纹 (fp) : %s\n' "$(state_value fingerprint)"
  printf 'Xray 版本 : %s\n' "$(state_value xray_version)"
  printf '========================================\n\n%s\n\n' "${uri}"
  command -v qrencode >/dev/null 2>&1 && qrencode -t UTF8 "${uri}"
}

show_status() {
  require_root
  systemctl status xray.service --no-pager
}

update_xray() {
  require_root
  require_linux_systemd
  [[ -r "${STATE_FILE}" ]] || die "没有找到现有安装状态。"
  validate_version
  confirm "将 Xray 更新/切换到 ${XRAY_VERSION}，继续？"
  install_dependencies
  install_xray_core
  "${XRAY_BIN}" run -test -config "${XRAY_CONFIG}" >/dev/null
  systemctl restart xray.service
  systemctl is-active --quiet xray.service || die "更新后 Xray 未正常运行。"

  local candidate
  candidate="$(mktemp)"
  TEMP_FILES+=("${candidate}")
  jq --arg version "${XRAY_VERSION}" '.xray_version = $version' "${STATE_FILE}" >"${candidate}"
  install -o root -g root -m 0600 "${candidate}" "${STATE_FILE}"
  install_manager
  (( SKIP_CHECK == 1 )) || run_check
  info "Xray 已更新到 ${XRAY_VERSION}"
}

uninstall_all() {
  require_root
  require_linux_systemd
  confirm "将卸载 Xray 并删除本项目的配置与状态，继续？"
  install_dependencies
  download_installer
  bash "${DOWNLOADED_INSTALLER}" remove --purge

  local preserved_state=""
  if [[ -d "${STATE_DIR}" ]]; then
    preserved_state="/root/xray-reality-state-$(date -u +%Y%m%dT%H%M%SZ)"
    cp -a -- "${STATE_DIR}" "${preserved_state}"
    chmod -R go-rwx "${preserved_state}"
  fi
  rm -f -- "${BBR_SYSCTL_FILE}"
  rm -f -- "${BBR_MODULE_FILE}"
  rm -rf -- "${STATE_DIR}"
  rm -f -- "${MANAGER_BIN}"
  info "卸载完成。"
  [[ -n "${preserved_state}" ]] && info "原状态和备份保存在 ${preserved_state}"
}

run_install() {
  require_root
  require_linux_systemd

  # Auto-enable unattended mode when invoked via `curl ... | sudo bash` pipe
  if ! can_prompt_tty; then
    ASSUME_YES=1
  fi

  prompt_sni
  validate_install_options

  [[ -f "${XRAY_CONFIG}" ]] && warn "现有 ${XRAY_CONFIG} 将先自动备份，再由新配置替换。"
  printf '\n将部署：Xray %s / VLESS + TCP + REALITY + Vision\n端口：%s\nSNI：%s\nBBR：%s\n\n' \
    "${XRAY_VERSION}" "${PORT}" "${SNI}" "$([[ ${ENABLE_BBR} -eq 1 ]] && printf '开启' || printf '关闭')"
  confirm "继续安装？"

  install_dependencies
  check_target
  warn_if_port_is_busy
  install_xray_core
  detect_public_address
  select_listen_address
  generate_credentials
  activate_config
  enable_bbr
  write_state
  install_manager

  if (( SKIP_CHECK == 0 )); then
    run_check
  fi

  info "一键部署完成！后续管理命令：sudo xray-reality show | check | status | update | uninstall"
  show_config
}

parse_args() {
  if (($# > 0)) && [[ "$1" != -* ]]; then
    COMMAND="$1"
    shift
  fi

  while (($# > 0)); do
    case "$1" in
      --port) [[ $# -ge 2 ]] || die "--port 缺少值"; PORT="$2"; shift 2 ;;
      --sni) [[ $# -ge 2 ]] || die "--sni 缺少值"; SNI="$2"; SNI_EXPLICIT=1; shift 2 ;;
      --address) [[ $# -ge 2 ]] || die "--address 缺少值"; ADDRESS="$2"; shift 2 ;;
      --listen) [[ $# -ge 2 ]] || die "--listen 缺少值"; LISTEN="$2"; shift 2 ;;
      --uuid) [[ $# -ge 2 ]] || die "--uuid 缺少值"; UUID="$2"; shift 2 ;;
      --version) [[ $# -ge 2 ]] || die "--version 缺少值"; XRAY_VERSION="$2"; shift 2 ;;
      --fingerprint) [[ $# -ge 2 ]] || die "--fingerprint 缺少值"; FINGERPRINT="$2"; shift 2 ;;
      --enable-bbr) ENABLE_BBR=1; shift ;;
      --disable-bbr) ENABLE_BBR=0; shift ;;
      --skip-check) SKIP_CHECK=1; shift ;;
      --interactive) INTERACTIVE_MODE=1; shift ;;
      -y|--yes) ASSUME_YES=1; EXPLICIT_YES=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "未知参数：$1" ;;
    esac
  done
}

main() {
  parse_args "$@"
  case "${COMMAND}" in
    install) run_install ;;
    check) run_check ;;
    show) show_config ;;
    status) show_status ;;
    update) update_xray ;;
    uninstall) uninstall_all ;;
    help) usage ;;
    *) usage >&2; die "未知命令：${COMMAND}" ;;
  esac
}

main "$@"
