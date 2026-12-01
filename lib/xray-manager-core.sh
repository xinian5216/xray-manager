#!/usr/bin/env bash
# Xray Manager - interactive installer & manager
# Target: common Linux VPS distributions (systemd / Alpine OpenRC)
# Upstream: XTLS/Xray-core + XTLS/Xray-install
#
# Run:
#   chmod +x xray-manager.sh
#   sudo ./xray-manager.sh
#
# After "Install/Repair", this script can install itself as:
#   xraym

set -Eeuo pipefail
IFS=$'\n\t'
umask 027

SCRIPT_VERSION="1.11.0"
XRAY_BIN="/usr/local/bin/xray"
XRAY_ROOT="/usr/local/etc/xray"
CONF_DIR="${XRAY_ROOT}/conf.d"
CERT_DIR="${XRAY_ROOT}/certs"
ASSET_DIR="/usr/local/share/xray"
LOG_DIR="/var/log/xray"
STATE_DIR="/etc/xray-manager"
BACKUP_DIR="${STATE_DIR}/backups"
DEFAULT_BACKUP_RETENTION=30
BASE_FILE="${CONF_DIR}/00_base.json"
ROUTING_FILE="${CONF_DIR}/30_routing.json"
DOWNLOAD_PROXY_FILE="${STATE_DIR}/download_proxy"
DNS64_STATE_FILE="${STATE_DIR}/dns64.state"
DOWNLOAD_PROXY="${XRAY_DOWNLOAD_PROXY:-}"
CONFIG_MIGRATION_STATE_FILE="${XRAY_MANAGER_CONFIG_MIGRATION_STATE_FILE:-${STATE_DIR}/config_migration.state}"
SYSTEMD_MANAGER_DROPIN="${XRAY_MANAGER_SYSTEMD_DROPIN:-/etc/systemd/system/xray.service.d/20-xray-manager-offline.conf}"
LOCK_DIR="${XRAY_MANAGER_LOCK_DIR:-/run/xray-manager.lock}"
LOGROTATE_FILE="${XRAY_MANAGER_LOGROTATE_FILE:-/etc/logrotate.d/xray-manager}"
CRON_LOGROTATE_FILE="${XRAY_MANAGER_CRON_LOGROTATE_FILE:-/etc/periodic/daily/xray-manager-logrotate}"
ACME_BIN="${XRAY_MANAGER_ACME_BIN:-/root/.acme.sh/acme.sh}"
MANAGER_LOCK_HELD=0

OFFICIAL_INSTALLER="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
OFFICIAL_ALPINE_INSTALLER="https://github.com/XTLS/Xray-install/raw/main/alpinelinux/install-release.sh"
ACME_PINNED_VERSION="3.1.4"
ACME_PINNED_COMMIT="3661fd86b6304115e42f43910e6dd452ab9866d6"
ACME_SCRIPT_SHA256="fcabf274d4f96966ec933879ae0257266e8ef2f7d16161f14b84dd896c0cac32"

C_RESET='\033[0m'
C_RED='\033[31m'
C_GREEN='\033[32m'
C_YELLOW='\033[33m'
C_BLUE='\033[34m'
C_CYAN='\033[36m'
C_BOLD='\033[1m'

info() { printf "${C_BLUE}[i]${C_RESET} %s\n" "$*" >&2; }
ok()   { printf "${C_GREEN}[✓]${C_RESET} %s\n" "$*" >&2; }
warn() { printf "${C_YELLOW}[!]${C_RESET} %s\n" "$*" >&2; }
err()  { printf "${C_RED}[x]${C_RESET} %s\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

pause() {
  printf "\n按 Enter 返回..."
  read -r _ || true
}

confirm() {
  local prompt="${1:-确认继续？}" ans
  read -r -p "$prompt [y/N]: " ans || true
  [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

ask_default() {
  local prompt="$1" default="$2" value
  read -r -p "$prompt [$default]: " value || true
  printf '%s' "${value:-$default}"
}

ask_required() {
  local prompt="$1" value
  while true; do
    read -r -p "$prompt: " value || true
    [[ -n "$value" ]] && { printf '%s' "$value"; return 0; }
    warn "不能为空。"
  done
}

ask_port() {
  local prompt="${1:-端口}" default="${2:-443}" value
  while true; do
    value="$(ask_default "$prompt" "$default")"
    if [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 1 && value <= 65535 )); then
      printf '%s' "$value"
      return 0
    fi
    warn "端口必须是 1-65535。"
  done
}

sanitize_tag() {
  local t="$1"
  t="${t// /-}"
  t="$(printf '%s' "$t" | tr -cd '[:alnum:]_.-')"
  [[ -n "$t" ]] || t="inbound"
  printf '%s' "$t"
}

tag_exists() {
  local tag="$1"
  grep -Rqs --include='*.json' "\"tag\"[[:space:]]*:[[:space:]]*\"$tag\"" "$CONF_DIR" 2>/dev/null
}

ask_named_tag() {
  local kind="$1" default="$2" t
  while true; do
    t="$(ask_default "${kind}名称/Tag" "$default")"
    t="$(sanitize_tag "$t")"
    if ! tag_exists "$t"; then
      printf '%s' "$t"
      return 0
    fi
    warn "Tag '$t' 已存在，请换一个。"
  done
}

ask_tag() {
  ask_named_tag "入站" "$1"
}

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "请使用 root 运行：sudo bash $0"
  [[ -n "${BASH_VERSION:-}" ]] || die "本脚本需要 Bash。"
}

acquire_manager_lock() {
  local operation="$1" owner_pid owner_operation owner_started
  if mkdir -m 700 "$LOCK_DIR" 2>/dev/null; then
    printf '%s\n' "${BASHPID:-$$}" >"$LOCK_DIR/pid"
    printf '%s\n' "$operation" >"$LOCK_DIR/operation"
    date -u +%Y-%m-%dT%H:%M:%SZ >"$LOCK_DIR/started"
    MANAGER_LOCK_HELD=1
    return 0
  fi

  owner_pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  owner_operation="$(cat "$LOCK_DIR/operation" 2>/dev/null || printf unknown)"
  owner_started="$(cat "$LOCK_DIR/started" 2>/dev/null || printf unknown)"
  if [[ "$owner_pid" =~ ^[0-9]+$ ]] && kill -0 "$owner_pid" 2>/dev/null; then
    err "Xray Manager 正在执行：$owner_operation（PID $owner_pid，开始于 $owner_started）。"
    return 1
  fi

  warn "发现已失效的 Xray Manager 锁，正在安全清理。"
  rm -f "$LOCK_DIR/pid" "$LOCK_DIR/operation" "$LOCK_DIR/started"
  rmdir "$LOCK_DIR" 2>/dev/null || {
    err "锁目录包含未知文件，拒绝清理：$LOCK_DIR"
    return 1
  }
  mkdir -m 700 "$LOCK_DIR" || return 1
  printf '%s\n' "${BASHPID:-$$}" >"$LOCK_DIR/pid"
  printf '%s\n' "$operation" >"$LOCK_DIR/operation"
  date -u +%Y-%m-%dT%H:%M:%SZ >"$LOCK_DIR/started"
  MANAGER_LOCK_HELD=1
}

release_manager_lock() {
  (( MANAGER_LOCK_HELD )) || return 0
  if [[ "$(cat "$LOCK_DIR/pid" 2>/dev/null || true)" == "${BASHPID:-$$}" ]]; then
    rm -f "$LOCK_DIR/pid" "$LOCK_DIR/operation" "$LOCK_DIR/started"
    rmdir "$LOCK_DIR" 2>/dev/null || true
  fi
  MANAGER_LOCK_HELD=0
}

with_manager_lock() (
  local operation="$1"
  shift
  acquire_manager_lock "$operation" || return 1
  trap release_manager_lock EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  "$@"
)

OS_ID="unknown"
OS_LIKE=""
PKG_MGR=""
INIT_SYS=""
XRAY_RUN_USER=""
XRAY_RUN_GROUP=""

detect_xray_run_identity() {
  local service_user="" service_group=""

  if [[ "$INIT_SYS" == "systemd" ]] && command -v systemctl >/dev/null 2>&1; then
    service_user="$(systemctl show xray -p User --value 2>/dev/null || true)"
    service_group="$(systemctl show xray -p Group --value 2>/dev/null || true)"
  fi

  if [[ -z "$service_user" ]] || ! id "$service_user" >/dev/null 2>&1; then
    if id nobody >/dev/null 2>&1; then
      service_user="nobody"
    else
      service_user="root"
    fi
  fi

  if [[ -z "$service_group" ]] || ! getent group "$service_group" >/dev/null 2>&1; then
    service_group="$(id -gn "$service_user" 2>/dev/null || true)"
  fi

  XRAY_RUN_USER="${service_user:-root}"
  XRAY_RUN_GROUP="${service_group:-root}"
}

detect_platform() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_LIKE="${ID_LIKE:-}"
  fi

  if command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
  elif command -v dnf >/dev/null 2>&1; then
    PKG_MGR="dnf"
  elif command -v yum >/dev/null 2>&1; then
    PKG_MGR="yum"
  elif command -v zypper >/dev/null 2>&1; then
    PKG_MGR="zypper"
  elif command -v pacman >/dev/null 2>&1; then
    PKG_MGR="pacman"
  elif command -v apk >/dev/null 2>&1; then
    PKG_MGR="apk"
  else
    PKG_MGR="unknown"
  fi

  if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    INIT_SYS="systemd"
  elif command -v rc-service >/dev/null 2>&1; then
    INIT_SYS="openrc"
  else
    INIT_SYS="unknown"
  fi

  detect_xray_run_identity
}


load_network_state() {
  if [[ -z "${DOWNLOAD_PROXY:-}" && -r "$DOWNLOAD_PROXY_FILE" ]]; then
    DOWNLOAD_PROXY="$(head -n 1 "$DOWNLOAD_PROXY_FILE" 2>/dev/null || true)"
  fi
}

run_net_command() {
  if [[ -n "${DOWNLOAD_PROXY:-}" ]]; then
    env \
      http_proxy="$DOWNLOAD_PROXY" \
      https_proxy="$DOWNLOAD_PROXY" \
      HTTP_PROXY="$DOWNLOAD_PROXY" \
      HTTPS_PROXY="$DOWNLOAD_PROXY" \
      ALL_PROXY="$DOWNLOAD_PROXY" \
      all_proxy="$DOWNLOAD_PROXY" \
      "$@"
  else
    "$@"
  fi
}

curl_net() {
  if [[ -n "${DOWNLOAD_PROXY:-}" ]]; then
    curl -x "$DOWNLOAD_PROXY" "$@"
  else
    curl "$@"
  fi
}

ensure_bootstrap_curl() {
  command -v curl >/dev/null 2>&1 && return 0

  warn "未检测到 curl，尝试先从系统软件源安装最小下载组件。"
  case "$PKG_MGR" in
    apt)
      run_net_command apt-get update &&
      run_net_command env DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates
      ;;
    dnf) run_net_command dnf -y install curl ca-certificates ;;
    yum) run_net_command yum -y install curl ca-certificates ;;
    zypper) run_net_command zypper --non-interactive install --no-recommends curl ca-certificates ;;
    pacman) run_net_command pacman -Syy --noconfirm --needed curl ca-certificates ;;
    apk) run_net_command apk add --no-cache curl ca-certificates ;;
    *) return 1 ;;
  esac

  command -v curl >/dev/null 2>&1
}

has_global_ipv4() {
  command -v ip >/dev/null 2>&1 || return 1
  ip -4 addr show scope global 2>/dev/null | grep -qE 'inet[[:space:]]'
}

has_global_ipv6() {
  command -v ip >/dev/null 2>&1 || return 1
  ip -6 addr show scope global 2>/dev/null | grep -qE 'inet6[[:space:]]'
}

default_public_listen() {
  # A pure IPv6 VPS must not default to 0.0.0.0, otherwise Xray would only
  # expose an IPv4 wildcard socket that the server does not even have.
  if has_global_ipv6 && ! has_global_ipv4; then
    printf '::'
  else
    printf '0.0.0.0'
  fi
}

test_ipv4_internet() {
  command -v curl >/dev/null 2>&1 || return 1
  curl -4 -fsS --connect-timeout 4 --max-time 8 \
    https://www.cloudflare.com/cdn-cgi/trace -o /dev/null 2>/dev/null
}

test_ipv6_internet() {
  command -v curl >/dev/null 2>&1 || return 1
  curl -6 -fsS --connect-timeout 4 --max-time 8 \
    https://www.cloudflare.com/cdn-cgi/trace -o /dev/null 2>/dev/null
}

test_ipv4_via_default_stack() {
  command -v curl >/dev/null 2>&1 || return 1
  # ipv4.google.com is intentionally IPv4-only; on IPv6-only networks it works
  # only when DNS64 + NAT64 (or an explicit proxy) supplies translation.
  curl_net -fsS --connect-timeout 4 --max-time 10 \
    https://ipv4.google.com/ -o /dev/null 2>/dev/null
}

test_official_installer_access() {
  command -v curl >/dev/null 2>&1 || return 1
  curl_net -fsSIL --connect-timeout 5 --max-time 12 \
    "$OFFICIAL_INSTALLER" -o /dev/null 2>/dev/null
}

curl_supports_doh() {
  command -v curl >/dev/null 2>&1 || return 1
  curl --help all 2>/dev/null | grep -q -- '--doh-url'
}

test_cloudflare_dns64_nat64() {
  # This changes no system DNS. Cloudflare's DNS64 resolver synthesizes AAAA
  # records; success proves the VPS also has a working NAT64 path.
  curl_supports_doh || return 1

  local dns64
  for dns64 in "2606:4700:4700::64" "2606:4700:4700::6400"; do
    if curl -6 -fsS --connect-timeout 5 --max-time 12 \
      --doh-url "https://cloudflare-dns.com/dns-query" \
      --resolve "cloudflare-dns.com:443:[$dns64]" \
      https://ipv4.google.com/ -o /dev/null 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

default_ipv6_interface() {
  ip -6 route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

enable_cloudflare_dns64() {
  mkdir -p "$STATE_DIR"

  if [[ -s "$DNS64_STATE_FILE" ]]; then
    warn "检测到脚本以前已经修改过 DNS64。"
    return 0
  fi

  if ! test_cloudflare_dns64_nat64; then
    err "Cloudflare DNS64 测试失败：没有确认到可用 NAT64。"
    warn "DNS64 只能负责合成 AAAA；如果 VPS 提供商没有 NAT64 网关，改 DNS 也无法访问 IPv4。"
    return 1
  fi

  local iface target backup ts
  ts="$(date +%Y%m%d-%H%M%S)"

  if command -v resolvectl >/dev/null 2>&1 && \
     [[ "$INIT_SYS" == "systemd" ]] && \
     systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    iface="$(default_ipv6_interface)"
    [[ -n "$iface" ]] || {
      err "无法识别默认 IPv6 网卡。"
      return 1
    }

    resolvectl dns "$iface" 2606:4700:4700::64 2606:4700:4700::6400
    resolvectl domain "$iface" '~.'
    resolvectl flush-caches 2>/dev/null || true
    printf 'resolved|%s\n' "$iface" >"$DNS64_STATE_FILE"
  else
    target="$(readlink -f /etc/resolv.conf 2>/dev/null || printf '/etc/resolv.conf')"
    [[ -f "$target" || -e "$target" ]] || target="/etc/resolv.conf"

    backup="${STATE_DIR}/resolv.conf.before-dns64.${ts}"
    cp -L "$target" "$backup" 2>/dev/null || cp "$target" "$backup" 2>/dev/null || {
      err "无法备份 $target。"
      return 1
    }

    cat >"$target" <<'EOF'
# Managed by xray-manager: Cloudflare DNS64
nameserver 2606:4700:4700::64
nameserver 2606:4700:4700::6400
options timeout:2 attempts:3
EOF
    printf 'file|%s|%s\n' "$target" "$backup" >"$DNS64_STATE_FILE"
  fi

  chmod 600 "$DNS64_STATE_FILE" 2>/dev/null || true

  if test_ipv4_via_default_stack; then
    ok "Cloudflare DNS64 已启用，NAT64 访问 IPv4 测试通过。"
    return 0
  fi

  err "DNS64 已写入，但 IPv4-over-IPv6 测试仍失败，自动恢复原 DNS。"
  restore_dns64 >/dev/null 2>&1 || true
  return 1
}

restore_dns64() {
  [[ -s "$DNS64_STATE_FILE" ]] || {
    warn "没有找到由本脚本保存的 DNS64 修改记录。"
    return 0
  }

  local mode a b
  IFS='|' read -r mode a b <"$DNS64_STATE_FILE"

  case "$mode" in
    resolved)
      if command -v resolvectl >/dev/null 2>&1; then
        resolvectl revert "$a" || true
        resolvectl flush-caches 2>/dev/null || true
      fi
      ;;
    file)
      if [[ -n "${b:-}" && -f "$b" ]]; then
        cp "$b" "$a"
      else
        err "DNS 备份文件不存在：${b:-未知}"
        return 1
      fi
      ;;
    *)
      err "未知 DNS64 状态格式。"
      return 1
      ;;
  esac

  rm -f "$DNS64_STATE_FILE"
  ok "已恢复脚本修改前的 DNS 设置。"
}

set_download_proxy() {
  local proxy
  echo >&2
  echo "支持示例："
  echo "  http://[IPv6地址]:端口"
  echo "  http://user:pass@[IPv6地址]:端口"
  echo "  socks5h://[IPv6地址]:端口"
  echo "  socks5h://域名:端口"
  proxy="$(ask_required "输入 IPv6 可达的 HTTP/SOCKS5 代理 URL")"

  DOWNLOAD_PROXY="$proxy"
  if ! curl_net -fsSIL --connect-timeout 6 --max-time 15 \
       "$OFFICIAL_INSTALLER" -o /dev/null 2>/dev/null; then
    err "通过这个代理仍无法访问 XTLS 官方安装脚本。"
    DOWNLOAD_PROXY=""
    return 1
  fi

  ok "代理测试通过。"
  if confirm "保存这个下载代理供以后更新 Xray/GeoData 使用？"; then
    mkdir -p "$STATE_DIR"
    printf '%s\n' "$DOWNLOAD_PROXY" >"$DOWNLOAD_PROXY_FILE"
    chmod 600 "$DOWNLOAD_PROXY_FILE"
    warn "代理 URL 会以 root-only 文件保存；若 URL 内含密码，它也会被保存。"
  fi
}

clear_download_proxy() {
  DOWNLOAD_PROXY=""
  rm -f "$DOWNLOAD_PROXY_FILE"
  ok "已清除下载代理。"
}

network_stack_label() {
  local v4net="失败" v6net="失败"
  test_ipv4_internet && v4net="正常"
  test_ipv6_internet && v6net="正常"

  if [[ "$v6net" == "正常" && "$v4net" != "正常" ]]; then
    printf 'IPv6-only'
  elif [[ "$v6net" == "正常" && "$v4net" == "正常" ]]; then
    printf '双栈'
  elif [[ "$v4net" == "正常" ]]; then
    printf 'IPv4-only'
  else
    printf '网络异常/未确认'
  fi
}

network_report() {
  echo "========== 网络栈诊断 =========="
  echo "网络类型       : $(network_stack_label)"
  echo "全局 IPv4 地址 :"
  ip -4 -br addr show scope global 2>/dev/null || true
  echo "全局 IPv6 地址 :"
  ip -6 -br addr show scope global 2>/dev/null || true
  echo "IPv4 互联网    : $(test_ipv4_internet && echo 正常 || echo 失败)"
  echo "IPv6 互联网    : $(test_ipv6_internet && echo 正常 || echo 失败)"
  echo "IPv4-only 站点 : $(test_ipv4_via_default_stack && echo 可达 || echo 不可达)"
  echo "GitHub/XTLS    : $(test_official_installer_access && echo 可达 || echo 不可达)"
  echo "DNS64 状态     : $([[ -s "$DNS64_STATE_FILE" ]] && echo 已由脚本启用 || echo 未由脚本启用)"
  echo "下载代理       : $([[ -n "${DOWNLOAD_PROXY:-}" ]] && echo 已设置 || echo 未设置)"
  echo "公网入站默认监听: $(default_public_listen)"
  echo
  echo "IPv6 默认路由："
  ip -6 route show default 2>/dev/null || true
}

prepare_download_network() {
  ensure_bootstrap_curl || {
    err "缺少 curl，且系统软件源无法自动安装它。"
    warn "如果这是纯 IPv6 VPS，先确认发行版软件源本身能够通过 IPv6 访问。"
    return 1
  }

  load_network_state

  # If the configured proxy already makes the official source reachable, use it.
  if [[ -n "${DOWNLOAD_PROXY:-}" ]] && test_official_installer_access; then
    info "将使用已配置的下载代理。"
    return 0
  fi

  # Normal dual-stack / IPv4 / directly reachable IPv6 path.
  if test_official_installer_access; then
    return 0
  fi

  if test_ipv6_internet && ! test_ipv4_internet; then
    warn "检测到 IPv6-only VPS，且当前无法直接获取 XTLS/GitHub 资源。"

    # Provider may already expose NAT64 but its current resolver lacks DNS64.
    if test_cloudflare_dns64_nat64; then
      info "检测到 VPS 底层存在可用 NAT64；Cloudflare DNS64 测试通过。"
      if confirm "启用 Cloudflare DNS64，让安装器和软件源访问 IPv4-only 资源？"; then
        enable_cloudflare_dns64 || true
        if test_official_installer_access; then
          return 0
        fi
      fi
    else
      warn "没有检测到可用 NAT64，单纯修改 DNS 无法解决。"
    fi

    echo
    warn "这台机器当前没有一条可确认的 IPv4 出口。"
    echo '可以给脚本一个“IPv6 本身可访问、且能代你访问 IPv4”的 HTTP/SOCKS5 代理。'
    if confirm "现在设置下载代理？"; then
      set_download_proxy && return 0
    fi

    err "无法建立 Xray 安装所需的下载链路。"
    warn "这不是 Xray 的 IPv6 限制，而是 IPv6-only 主机访问 IPv4-only 上游资源时缺少 NAT64/代理。"
    return 1
  fi

  err "当前无法访问 XTLS 官方安装源，请检查 DNS、路由、出口防火墙或设置下载代理。"
  if confirm "现在设置下载代理？"; then
    set_download_proxy && return 0
  fi
  return 1
}

ipv6_only_menu() {
  while true; do
    clear || true
    echo "========== IPv6-only / NAT64 网络助手 =========="
    echo "1) 网络栈完整诊断"
    echo "2) 自动准备 Xray 下载网络"
    echo "3) 测试 NAT64 + Cloudflare DNS64"
    echo "4) 启用 Cloudflare DNS64"
    echo "5) 恢复修改前 DNS"
    echo "6) 设置 Xray/GitHub 下载代理"
    echo "7) 清除下载代理"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) network_report; pause ;;
      2)
        if prepare_download_network; then
          ok "下载网络准备完成。"
        fi
        pause
        ;;
      3)
        if test_cloudflare_dns64_nat64; then
          ok "测试通过：Cloudflare DNS64 + 这台 VPS 的 NAT64 可以共同访问 IPv4-only 目标。"
        else
          err "测试失败：未确认到可用 NAT64，或者本机 curl 不支持 DoH。"
        fi
        pause
        ;;
      4) enable_cloudflare_dns64; pause ;;
      5) restore_dns64; pause ;;
      6) set_download_proxy; pause ;;
      7) clear_download_proxy; pause ;;
      0) return ;;
    esac
  done
}

pkg_install_base() {
  info "安装/检查基础依赖..."
  case "$PKG_MGR" in
    apt)
      run_net_command apt-get update
      run_net_command env DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates jq openssl unzip iproute2 procps tar gzip
      ;;
    dnf)
      run_net_command dnf -y install curl ca-certificates jq openssl unzip iproute procps-ng tar gzip
      ;;
    yum)
      run_net_command yum -y install curl ca-certificates jq openssl unzip iproute procps-ng tar gzip
      ;;
    zypper)
      run_net_command zypper --non-interactive install --no-recommends curl ca-certificates jq openssl unzip iproute2 procps tar gzip
      ;;
    pacman)
      run_net_command pacman -Syy --noconfirm --needed curl ca-certificates jq openssl unzip iproute2 procps-ng tar gzip
      ;;
    apk)
      run_net_command apk add --no-cache bash curl ca-certificates jq openssl unzip iproute2 procps coreutils tar gzip
      ;;
    *)
      die "无法识别包管理器，请先手动安装 curl jq openssl unzip iproute2/procps。"
      ;;
  esac
}

ensure_runtime_dependencies() {
  local command_name
  local -a missing=()

  for command_name in curl jq openssl unzip ip ss ps tar gzip base64; do
    command -v "$command_name" >/dev/null 2>&1 || missing+=("$command_name")
  done
  (( ${#missing[@]} == 0 )) && return 0

  warn "检测到缺失的运行依赖：$(printf '%s ' "${missing[@]}")"
  pkg_install_base
}

pkg_install_optional() {
  local pkg="$1"
  case "$PKG_MGR" in
    apt) run_net_command env DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" ;;
    dnf) run_net_command dnf -y install "$pkg" ;;
    yum) run_net_command yum -y install "$pkg" ;;
    zypper) run_net_command zypper --non-interactive install "$pkg" ;;
    pacman) run_net_command pacman -S --noconfirm --needed "$pkg" ;;
    apk) run_net_command apk add --no-cache "$pkg" ;;
    *) return 1 ;;
  esac
}

ensure_layout() {
  local run_user="${XRAY_RUN_USER:-root}"
  local run_group="${XRAY_RUN_GROUP:-$(id -gn "$run_user" 2>/dev/null || printf 'root')}"

  mkdir -p "$CONF_DIR" "$CERT_DIR" "$ASSET_DIR" "$LOG_DIR" "$STATE_DIR" "$BACKUP_DIR"
  chown root:root "$STATE_DIR" "$BACKUP_DIR" 2>/dev/null || true
  chmod 700 "$STATE_DIR" "$BACKUP_DIR" 2>/dev/null || true

  if [[ ! -f "$BASE_FILE" ]]; then
    cat >"$BASE_FILE" <<'JSON'
{
  "log": {
    "loglevel": "warning",
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log"
  },
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ]
}
JSON
  fi

  touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
  chown root:"$run_group" "$LOG_DIR" 2>/dev/null || true
  chmod 750 "$LOG_DIR" 2>/dev/null || true
  chown "$run_user":"$run_group" "$LOG_DIR/access.log" "$LOG_DIR/error.log" 2>/dev/null || true
  chmod 600 "$LOG_DIR/access.log" "$LOG_DIR/error.log" 2>/dev/null || true
  chown root:"$run_group" "$XRAY_ROOT" "$CONF_DIR" "$CERT_DIR" 2>/dev/null || true
  chmod 750 "$XRAY_ROOT" "$CONF_DIR" "$CERT_DIR" 2>/dev/null || true
  find "$CONF_DIR" -maxdepth 1 -type f -name '*.json' -exec chown root:"$run_group" {} \; -exec chmod 640 {} \; 2>/dev/null || true
}

install_manager_command() {
  local self dest
  self="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
  dest="${XRAY_MANAGER_CORE_INSTALL_PATH:-/usr/local/lib/xray-manager/xray-manager-core.sh}"
  if [[ -L "$dest" ]]; then
    dest="$(readlink -f "$dest" || printf '%s' "$dest")"
  elif [[ -e /usr/local/lib/xray-manager/current/xray-manager-core.sh ]]; then
    dest="$(readlink -f /usr/local/lib/xray-manager/current/xray-manager-core.sh || printf '%s' "$dest")"
  fi
  if [[ -f "$self" ]]; then
    install -d -m 755 "$(dirname "$dest")"
    install -m 755 "$self" "$dest"
    ok "管理核心已安装：$dest"
  fi
}

download_to_tmp() {
  local url="$1" out="$2"
  curl_net -fL --retry 4 --connect-timeout 12 --max-time 180 -o "$out" "$url"
}

run_systemd_installer() {
  local script="$1" action="$2"
  shift 2
  local args=("$action" "$@")
  if [[ -n "${DOWNLOAD_PROXY:-}" ]]; then
    args+=("-p" "$DOWNLOAD_PROXY")
    env \
      JSONS_PATH="$CONF_DIR" \
      http_proxy="$DOWNLOAD_PROXY" https_proxy="$DOWNLOAD_PROXY" \
      HTTP_PROXY="$DOWNLOAD_PROXY" HTTPS_PROXY="$DOWNLOAD_PROXY" \
      ALL_PROXY="$DOWNLOAD_PROXY" all_proxy="$DOWNLOAD_PROXY" \
      bash "$script" "${args[@]}"
  else
    env JSONS_PATH="$CONF_DIR" bash "$script" "${args[@]}"
  fi
}

run_alpine_installer() {
  local script="$1"
  run_net_command ash "$script"
}

configure_openrc_confdir() {
  mkdir -p /etc/conf.d
  cat >/etc/conf.d/xray <<EOF
# Managed by xray-manager
confdir="$CONF_DIR/"
env="XRAY_LOCATION_ASSET=$ASSET_DIR/"
EOF
  rc-update add xray default >/dev/null 2>&1 || rc-update add xray >/dev/null 2>&1 || true
}

offline_sha256_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print $NF}'
  else
    printf 'unavailable'
  fi
}

offline_extract_xray() {
  local archive="$1" out="$2"
  rm -f "$out"

  if command -v unzip >/dev/null 2>&1; then
    unzip -p "$archive" xray >"$out" 2>/dev/null ||
      unzip -p "$archive" ./xray >"$out" 2>/dev/null || true
  elif command -v bsdtar >/dev/null 2>&1; then
    bsdtar -xOf "$archive" xray >"$out" 2>/dev/null ||
      bsdtar -xOf "$archive" ./xray >"$out" 2>/dev/null || true
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "$archive" "$out" <<'PY'
import sys
import zipfile

archive, output = sys.argv[1:]
with zipfile.ZipFile(archive) as package:
    names = package.namelist()
    member = "xray" if "xray" in names else "./xray" if "./xray" in names else None
    if member is None:
        raise SystemExit("Xray archive does not contain a root xray executable")
    with package.open(member) as source, open(output, "wb") as target:
        target.write(source.read())
PY
  else
    err "离线解压需要 unzip、bsdtar 或 python3，当前系统均未安装。"
    return 1
  fi

  [[ -s "$out" ]] || {
    err "Xray 压缩包中没有找到根目录下的 xray 可执行文件。"
    return 1
  }
  chmod 755 "$out"
}

offline_validate_file() {
  local file="$1" label="$2" minimum="${3:-1024}" size
  [[ -f "$file" && -r "$file" ]] || {
    err "$label 不存在或不可读：$file"
    return 1
  }
  size="$(wc -c <"$file" 2>/dev/null || printf '0')"
  [[ "$size" =~ ^[0-9]+$ ]] || size=0
  (( size >= minimum )) || {
    err "$label 文件异常小（${size} bytes）：$file"
    return 1
  }
}

extract_xray_config_source() {
  local command_line="$1" token expect=""
  local -a tokens=()
  local IFS=' '

  command_line="${command_line//;/ }"
  command_line="${command_line//\{/ }"
  command_line="${command_line//\}/ }"
  read -r -a tokens <<<"$command_line"

  for token in "${tokens[@]}"; do
    token="${token//\"/}"
    token="${token//\'/}"
    if [[ -n "$expect" ]]; then
      printf '%s\t%s' "$expect" "$token"
      return 0
    fi
    case "$token" in
      -config|-c) expect="file" ;;
      -confdir) expect="dir" ;;
      -config=*|-c=*) printf 'file\t%s' "${token#*=}"; return 0 ;;
      -confdir=*) printf 'dir\t%s' "${token#*=}"; return 0 ;;
    esac
  done
  return 1
}

extract_xray_binary_from_command() {
  local command_line="$1" token
  local -a tokens=()
  local IFS=' '

  command_line="${command_line//;/ }"
  command_line="${command_line//\{/ }"
  command_line="${command_line//\}/ }"
  read -r -a tokens <<<"$command_line"

  for token in "${tokens[@]}"; do
    token="${token//\"/}"
    token="${token//\'/}"
    case "$token" in
      path=*|argv\[\]=*|command=*) token="${token#*=}" ;;
    esac
    if [[ "${token##*/}" == "xray" && -x "$token" ]]; then
      printf '%s' "$token"
      return 0
    fi
  done
  return 1
}

discover_existing_xray_binary() {
  local path="${XRAY_MANAGER_LEGACY_XRAY_BIN:-}" command_line=""

  if [[ -n "$path" ]]; then
    [[ -x "$path" ]] || {
      err "指定的旧 Xray 不可执行：$path"
      return 1
    }
    printf '%s' "$path"
    return 0
  fi

  if [[ "$INIT_SYS" == "systemd" ]] && command -v systemctl >/dev/null 2>&1; then
    command_line="$(systemctl show xray -p ExecStart --value 2>/dev/null || true)"
    path="$(extract_xray_binary_from_command "$command_line" 2>/dev/null || true)"
    if [[ -n "$path" ]]; then
      printf '%s' "$path"
      return 0
    fi
  elif [[ "$INIT_SYS" == "openrc" ]]; then
    for path in /etc/conf.d/xray /etc/init.d/xray; do
      [[ -r "$path" ]] || continue
      command_line="$(tr '\n' ' ' <"$path")"
      path="$(extract_xray_binary_from_command "$command_line" 2>/dev/null || true)"
      if [[ -n "$path" ]]; then
        printf '%s' "$path"
        return 0
      fi
    done
  fi

  for path in "$XRAY_BIN" /usr/bin/xray /opt/xray/xray; do
    if [[ -x "$path" ]]; then
      printf '%s' "$path"
      return 0
    fi
  done
  path="$(command -v xray 2>/dev/null || true)"
  [[ -n "$path" && -x "$path" ]] || return 1
  printf '%s' "$path"
}

discover_existing_xray_config() {
  local discovered="" kind="" path="" command_line=""

  if [[ -n "${XRAY_MANAGER_LEGACY_CONFIG:-}" ]]; then
    path="${XRAY_MANAGER_LEGACY_CONFIG%/}"
    if [[ -f "$path" &&
          "$path" != "${CONF_DIR%/}/"* ]]; then
      printf 'file\t%s' "$path"
      return 0
    elif [[ -d "$path" &&
            "$path" != "${CONF_DIR%/}" &&
            "$path" != "${CONF_DIR%/}/"* ]]; then
      printf 'dir\t%s' "$path"
      return 0
    fi
    err "指定的旧配置不存在：$path"
    return 1
  fi

  if [[ "$INIT_SYS" == "systemd" ]] && command -v systemctl >/dev/null 2>&1; then
    command_line="$(systemctl show xray -p ExecStart --value 2>/dev/null || true)"
    discovered="$(extract_xray_config_source "$command_line" 2>/dev/null || true)"
    if [[ -n "$discovered" ]]; then
      IFS=$'\t' read -r kind path <<<"$discovered"
      path="${path%/}"
      if [[ "$path" != "${CONF_DIR%/}" &&
            "$path" != "${CONF_DIR%/}/"* ]]; then
        if [[ "$kind" == "file" && -f "$path" ]] ||
           [[ "$kind" == "dir" && -d "$path" ]]; then
          printf '%s\t%s' "$kind" "$path"
          return 0
        fi
      fi
    fi
  elif [[ "$INIT_SYS" == "openrc" ]]; then
    for path in /etc/conf.d/xray /etc/init.d/xray; do
      [[ -r "$path" ]] || continue
      command_line="$(tr '\n' ' ' <"$path")"
      discovered="$(extract_xray_config_source "$command_line" 2>/dev/null || true)"
      [[ -n "$discovered" ]] || continue
      IFS=$'\t' read -r kind path <<<"$discovered"
      path="${path%/}"
      if [[ "$path" != "${CONF_DIR%/}" &&
            "$path" != "${CONF_DIR%/}/"* ]] &&
         { [[ "$kind" == "file" && -f "$path" ]] ||
           [[ "$kind" == "dir" && -d "$path" ]]; }; then
        printf '%s\t%s' "$kind" "$path"
        return 0
      fi
    done
  fi

  # v1.4.0 may already have installed this drop-in and hidden the old
  # config.json. Recover that legacy config instead of treating conf.d as the
  # original source.
  if [[ -f "$SYSTEMD_MANAGER_DROPIN" && ! -s "$CONFIG_MIGRATION_STATE_FILE" ]]; then
    for path in "$XRAY_ROOT/config.json" /etc/xray/config.json; do
      if [[ -f "$path" ]]; then
        printf 'file\t%s' "$path"
        return 0
      fi
    done
  fi

  # Fallback for standard XTLS installations when service metadata is absent.
  for path in "$XRAY_ROOT/config.json" /etc/xray/config.json; do
    if [[ -f "$path" && "$path" != "$BASE_FILE" ]]; then
      printf 'file\t%s' "$path"
      return 0
    fi
  done
  return 1
}

backup_xray_service_state() {
  local backup="$1"
  if [[ "$INIT_SYS" == "systemd" ]] && command -v systemctl >/dev/null 2>&1; then
    systemctl cat xray >"$backup/xray.service.txt" 2>/dev/null || true
    systemctl show xray -p ExecStart -p FragmentPath -p DropInPaths \
      >"$backup/xray.service-state.txt" 2>/dev/null || true
    systemctl is-enabled xray >"$backup/xray.service-enabled.txt" 2>/dev/null || true
    systemctl is-active xray >"$backup/xray.service-active.txt" 2>/dev/null || true

    if [[ -f /etc/systemd/system/xray.service ]]; then
      cp -a /etc/systemd/system/xray.service "$backup/xray.service" || true
    fi
    if [[ -d /etc/systemd/system/xray.service.d ]]; then
      cp -a /etc/systemd/system/xray.service.d "$backup/xray.service.d" || true
    fi
    if [[ -f /usr/lib/systemd/system/xray.service ]]; then
      cp -a /usr/lib/systemd/system/xray.service "$backup/xray.service.usr-lib" || true
    fi
    if [[ -f /lib/systemd/system/xray.service ]]; then
      cp -a /lib/systemd/system/xray.service "$backup/xray.service.lib" || true
    fi
  elif [[ "$INIT_SYS" == "openrc" ]]; then
    if [[ -f /etc/init.d/xray ]]; then
      cp -a /etc/init.d/xray "$backup/xray.init" || true
    fi
    if [[ -f /etc/conf.d/xray ]]; then
      cp -a /etc/conf.d/xray "$backup/xray.conf" || true
    fi
  fi
}

migrate_existing_xray_config() {
  local kind="$1" source="$2"
  local test_xray="${3:-$XRAY_BIN}"
  local stamp backup stage previous first_json

  source="${source%/}"
  echo
  warn "检测到脚本接管前的 Xray 配置：$source"
  echo "迁移目标：$CONF_DIR"
  echo "配置校验：$test_xray"
  echo "原配置只会复制，不会删除；当前目标目录和服务状态会先完整备份。"
  echo
  confirm "第一次确认：将现有 Xray 配置迁移给 Xray Manager 管理？" || {
    warn "已取消安装/修复，未修改配置和服务。"
    return 1
  }
  confirm "第二次确认：允许备份后替换 $CONF_DIR 的现有内容？" || {
    warn "已取消安装/修复，未修改配置和服务。"
    return 1
  }

  stamp="$(date +%Y%m%d-%H%M%S)"
  backup="$BACKUP_DIR/pre-migration-$stamp"
  stage="$XRAY_ROOT/.conf.d.migration-$stamp"
  previous="$XRAY_ROOT/conf.d.before-migration-$stamp"
  mkdir -p "$BACKUP_DIR" "$XRAY_ROOT" "$backup" "$stage"
  chmod 700 "$BACKUP_DIR" "$backup"

  if [[ -d "$CONF_DIR" ]]; then
    cp -a "$CONF_DIR" "$backup/manager-conf-before" || {
      err "无法备份当前 Manager 配置，已中止。"
      rm -rf "$stage"
      return 1
    }
  fi
  backup_xray_service_state "$backup"
  if [[ -f "$test_xray" ]]; then
    cp -a "$test_xray" "$backup/xray" || true
  fi

  if [[ "$kind" == "file" ]]; then
    if ! cp -a "$source" "$backup/legacy-config.json" ||
       ! install -m 640 "$source" "$stage/00_base.json"; then
      err "复制旧配置失败，已中止。"
      rm -rf "$stage"
      return 1
    fi
  else
    if ! cp -a "$source" "$backup/legacy-confdir" ||
       ! cp -a "$source"/. "$stage"/; then
      err "复制旧配置目录失败，已中止。"
      rm -rf "$stage"
      return 1
    fi
    if [[ ! -f "$stage/00_base.json" ]]; then
      first_json="$(find "$stage" -maxdepth 1 \( -type f -o -type l \) -name '*.json' -print |
        LC_ALL=C sort | head -n 1)"
      [[ -n "$first_json" ]] || {
        err "旧配置目录中没有 JSON 文件，已中止。"
        rm -rf "$stage"
        return 1
      }
      # Keep every legacy filename and its merge order intact.  This empty
      # base prevents ensure_layout from injecting a second default outbound.
      printf '{}\n' >"$stage/00_base.json"
    fi
  fi

  if ! XRAY_LOCATION_ASSET="$ASSET_DIR" "$test_xray" \
       run -confdir "$stage" -test >/dev/null 2>&1; then
    err "迁移后的配置测试失败，未覆盖 Manager 配置。"
    warn "原配置仍在：$source"
    warn "诊断备份位于：$backup"
    rm -rf "$stage"
    return 1
  fi

  if [[ -e "$CONF_DIR" ]]; then
    mv "$CONF_DIR" "$previous" || {
      err "无法暂存当前 Manager 配置，已中止。"
      rm -rf "$stage"
      return 1
    }
  fi
  if ! mv "$stage" "$CONF_DIR"; then
    err "写入迁移配置失败，正在恢复。"
    if [[ -e "$previous" ]]; then
      mv "$previous" "$CONF_DIR" || true
    fi
    return 1
  fi

  mkdir -p "$STATE_DIR"
  {
    printf 'source=%s\n' "$source"
    printf 'backup=%s\n' "$backup"
    printf 'previous_manager_conf=%s\n' "$previous"
    printf 'migrated_at=%s\n' "$stamp"
  } >"$CONFIG_MIGRATION_STATE_FILE"
  chmod 600 "$CONFIG_MIGRATION_STATE_FILE"

  ensure_layout
  ok "已有 Xray 配置已迁移并通过测试。"
  echo "配置来源：$source"
  echo "完整备份：$backup"
  [[ -e "$previous" ]] && echo "原 Manager 目录：$previous"
}

prepare_existing_xray_config() {
  local discovered kind source test_xray
  [[ -s "$CONFIG_MIGRATION_STATE_FILE" ]] && return 0

  discovered="$(discover_existing_xray_config || true)"
  [[ -n "$discovered" ]] || return 0
  IFS=$'\t' read -r kind source <<<"$discovered"
  [[ -n "$kind" && -n "$source" ]] || return 0
  test_xray="$(discover_existing_xray_binary || true)"
  if [[ -z "$test_xray" ]]; then
    err "检测到已有 Xray 配置，但找不到可用于校验的旧 Xray，已停止安装/修复。"
    warn "可通过 XRAY_MANAGER_LEGACY_XRAY_BIN=/实际/xray/路径 明确指定。"
    return 1
  fi
  migrate_existing_xray_config "$kind" "$source" "$test_xray"
}

configure_systemd_offline_service() {
  local unit="/etc/systemd/system/xray.service"
  local dropin="/etc/systemd/system/xray.service.d/20-xray-manager-offline.conf"
  local service_user="${XRAY_RUN_USER:-root}"
  local service_group="${XRAY_RUN_GROUP:-root}"

  if [[ ! -f "$unit" && ! -f /usr/lib/systemd/system/xray.service && ! -f /lib/systemd/system/xray.service ]]; then
    cat >"$unit" <<EOF
[Unit]
Description=Xray Service
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
User=$service_user
Group=$service_group
Environment=XRAY_LOCATION_ASSET=$ASSET_DIR
ExecStart=$XRAY_BIN run -confdir $CONF_DIR
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  else
    mkdir -p "$(dirname "$dropin")"
    cat >"$dropin" <<EOF
[Service]
Environment=XRAY_LOCATION_ASSET=$ASSET_DIR
ExecStart=
ExecStart=$XRAY_BIN run -confdir $CONF_DIR
EOF
  fi

  systemctl daemon-reload
  systemctl enable xray >/dev/null 2>&1 || true
}

configure_openrc_offline_service() {
  local service_user="${XRAY_RUN_USER:-root}"
  local service_group="${XRAY_RUN_GROUP:-root}"
  if [[ ! -f /etc/init.d/xray ]]; then
    cat >/etc/init.d/xray <<EOF
#!/sbin/openrc-run
description="Xray Service"
command="$XRAY_BIN"
command_args="run -confdir $CONF_DIR"
command_user="$service_user:$service_group"
command_background="yes"
pidfile="/run/xray.pid"
start_stop_daemon_args="--make-pidfile"
export XRAY_LOCATION_ASSET="$ASSET_DIR"

depend() {
  need net
  after firewall
}
EOF
    chmod 755 /etc/init.d/xray
  fi
  configure_openrc_confdir
}

configure_offline_service() {
  case "$INIT_SYS" in
    systemd) configure_systemd_offline_service ;;
    openrc) configure_openrc_offline_service ;;
    *)
      err "离线安装当前支持 systemd 和 OpenRC。"
      return 1
      ;;
  esac
}

offline_import_xray() {
  local archive="$1" geoip="$2" geosite="$3"
  local tmp backup stamp

  offline_validate_file "$archive" "Xray 压缩包" 1024 || return 1
  offline_validate_file "$geoip" "GeoIP" 1024 || return 1
  offline_validate_file "$geosite" "GeoSite" 1024 || return 1

  detect_platform
  prepare_existing_xray_config || return 1
  ensure_layout
  tmp="$(mktemp -d)"
  mkdir -p "$tmp/assets"
  offline_extract_xray "$archive" "$tmp/xray" || { rm -rf "$tmp"; return 1; }
  install -m 644 "$geoip" "$tmp/assets/geoip.dat"
  install -m 644 "$geosite" "$tmp/assets/geosite.dat"

  if ! "$tmp/xray" version >/dev/null 2>&1 && ! "$tmp/xray" -version >/dev/null 2>&1; then
    err "压缩包中的 xray 无法在本机运行，通常是 CPU 架构不匹配或文件损坏。"
    rm -rf "$tmp"
    return 1
  fi

  if ! XRAY_LOCATION_ASSET="$tmp/assets" "$tmp/xray" run -confdir "$CONF_DIR" -test >/dev/null 2>&1; then
    err "离线 Xray + GeoData 无法通过当前配置测试，未写入系统。"
    rm -rf "$tmp"
    return 1
  fi

  stamp="$(date +%Y%m%d-%H%M%S)"
  backup="$BACKUP_DIR/offline-payload-$stamp"
  mkdir -p "$backup"
  if [[ -f "$XRAY_BIN" ]]; then
    cp -a "$XRAY_BIN" "$backup/xray"
  fi
  if [[ -f "$ASSET_DIR/geoip.dat" ]]; then
    cp -a "$ASSET_DIR/geoip.dat" "$backup/geoip.dat"
  fi
  if [[ -f "$ASSET_DIR/geosite.dat" ]]; then
    cp -a "$ASSET_DIR/geosite.dat" "$backup/geosite.dat"
  fi

  service_stop >/dev/null 2>&1 || true
  mkdir -p "$(dirname "$XRAY_BIN")"
  install -m 755 "$tmp/xray" "${XRAY_BIN}.new"
  install -m 644 "$tmp/assets/geoip.dat" "$ASSET_DIR/geoip.dat.new"
  install -m 644 "$tmp/assets/geosite.dat" "$ASSET_DIR/geosite.dat.new"
  mv -f "${XRAY_BIN}.new" "$XRAY_BIN"
  mv -f "$ASSET_DIR/geoip.dat.new" "$ASSET_DIR/geoip.dat"
  mv -f "$ASSET_DIR/geosite.dat.new" "$ASSET_DIR/geosite.dat"

  if ! configure_offline_service || ! test_config || ! service_restart; then
    err "离线文件已导入，但服务启动失败。旧文件备份位于：$backup"
    rm -rf "$tmp"
    return 1
  fi

  rm -rf "$tmp"
  ok "离线安装完成，全程未访问网络。"
  echo "Xray SHA256   : $(offline_sha256_file "$XRAY_BIN")"
  echo "GeoIP SHA256  : $(offline_sha256_file "$ASSET_DIR/geoip.dat")"
  echo "GeoSite SHA256: $(offline_sha256_file "$ASSET_DIR/geosite.dat")"
  echo "旧文件备份    : $backup"
  "$XRAY_BIN" version 2>/dev/null | head -n 1 || "$XRAY_BIN" -version 2>/dev/null | head -n 1 || true
}

offline_import_geodata() {
  local geoip="$1" geosite="$2"
  local tmp backup stamp had_geoip=0 had_geosite=0

  offline_validate_file "$geoip" "GeoIP" 1024 || return 1
  offline_validate_file "$geosite" "GeoSite" 1024 || return 1
  xray_exists || { err "尚未安装 Xray，无法单独更新 GeoData。"; return 1; }

  ensure_layout
  tmp="$(mktemp -d)"
  mkdir -p "$tmp/assets"
  install -m 644 "$geoip" "$tmp/assets/geoip.dat"
  install -m 644 "$geosite" "$tmp/assets/geosite.dat"

  if ! XRAY_LOCATION_ASSET="$tmp/assets" "$XRAY_BIN" run -confdir "$CONF_DIR" -test >/dev/null 2>&1; then
    err "新 GeoData 无法通过当前配置测试，未写入系统。"
    rm -rf "$tmp"
    return 1
  fi

  stamp="$(date +%Y%m%d-%H%M%S)"
  backup="$BACKUP_DIR/geodata-$stamp"
  mkdir -p "$backup"
  if [[ -f "$ASSET_DIR/geoip.dat" ]]; then
    cp -a "$ASSET_DIR/geoip.dat" "$backup/geoip.dat"
    had_geoip=1
  fi
  if [[ -f "$ASSET_DIR/geosite.dat" ]]; then
    cp -a "$ASSET_DIR/geosite.dat" "$backup/geosite.dat"
    had_geosite=1
  fi

  install -m 644 "$tmp/assets/geoip.dat" "$ASSET_DIR/geoip.dat.new"
  install -m 644 "$tmp/assets/geosite.dat" "$ASSET_DIR/geosite.dat.new"
  mv -f "$ASSET_DIR/geoip.dat.new" "$ASSET_DIR/geoip.dat"
  mv -f "$ASSET_DIR/geosite.dat.new" "$ASSET_DIR/geosite.dat"

  if test_config && service_restart; then
    rm -rf "$tmp"
    ok "GeoIP / GeoSite 更新完成。"
    echo "GeoIP SHA256  : $(offline_sha256_file "$ASSET_DIR/geoip.dat")"
    echo "GeoSite SHA256: $(offline_sha256_file "$ASSET_DIR/geosite.dat")"
    echo "旧文件备份    : $backup"
    return 0
  fi

  err "GeoData 更新后配置或服务异常，正在回滚。"
  if (( had_geoip )); then
    cp -a "$backup/geoip.dat" "$ASSET_DIR/geoip.dat"
  else
    rm -f "$ASSET_DIR/geoip.dat"
  fi
  if (( had_geosite )); then
    cp -a "$backup/geosite.dat" "$ASSET_DIR/geosite.dat"
  else
    rm -f "$ASSET_DIR/geosite.dat"
  fi
  service_restart || true
  rm -rf "$tmp"
  return 1
}

offline_import_menu() {
  local archive geoip geosite
  echo "========== 完全离线安装 / 导入 =========="
  echo "此流程不会调用 curl、wget、apt、apk 或其他网络下载。"
  echo "请事先上传与本机架构匹配的 Xray ZIP、geoip.dat 和 geosite.dat。"
  archive="$(ask_required "Xray ZIP 路径")"
  geoip="$(ask_required "geoip.dat 路径")"
  geosite="$(ask_required "geosite.dat 路径")"
  offline_import_xray "$archive" "$geoip" "$geosite"
}

install_or_repair_xray() {
  detect_platform
  prepare_existing_xray_config || return 1
  ensure_layout
  load_network_state
  prepare_download_network || return 1
  pkg_install_base

  local target="" current manual_result prerelease="false" tag
  current="$(xray_current_version 2>/dev/null || printf '未安装')"

  # Version selection for GitHub installs. On any menu cancel we fall back to
  # the official installer default (latest stable), matching the previous
  # behaviour of "install/repair".
  local releases_file asset_name latest_pub latest_stable
  releases_file="$(mktemp)"
  if xray_github_fetch_releases "$releases_file"; then
    asset_name="$(xray_github_asset_name 2>/dev/null)" || asset_name=""
    if [[ -n "$asset_name" ]]; then
      target=""
      prerelease="false"
      while [[ -z "$target" ]]; do
        echo
        echo "========== Xray Core 版本选择 =========="
        echo
        echo "当前版本      : $current"
        latest_pub="$(xray_github_latest_published "$releases_file" "$asset_name" || true)"
        if [[ -n "$latest_pub" ]]; then
          IFS=$'\t' read -r tag prerelease <<<"$latest_pub"
          echo "最新发布版    : $tag [$(xray_release_label "$prerelease")]"
        else
          echo "最新发布版    : 未知"
        fi
        latest_stable="$(xray_github_latest_stable "$releases_file" "$asset_name" || true)"
        if [[ -n "$latest_stable" ]]; then
          IFS=$'\t' read -r tag prerelease <<<"$latest_stable"
          echo "最新稳定版    : $tag [$(xray_release_label "$prerelease")]"
        else
          echo "最新稳定版    : 未知"
        fi
        echo
        echo "1) 最新发布版 [默认]"
        echo "2) 最新稳定版"
        echo "3) 选择历史版本"
        echo "4) 手动输入版本"
        echo "0) 使用官方安装器默认版本"
        local c
        read -r -p "请选择 [1]: " c || true
        case "${c:-1}" in
          1)
            if [[ -n "$latest_pub" ]]; then
              IFS=$'\t' read -r target prerelease <<<"$latest_pub"
            else
              warn "没有可安装的最新发布版。"
            fi
            ;;
          2)
            if [[ -n "$latest_stable" ]]; then
              IFS=$'\t' read -r target prerelease <<<"$latest_stable"
            else
              warn "没有可安装的最新稳定版。"
            fi
            ;;
          3)
            if manual_result="$(xray_history_menu "$releases_file" "$asset_name")"; then
              IFS=$'\t' read -r target prerelease <<<"$manual_result"
            fi
            ;;
          4)
            if manual_result="$(xray_ask_manual_version "$releases_file")"; then
              IFS=$'\t' read -r target prerelease <<<"$manual_result"
            fi
            ;;
          0) break ;;
          *) warn "无效选择。" ;;
        esac
      done
    else
      warn "当前架构（$(uname -m)）暂不支持版本选择，无法固定目标版本。"
      if ! confirm "将使用官方安装器默认版本继续？"; then
        rm -f "$releases_file"
        return 1
      fi
    fi
  else
    warn "无法获取 GitHub Release 列表，无法固定目标版本。"
    if ! confirm "将使用官方安装器默认版本继续？"; then
      rm -f "$releases_file"
      return 1
    fi
  fi
  rm -f "$releases_file"

  local tmp
  tmp="$(mktemp -d)"

  if [[ "$INIT_SYS" == "systemd" ]]; then
    info "使用 XTLS 官方 systemd 安装器安装/修复 Xray..."
    download_to_tmp "$OFFICIAL_INSTALLER" "$tmp/install-release.sh"
    chmod +x "$tmp/install-release.sh"
    if [[ -n "$target" ]] && [[ "$target" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      if ! xray_confirm_install_target "$current" "$target" "$prerelease"; then
        rm -rf "$tmp"
        return 1
      fi
      if ! xray_install_selected_version "$target"; then
        err "Xray 安装/修复未完成，已按上述日志处理。"
        rm -rf "$tmp"
        return 1
      fi
      systemctl daemon-reload
      systemctl enable xray >/dev/null 2>&1 || true
      ensure_layout
      configure_logrotate || warn "日志轮转配置未完成，可稍后在服务与日志菜单中配置。"
      install_manager_command
      xray_print_update_summary "$current" "$target" "$prerelease"
      return 0
    fi
    run_systemd_installer "$tmp/install-release.sh" install
    systemctl daemon-reload
    systemctl enable xray >/dev/null 2>&1 || true
  elif [[ "$INIT_SYS" == "openrc" && "$PKG_MGR" == "apk" ]]; then
    if [[ -n "$target" ]] && [[ "$target" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      if ! xray_confirm_install_target "$current" "$target" "$prerelease"; then
        rm -rf "$tmp"
        return 1
      fi
      if ! xray_install_selected_version "$target"; then
        err "Xray 安装/修复未完成，已按上述日志处理。"
        rm -rf "$tmp"
        return 1
      fi
      ensure_layout
      configure_logrotate || warn "日志轮转配置未完成，可稍后在服务与日志菜单中配置。"
      install_manager_command
      xray_print_update_summary "$current" "$target" "$prerelease"
      return 0
    fi
    info "使用 XTLS 官方 Alpine/OpenRC 安装器安装/修复 Xray..."
    download_to_tmp "$OFFICIAL_ALPINE_INSTALLER" "$tmp/install-release.sh"
    chmod +x "$tmp/install-release.sh"
    run_alpine_installer "$tmp/install-release.sh"
    configure_openrc_confdir
  else
    die "当前初始化系统不在自动安装范围。支持 systemd；Alpine 支持 OpenRC。"
  fi

  ensure_layout
  configure_logrotate || warn "日志轮转配置未完成，可稍后在服务与日志菜单中配置。"

  if test_config; then
    service_restart
    install_manager_command
    rm -rf "$tmp"
    ok "Xray 安装/修复完成。"
    "$XRAY_BIN" version 2>/dev/null | head -n 1 || "$XRAY_BIN" -version 2>/dev/null | head -n 1 || true
  else
    die "Xray 已安装，但当前配置测试失败。请先检查配置。"
  fi
}

xray_exists() {
  [[ -x "$XRAY_BIN" ]]
}

need_xray() {
  xray_exists || {
    warn "尚未检测到 Xray。"
    if confirm "现在安装 Xray？"; then
      install_or_repair_xray
    else
      return 1
    fi
  }
}

test_config_dir() {
  local dir="$1"
  XRAY_LOCATION_ASSET="$ASSET_DIR" "$XRAY_BIN" run -confdir "$dir" -test
}

test_config() {
  xray_exists || return 1
  test_config_dir "$CONF_DIR"
}

service_restart() {
  case "$INIT_SYS" in
    systemd)
      systemctl restart xray
      ;;
    openrc)
      rc-service xray restart
      ;;
    *)
      die "无法识别服务管理器。"
      ;;
  esac
}

service_start() {
  case "$INIT_SYS" in
    systemd) systemctl start xray ;;
    openrc) rc-service xray start ;;
    *) return 1 ;;
  esac
}

service_stop() {
  case "$INIT_SYS" in
    systemd) systemctl stop xray ;;
    openrc) rc-service xray stop ;;
    *) return 1 ;;
  esac
}

service_status() {
  case "$INIT_SYS" in
    systemd) systemctl --no-pager -l status xray || true ;;
    openrc) rc-service xray status || true ;;
    *) warn "无法识别服务管理器。" ;;
  esac
}

show_logs() {
  log_menu
}

backup_retention_file() {
  printf '%s/backup_retention' "$STATE_DIR"
}

backup_retention_limit() {
  local f val
  f="$(backup_retention_file)"
  if [[ -r "$f" ]]; then
    val="$(tr -d '[:space:]' <"$f" 2>/dev/null || true)"
    if [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 0 && val <= 1000 )); then
      printf '%s' "$val"
      return 0
    fi
  fi
  printf '%s' "$DEFAULT_BACKUP_RETENTION"
}

list_config_backups_newest_first() {
  local -a entries=()
  local f mtime
  [[ -d "$BACKUP_DIR" ]] || return 0
  shopt -s nullglob
  for f in "$BACKUP_DIR"/xray-config-*.tar.gz; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    mtime="$(stat -c '%.9Y' "$f" 2>/dev/null || true)"
    [[ "$mtime" =~ ^[0-9]+(\.[0-9]+)?$ ]] || mtime="$(stat -c '%Y' "$f" 2>/dev/null || printf '0')"
    entries+=("${mtime}"$'\t'"${f}")
  done
  shopt -u nullglob
  (( ${#entries[@]} > 0 )) || return 0
  printf '%s\n' "${entries[@]}" | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2r | cut -f2-
}

prune_old_backups() {
  local limit="${1:-}" protect="${2:-}"
  local f kept=0 removed=0
  [[ -n "$limit" ]] || limit="$(backup_retention_limit)"
  [[ "$limit" =~ ^[0-9]+$ ]] || limit="$DEFAULT_BACKUP_RETENTION"
  (( limit == 0 )) && return 0

  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    if [[ -n "$protect" && "$f" == "$protect" ]]; then
      kept=$((kept + 1))
      continue
    fi
    if (( kept < limit )); then
      kept=$((kept + 1))
    else
      if rm -f -- "$f"; then
        removed=$((removed + 1))
      fi
    fi
  done < <(list_config_backups_newest_first)

  if (( removed > 0 )); then
    info "已按保留策略清理 ${removed} 份旧配置备份（保留最近 ${limit} 份）。"
  fi
  return 0
}

backup_now() {
  ensure_layout
  local ts stage temp_file token file wireguard_dir xray_version
  ts="$(date +%Y%m%d-%H%M%S)"
  stage="$(mktemp -d "$BACKUP_DIR/.backup-stage.XXXXXX")"
  temp_file="$(mktemp "$BACKUP_DIR/.xray-config-$ts.XXXXXX")"
  token="${temp_file##*.}"
  file="$BACKUP_DIR/xray-config-$ts-$token.tar.gz"
  wireguard_dir="${STATE_DIR}/wireguard"

  rm -f "$temp_file"
  cp -a "$CONF_DIR" "$stage/$(basename "$CONF_DIR")" || {
    rm -rf "$stage"
    err "无法暂存 Xray 配置，备份已取消。"
    return 1
  }
  [[ ! -d "$CERT_DIR" ]] || cp -a "$CERT_DIR" "$stage/$(basename "$CERT_DIR")"
  [[ ! -d "$wireguard_dir" ]] || cp -a "$wireguard_dir" "$stage/wireguard"

  xray_version="$(
    "$XRAY_BIN" version 2>/dev/null | head -n 1 ||
      "$XRAY_BIN" -version 2>/dev/null | head -n 1 || true
  )"
  jq -n \
    --arg format "1" \
    --arg created_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg manager_version "$SCRIPT_VERSION" \
    --arg xray_version "$xray_version" \
    --argjson certificates "$([[ -d "$CERT_DIR" ]] && printf true || printf false)" \
    --argjson wireguard "$([[ -d "$wireguard_dir" ]] && printf true || printf false)" \
    '{
      format: ($format | tonumber),
      createdAt: $created_at,
      managerVersion: $manager_version,
      xrayVersion: $xray_version,
      includes: {
        configuration: true,
        certificates: $certificates,
        wireguard: $wireguard
      }
    }' >"$stage/backup-manifest.json"

  if ! tar -C "$stage" -czf "$temp_file" .; then
    rm -rf "$stage"
    rm -f "$temp_file"
    err "创建备份压缩包失败。"
    return 1
  fi
  chmod 600 "$temp_file"
  mv "$temp_file" "$file"
  rm -rf "$stage"
  prune_old_backups "$(backup_retention_limit)" "$file" || true
  printf '%s' "$file"
}

safe_write_config_file() {
  local filename="$1" json="$2" success_message="$3"
  local tmp backup previous had_previous=0

  [[ "$filename" == "$(basename "$filename")" && "$filename" == *.json ]] || {
    err "拒绝写入不安全的配置文件名：$filename"
    return 1
  }

  ensure_layout

  jq -e . >/dev/null <<<"$json" || {
    err "生成的 JSON 无效。"
    return 1
  }

  tmp="$(mktemp -d)"
  cp -a "$CONF_DIR/." "$tmp/" 2>/dev/null || true
  printf '%s\n' "$json" >"$tmp/$filename"

  info "测试完整配置..."
  if ! test_config_dir "$tmp"; then
    rm -rf "$tmp"
    err "Xray 配置测试失败，未写入正式配置。"
    return 1
  fi

  backup="$(backup_now)"
  previous="$(mktemp)"
  if [[ -f "$CONF_DIR/$filename" ]]; then
    cp -a "$CONF_DIR/$filename" "$previous"
    had_previous=1
  fi
  cp "$tmp/$filename" "$CONF_DIR/$filename"
  rm -rf "$tmp"

  chown root:"$XRAY_RUN_GROUP" "$CONF_DIR/$filename" 2>/dev/null || true
  chmod 640 "$CONF_DIR/$filename" 2>/dev/null || true

  if service_restart; then
    rm -f "$previous"
    ok "$success_message"
    info "自动备份：$backup"
  else
    err "服务重启失败，正在回滚..."
    if (( had_previous )); then
      cp -a "$previous" "$CONF_DIR/$filename"
    else
      rm -f "$CONF_DIR/$filename"
    fi
    rm -f "$previous"
    service_restart || true
    return 1
  fi
}

safe_write_inbound() {
  local tag="$1" json="$2"
  safe_write_config_file \
    "10_inbound_$(sanitize_tag "$tag").json" \
    "$json" \
    "已添加入站：$tag"
}

safe_remove_config_file() {
  local file="$1" success_message="$2" backup held
  [[ -f "$file" && "$file" == "$CONF_DIR/"*.json ]] || {
    err "目标不是可管理的配置文件。"
    return 1
  }

  backup="$(backup_now)"
  held="$(mktemp)"
  mv "$file" "$held"

  info "测试删除后的完整配置..."
  if test_config && service_restart; then
    rm -f "$held"
    ok "$success_message"
    info "自动备份：$backup"
    return 0
  fi

  err "删除后配置或服务异常，正在回滚..."
  mv "$held" "$file"
  service_restart || true
  return 1
}

port_in_use() {
  local port="$1"
  ss -H -lntu 2>/dev/null | awk '{print $5}' | grep -Eq "[:.]${port}$"
}

warn_port() {
  local port="$1"
  if port_in_use "$port"; then
    warn "检测到端口 $port 已被监听。若不是现有 Xray 入站，请换端口。"
    confirm "仍继续使用 $port？" || return 1
  fi
}

random_secret() {
  openssl rand -base64 24 | tr -d '\n'
}

generate_shadowsocks_secret() {
  local method="$1" keylen
  case "$method" in
    2022-blake3-aes-128-gcm) keylen=16 ;;
    2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) keylen=32 ;;
    *) random_secret; return ;;
  esac
  openssl rand -base64 "$keylen" | tr -d '\n'
}

random_hex() {
  local bytes="${1:-8}"
  openssl rand -hex "$bytes"
}

generate_uuid() {
  if xray_exists; then
    "$XRAY_BIN" uuid 2>/dev/null | head -n 1
  elif [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid
  else
    python3 - <<'PY' 2>/dev/null || openssl rand -hex 16
import uuid
print(uuid.uuid4())
PY
  fi
}

MANAGED_CERT=""
MANAGED_KEY=""
TLS_DOMAIN=""

copy_existing_certificate() {
  local tag="$1" cert key target
  cert="$(ask_required "证书 fullchain/cert 文件绝对路径")"
  key="$(ask_required "私钥 key 文件绝对路径")"
  [[ -f "$cert" ]] || { err "证书不存在：$cert"; return 1; }
  [[ -f "$key" ]] || { err "私钥不存在：$key"; return 1; }

  target="$CERT_DIR/$(sanitize_tag "$tag")"
  mkdir -p "$target"
  cp "$cert" "$target/fullchain.pem"
  cp "$key" "$target/key.pem"
  chown -R root:"$XRAY_RUN_GROUP" "$target" 2>/dev/null || true
  chmod 750 "$target" 2>/dev/null || true
  chmod 640 "$target/fullchain.pem" "$target/key.pem" 2>/dev/null || true

  MANAGED_CERT="$target/fullchain.pem"
  MANAGED_KEY="$target/key.pem"
  ok "证书已复制到 Xray 管理目录。"
}

install_socat_for_acme() {
  command -v socat >/dev/null 2>&1 && return 0
  case "$PKG_MGR" in
    apt|dnf|yum|zypper|pacman|apk) pkg_install_optional socat ;;
    *) return 1 ;;
  esac
}

install_pinned_acme_sh() {
  local email="$1" tmp archive script actual acme_dir
  if [[ -x "$ACME_BIN" ]]; then
    return 0
  fi
  info "下载固定版本 acme.sh ${ACME_PINNED_VERSION}（${ACME_PINNED_COMMIT:0:12}）..."
  tmp="$(mktemp -d)"
  archive="$tmp/acme.sh.tar.gz"
  if ! curl_net -fL --retry 4 --connect-timeout 15 --max-time 120 \
    "https://github.com/acmesh-official/acme.sh/archive/${ACME_PINNED_COMMIT}.tar.gz" \
    -o "$archive"; then
    rm -rf "$tmp"
    err "无法下载固定版本的 acme.sh。"
    warn "请先手动安装受信任的 ${ACME_BIN}，再重新签发。"
    return 1
  fi
  tar -tzf "$archive" >/dev/null || {
    rm -rf "$tmp"
    err "acme.sh 归档损坏，拒绝安装。"
    return 1
  }
  tar -xzf "$archive" -C "$tmp"
  script="$tmp/acme.sh-${ACME_PINNED_COMMIT}/acme.sh"
  [[ -f "$script" ]] || {
    rm -rf "$tmp"
    err "acme.sh 归档中没有安装脚本。"
    return 1
  }
  actual="$(offline_sha256_file "$script")"
  if [[ "$actual" != "$ACME_SCRIPT_SHA256" ]]; then
    rm -rf "$tmp"
    err "acme.sh 脚本 SHA256 与固定值不符，拒绝执行。"
    warn "请预装受信任的 acme.sh，不要使用 curl | sh。"
    return 1
  fi
  ( cd "$tmp/acme.sh-${ACME_PINNED_COMMIT}" && bash ./acme.sh --install -m "$email" )
  rm -rf "$tmp"
  acme_dir="$(dirname "$ACME_BIN")"
  chmod 700 "$acme_dir" 2>/dev/null || true
  [[ ! -f "$acme_dir/account.conf" ]] || chmod 600 "$acme_dir/account.conf" 2>/dev/null || true
  [[ -x "$ACME_BIN" ]]
}

acme_install_managed_cert() {
  local acme="$1" tag="$2" domain="$3" target reloadcmd
  target="$CERT_DIR/$(sanitize_tag "$tag")"
  mkdir -p "$target"
  MANAGED_CERT="$target/fullchain.pem"
  MANAGED_KEY="$target/key.pem"
  TLS_DOMAIN="$domain"

  if [[ "$INIT_SYS" == "systemd" ]]; then
    reloadcmd="chgrp $XRAY_RUN_GROUP '$MANAGED_CERT' '$MANAGED_KEY' 2>/dev/null || true; chmod 640 '$MANAGED_CERT' '$MANAGED_KEY' 2>/dev/null || true; systemctl restart xray"
  else
    reloadcmd="chgrp $XRAY_RUN_GROUP '$MANAGED_CERT' '$MANAGED_KEY' 2>/dev/null || true; chmod 640 '$MANAGED_CERT' '$MANAGED_KEY' 2>/dev/null || true; rc-service xray restart"
  fi

  "$acme" --install-cert -d "$domain" \
    --key-file "$MANAGED_KEY" \
    --fullchain-file "$MANAGED_CERT" \
    --reloadcmd "$reloadcmd"

  chown -R root:"$XRAY_RUN_GROUP" "$target" 2>/dev/null || true
  chmod 750 "$target" 2>/dev/null || true
  chmod 640 "$MANAGED_CERT" "$MANAGED_KEY" 2>/dev/null || true
  ok "证书已签发并部署：$domain"
}

acme_issue_certificate() {
  local tag="$1" domain email acme
  domain="$(ask_required "证书域名（需已解析到本机）")"
  if [[ ! "$domain" =~ ^[A-Za-z0-9.-]+$ ]]; then
    err "域名格式不安全。"
    return 1
  fi
  email="$(ask_required "ACME 邮箱")"

  if port_in_use 80; then
    err "80/TCP 当前已被占用。acme.sh standalone HTTP-01 需要 80 端口空闲。"
    warn '如果你正在运行 Nginx/Caddy，请改用“已有证书”或 Cloudflare DNS-01 方式签发。'
    return 1
  fi

  install_socat_for_acme || warn "未能自动安装 socat，acme.sh standalone 可能失败。"

  if [[ ! -x "$ACME_BIN" ]]; then
    install_pinned_acme_sh "$email" || return 1
  fi
  acme="$ACME_BIN"
  [[ -x "$acme" ]] || { err "acme.sh 安装失败。"; return 1; }

  ufw_allow_if_active 80 tcp

  info "使用 Let's Encrypt standalone HTTP-01 签发..."
  "$acme" --set-default-ca --server letsencrypt

  local issue_args=(--issue --standalone -d "$domain" --server letsencrypt)
  if [[ "$(default_public_listen)" == "::" ]]; then
    issue_args+=(--listen-v6)
    info "检测到 IPv6-only：ACME standalone 将显式监听 IPv6。"
  fi
  "$acme" "${issue_args[@]}"
  acme_install_managed_cert "$acme" "$tag" "$domain"
}

acme_issue_certificate_dns_cf() {
  local tag="$1" domain email acme acme_dir cf_token="" cf_zone_id="" rc=0
  local -a env_args=()

  domain="$(ask_required "证书域名（支持普通域名或 *.example.com 泛域名）")"
  if [[ "$domain" == *..* || "$domain" != *.* ]] ||
     [[ ! "$domain" =~ ^(\*\.)?[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    err "域名格式不安全。"
    return 1
  fi
  email="$(ask_required "ACME 邮箱")"

  if [[ -n "${CF_Token:-}" ]] && confirm "检测到环境变量 CF_Token，使用当前环境变量中的 API Token？"; then
    cf_token="$CF_Token"
  else
    read -r -s -p "Cloudflare API Token (Zone:DNS:Edit): " cf_token || true
    echo
  fi
  [[ -n "$cf_token" ]] || { err "Cloudflare API Token 不能为空。"; return 1; }

  read -r -p "Cloudflare Zone ID（可选，留空自动探测）: " cf_zone_id || true
  [[ -n "$cf_zone_id" ]] || cf_zone_id="${CF_Zone_ID:-}"

  if [[ ! -x "$ACME_BIN" ]]; then
    install_pinned_acme_sh "$email" || { cf_token=""; cf_zone_id=""; return 1; }
  fi
  acme="$ACME_BIN"
  [[ -x "$acme" ]] || { cf_token=""; cf_zone_id=""; err "acme.sh 安装失败。"; return 1; }
  acme_dir="$(dirname "$acme")"
  if [[ ! -f "$acme_dir/dnsapi/dns_cf.sh" ]]; then
    cf_token=""; cf_zone_id=""
    err "未找到 acme.sh Cloudflare DNS 插件：$acme_dir/dnsapi/dns_cf.sh"
    return 1
  fi

  info "使用 Let's Encrypt + Cloudflare DNS-01 签发..."
  "$acme" --set-default-ca --server letsencrypt || { cf_token=""; cf_zone_id=""; return 1; }

  env_args=("CF_Token=$cf_token")
  [[ -z "$cf_zone_id" ]] || env_args+=("CF_Zone_ID=$cf_zone_id")

  if ! env "${env_args[@]}" "$acme" --issue --dns dns_cf -d "$domain" --server letsencrypt; then
    rc=$?
  fi
  cf_token=""
  cf_zone_id=""
  env_args=()
  chmod 700 "$acme_dir" 2>/dev/null || true
  [[ ! -f "$acme_dir/account.conf" ]] || chmod 600 "$acme_dir/account.conf" 2>/dev/null || true
  (( rc == 0 )) || return "$rc"

  info "acme.sh 已将续期凭据保存在 root-only 的 ${acme_dir}/account.conf（600），未写入 Xray 配置或备份。"
  acme_install_managed_cert "$acme" "$tag" "$domain"
}

tls_certificate_wizard() {
  local tag="$1" c
  MANAGED_CERT=""
  MANAGED_KEY=""
  TLS_DOMAIN=""

  echo
  echo "TLS 证书来源："
  echo "1) 使用已有证书（复制到受管目录）"
  echo "2) acme.sh + Let's Encrypt 自动签发（HTTP-01，80/TCP 必须空闲）"
  echo "3) acme.sh + Let's Encrypt 自动签发（Cloudflare DNS-01，无需 80 端口，支持泛域名）"
  read -r -p "请选择 [1]: " c || true
  c="${c:-1}"

  case "$c" in
    1) copy_existing_certificate "$tag" ;;
    2) acme_issue_certificate "$tag" ;;
    3) acme_issue_certificate_dns_cf "$tag" ;;
    *) err "无效选择。"; return 1 ;;
  esac
}

managed_cert_dirs() {
  local d
  [[ -d "$CERT_DIR" ]] || return 0
  shopt -s nullglob
  for d in "$CERT_DIR"/*; do
    [[ -d "$d" && ! -L "$d" ]] || continue
    printf '%s\n' "$d"
  done | LC_ALL=C sort
  shopt -u nullglob
}

cert_referencing_inbounds() {
  local cert_dir="${1%/}"
  local -a files=()
  [[ -d "$CONF_DIR" ]] || return 0
  shopt -s nullglob
  files=("$CONF_DIR"/*.json)
  shopt -u nullglob
  (( ${#files[@]} > 0 )) || return 0
  jq -r --arg dir "$cert_dir" '
    .inbounds[]? |
    select(
      any(.streamSettings.tlsSettings.certificates[]?;
        ((.certificateFile // "") | startswith($dir + "/")) or
        ((.keyFile // "") | startswith($dir + "/")) or
        (.certificateFile // "") == $dir or
        (.keyFile // "") == $dir
      )
    ) | .tag // empty
  ' "${files[@]}" 2>/dev/null | awk 'NF && !seen[$0]++ { out = (out ? out "," $0 : $0) } END { print out }'
}

cert_expiry_info() {
  local cert="$1" domain="" enddate="" end_epoch="" now_epoch="" days="?" status="无法解析" san="" subj=""
  if [[ ! -r "$cert" ]]; then
    printf -- '-\t-\t不可读\n'
    return 0
  fi
  if ! openssl x509 -noout -in "$cert" >/dev/null 2>&1; then
    printf -- '-\t-\t无法解析\n'
    return 0
  fi
  san="$(openssl x509 -noout -ext subjectAltName -in "$cert" 2>/dev/null | grep -oE 'DNS:[^, ]+' | head -n 1 | sed 's/^DNS://' || true)"
  if [[ -n "$san" ]]; then
    domain="$san"
  else
    subj="$(openssl x509 -noout -subject -in "$cert" 2>/dev/null || true)"
    domain="$(printf '%s' "$subj" | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' | head -n 1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
  fi
  [[ -n "$domain" ]] || domain="-"

  enddate="$(openssl x509 -noout -enddate -in "$cert" 2>/dev/null | sed 's/^notAfter=//' || true)"
  if [[ -n "$enddate" ]]; then
    end_epoch="$(date -u -d "$enddate" +%s 2>/dev/null || true)"
    now_epoch="$(date -u +%s 2>/dev/null || true)"
    if [[ "$end_epoch" =~ ^[0-9]+$ && "$now_epoch" =~ ^[0-9]+$ ]]; then
      days=$(( (end_epoch - now_epoch) / 86400 ))
      if (( days < 0 )); then
        status="已过期"
      elif (( days <= 7 )); then
        status="紧急"
      elif (( days <= 30 )); then
        status="即将到期"
      else
        status="正常"
      fi
      printf '%s\t%s\t%s\n' "$domain" "${days}d" "$status"
      return 0
    fi
  fi

  if ! openssl x509 -checkend 0 -noout -in "$cert" >/dev/null 2>&1; then
    days="<0d"; status="已过期"
  elif ! openssl x509 -checkend 604800 -noout -in "$cert" >/dev/null 2>&1; then
    days="<=7d"; status="紧急"
  elif ! openssl x509 -checkend 2592000 -noout -in "$cert" >/dev/null 2>&1; then
    days="<=30d"; status="即将到期"
  else
    days=">30d"; status="正常"
  fi
  printf '%s\t%s\t%s\n' "$domain" "$days" "$status"
}

list_managed_certificates() {
  local -a dirs=()
  local d idx=0 name cert domain days status refs
  while IFS= read -r d; do
    [[ -n "$d" ]] && dirs+=("$d")
  done < <(managed_cert_dirs)

  echo
  if (( ${#dirs[@]} == 0 )); then
    echo "暂无受管 TLS 证书（目录：$CERT_DIR）。"
    return 1
  fi

  printf "%-5s %-18s %-28s %-8s %-10s %s\n" "INDEX" "NAME" "DOMAIN" "REMAIN" "STATUS" "INBOUNDS"
  printf "%-5s %-18s %-28s %-8s %-10s %s\n" "-----" "------------------" "----------------------------" "--------" "----------" "--------"
  for d in "${dirs[@]}"; do
    idx=$((idx + 1))
    name="$(basename "$d")"
    cert="$d/fullchain.pem"
    IFS=$'\t' read -r domain days status <<<"$(cert_expiry_info "$cert")"
    refs="$(cert_referencing_inbounds "$d")"
    printf "%-5s %-18s %-28s %-8s %-10s %s\n" "$idx" "$name" "${domain:--}" "${days:--}" "${status:--}" "${refs:--}"
  done
  echo
}

select_managed_cert_dir() {
  local prompt="$1" requested="${2:-}"
  local -a dirs=()
  local d choice idx
  while IFS= read -r d; do
    [[ -n "$d" ]] && dirs+=("$d")
  done < <(managed_cert_dirs)
  (( ${#dirs[@]} > 0 )) || { warn "暂无受管 TLS 证书。"; return 1; }

  choice="$requested"
  if [[ -z "$choice" ]]; then
    list_managed_certificates || return 1
    choice="$(ask_required "$prompt")"
  fi

  if [[ "$choice" =~ ^[0-9]+$ ]]; then
    idx="$choice"
    (( idx >= 1 && idx <= ${#dirs[@]} )) || { err "证书编号超出范围：$choice"; return 1; }
    printf '%s' "${dirs[$((idx - 1))]}"
    return 0
  fi

  for d in "${dirs[@]}"; do
    if [[ "$(basename "$d")" == "$choice" ]]; then
      printf '%s' "$d"
      return 0
    fi
  done
  err "未找到受管证书：$choice"
  return 1
}

renew_managed_certificate() {
  [[ -x "$ACME_BIN" ]] || { err "未检测到 acme.sh：$ACME_BIN"; return 1; }
  local choice="" dir domain days status
  local -a renew_args=()
  list_managed_certificates || true
  choice="$(ask_default "输入证书编号/名称，或输入 a 续期全部到期证书（0 取消）" "a")"
  [[ "$choice" == "0" ]] && return 0

  if [[ "${choice,,}" == "a" ]]; then
    "$ACME_BIN" --cron || { err "acme.sh 批量续期失败。"; return 1; }
    ok "acme.sh 续期检查已完成。"
  else
    dir="$(select_managed_cert_dir "选择要续期的证书" "$choice")" || return 1
    IFS=$'\t' read -r domain days status <<<"$(cert_expiry_info "$dir/fullchain.pem")"
    [[ -n "$domain" && "$domain" != "-" ]] || { err "无法从证书解析域名：$dir/fullchain.pem"; return 1; }
    info "目标证书：$(basename "$dir")（域名：$domain，剩余：$days，状态：$status）"
    renew_args=(--renew -d "$domain")
    if confirm "是否强制续期（--force）？"; then
      renew_args+=(--force)
    fi
    "$ACME_BIN" "${renew_args[@]}" || { err "证书续期失败：$domain"; return 1; }
    chown -R root:"$XRAY_RUN_GROUP" "$dir" 2>/dev/null || true
    chmod 750 "$dir" 2>/dev/null || true
    chmod 640 "$dir/fullchain.pem" "$dir/key.pem" 2>/dev/null || true
    ok "证书续期完成：$domain"
  fi

  if [[ -n "$INIT_SYS" ]] && xray_exists; then
    service_restart || warn "Xray 重启失败，请检查服务状态。"
  fi
}

delete_managed_certificate() {
  local requested="${1:-}" dir name refs backup
  dir="$(select_managed_cert_dir "选择要删除的证书（编号或目录名）" "$requested")" || return 1
  name="$(basename "$dir")"

  if [[ ! -d "$dir" || -L "$dir" || "$(dirname "$dir")" != "${CERT_DIR%/}" ]]; then
    err "目标不是受管证书目录：$dir"
    return 1
  fi

  refs="$(cert_referencing_inbounds "$dir")"
  if [[ -n "$refs" ]]; then
    err "证书目录 $name 仍被以下入站引用，拒绝删除：$refs"
    warn "请先修改或删除对应入站，再清理该证书。"
    return 1
  fi

  confirm "确认删除未被引用的证书目录 ${name}？" || return 0
  backup="$(backup_now)" || { err "删除前备份失败，操作已取消。"; return 1; }
  rm -rf -- "$dir"
  ok "已删除证书目录：$name"
  info "删除前备份：$backup"
}

TRANSPORT="raw"
TRANSPORT_SETTINGS='{}'
TRANSPORT_PATH=""
TRANSPORT_HOST=""
GRPC_SERVICE=""
STREAM_SETTINGS='{}'
SECURITY_SETTINGS='{}'

choose_transport() {
  local c path host service mtu
  echo
  echo "传输方式："
  echo "1) RAW/TCP（最简单）"
  echo "2) XHTTP"
  echo "3) gRPC"
  echo "4) WebSocket"
  echo "5) HTTPUpgrade"
  echo "6) mKCP/UDP"
  read -r -p "请选择 [1]: " c || true
  c="${c:-1}"

  TRANSPORT_PATH=""
  TRANSPORT_HOST=""
  GRPC_SERVICE=""

  case "$c" in
    1)
      TRANSPORT="raw"
      TRANSPORT_SETTINGS='{"rawSettings":{"header":{"type":"none"}}}'
      ;;
    2)
      TRANSPORT="xhttp"
      path="$(ask_default "XHTTP Path" "/$(random_hex 6)")"
      [[ "$path" == /* ]] || path="/$path"
      TRANSPORT_PATH="$path"
      TRANSPORT_SETTINGS="$(jq -cn --arg p "$path" '{xhttpSettings:{path:$p}}')"
      ;;
    3)
      TRANSPORT="grpc"
      service="$(ask_default "gRPC serviceName" "$(random_hex 8)")"
      GRPC_SERVICE="$service"
      TRANSPORT_SETTINGS="$(jq -cn --arg s "$service" '{grpcSettings:{serviceName:$s}}')"
      ;;
    4)
      TRANSPORT="websocket"
      path="$(ask_default "WebSocket Path" "/$(random_hex 6)")"
      [[ "$path" == /* ]] || path="/$path"
      host="$(ask_default "WebSocket Host（可为空/域名）" "")"
      TRANSPORT_PATH="$path"
      TRANSPORT_HOST="$host"
      TRANSPORT_SETTINGS="$(jq -cn --arg p "$path" --arg h "$host" '
        if $h=="" then {wsSettings:{path:$p}} else {wsSettings:{path:$p,host:$h}} end')"
      ;;
    5)
      TRANSPORT="httpupgrade"
      path="$(ask_default "HTTPUpgrade Path" "/$(random_hex 6)")"
      [[ "$path" == /* ]] || path="/$path"
      host="$(ask_default "HTTPUpgrade Host（可为空/域名）" "")"
      TRANSPORT_PATH="$path"
      TRANSPORT_HOST="$host"
      TRANSPORT_SETTINGS="$(jq -cn --arg p "$path" --arg h "$host" '
        if $h=="" then {httpupgradeSettings:{path:$p}} else {httpupgradeSettings:{path:$p,host:$h}} end')"
      ;;
    6)
      TRANSPORT="mkcp"
      mtu="$(ask_default "mKCP MTU" "1350")"
      [[ "$mtu" =~ ^[0-9]+$ ]] || mtu=1350
      TRANSPORT_SETTINGS="$(jq -cn --argjson mtu "$mtu" '{
        kcpSettings:{
          mtu:$mtu,
          tti:20,
          uplinkCapacity:100,
          downlinkCapacity:100,
          congestion:false,
          readBufferSize:2,
          writeBufferSize:2
        }
      }')"
      ;;
    *)
      warn "无效选择，使用 RAW。"
      TRANSPORT="raw"
      TRANSPORT_SETTINGS='{"rawSettings":{"header":{"type":"none"}}}'
      ;;
  esac
}

REALITY_PUBLIC=""
REALITY_PRIVATE=""
REALITY_SNI=""
REALITY_TARGET=""
REALITY_SHORTID=""
REALITY_TARGET_RISK_REASON=""
REALITY_TARGET_HIGH_RISK=0
REALITY_LIMIT_FALLBACK=0
REALITY_LIMIT_UP_AFTER=0
REALITY_LIMIT_UP_RATE=0
REALITY_LIMIT_UP_BURST=0
REALITY_LIMIT_DOWN_AFTER=0
REALITY_LIMIT_DOWN_RATE=0
REALITY_LIMIT_DOWN_BURST=0

random_range() {
  local min="$1" max="$2" hex value
  (( min <= max )) || return 1
  hex="$(openssl rand -hex 4 2>/dev/null)" || return 1
  value=$((16#$hex))
  printf '%s' "$((min + value % (max - min + 1)))"
}

known_shared_cdn_name() {
  local name="${1,,}"
  name="${name%.}"
  case "$name" in
    cloudflare.com|*.cloudflare.com|*.pages.dev|*.workers.dev|\
    *.cloudfront.net|*.fastly.net|*.fastlylb.net|\
    *.akamai.net|*.akamaiedge.net|*.akamaihd.net|*.akamaized.net|\
    *.edgekey.net|*.edgesuite.net|*.azureedge.net|*.azurefd.net|\
    *.trafficmanager.net|*.cdn77.org|*.b-cdn.net|\
    google.com|*.google.com|apple.com|*.apple.com|\
    microsoft.com|*.microsoft.com)
      return 0
      ;;
  esac
  return 1
}

reality_target_risk_check() {
  local host="$1" port="$2" dns_hint="" headers=""
  REALITY_TARGET_RISK_REASON=""

  if known_shared_cdn_name "$host"; then
    REALITY_TARGET_RISK_REASON="目标域名本身属于常见共享 CDN 或大型公共站点"
    return 0
  fi

  [[ "${XRAY_MANAGER_SKIP_TARGET_PROBE:-0}" == "1" ]] && return 1

  if command -v dig >/dev/null 2>&1; then
    dns_hint="$(dig +short CNAME "$host" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
    if [[ "$dns_hint" =~ (cloudfront\.net|fastly\.net|fastlylb\.net|akamai|edgekey\.net|edgesuite\.net|azureedge\.net|azurefd\.net|trafficmanager\.net|cdn77\.org|b-cdn\.net) ]]; then
      REALITY_TARGET_RISK_REASON="DNS CNAME 指向共享 CDN：$dns_hint"
      return 0
    fi
  fi

  if command -v curl >/dev/null 2>&1; then
    headers="$(curl -ksSI --connect-timeout 4 --max-time 7 "https://${host}:${port}/" 2>/dev/null || true)"
    if grep -Eiq '^(server:[[:space:]]*(cloudflare|akamaighost)|cf-ray:|x-amz-cf-|x-served-by:|x-azure-ref:)' <<<"$headers"; then
      REALITY_TARGET_RISK_REASON="HTTPS 响应头显示目标可能位于共享 CDN"
      return 0
    fi
  fi

  return 1
}

configure_reality_fallback_limits() {
  local profile up_after_mib down_after_mib up_rate_kib down_rate_kib up_burst_kib down_burst_kib

  echo
  warn "REALITY 会把未通过认证的连接转发到 target；限速只能降低被扫描滥用后的流量损失。"
  echo "回落连接保护："
  echo "1) 流量保护（推荐低流量 VPS，参数随机化）"
  echo "2) 隐蔽平衡（限速更宽松，参数随机化）"
  echo "3) 不限速（隐蔽优先，仅建议安全 target）"
  profile="$(ask_default "请选择" "1")"

  case "$profile" in
    1)
      up_after_mib="$(random_range 4 8)"
      down_after_mib="$(random_range 6 12)"
      up_rate_kib="$(random_range 128 320)"
      down_rate_kib="$(random_range 256 640)"
      up_burst_kib="$(random_range 768 1536)"
      down_burst_kib="$(random_range 1536 3072)"
      ;;
    2)
      up_after_mib="$(random_range 8 16)"
      down_after_mib="$(random_range 12 24)"
      up_rate_kib="$(random_range 512 1024)"
      down_rate_kib="$(random_range 1024 2048)"
      up_burst_kib="$(random_range 2048 4096)"
      down_burst_kib="$(random_range 4096 8192)"
      ;;
    3)
      if (( REALITY_TARGET_HIGH_RISK )); then
        warn "高风险共享 CDN target 关闭限速后，扫描者可能持续消耗你的 VPS 流量。"
        warn "不限速更接近正常网站行为，但不能防止回落流量滥用。"
        confirm "确认仍关闭 REALITY 回落限速？" || return 1
      fi
      REALITY_LIMIT_FALLBACK=0
      warn "已关闭 REALITY 回落限速。请优先使用非共享 CDN target，并持续关注 VPS 流量。"
      return 0
      ;;
    *)
      err "无效选择。"
      return 1
      ;;
  esac

  REALITY_LIMIT_FALLBACK=1
  REALITY_LIMIT_UP_AFTER=$((up_after_mib * 1024 * 1024))
  REALITY_LIMIT_DOWN_AFTER=$((down_after_mib * 1024 * 1024))
  REALITY_LIMIT_UP_RATE=$((up_rate_kib * 1024))
  REALITY_LIMIT_DOWN_RATE=$((down_rate_kib * 1024))
  REALITY_LIMIT_UP_BURST=$((up_burst_kib * 1024))
  REALITY_LIMIT_DOWN_BURST=$((down_burst_kib * 1024))
}

generate_reality_keys() {
  local out pubout
  out="$("$XRAY_BIN" x25519 2>/dev/null)" || return 1
  REALITY_PRIVATE="$(printf '%s\n' "$out" | awk -F': *' 'tolower($1) ~ /private/ {print $2; exit}')"
  REALITY_PUBLIC="$(printf '%s\n' "$out" | awk -F': *' 'tolower($1) ~ /(password|public)/ {print $2; exit}')"

  if [[ -z "$REALITY_PRIVATE" ]]; then
    REALITY_PRIVATE="$(printf '%s\n' "$out" | awk 'NR==1 {print $NF}')"
  fi

  if [[ -z "$REALITY_PUBLIC" && -n "$REALITY_PRIVATE" ]]; then
    pubout="$("$XRAY_BIN" x25519 -i "$REALITY_PRIVATE" 2>/dev/null || true)"
    REALITY_PUBLIC="$(printf '%s\n' "$pubout" | awk -F': *' 'tolower($1) ~ /(password|public)/ {print $2; exit}')"
  fi

  [[ -n "$REALITY_PRIVATE" && -n "$REALITY_PUBLIC" ]]
}

build_reality_settings() {
  local target_host target_port sni
  [[ "$TRANSPORT" == "raw" || "$TRANSPORT" == "xhttp" || "$TRANSPORT" == "grpc" ]] || {
    err "REALITY 仅在本向导中用于 RAW / XHTTP / gRPC。"
    return 1
  }

  generate_reality_keys || {
    err "无法生成 REALITY X25519 密钥。"
    return 1
  }

  echo
  info "优先使用自己的域名/本机 Web 服务，或同 ASN 的非 CDN 小站；避免 Cloudflare 等共享 CDN。"
  target_host="$(ask_required "REALITY target 域名或 IP（不含端口）")"
  target_port="$(ask_port "REALITY target 端口" "443")"
  sni="$(ask_default "客户端 SNI/serverName" "$target_host")"

  if reality_target_risk_check "$target_host" "$target_port"; then
    REALITY_TARGET_HIGH_RISK=1
    warn "高风险 REALITY target：$REALITY_TARGET_RISK_REASON"
    warn "未认证连接可能借此把你的 VPS 当作 CDN 转发节点并消耗流量。"
    confirm "仍然使用这个 target？" || {
      warn "已取消，请重新选择非共享 CDN target。"
      return 1
    }
  else
    REALITY_TARGET_HIGH_RISK=0
    info "未发现明显共享 CDN 特征；这是启发式检测，不能代替人工确认。"
  fi

  configure_reality_fallback_limits || return 1

  REALITY_TARGET="${target_host}:${target_port}"
  REALITY_SNI="$sni"
  REALITY_SHORTID="$(random_hex 8)"

  SECURITY_SETTINGS="$(jq -cn \
    --arg target "$REALITY_TARGET" \
    --arg sni "$REALITY_SNI" \
    --arg private "$REALITY_PRIVATE" \
    --arg sid "$REALITY_SHORTID" \
    --argjson limit "$REALITY_LIMIT_FALLBACK" \
    --argjson up_after "$REALITY_LIMIT_UP_AFTER" \
    --argjson up_rate "$REALITY_LIMIT_UP_RATE" \
    --argjson up_burst "$REALITY_LIMIT_UP_BURST" \
    --argjson down_after "$REALITY_LIMIT_DOWN_AFTER" \
    --argjson down_rate "$REALITY_LIMIT_DOWN_RATE" \
    --argjson down_burst "$REALITY_LIMIT_DOWN_BURST" \
    '{
      security:"reality",
      realitySettings:({
        show:false,
        target:$target,
        xver:0,
        serverNames:[$sni],
        privateKey:$private,
        shortIds:[$sid]
      } + (if $limit == 1 then {
        limitFallbackUpload:{
          afterBytes:$up_after,
          bytesPerSec:$up_rate,
          burstBytesPerSec:$up_burst
        },
        limitFallbackDownload:{
          afterBytes:$down_after,
          bytesPerSec:$down_rate,
          burstBytesPerSec:$down_burst
        }
      } else {} end))
    }')"
}

build_tls_settings() {
  local tag="$1" server_name
  tls_certificate_wizard "$tag" || return 1
  server_name="$(ask_default "TLS SNI/证书域名" "${TLS_DOMAIN:-}")"
  SECURITY_SETTINGS="$(jq -cn \
    --arg cert "$MANAGED_CERT" \
    --arg key "$MANAGED_KEY" \
    --arg sn "$server_name" \
    '{
      security:"tls",
      tlsSettings:{
        serverName:$sn,
        certificates:[
          {
            usage:"encipherment",
            certificateFile:$cert,
            keyFile:$key
          }
        ]
      }
    }')"
}

build_stream_settings() {
  local protocol="$1" tag="$2" sec_choice base
  STREAM_SETTINGS='{}'
  SECURITY_SETTINGS='{}'
  choose_transport

  base="$(jq -cn --arg m "$TRANSPORT" --argjson s "$TRANSPORT_SETTINGS" '$s + {method:$m}')"

  if [[ "$TRANSPORT" == "mkcp" ]]; then
    warn "mKCP 向导使用无 TLS/REALITY 的基础模式；新版 mKCP 的旧 header/seed 已移除，需要伪装可用 FinalMask + 自定义 JSON。"
    if [[ "$protocol" == "vless" ]]; then
      warn "VLESS 公网使用通常应有外层传输安全；这里更建议 VMess+mKCP，或自行配置 VLESS Encryption/FinalMask。"
      confirm "仍创建 VLESS + mKCP + security=none？" || return 1
    fi
    STREAM_SETTINGS="$(jq -cn --argjson b "$base" '$b + {security:"none"}')"
    return 0
  fi

  echo
  if [[ "$protocol" == "vless" && ( "$TRANSPORT" == "raw" || "$TRANSPORT" == "xhttp" || "$TRANSPORT" == "grpc" ) ]]; then
    echo "传输安全："
    echo "1) REALITY（推荐）"
    echo "2) TLS"
    echo "3) none（仅可信私网/自行承担风险）"
    read -r -p "请选择 [1]: " sec_choice || true
    sec_choice="${sec_choice:-1}"
  elif [[ "$protocol" == "trojan" ]]; then
    echo "Trojan 正常公网使用应启用 TLS。"
    echo "1) TLS"
    echo "2) none（仅可信私网）"
    read -r -p "请选择 [1]: " sec_choice || true
    sec_choice="${sec_choice:-1}"
    [[ "$sec_choice" == "2" ]] && sec_choice="3"
  else
    echo "传输安全："
    echo "1) TLS"
    echo "2) none"
    read -r -p "请选择 [1]: " sec_choice || true
    sec_choice="${sec_choice:-1}"
    [[ "$sec_choice" == "2" ]] && sec_choice="3"
  fi

  case "$sec_choice" in
    1)
      if [[ "$protocol" == "vless" && ( "$TRANSPORT" == "raw" || "$TRANSPORT" == "xhttp" || "$TRANSPORT" == "grpc" ) ]]; then
        build_reality_settings || return 1
      else
        build_tls_settings "$tag" || return 1
      fi
      ;;
    2)
      build_tls_settings "$tag" || return 1
      ;;
    3)
      warn "你选择了 security=none。公网场景请确认协议/网络环境确实适合。"
      confirm "继续？" || return 1
      SECURITY_SETTINGS='{"security":"none"}'
      ;;
    *)
      err "无效选择。"
      return 1
      ;;
  esac

  STREAM_SETTINGS="$(jq -cn --argjson b "$base" --argjson s "$SECURITY_SETTINGS" '$b + $s')"
}

managed_ufw_comment() {
  local tag="$1" protocol="$2"
  printf 'XrayManager:%s:%s' "$(sanitize_tag "$tag")" "$protocol"
}

managed_ufw_allow() {
  local port="$1" protocol="$2" tag="${3:-}" comment="Xray"
  [[ -n "$tag" ]] && comment="$(managed_ufw_comment "$tag" "$protocol")"
  ufw allow "$port/$protocol" comment "$comment" >/dev/null 2>&1 || \
    ufw allow "$port/$protocol" >/dev/null 2>&1 || true
}

remove_managed_ufw_rules() {
  local tag="$1" port="$2" protocol comment status
  command -v ufw >/dev/null 2>&1 || return 0
  status="$(ufw status 2>/dev/null || true)"
  [[ "$status" == *"Status: active"* ]] || return 0

  for protocol in tcp udp; do
    comment="$(managed_ufw_comment "$tag" "$protocol")"
    if printf '%s\n' "$status" | grep -F -- "$comment" | \
       grep -Eq "(^|[[:space:]])${port}/${protocol}([[:space:]]|$)"; then
      ufw --force delete allow "$port/$protocol" >/dev/null 2>&1 || \
        warn "无法自动清理由管理器创建的 UFW 规则：$port/$protocol"
    fi
  done
  return 0
}

maybe_ufw_for_transport() {
  local port="$1" transport="$2" protocol="${3:-}" tag="${4:-}"
  command -v ufw >/dev/null 2>&1 || return 0
  ufw status 2>/dev/null | grep -q '^Status: active' || return 0

  if [[ "$transport" == "mkcp" || "$transport" == "hysteria" || "$protocol" == "wireguard" ]]; then
    managed_ufw_allow "$port" udp "$tag"
  elif [[ "$protocol" == "shadowsocks" ]]; then
    managed_ufw_allow "$port" tcp "$tag"
    managed_ufw_allow "$port" udp "$tag"
  else
    managed_ufw_allow "$port" tcp "$tag"
  fi
}

show_created_summary() {
  local tag="$1" protocol="$2" listen="$3" port="$4" credential="$5"
  echo
  printf "${C_BOLD}创建结果${C_RESET}\n"
  printf "  Tag        : %s\n" "$tag"
  printf "  Protocol   : %s\n" "$protocol"
  printf "  Listen     : %s\n" "$listen"
  printf "  Port       : %s\n" "$port"
  [[ -n "$credential" ]] && printf "  Credential : %s\n" "$credential"
  [[ -n "$TRANSPORT" ]] && printf "  Transport  : %s\n" "$TRANSPORT"
  [[ -n "$TRANSPORT_PATH" ]] && printf "  Path       : %s\n" "$TRANSPORT_PATH"
  [[ -n "$TRANSPORT_HOST" ]] && printf "  Host       : %s\n" "$TRANSPORT_HOST"
  [[ -n "$GRPC_SERVICE" ]] && printf "  gRPC       : %s\n" "$GRPC_SERVICE"
  if [[ -n "$REALITY_SNI" ]]; then
    printf "  REALITY SNI: %s\n" "$REALITY_SNI"
    printf "  Target     : %s\n" "$REALITY_TARGET"
    printf "  PublicKey  : %s\n" "$REALITY_PUBLIC"
    printf "  ShortID    : %s\n" "$REALITY_SHORTID"
    if (( REALITY_LIMIT_FALLBACK )); then
      printf "  Fallback   : 已启用未认证连接随机限速\n"
    else
      printf "  Fallback   : 未限速\n"
    fi
  fi
  echo
}

add_vless() {
  need_xray || return
  local tag port listen uuid flow stream json
  TRANSPORT=""; TRANSPORT_PATH=""; TRANSPORT_HOST=""; GRPC_SERVICE=""
  REALITY_PUBLIC=""; REALITY_SNI=""; REALITY_TARGET=""; REALITY_SHORTID=""
  REALITY_TARGET_HIGH_RISK=0
  REALITY_LIMIT_FALLBACK=0

  tag="$(ask_tag "vless-reality")"
  port="$(ask_port "监听端口" "443")"
  warn_port "$port" || return
  listen="$(ask_default "监听地址" "$(default_public_listen)")"
  uuid="$(ask_default "UUID（留默认自动生成）" "$(generate_uuid)")"

  build_stream_settings "vless" "$tag" || return
  stream="$STREAM_SETTINGS"

  flow=""
  if jq -e '.security=="reality"' >/dev/null <<<"$stream" && [[ "$TRANSPORT" == "raw" ]]; then
    if confirm "RAW + REALITY 是否启用 xtls-rprx-vision？（推荐）"; then
      flow="xtls-rprx-vision"
    fi
  fi

  json="$(jq -cn \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg id "$uuid" --arg flow "$flow" --argjson stream "$stream" '
    {
      inbounds:[
        {
          tag:$tag,
          listen:$listen,
          port:$port,
          protocol:"vless",
          settings:{
            users:[{id:$id,level:0,email:($tag+"@xray.local"),flow:$flow}],
            decryption:"none"
          },
          streamSettings:$stream,
          sniffing:{enabled:true,destOverride:["http","tls","quic"]}
        }
      ]
    }')"

  safe_write_inbound "$tag" "$json" || return
  maybe_ufw_for_transport "$port" "$TRANSPORT" "vless" "$tag"
  show_created_summary "$tag" "vless" "$listen" "$port" "$uuid"
}

add_vmess() {
  need_xray || return
  local tag port listen uuid stream json
  TRANSPORT=""; TRANSPORT_PATH=""; TRANSPORT_HOST=""; GRPC_SERVICE=""
  REALITY_PUBLIC=""; REALITY_SNI=""; REALITY_TARGET=""; REALITY_SHORTID=""

  tag="$(ask_tag "vmess")"
  port="$(ask_port "监听端口" "8443")"
  warn_port "$port" || return
  listen="$(ask_default "监听地址" "$(default_public_listen)")"
  uuid="$(ask_default "UUID（留默认自动生成）" "$(generate_uuid)")"
  build_stream_settings "vmess" "$tag" || return
  stream="$STREAM_SETTINGS"

  json="$(jq -cn \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg id "$uuid" --argjson stream "$stream" '
    {
      inbounds:[
        {
          tag:$tag,
          listen:$listen,
          port:$port,
          protocol:"vmess",
          settings:{users:[{id:$id,level:0,email:($tag+"@xray.local")}]},
          streamSettings:$stream,
          sniffing:{enabled:true,destOverride:["http","tls","quic"]}
        }
      ]
    }')"

  safe_write_inbound "$tag" "$json" || return
  maybe_ufw_for_transport "$port" "$TRANSPORT" "vmess" "$tag"
  show_created_summary "$tag" "vmess" "$listen" "$port" "$uuid"
  warn "VMess 对系统时间敏感，建议保持 NTP/chrony 正常。"
}

add_trojan() {
  need_xray || return
  local tag port listen password stream json
  TRANSPORT=""; TRANSPORT_PATH=""; TRANSPORT_HOST=""; GRPC_SERVICE=""
  REALITY_PUBLIC=""; REALITY_SNI=""; REALITY_TARGET=""; REALITY_SHORTID=""

  tag="$(ask_tag "trojan-tls")"
  port="$(ask_port "监听端口" "443")"
  warn_port "$port" || return
  listen="$(ask_default "监听地址" "$(default_public_listen)")"
  password="$(ask_default "Trojan 密码" "$(random_secret)")"
  build_stream_settings "trojan" "$tag" || return
  stream="$STREAM_SETTINGS"

  json="$(jq -cn \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg password "$password" --argjson stream "$stream" '
    {
      inbounds:[
        {
          tag:$tag,
          listen:$listen,
          port:$port,
          protocol:"trojan",
          settings:{users:[{password:$password,level:0,email:($tag+"@xray.local")}]},
          streamSettings:$stream,
          sniffing:{enabled:true,destOverride:["http","tls","quic"]}
        }
      ]
    }')"

  safe_write_inbound "$tag" "$json" || return
  maybe_ufw_for_transport "$port" "$TRANSPORT" "trojan" "$tag"
  show_created_summary "$tag" "trojan" "$listen" "$port" "$password"
}

add_shadowsocks() {
  need_xray || return
  local tag port listen method keylen password network json c
  TRANSPORT="native"
  TRANSPORT_PATH=""
  TRANSPORT_HOST=""
  GRPC_SERVICE=""
  REALITY_PUBLIC=""; REALITY_SNI=""; REALITY_TARGET=""; REALITY_SHORTID=""

  tag="$(ask_tag "ss2022")"
  port="$(ask_port "监听端口" "8388")"
  warn_port "$port" || return
  listen="$(ask_default "监听地址" "$(default_public_listen)")"

  echo "加密方式："
  echo "1) 2022-blake3-aes-128-gcm"
  echo "2) 2022-blake3-aes-256-gcm"
  echo "3) 2022-blake3-chacha20-poly1305"
  echo "4) aes-256-gcm（兼容旧客户端）"
  read -r -p "请选择 [2]: " c || true
  c="${c:-2}"
  case "$c" in
    1) method="2022-blake3-aes-128-gcm"; keylen=16 ;;
    2) method="2022-blake3-aes-256-gcm"; keylen=32 ;;
    3) method="2022-blake3-chacha20-poly1305"; keylen=32 ;;
    4) method="aes-256-gcm"; keylen=0 ;;
    *) method="2022-blake3-aes-256-gcm"; keylen=32 ;;
  esac

  password="$(generate_shadowsocks_secret "$method")"
  if (( keylen > 0 )); then
    info "已随机生成与加密方式匹配的 SS2022 PSK；末尾 = 或 == 只是 Base64 填充。"
  fi
  password="$(ask_default "密码/PSK" "$password")"
  network="$(ask_default "监听网络 tcp / udp / tcp,udp" "tcp,udp")"
  [[ "$network" == "tcp" || "$network" == "udp" || "$network" == "tcp,udp" ]] || network="tcp,udp"

  json="$(jq -cn \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg method "$method" --arg password "$password" --arg network "$network" '
    {
      inbounds:[
        {
          tag:$tag,
          listen:$listen,
          port:$port,
          protocol:"shadowsocks",
          settings:{
            network:$network,
            method:$method,
            password:$password,
            level:0,
            email:($tag+"@xray.local")
          }
        }
      ]
    }')"

  safe_write_inbound "$tag" "$json" || return
  maybe_ufw_for_transport "$port" "native" "shadowsocks" "$tag"
  show_created_summary "$tag" "shadowsocks" "$listen" "$port" "$password"
  printf "  Method     : %s\n\n" "$method"
}

add_socks() {
  need_xray || return
  local tag port listen auth user pass udp json c
  TRANSPORT="local"
  TRANSPORT_PATH=""; TRANSPORT_HOST=""; GRPC_SERVICE=""
  REALITY_PUBLIC=""; REALITY_SNI=""; REALITY_TARGET=""; REALITY_SHORTID=""

  warn "SOCKS 本身不加密，默认只监听 127.0.0.1。"
  tag="$(ask_tag "socks-local")"
  port="$(ask_port "监听端口" "1080")"
  warn_port "$port" || return
  listen="$(ask_default "监听地址" "127.0.0.1")"

  echo "认证：1) 用户名密码  2) 无认证"
  read -r -p "请选择 [1]: " c || true
  c="${c:-1}"
  if [[ "$c" == "2" ]]; then
    auth="noauth"; user=""; pass=""
  else
    auth="password"
    user="$(ask_default "用户名" "xray")"
    pass="$(ask_default "密码" "$(random_secret)")"
  fi
  udp="true"
  confirm "启用 UDP？" || udp="false"

  if [[ "$auth" == "password" ]]; then
    json="$(jq -cn \
      --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
      --arg user "$user" --arg pass "$pass" --argjson udp "$udp" '
      {inbounds:[{tag:$tag,listen:$listen,port:$port,protocol:"socks",
      settings:{auth:"password",users:[{user:$user,pass:$pass}],udp:$udp,userLevel:0}}]}')"
  else
    json="$(jq -cn \
      --arg tag "$tag" --arg listen "$listen" --argjson port "$port" --argjson udp "$udp" '
      {inbounds:[{tag:$tag,listen:$listen,port:$port,protocol:"socks",
      settings:{auth:"noauth",udp:$udp,userLevel:0}}]}')"
  fi

  safe_write_inbound "$tag" "$json" || return
  if [[ "$listen" != "127.0.0.1" && "$listen" != "::1" ]]; then
    warn "你把 SOCKS 暴露到了非本机地址，请确保防火墙只允许可信来源。"
  fi
  show_created_summary "$tag" "socks" "$listen" "$port" "${user:+$user:$pass}"
}

add_http() {
  need_xray || return
  local tag port listen user pass json
  TRANSPORT="local"
  TRANSPORT_PATH=""; TRANSPORT_HOST=""; GRPC_SERVICE=""
  REALITY_PUBLIC=""; REALITY_SNI=""; REALITY_TARGET=""; REALITY_SHORTID=""

  warn "HTTP 入站不加密，默认只监听 127.0.0.1。"
  tag="$(ask_tag "http-local")"
  port="$(ask_port "监听端口" "8080")"
  warn_port "$port" || return
  listen="$(ask_default "监听地址" "127.0.0.1")"
  user="$(ask_default "用户名" "xray")"
  pass="$(ask_default "密码" "$(random_secret)")"

  json="$(jq -cn \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg user "$user" --arg pass "$pass" '
    {inbounds:[{tag:$tag,listen:$listen,port:$port,protocol:"http",
    settings:{users:[{user:$user,pass:$pass}],allowTransparent:false,userLevel:0}}]}')"

  safe_write_inbound "$tag" "$json" || return
  if [[ "$listen" != "127.0.0.1" && "$listen" != "::1" ]]; then
    warn "你把 HTTP 代理暴露到了非本机地址，请确保防火墙只允许可信来源。"
  fi
  show_created_summary "$tag" "http" "$listen" "$port" "$user:$pass"
}

add_hysteria2() {
  need_xray || return
  local tag port listen auth stream json domain cert key up down
  TRANSPORT="hysteria"
  TRANSPORT_PATH=""
  TRANSPORT_HOST=""
  GRPC_SERVICE=""
  REALITY_PUBLIC=""; REALITY_SNI=""; REALITY_TARGET=""; REALITY_SHORTID=""

  tag="$(ask_tag "hysteria2")"
  port="$(ask_port "UDP 监听端口" "443")"
  warn_port "$port" || return
  listen="$(ask_default "监听地址" "$(default_public_listen)")"
  auth="$(ask_default "Hysteria2 auth" "$(random_secret)")"

  tls_certificate_wizard "$tag" || return
  domain="$(ask_default "TLS SNI/证书域名" "${TLS_DOMAIN:-}")"
  cert="$MANAGED_CERT"
  key="$MANAGED_KEY"
  up="$(ask_default "Brutal 上行参考速率" "100 mbps")"
  down="$(ask_default "Brutal 下行参考速率" "100 mbps")"

  stream="$(jq -cn \
    --arg sn "$domain" --arg cert "$cert" --arg key "$key" \
    --arg auth "$auth" --arg up "$up" --arg down "$down" '
    {
      method:"hysteria",
      security:"tls",
      tlsSettings:{
        serverName:$sn,
        alpn:["h3"],
        certificates:[{usage:"encipherment",certificateFile:$cert,keyFile:$key}]
      },
      hysteriaSettings:{version:2,auth:$auth},
      finalmask:{quicParams:{congestion:"brutal",brutalUp:$up,brutalDown:$down}}
    }')"

  json="$(jq -cn \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg auth "$auth" --argjson stream "$stream" '
    {
      inbounds:[
        {
          tag:$tag,
          listen:$listen,
          port:$port,
          protocol:"hysteria",
          settings:{version:2,users:[{auth:$auth,level:0,email:($tag+"@xray.local")}]},
          streamSettings:$stream
        }
      ]
    }')"

  safe_write_inbound "$tag" "$json" || return
  maybe_ufw_for_transport "$port" "hysteria" "hysteria" "$tag"
  show_created_summary "$tag" "hysteria2" "$listen" "$port" "$auth"
  printf "  SNI        : %s\n" "$domain"
  printf "  ALPN       : h3\n\n"
}

install_wireguard_tools() {
  command -v wg >/dev/null 2>&1 && return 0
  case "$PKG_MGR" in
    apt) pkg_install_optional wireguard-tools ;;
    dnf|yum) pkg_install_optional wireguard-tools ;;
    zypper) pkg_install_optional wireguard-tools ;;
    pacman) pkg_install_optional wireguard-tools ;;
    apk) pkg_install_optional wireguard-tools ;;
    *) return 1 ;;
  esac
}

validate_wireguard_key() {
  local value="$1" decoded
  [[ "$value" =~ ^[A-Za-z0-9+/]{43}=$ ]] || return 1
  decoded="$(printf '%s' "$value" | base64 --decode 2>/dev/null |
    wc -c | tr -d '[:space:]')" || return 1
  [[ "$decoded" == "32" ]]
}

ask_wireguard_key() {
  local prompt="$1" value
  while true; do
    value="$(ask_required "$prompt")"
    if validate_wireguard_key "$value"; then
      printf '%s' "$value"
      return 0
    fi
    warn "WireGuard 密钥必须是编码后长度为 44 位的标准 Base64 32 字节密钥。"
  done
}

validate_ipv4_address() {
  local address="$1" part
  local -a parts=()
  [[ "$address" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  IFS=. read -r -a parts <<<"$address"
  (( ${#parts[@]} == 4 )) || return 1
  for part in "${parts[@]}"; do
    (( ${#part} <= 3 && 10#$part <= 255 )) || return 1
  done
}

validate_ipv6_address() {
  local address="$1" tail part compressed=0 count=0
  local -a parts=()
  [[ "$address" == *:* && "$address" =~ ^[[:xdigit:]:.]+$ ]] || return 1
  [[ "$address" != *:::* ]] || return 1
  if [[ "$address" == *.* ]]; then
    tail="${address##*:}"
    validate_ipv4_address "$tail" || return 1
    address="${address%:*}:0:0"
  fi
  if [[ "$address" == *::* ]]; then
    tail="${address#*::}"
    [[ "$tail" != *::* ]] || return 1
    compressed=1
  else
    [[ "$address" != :* && "$address" != *: ]] || return 1
  fi
  IFS=: read -r -a parts <<<"$address"
  for part in "${parts[@]}"; do
    [[ -n "$part" ]] || continue
    [[ "$part" =~ ^[[:xdigit:]]{1,4}$ ]] || return 1
    count=$((count + 1))
  done
  if (( compressed )); then
    (( count < 8 ))
  else
    (( count == 8 ))
  fi
}

validate_wireguard_cidr() {
  local value="$1" address prefix
  [[ "$value" == */* ]] || return 1
  address="${value%/*}"
  prefix="${value##*/}"
  [[ -n "$address" && "$prefix" =~ ^[0-9]{1,3}$ ]] || return 1
  if [[ "$address" == *:* ]]; then
    validate_ipv6_address "$address" && (( 10#$prefix <= 128 ))
  else
    validate_ipv4_address "$address" && (( 10#$prefix <= 32 ))
  fi
}

validate_wireguard_cidr_list() {
  local value="$1" item count=0
  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    validate_wireguard_cidr "$item" || return 1
    count=$((count + 1))
  done < <(jq -r '.[]' <<<"$(csv_to_json_array "$value")")
  (( count > 0 ))
}

ask_wireguard_cidrs() {
  local prompt="$1" default="$2" value
  while true; do
    value="$(ask_default "$prompt" "$default")"
    if validate_wireguard_cidr_list "$value"; then
      printf '%s' "$value"
      return 0
    fi
    warn "请输入有效的 IPv4/IPv6 CIDR，多个地址用逗号分隔。"
  done
}

validate_wireguard_endpoint() {
  local endpoint="$1" host port
  if [[ "$endpoint" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]}"
    validate_ipv6_address "$host" || return 1
  elif [[ "$endpoint" =~ ^([^:[:space:]]+):([0-9]+)$ ]]; then
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]}"
    [[ -n "$host" ]] || return 1
  else
    return 1
  fi
  (( 10#$port >= 1 && 10#$port <= 65535 ))
}

ask_wireguard_endpoint() {
  local prompt="$1" default="$2" value
  while true; do
    value="$(ask_default "$prompt" "$default")"
    if validate_wireguard_endpoint "$value"; then
      printf '%s' "$value"
      return 0
    fi
    warn "Endpoint 必须是 域名:端口、IPv4:端口 或 [IPv6]:端口。"
  done
}

ask_wireguard_mtu() {
  local prompt="${1:-MTU}" default="${2:-1280}" value
  while true; do
    value="$(ask_default "$prompt" "$default")"
    if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value >= 576 && 10#$value <= 9000 )); then
      printf '%s' "$((10#$value))"
      return 0
    fi
    warn "WireGuard MTU 必须在 576-9000 之间；IPv6 建议不低于 1280。"
  done
}

ask_wireguard_keepalive() {
  local prompt="${1:-KeepAlive 秒数}" default="${2:-0}" value
  while true; do
    value="$(ask_default "$prompt" "$default")"
    if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value <= 65535 )); then
      printf '%s' "$((10#$value))"
      return 0
    fi
    warn "KeepAlive 必须是 0-65535 之间的整数；NAT 场景通常使用 25。"
  done
}

wireguard_profile_directory() {
  printf '%s/wireguard/%s' "$STATE_DIR" "$(sanitize_tag "$1")"
}

wireguard_profile_path() {
  local tag="$1" public_key="$2" digest
  digest="$(printf '%s' "$public_key" | openssl dgst -sha256 | awk '{print $NF}')"
  printf '%s/%s.json' "$(wireguard_profile_directory "$tag")" "$digest"
}

wireguard_save_profile() {
  local tag="$1" label="$2" public_key="$3" private_key="$4" addresses="$5"
  local endpoint_host="$6" dns="$7" allowed="$8" keepalive="$9"
  local server_public="${10}" dir file tmp
  dir="$(wireguard_profile_directory "$tag")"
  mkdir -p "$dir"
  chmod 700 "${STATE_DIR}/wireguard" "$dir"
  file="$(wireguard_profile_path "$tag" "$public_key")"
  tmp="$(mktemp "$dir/.peer.XXXXXX")"
  chmod 600 "$tmp"
  jq -n \
    --arg label "$label" --arg public "$public_key" --arg private "$private_key" \
    --arg addresses "$addresses" --arg endpoint "$endpoint_host" --arg dns "$dns" \
    --arg allowed "$allowed" --arg server "$server_public" \
    --argjson keepalive "$keepalive" '
      {
        label:$label,publicKey:$public,privateKey:$private,address:$addresses,
        endpointHost:$endpoint,dns:$dns,allowedIPs:$allowed,
        keepAlive:$keepalive,serverPublicKey:$server
      }
    ' >"$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$file"
  chmod 600 "$file"
}

wireguard_peer_label() {
  local tag="$1" public_key="$2" index="$3" profile
  profile="$(wireguard_profile_path "$tag" "$public_key")"
  if [[ -r "$profile" ]]; then
    jq -r --arg fallback "peer-$index" '.label // $fallback' "$profile"
  else
    printf 'peer-%s' "$index"
  fi
}

wireguard_peer_label_exists() {
  local tag="$1" label="$2" ignore="${3:-}" profile
  shopt -s nullglob
  for profile in "$(wireguard_profile_directory "$tag")"/*.json; do
    [[ "$profile" != "$ignore" ]] || continue
    if jq -e --arg label "$label" '.label == $label' "$profile" >/dev/null 2>&1; then
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

wireguard_next_client_address() {
  local file="$1" number candidate
  for ((number = 2; number <= 254; number++)); do
    candidate="10.66.66.${number}/32"
    if ! jq -e --arg address "$candidate" '
      .inbounds[0].settings.peers[]?.allowedIPs[]? | select(. == $address)
    ' "$file" >/dev/null 2>&1; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  err "10.66.66.0/24 已没有可自动分配的客户端地址。"
  return 1
}

wireguard_ipv4_integer() {
  local address="$1" a b c d
  IFS=. read -r a b c d <<<"$address"
  printf '%s' "$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))"
}

wireguard_ipv6_expanded() {
  local address="${1,,}" left right part tail a b c d missing index output=""
  local -a left_parts=() right_parts=() parts=()
  if [[ "$address" == *.* ]]; then
    tail="${address##*:}"
    IFS=. read -r a b c d <<<"$tail"
    address="${address%:*}:$(printf '%x:%x' \
      "$(( (10#$a << 8) | 10#$b ))" "$(( (10#$c << 8) | 10#$d ))")"
  fi
  if [[ "$address" == *::* ]]; then
    left="${address%%::*}"
    right="${address#*::}"
    [[ -z "$left" ]] || IFS=: read -r -a left_parts <<<"$left"
    [[ -z "$right" ]] || IFS=: read -r -a right_parts <<<"$right"
    missing=$((8 - ${#left_parts[@]} - ${#right_parts[@]}))
    parts=("${left_parts[@]}")
    for ((index = 0; index < missing; index++)); do parts+=(0); done
    parts+=("${right_parts[@]}")
  else
    IFS=: read -r -a parts <<<"$address"
  fi
  for part in "${parts[@]}"; do
    output="${output}$(printf '%04x' "$((16#$part))"):"
  done
  printf '%s' "${output%:}"
}

wireguard_ipv6_prefix_match() {
  local first="$1" second="$2" prefix="$3" full partial index mask
  local -a first_parts=() second_parts=()
  IFS=: read -r -a first_parts <<<"$(wireguard_ipv6_expanded "$first")"
  IFS=: read -r -a second_parts <<<"$(wireguard_ipv6_expanded "$second")"
  full=$((10#$prefix / 16))
  partial=$((10#$prefix % 16))
  for ((index = 0; index < full; index++)); do
    (( 16#${first_parts[index]} == 16#${second_parts[index]} )) || return 1
  done
  if (( partial > 0 )); then
    mask="$(( (0xffff << (16 - partial)) & 0xffff ))"
    (( (16#${first_parts[full]} & mask) == (16#${second_parts[full]} & mask) )) || return 1
  fi
}

wireguard_cidrs_overlap() {
  local first="$1" second="$2" first_address second_address first_prefix second_prefix prefix mask
  first_address="${first%/*}"
  second_address="${second%/*}"
  first_prefix="${first##*/}"
  second_prefix="${second##*/}"
  if [[ "$first_address" == *:* || "$second_address" == *:* ]]; then
    [[ "$first_address" == *:* && "$second_address" == *:* ]] || return 1
    prefix="$first_prefix"
    (( 10#$second_prefix >= 10#$prefix )) || prefix="$second_prefix"
    wireguard_ipv6_prefix_match "$first_address" "$second_address" "$prefix"
    return
  fi
  prefix="$first_prefix"
  (( 10#$second_prefix >= 10#$prefix )) || prefix="$second_prefix"
  if (( 10#$prefix == 0 )); then
    return 0
  fi
  mask="$(( (0xffffffff << (32 - 10#$prefix)) & 0xffffffff ))"
  (( ($(wireguard_ipv4_integer "$first_address") & mask) ==
     ($(wireguard_ipv4_integer "$second_address") & mask) ))
}

wireguard_peer_addresses_available() {
  local file="$1" addresses="$2" ignore="${3:--1}" proposed existing index
  while IFS= read -r proposed; do
    [[ -n "$proposed" ]] || continue
    while IFS=$'\t' read -r index existing; do
      [[ -n "$existing" ]] || continue
      [[ "$index" != "$ignore" ]] || continue
      if wireguard_cidrs_overlap "$proposed" "$existing"; then
        err "客户端地址 $proposed 与已有 Peer $((index + 1)) 的 $existing 冲突。"
        return 1
      fi
    done < <(jq -r '
      (.inbounds[0].settings.peers // []) | to_entries[]? |
      .key as $index | .value.allowedIPs[]? | [$index, .] | @tsv
    ' "$file")
  done < <(jq -r '.[]' <<<"$(csv_to_json_array "$addresses")")
}

wireguard_default_client_routes() {
  local addresses="$1" value ipv4=0 ipv6=0
  while IFS= read -r value; do
    [[ -n "$value" ]] || continue
    if [[ "$value" == *:* ]]; then ipv6=1; else ipv4=1; fi
  done < <(jq -r '.[]' <<<"$(csv_to_json_array "$addresses")")
  if (( ipv4 && ipv6 )); then
    printf '%s' '0.0.0.0/0,::/0'
  elif (( ipv6 )); then
    printf '%s' '::/0'
  else
    printf '%s' '0.0.0.0/0'
  fi
}

wireguard_server_public_key() {
  local file="$1" private
  private="$(jq -r '.inbounds[0].settings.secretKey // empty' "$file")"
  validate_wireguard_key "$private" || return 1
  install_wireguard_tools || return 1
  printf '%s' "$private" | wg pubkey
}

render_wireguard_client_config() {
  local tag="$1" index="$2" file public profile private address endpoint port server dns allowed keepalive mtu
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" && "$index" =~ ^[0-9]+$ && "$index" -ge 1 ]] || return 1
  public="$(jq -r --argjson index "$((index - 1))" '
    .inbounds[0].settings.peers[$index].publicKey // empty
  ' "$file")"
  [[ -n "$public" ]] || { err "WireGuard Peer INDEX 不存在。"; return 1; }
  profile="$(wireguard_profile_path "$tag" "$public")"
  [[ -r "$profile" ]] || {
    err "该 Peer 没有保存的客户端配置；导入现有公钥时不会拥有客户端私钥。"
    return 1
  }
  private="$(jq -r '.privateKey // empty' "$profile")"
  [[ -n "$private" ]] || {
    err "该 Peer 是通过已有客户端公钥导入的，私钥只保存在原客户端。"
    return 1
  }
  address="$(jq -r '.address // empty' "$profile")"
  endpoint="$(jq -r '.endpointHost // empty' "$profile")"
  server="$(jq -r '.serverPublicKey // empty' "$profile")"
  dns="$(jq -r '.dns // empty' "$profile")"
  allowed="$(jq -r '.allowedIPs // empty' "$profile")"
  keepalive="$(jq -r '.keepAlive // 0' "$profile")"
  port="$(jq -r '.inbounds[0].port' "$file")"
  mtu="$(jq -r '.inbounds[0].settings.mtu // 1420' "$file")"
  [[ -n "$endpoint" && -n "$server" ]] || { err "客户端配置缺少服务端地址或公钥。"; return 1; }

  printf '[Interface]\nPrivateKey = %s\nAddress = %s\n' "$private" "$address"
  [[ -z "$dns" ]] || printf 'DNS = %s\n' "$dns"
  printf 'MTU = %s\n\n[Peer]\nPublicKey = %s\nEndpoint = %s:%s\nAllowedIPs = %s\n' \
    "$mtu" "$server" "$(uri_host "$endpoint")" "$port" "$allowed"
  (( keepalive == 0 )) || printf 'PersistentKeepalive = %s\n' "$keepalive"
}

add_wireguard() {
  need_xray || return
  local tag port listen server_priv server_pub client_priv client_pub allowed mtu json
  local mode label endpoint_host dns routes keepalive profile
  TRANSPORT="wireguard"
  TRANSPORT_PATH=""; TRANSPORT_HOST=""; GRPC_SERVICE=""
  REALITY_PUBLIC=""; REALITY_SNI=""; REALITY_TARGET=""; REALITY_SHORTID=""

  warn "这是 Xray 的 userspace WireGuard 入站；它不是专门为代理伪装设计的。"
  tag="$(ask_tag "wireguard-in")"
  port="$(ask_port "UDP 监听端口" "51820")"
  warn_port "$port" || return
  listen="$(ask_default "监听地址" "$(default_public_listen)")"

  install_wireguard_tools || {
    err "无法安装 wireguard-tools，无法安全生成 WireGuard 密钥。"
    return 1
  }

  server_priv="$(wg genkey)"
  server_pub="$(printf '%s' "$server_priv" | wg pubkey)"
  mode="$(ask_default "客户端密钥：1 自动生成 / 2 导入已有客户端 PublicKey" "1")"
  label="$(ask_default "客户端名称" "${tag}-client1")"
  allowed="$(ask_wireguard_cidrs "客户端隧道地址/CIDR" "10.66.66.2/32")"
  mtu="$(ask_wireguard_mtu "MTU" "1420")"
  client_priv=""
  endpoint_host=""
  dns=""
  routes="$(wireguard_default_client_routes "$allowed")"
  keepalive=0
  case "$mode" in
    1)
      client_priv="$(wg genkey)"
      client_pub="$(printf '%s' "$client_priv" | wg pubkey)"
      case "$listen" in
        0.0.0.0|::|'') endpoint_host="$(ask_required "客户端连接的服务器域名/IP")" ;;
        *) endpoint_host="$(ask_default "客户端连接的服务器域名/IP" "$listen")" ;;
      esac
      dns="$(ask_default "客户端 DNS（留空不写入）" "1.1.1.1")"
      routes="$(ask_wireguard_cidrs "客户端代理网段 AllowedIPs" "$routes")"
      keepalive="$(ask_wireguard_keepalive "PersistentKeepalive 秒数（NAT 推荐 25）" "25")"
      ;;
    2)
      client_pub="$(ask_wireguard_key "已有客户端 WireGuard PublicKey")"
      ;;
    *) err "无效的客户端密钥模式。"; return 1 ;;
  esac

  json="$(jq -cn \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg priv "$server_priv" --arg pub "$client_pub" \
    --argjson allowed "$(csv_to_json_array "$allowed")" --argjson mtu "$mtu" '
    {
      inbounds:[
        {
          tag:$tag,
          listen:$listen,
          port:$port,
          protocol:"wireguard",
          settings:{
            secretKey:$priv,
            peers:[{publicKey:$pub,allowedIPs:$allowed}],
            mtu:$mtu
          }
        }
      ]
    }')"

  safe_write_inbound "$tag" "$json" || return
  if ! wireguard_save_profile "$tag" "$label" "$client_pub" "$client_priv" "$allowed" \
       "$endpoint_host" "$dns" "$routes" "$keepalive" "$server_pub"; then
    warn "入站已创建，但客户端配置保存失败；请安全保存客户端私钥。"
  fi
  maybe_ufw_for_transport "$port" "wireguard" "wireguard" "$tag"
  show_created_summary "$tag" "wireguard" "$listen" "$port" ""
  printf '  Server PublicKey : %s\n' "$server_pub"
  printf '  Client PublicKey : %s\n' "$client_pub"
  printf '  Client Address   : %s\n' "$allowed"
  if [[ -n "$client_priv" ]]; then
    profile="$(wireguard_profile_path "$tag" "$client_pub")"
    printf '  Client Profile   : %s（仅 root 可读）\n\n' "$profile"
    info "请在入站详情 → 分享配置与二维码中查看完整 WireGuard 客户端配置。"
  else
    echo
    info "已登记现有客户端公钥；客户端私钥仍只保存在原设备。"
  fi
}

add_tunnel() {
  need_xray || return
  local tag listen_choice listen_default listen port network_choice network
  local target target_port outbound protocol file json
  TRANSPORT="tunnel"
  TRANSPORT_PATH=""; TRANSPORT_HOST=""; GRPC_SERVICE=""
  REALITY_PUBLIC=""; REALITY_SNI=""; REALITY_TARGET=""; REALITY_SHORTID=""

  tag="$(ask_tag "tunnel")"
  if has_global_ipv4; then
    listen_default="1"
  else
    listen_default="2"
  fi
  echo "监听范围："
  echo "1) 公网 IPv4（0.0.0.0）"
  echo "2) 公网 IPv6（::）"
  echo "3) 仅本机（127.0.0.1）"
  echo "4) 自定义监听地址"
  listen_choice="$(ask_default "请选择" "$listen_default")"
  case "$listen_choice" in
    2) listen="::" ;;
    3) listen="127.0.0.1" ;;
    4) listen="$(ask_required "本地监听地址")" ;;
    *) listen="0.0.0.0" ;;
  esac
  port="$(ask_port "本地监听端口" "25565")"
  warn_port "$port" || return
  echo "转发协议：1) TCP  2) UDP  3) TCP + UDP"
  network_choice="$(ask_default "请选择" "1")"
  case "$network_choice" in
    2) network="udp" ;;
    3) network="tcp,udp" ;;
    *) network="tcp" ;;
  esac
  target="$(ask_required "转发目标域名/IP")"
  target_port="$(ask_port "转发目标端口" "$port")"
  outbound="$(choose_outbound_tag "该端口转发使用的出站" "direct")"
  protocol="$(
    file="$(find_outbound_file "$outbound" || true)"
    if [[ -n "$file" ]]; then
      jq -r --arg tag "$outbound" '.outbounds[]? | select(.tag == $tag) | .protocol' "$file"
    fi
  )"
  if [[ "$protocol" == "http" && "$network" != "tcp" ]]; then
    err "HTTP 出站不支持 UDP，请选择 TCP 或更换出站。"
    return
  fi

  json="$(jq -cn \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg network "$network" --arg target "$target" --argjson target_port "$target_port" '
    {inbounds:[{
      tag:$tag,listen:$listen,port:$port,protocol:"tunnel",
      settings:{
        allowedNetwork:$network,
        rewriteAddress:$target,
        rewritePort:$target_port,
        followRedirect:false,
        userLevel:0
      }
    }]}')"

  safe_write_inbound "$tag" "$json" || return
  if [[ "$listen" != "127.0.0.1" && "$listen" != "::1" ]]; then
    case "$network" in
      tcp) ufw_allow_if_active "$port" "tcp" "$tag" ;;
      udp) ufw_allow_if_active "$port" "udp" "$tag" ;;
      tcp,udp)
        ufw_allow_if_active "$port" "tcp" "$tag"
        ufw_allow_if_active "$port" "udp" "$tag"
        ;;
    esac
  fi
  if [[ "$outbound" != "direct" ]]; then
    if ! add_inbound_route_rule "$tag" "$outbound"; then
      warn "端口转发已创建，但出站路由创建失败；当前会使用默认出站。"
    fi
  fi
  show_created_summary "$tag" "tunnel" "$listen" "$port" ""
  printf "  Target     : %s:%s\n" "$target" "$target_port"
  printf "  Network    : %s\n" "$network"
  printf "  Outbound   : %s\n\n" "$outbound"
}

add_tun() {
  need_xray || return
  local tag name mtu gw4 gw6 routes json
  TRANSPORT="tun"

  warn "TUN 是本机透明接管/路由功能，不是给远程客户端连接的代理协议。"
  warn "错误的全局路由可能造成 VPS 失联；默认仅创建接口，不自动接管 0.0.0.0/0。"
  confirm "理解并继续？" || return

  tag="$(ask_tag "tun-local")"
  name="$(ask_default "TUN 接口名" "xraytun0")"
  mtu="$(ask_default "MTU" "1500")"
  [[ "$mtu" =~ ^[0-9]+$ ]] || mtu=1500
  gw4="$(ask_default "IPv4 gateway CIDR" "10.66.0.1/30")"
  gw6="$(ask_default "IPv6 gateway CIDR（留空则不加）" "")"

  routes='[]'
  if confirm "让 Xray 自动添加系统路由？（VPS 上建议先选 N）"; then
    warn "不要直接在远程 VPS 上盲目接管默认路由，否则可能把 SSH 也卷进 TUN。"
    local route_text
    route_text="$(ask_default "CIDR，逗号分隔" "10.0.0.0/8")"
    routes="$(jq -cn --arg s "$route_text" '$s|split(",")')"
  fi

  json="$(jq -cn \
    --arg tag "$tag" --arg name "$name" --arg gw4 "$gw4" --arg gw6 "$gw6" \
    --argjson mtu "$mtu" --argjson routes "$routes" '
    {
      inbounds:[
        {
          tag:$tag,
          protocol:"tun",
          settings:(
            {
              name:$name,
              mtu:$mtu,
              gateway:(if $gw6=="" then [$gw4] else [$gw4,$gw6] end),
              userLevel:0
            }
            + (if ($routes|length)>0 then {autoSystemRoutingTable:$routes,autoOutboundsInterface:"auto"} else {} end)
          )
        }
      ]
    }')"

  safe_write_inbound "$tag" "$json" || return
  ok "TUN 入站已创建。请自行确认 Linux 路由表后再扩大接管范围。"
}

import_custom_json() {
  need_xray || return
  local tag tmp input json
  tag="$(ask_tag "custom")"
  echo
  echo '请粘贴“单个 InboundObject”JSON，例如：'
  echo '{"tag":"custom","listen":"0.0.0.0","port":12345,"protocol":"...","settings":{}}'
  echo "输入完成后按 Ctrl-D："

  tmp="$(mktemp)"
  cat >"$tmp"
  input="$(cat "$tmp")"
  rm -f "$tmp"

  jq -e 'type=="object"' >/dev/null <<<"$input" || {
    err "输入不是有效 JSON 对象。"
    return
  }

  # Force the selected manager tag so filename, list and delete operations stay consistent.
  json="$(jq -cn --argjson inbound "$input" --arg tag "$tag" '
    {inbounds:[($inbound + {tag:$tag})]}')"

  safe_write_inbound "$tag" "$json"
}

add_inbound_menu() {
  while true; do
    clear || true
    echo "========== 添加 Xray 入站 =========="
    echo "1) VLESS（RAW/XHTTP/gRPC/WS/HTTPUpgrade/mKCP；REALITY/TLS）"
    echo "2) VMess（多传输；TLS/none）"
    echo "3) Trojan（多传输；TLS）"
    echo "4) Shadowsocks 2022 / AEAD"
    echo "5) Hysteria2"
    echo "6) SOCKS5（默认本机）"
    echo "7) HTTP Proxy（默认本机）"
    echo "8) WireGuard Inbound"
    echo "9) Tunnel / 端口映射"
    echo "10) TUN（高级，本机路由）"
    echo "11) 自定义 Inbound JSON（覆盖未来/冷门功能）"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) add_vless; pause ;;
      2) add_vmess; pause ;;
      3) add_trojan; pause ;;
      4) add_shadowsocks; pause ;;
      5) add_hysteria2; pause ;;
      6) add_socks; pause ;;
      7) add_http; pause ;;
      8) add_wireguard; pause ;;
      9) add_tunnel; pause ;;
      10) add_tun; pause ;;
      11) import_custom_json; pause ;;
      0) return ;;
    esac
  done
}

inbound_inventory_rows() {
  local file source
  shopt -s nullglob
  for file in "$CONF_DIR"/*.json; do
    case "$file" in
      "$CONF_DIR"/10_inbound_*.json) source="managed" ;;
      *) source="external" ;;
    esac
    jq -r --arg source "$source" --arg file "$file" '
      .inbounds[]? |
      (.settings.users // []) as $users |
      [
        (.tag // "-"),
        (.protocol // "-"),
        (.listen // "-"),
        ((.port // "-") | tostring),
        (.streamSettings.method // .streamSettings.network //
          (if .protocol == "shadowsocks" then "native" else "-" end)),
        (.streamSettings.security // "-"),
        (
          if .protocol == "shadowsocks" then
            if ($users | length) == 0 then "single/1"
            else "multi/" + (($users | length) | tostring) end
          elif .protocol == "wireguard" then
            "peers/" + (((.settings.peers // []) | length) | tostring)
          elif .protocol == "socks" and (.settings.auth // "") == "noauth" then
            "noauth"
          elif ($users | length) > 0 then
            "users/" + (($users | length) | tostring)
          else "-" end
        ),
        $source,
        $file
      ] | @tsv
    ' "$file" 2>/dev/null || true
  done
  shopt -u nullglob
}

list_inbounds() {
  ensure_layout
  local index=0 tag protocol listen port transport security users source file
  printf "\n%-5s %-22s %-13s %-18s %-7s %-11s %-9s %-10s %-9s\n" \
    "INDEX" "TAG" "PROTOCOL" "LISTEN" "PORT" "TRANSPORT" "SECURITY" "USERS" "SOURCE"
  printf "%-5s %-22s %-13s %-18s %-7s %-11s %-9s %-10s %-9s\n" \
    "-----" "----------------------" "-------------" "------------------" "-------" \
    "-----------" "---------" "----------" "---------"
  while IFS=$'\t' read -r tag protocol listen port transport security users source file; do
    [[ -n "$file" ]] || continue
    index=$((index + 1))
    printf "%-5s %-22s %-13s %-18s %-7s %-11s %-9s %-10s %-9s\n" \
      "$index" "$tag" "$protocol" "$listen" "$port" "$transport" "$security" "$users" "$source"
  done < <(inbound_inventory_rows)
  (( index > 0 )) || echo "暂无 Xray 入站。"
  echo
  (( index > 0 )) && info "输入编号或 Tag 选择；external 表示迁移/外部配置，只读查看。"
  return 0
}

find_any_inbound_file() {
  local tag="$1" file
  shopt -s nullglob
  for file in "$CONF_DIR"/*.json; do
    if jq -e --arg tag "$tag" '.inbounds[]? | select(.tag == $tag)' \
       "$file" >/dev/null 2>&1; then
      printf '%s' "$file"
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

resolve_inbound_selection() {
  local selection="$1" index=0 tag protocol listen port transport security users source file
  if find_any_inbound_file "$selection" >/dev/null 2>&1; then
    printf '%s' "$selection"
    return 0
  fi
  [[ "$selection" =~ ^[0-9]+$ ]] || return 1
  while IFS=$'\t' read -r tag protocol listen port transport security users source file; do
    [[ -n "$file" ]] || continue
    index=$((index + 1))
    if (( index == 10#$selection )); then
      [[ "$tag" != "-" ]] || return 1
      printf '%s' "$tag"
      return 0
    fi
  done < <(inbound_inventory_rows)
  return 1
}

choose_inbound_tag() {
  local prompt="${1:-选择入站}" requested="${2:-}" scope="${3:-managed}"
  local selection tag
  if [[ -n "$requested" ]]; then
    selection="$requested"
  else
    list_inbounds >&2
    selection="$(ask_required "$prompt（编号或 Tag）")"
  fi
  tag="$(resolve_inbound_selection "$selection" || true)"
  [[ -n "$tag" ]] || {
    err "未找到入站：$selection"
    return 1
  }
  if [[ "$scope" == "managed" ]] && ! find_inbound_file "$tag" >/dev/null 2>&1; then
    err "入站 $tag 位于迁移/外部配置中，目前只支持查看和诊断。"
    return 1
  fi
  printf '%s' "$tag"
}

inbound_networks() {
  local file="$1" tag="$2"
  jq -r --arg tag "$tag" '
    first(.inbounds[]? | select(.tag == $tag)) |
    if .protocol == "shadowsocks" then (.settings.network // "tcp,udp")
    elif .protocol == "wireguard" or .protocol == "hysteria" or
         (.streamSettings.method // "") == "mkcp" then "udp"
    elif .protocol == "tunnel" then (.settings.allowedNetwork // "tcp")
    elif .protocol == "socks" and (.settings.udp // false) then "tcp,udp"
    else "tcp" end
  ' "$file"
}

inbound_default_outbound() {
  local file tag
  if [[ -f "$ROUTING_FILE" ]]; then
    tag="$(jq -r '.routing.rules[]? | select(.ruleTag == "manager-default") |
      .outboundTag // empty' "$ROUTING_FILE" 2>/dev/null | head -n 1)"
    if [[ -n "$tag" ]]; then
      printf '%s' "$tag"
      return 0
    fi
  fi
  shopt -s nullglob
  for file in "$CONF_DIR"/*.json; do
    tag="$(jq -r '.outbounds[0].tag // empty' "$file" 2>/dev/null || true)"
    if [[ -n "$tag" ]]; then
      printf '%s' "$tag"
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  printf '%s' "-"
}

inbound_matching_routes() {
  local tag="$1" file
  shopt -s nullglob
  for file in "$CONF_DIR"/*.json; do
    jq -r --arg tag "$tag" '
      .routing.rules[]? |
      select((.inboundTag // []) | index($tag)) |
      "\(.ruleTag // "unnamed") → \(.outboundTag // "-")"
    ' "$file" 2>/dev/null || true
  done
  shopt -u nullglob
}

show_inbound_summary_file() {
  local file="$1" tag="$2" inbound protocol listen port transport security
  local count method credential source network routes default_outbound target sni
  inbound="$(jq -ce --arg tag "$tag" '
    first(.inbounds[]? | select(.tag == $tag))
  ' "$file" 2>/dev/null || true)"
  [[ -n "$inbound" && "$inbound" != "null" ]] || {
    err "未找到入站配置：$tag"
    return 1
  }

  protocol="$(jq -r '.protocol // "-"' <<<"$inbound")"
  listen="$(jq -r '.listen // "-"' <<<"$inbound")"
  port="$(jq -r '.port // "-"' <<<"$inbound")"
  transport="$(jq -r '.streamSettings.method // .streamSettings.network // "native"' <<<"$inbound")"
  security="$(jq -r '.streamSettings.security // "none"' <<<"$inbound")"
  count="$(jq -r '(.settings.users // []) | length' <<<"$inbound")"
  method="$(jq -r '.settings.method // ""' <<<"$inbound")"
  network="$(inbound_networks "$file" "$tag")"
  default_outbound="$(inbound_default_outbound)"
  routes="$(inbound_matching_routes "$tag")"
  case "$file" in
    "$CONF_DIR"/10_inbound_*.json) source="Xray Manager" ;;
    *) source="迁移/外部配置（只读）" ;;
  esac

  echo
  printf "${C_BOLD}入站详情：%s${C_RESET}\n" "$tag"
  printf '  协议        : %s\n' "$protocol"
  printf '  监听地址    : %s\n' "$listen"
  printf '  监听端口    : %s\n' "$port"
  printf '  网络        : %s\n' "${network//,/ + }"
  printf '  传输方式    : %s\n' "$transport"
  printf '  传输安全    : %s\n' "$security"
  [[ -z "$method" ]] || printf '  加密方式    : %s\n' "$method"

  if [[ "$protocol" == "wireguard" ]]; then
    count="$(jq -r '(.settings.peers // []) | length' <<<"$inbound")"
    printf '  客户端数量  : %s\n' "$count"
    printf '  MTU         : %s\n' "$(jq -r '.settings.mtu // 1420' <<<"$inbound")"
  elif [[ "$protocol" == "shadowsocks" ]]; then
    credential="$(jq -r '.settings.password // ""' <<<"$inbound")"
    if (( count == 0 )); then
      printf '  用户模式    : 单用户\n'
      printf '  用户数量    : 1\n'
      printf '  客户端密码  : %s\n' "$(mask_credential "$credential")"
    else
      printf '  用户模式    : 多用户\n'
      printf '  用户数量    : %s\n' "$count"
      if [[ "$method" == 2022-* ]]; then
        printf '  服务器主 PSK: %s（不是独立用户）\n' "$(mask_credential "$credential")"
        printf '  密码格式    : ServerPassword:UserPassword\n'
      else
        printf '  顶层密码    : 多用户模式下不参与客户端认证\n'
      fi
    fi
  elif (( count > 0 )); then
    printf '  用户数量    : %s\n' "$count"
  fi

  case "$security" in
    reality)
      sni="$(jq -r '.streamSettings.realitySettings.serverNames[0] // "-"' <<<"$inbound")"
      target="$(jq -r '.streamSettings.realitySettings.target //
        .streamSettings.realitySettings.dest // "-"' <<<"$inbound")"
      printf '  REALITY SNI : %s\n' "$sni"
      printf '  回落目标    : %s\n' "$target"
      ;;
    tls)
      sni="$(jq -r '.streamSettings.tlsSettings.serverName // "-"' <<<"$inbound")"
      printf '  TLS SNI     : %s\n' "$sni"
      ;;
  esac

  printf '  默认出口    : %s\n' "$default_outbound"
  if [[ -n "$routes" ]]; then
    while IFS= read -r target; do
      printf '  关联路由    : %s\n' "$target"
    done <<<"$routes"
  else
    printf '  关联路由    : 无入站专属规则\n'
  fi

  if [[ "$port" =~ ^[0-9]+$ ]]; then
    if port_in_use "$port"; then
      printf '  监听状态    : 正在监听\n'
    else
      printf '  监听状态    : 当前未检测到监听\n'
    fi
  fi
  printf '  配置来源    : %s\n' "$source"
  printf '  配置文件    : %s\n' "$file"
  echo
}

show_inbound_details() {
  local tag file
  tag="$(choose_inbound_tag "选择要查看的入站" "${1:-}" any)" || return 1
  file="$(find_any_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到入站：$tag"; return 1; }
  show_inbound_summary_file "$file" "$tag"
}

show_inbound_raw_config() {
  local tag file
  tag="$(choose_inbound_tag "选择要查看原始配置的入站" "${1:-}" any)" || return 1
  file="$(find_any_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到入站：$tag"; return 1; }

  if confirm "显示完整敏感信息（UUID、密码、REALITY 私钥等）？"; then
    warn "请勿截图、录屏或把完整输出粘贴到公开位置。"
    jq --arg tag "$tag" '{inbounds:[.inbounds[]? | select(.tag == $tag)]}' "$file"
  else
    info "已默认脱敏；如确需完整值，请重新进入并明确确认。"
    jq --arg tag "$tag" '
      def sensitive_key:
        . == "id" or . == "password" or . == "privatekey" or
        . == "publickey" or . == "auth" or . == "shortids" or
        . == "key" or . == "pass";
      {inbounds:[.inbounds[]? | select(.tag == $tag)]} |
      walk(
        if type == "object" then
          with_entries(
            if (.key | ascii_downcase | sensitive_key) then
              .value = "<redacted>"
            else . end
          )
        else . end
      )
    ' "$file"
  fi
}

find_inbound_file() {
  local tag="$1" f
  shopt -s nullglob
  for f in "$CONF_DIR"/10_inbound_*.json; do
    if jq -e --arg tag "$tag" '.inbounds[]? | select(.tag == $tag)' "$f" >/dev/null 2>&1; then
      printf '%s' "$f"
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

preview_inbound_change() {
  local file="$1" json="$2" before after
  before="$(mktemp)"
  after="$(mktemp)"
  jq . "$file" >"$before"
  jq . <<<"$json" >"$after"
  echo
  printf "${C_BOLD}配置差异（- 当前 / + 修改后）${C_RESET}\n"
  if command -v diff >/dev/null 2>&1; then
    diff -u --label "$(basename "$file") 当前" --label "$(basename "$file") 修改后" \
      "$before" "$after" || true
  else
    warn "系统缺少 diff，改为显示修改后的完整 JSON。"
    cat "$after"
  fi
  rm -f "$before" "$after"
}

write_inbound_candidate() {
  local file="$1" json="$2" success_message="$3" old_tag new_tag
  [[ -f "$file" && "$file" == "$CONF_DIR/"10_inbound_*.json ]] || {
    err "目标不是由 Xray Manager 管理的入站文件。"
    return 1
  }
  jq -e '
    type == "object" and
    (.inbounds | type == "array" and length == 1) and
    (.inbounds[0] | type == "object")
  ' >/dev/null <<<"$json" || {
    err "一个受管入站文件必须只包含一个 InboundObject。"
    return 1
  }

  old_tag="$(jq -r '.inbounds[0].tag // empty' "$file")"
  new_tag="$(jq -r '.inbounds[0].tag // empty' <<<"$json")"
  [[ -n "$old_tag" && "$new_tag" == "$old_tag" ]] || {
    err "为避免路由引用和文件名失配，入站 Tag 不能在编辑器中直接修改。"
    return 1
  }

  if cmp -s <(jq -S . "$file") <(jq -S . <<<"$json"); then
    info "配置没有变化，无需写入或重启。"
    return 0
  fi

  warn "以下差异可能含 UUID、密码或密钥，请勿复制到公开位置。"
  preview_inbound_change "$file" "$json"
  confirm "确认应用以上修改？" || {
    warn "已取消，正式配置未改变。"
    return 1
  }
  safe_write_config_file "$(basename "$file")" "$json" "$success_message"
}

edit_inbound_json() {
  local file="$1" tag="$2" tmp editor json
  warn "高级编辑允许修改协议与传输细节；错误字段会被完整配置测试拦截。"
  tmp="$(mktemp --suffix=.json 2>/dev/null || mktemp)"
  jq . "$file" >"$tmp"

  editor="${VISUAL:-${EDITOR:-}}"
  if [[ -n "$editor" ]] && command -v "$editor" >/dev/null 2>&1; then
    "$editor" "$tmp" || { rm -f "$tmp"; return 1; }
  elif command -v nano >/dev/null 2>&1; then
    nano "$tmp" || { rm -f "$tmp"; return 1; }
  elif command -v vi >/dev/null 2>&1; then
    vi "$tmp" || { rm -f "$tmp"; return 1; }
  else
    warn "未找到可用终端编辑器，请粘贴修改后的完整 JSON，按 Ctrl-D 结束。"
    cat >"$tmp"
  fi

  json="$(cat "$tmp")"
  rm -f "$tmp"
  jq -e . >/dev/null <<<"$json" || {
    err "JSON 语法无效，未修改正式配置。"
    return 1
  }
  write_inbound_candidate "$file" "$json" "已更新入站：$tag"
}

edit_inbound() {
  need_xray || return
  local tag file protocol port old_port listen json c transport
  tag="$(choose_inbound_tag "选择要编辑的入站" "${1:-}")" || return 1
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到 Tag：$tag"; return; }
  protocol="$(jq -r '.inbounds[0].protocol // "-"' "$file")"

  echo "配置文件：$file"
  echo "协议：$protocol"
  echo "1) 修改监听端口"
  echo "2) 修改监听地址"
  echo "3) 高级：编辑完整 Inbound JSON"
  echo "0) 取消"
  read -r -p "请选择: " c || true
  case "$c" in
    1)
      old_port="$(jq -r '.inbounds[0].port // empty' "$file")"
      [[ "$old_port" =~ ^[0-9]+$ ]] || {
        err "该入站没有普通数字端口，请使用高级 JSON 编辑。"
        return 1
      }
      port="$(ask_port "新监听端口" "$old_port")"
      if [[ "$port" == "$old_port" ]]; then
        info "端口没有变化。"
        return
      fi
      warn_port "$port" || return
      json="$(jq --arg tag "$tag" --argjson port "$port" '
        .inbounds |= map(if .tag == $tag then .port = $port else . end)
      ' "$file")"
      if write_inbound_candidate "$file" "$json" "已更新入站端口：$tag"; then
        transport="$(jq -r '.inbounds[0].streamSettings.method // "native"' "$file")"
        maybe_ufw_for_transport "$port" "$transport" "$protocol" "$tag"
        remove_managed_ufw_rules "$tag" "$old_port"
      fi
      ;;
    2)
      listen="$(jq -r '.inbounds[0].listen // empty' "$file")"
      listen="$(ask_default "新监听地址" "${listen:-0.0.0.0}")"
      if [[ "$listen" == "$(jq -r '.inbounds[0].listen // empty' "$file")" ]]; then
        info "监听地址没有变化。"
        return
      fi
      if [[ "$protocol" == "socks" || "$protocol" == "http" ]] && \
         [[ "$listen" != "127.0.0.1" && "$listen" != "::1" ]]; then
        warn "$protocol 入站本身不加密，暴露公网会有明显风险。"
        confirm "确认使用非本机监听地址？" || return
      fi
      json="$(jq --arg tag "$tag" --arg listen "$listen" '
        .inbounds |= map(if .tag == $tag then .listen = $listen else . end)
      ' "$file")"
      write_inbound_candidate "$file" "$json" "已更新入站监听地址：$tag"
      ;;
    3) edit_inbound_json "$file" "$tag" ;;
    0) return ;;
    *) err "无效选择。"; return 1 ;;
  esac
}

inbound_supports_user_management() {
  case "$1" in
    vless|vmess|trojan|shadowsocks|hysteria|socks|http|wireguard) return 0 ;;
    *) return 1 ;;
  esac
}

mask_credential() {
  local value="$1" length
  length="${#value}"
  if (( length <= 8 )); then
    printf '********'
  else
    printf '%s…%s' "${value:0:4}" "${value: -4}"
  fi
}

list_inbound_users_file() {
  local file="$1" reveal="${2:-0}" protocol count i email credential flow method
  local tag profile addresses
  protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
  if [[ "$protocol" == "wireguard" ]]; then
    tag="$(jq -r '.inbounds[0].tag' "$file")"
    count="$(jq -r '(.inbounds[0].settings.peers // []) | length' "$file")"
    printf '\n%-6s %-24s %-34s %-28s %-12s\n' \
      "INDEX" "NAME" "CLIENT PUBLIC KEY" "CLIENT ADDRESS" "PROFILE"
    printf '%-6s %-24s %-34s %-28s %-12s\n' \
      "------" "------------------------" "----------------------------------" \
      "----------------------------" "------------"
    for ((i = 0; i < count; i++)); do
      credential="$(jq -r --argjson i "$i" '.inbounds[0].settings.peers[$i].publicKey' "$file")"
      addresses="$(jq -r --argjson i "$i" '
        .inbounds[0].settings.peers[$i].allowedIPs | join(",")
      ' "$file")"
      email="$(wireguard_peer_label "$tag" "$credential" "$((i + 1))")"
      profile="$(wireguard_profile_path "$tag" "$credential")"
      if [[ -r "$profile" ]] && jq -e '.privateKey | length > 0' "$profile" >/dev/null 2>&1; then
        flow="可导出"
      else
        flow="仅公钥"
      fi
      (( reveal == 1 )) || credential="$(mask_credential "$credential")"
      printf '%-6s %-24s %-34s %-28s %-12s\n' \
        "$((i + 1))" "$email" "$credential" "$addresses" "$flow"
    done
    echo
    return 0
  fi
  count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"

  if [[ "$protocol" == "shadowsocks" ]] && (( count > 0 )); then
    method="$(jq -r '.inbounds[0].settings.method // "-"' "$file")"
    if [[ "$method" == 2022-* ]]; then
      credential="$(jq -r '.inbounds[0].settings.password // empty' "$file")"
      (( reveal == 1 )) || credential="$(mask_credential "$credential")"
      printf '\n服务器主 PSK : %s（不是用户，不能单独生成多用户链接）\n' "$credential"
      printf '客户端密码格式: ServerPassword:UserPassword\n'
    else
      printf '\n多用户模式：顶层默认密码不会用于客户端认证。\n'
    fi
  fi

  printf "\n%-6s %-28s %-28s %-22s\n" "INDEX" "NAME / EMAIL" "CREDENTIAL" "FLOW / METHOD"
  printf "%-6s %-28s %-28s %-22s\n" "------" "----------------------------" "----------------------------" "----------------------"

  if [[ "$protocol" == "shadowsocks" ]] && (( count == 0 )); then
    email="$(jq -r '.inbounds[0].settings.email // "default"' "$file")"
    credential="$(jq -r '.inbounds[0].settings.password // empty' "$file")"
    method="$(jq -r '.inbounds[0].settings.method // "-"' "$file")"
    (( reveal == 1 )) || credential="$(mask_credential "$credential")"
    printf "%-6s %-28s %-28s %-22s\n" "0" "$email" "$credential" "$method"
  fi

  for ((i = 0; i < count; i++)); do
    email="$(jq -r --argjson i "$i" '
      .inbounds[0].settings.users[$i] |
      (.email // .user // ("user-" + (($i + 1) | tostring)))
    ' "$file")"
    credential="$(jq -r --argjson i "$i" '
      .inbounds[0].settings.users[$i] |
      (.id // .password // .auth // .pass // empty)
    ' "$file")"
    flow="$(jq -r --argjson i "$i" '
      .inbounds[0].settings.users[$i] |
      (.flow // .method // "-")
    ' "$file")"
    (( reveal == 1 )) || credential="$(mask_credential "$credential")"
    printf "%-6s %-28s %-28s %-22s\n" "$((i + 1))" "$email" "$credential" "$flow"
  done
  echo
}

list_inbound_users() {
  local tag file protocol reveal=0
  tag="$(choose_inbound_tag "选择要查看用户的入站" "${1:-}")" || return 1
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到 Tag：$tag"; return; }
  protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
  inbound_supports_user_management "$protocol" || {
    err "$protocol 入站不支持此用户管理器，请使用高级 JSON 编辑。"
    return 1
  }
  if confirm "显示完整凭据？"; then
    reveal=1
    warn "请勿截图、录屏或把凭据粘贴到公开位置。"
  fi
  echo "配置文件：$file"
  list_inbound_users_file "$file" "$reveal"
}

generate_shadowsocks_user_secret() {
  generate_shadowsocks_secret "$1"
}

inbound_user_label_exists() {
  local file="$1" label="$2" ignore_index="${3:--1}"
  jq -e --arg label "$label" --argjson ignore "$ignore_index" '
    (.inbounds[0].settings.users // [])
    | to_entries[]?
    | select(.key != $ignore)
    | .value
    | select((.email // .user // "") == $label)
  ' "$file" >/dev/null 2>&1
}

add_wireguard_peer() {
  local tag="$1" file="$2" count mode label addresses private public endpoint dns routes
  local keepalive server_public json listen
  count="$(jq -r '(.inbounds[0].settings.peers // []) | length' "$file")"
  mode="$(ask_default "客户端密钥：1 自动生成 / 2 导入已有客户端 PublicKey" "1")"
  label="$(ask_default "客户端名称" "${tag}-client$((count + 1))")"
  if wireguard_peer_label_exists "$tag" "$label"; then
    err "WireGuard 客户端名称已存在：$label"
    return 1
  fi
  addresses="$(ask_wireguard_cidrs "客户端隧道地址/CIDR" \
    "$(wireguard_next_client_address "$file")")" || return 1
  wireguard_peer_addresses_available "$file" "$addresses" || return 1
  private=""
  endpoint=""
  dns=""
  routes="$(wireguard_default_client_routes "$addresses")"
  keepalive=0
  server_public="$(wireguard_server_public_key "$file")" || {
    err "无法根据服务端私钥推导 WireGuard 服务端公钥。"
    return 1
  }
  case "$mode" in
    1)
      private="$(wg genkey)"
      public="$(printf '%s' "$private" | wg pubkey)"
      listen="$(jq -r '.inbounds[0].listen // empty' "$file")"
      case "$listen" in
        0.0.0.0|::|'') endpoint="$(ask_required "客户端连接的服务器域名/IP")" ;;
        *) endpoint="$(ask_default "客户端连接的服务器域名/IP" "$listen")" ;;
      esac
      dns="$(ask_default "客户端 DNS（留空不写入）" "1.1.1.1")"
      routes="$(ask_wireguard_cidrs "客户端代理网段 AllowedIPs" "$routes")"
      keepalive="$(ask_wireguard_keepalive "PersistentKeepalive 秒数（NAT 推荐 25）" "25")"
      ;;
    2) public="$(ask_wireguard_key "已有客户端 WireGuard PublicKey")" ;;
    *) err "无效的客户端密钥模式。"; return 1 ;;
  esac
  if jq -e --arg public "$public" '
    .inbounds[0].settings.peers[]? | select(.publicKey == $public)
  ' "$file" >/dev/null 2>&1; then
    err "WireGuard 客户端公钥已存在。"
    return 1
  fi
  json="$(jq --arg public "$public" --argjson addresses "$(csv_to_json_array "$addresses")" '
    .inbounds[0].settings.peers = ((.inbounds[0].settings.peers // []) +
      [{publicKey:$public,allowedIPs:$addresses}])
  ' "$file")"
  write_inbound_candidate "$file" "$json" "已向 WireGuard 入站 $tag 添加客户端：$label" || return 1
  wireguard_save_profile "$tag" "$label" "$public" "$private" "$addresses" \
    "$endpoint" "$dns" "$routes" "$keepalive" "$server_public" || {
    warn "Peer 已添加，但 root-only 客户端配置保存失败。"
    return 1
  }
  [[ -z "$private" ]] || info '客户端配置已保存；可在分享配置与二维码中按 INDEX 导出。'
}

edit_wireguard_peer() {
  local tag="$1" file="$2" count index array_index choice public profile label value json tmp
  count="$(jq -r '(.inbounds[0].settings.peers // []) | length' "$file")"
  list_inbound_users_file "$file" 0
  index="$(ask_default "客户端 INDEX" "1")"
  [[ "$index" =~ ^[0-9]+$ ]] && (( 10#$index >= 1 && 10#$index <= count )) || {
    err "WireGuard 客户端 INDEX 不存在。"
    return 1
  }
  array_index=$((10#$index - 1))
  public="$(jq -r --argjson index "$array_index" '
    .inbounds[0].settings.peers[$index].publicKey
  ' "$file")"
  profile="$(wireguard_profile_path "$tag" "$public")"
  echo "1) 修改客户端名称"
  echo "2) 修改客户端隧道地址/CIDR"
  read -r -p "请选择: " choice || true
  case "$choice" in
    1)
      label="$(wireguard_peer_label "$tag" "$public" "$index")"
      value="$(ask_default "新客户端名称" "$label")"
      if wireguard_peer_label_exists "$tag" "$value" "$profile"; then
        err "WireGuard 客户端名称已存在：$value"
        return 1
      fi
      if [[ ! -r "$profile" ]]; then
        wireguard_save_profile "$tag" "$value" "$public" "" \
          "$(jq -r --argjson i "$array_index" '
            .inbounds[0].settings.peers[$i].allowedIPs | join(",")
          ' "$file")" "" "" "0.0.0.0/0" 0 "" || return 1
      else
        tmp="$(mktemp "$(wireguard_profile_directory "$tag")/.peer.XXXXXX")"
        chmod 600 "$tmp"
        jq --arg label "$value" '.label = $label' "$profile" >"$tmp" || {
          rm -f "$tmp"
          return 1
        }
        mv "$tmp" "$profile"
        chmod 600 "$profile"
      fi
      ok "已更新 WireGuard 客户端名称：$value"
      ;;
    2)
      value="$(jq -r --argjson i "$array_index" '
        .inbounds[0].settings.peers[$i].allowedIPs | join(",")
      ' "$file")"
      value="$(ask_wireguard_cidrs "新客户端隧道地址/CIDR" "$value")"
      wireguard_peer_addresses_available "$file" "$value" "$array_index" || return 1
      json="$(jq --argjson i "$array_index" --argjson addresses "$(csv_to_json_array "$value")" '
        .inbounds[0].settings.peers[$i].allowedIPs = $addresses
      ' "$file")"
      write_inbound_candidate "$file" "$json" \
        "已更新 WireGuard 入站 $tag 的客户端 $index 地址" || return 1
      if [[ -r "$profile" ]]; then
        tmp="$(mktemp "$(wireguard_profile_directory "$tag")/.peer.XXXXXX")"
        chmod 600 "$tmp"
        jq --arg address "$value" '.address = $address' "$profile" >"$tmp" || {
          rm -f "$tmp"
          return 1
        }
        mv "$tmp" "$profile"
        chmod 600 "$profile"
      fi
      ;;
    *) err "无效选择。"; return 1 ;;
  esac
}

delete_wireguard_peer() {
  local tag="$1" file="$2" count index array_index public profile json
  count="$(jq -r '(.inbounds[0].settings.peers // []) | length' "$file")"
  (( count > 1 )) || {
    err "拒绝删除最后一个 WireGuard 客户端；请先添加替代客户端或删除整个入站。"
    return 1
  }
  list_inbound_users_file "$file" 0
  index="$(ask_default "要删除的客户端 INDEX" "1")"
  [[ "$index" =~ ^[0-9]+$ ]] && (( 10#$index >= 1 && 10#$index <= count )) || {
    err "WireGuard 客户端 INDEX 不存在。"
    return 1
  }
  array_index=$((10#$index - 1))
  public="$(jq -r --argjson index "$array_index" '
    .inbounds[0].settings.peers[$index].publicKey
  ' "$file")"
  profile="$(wireguard_profile_path "$tag" "$public")"
  json="$(jq --argjson index "$array_index" '
    .inbounds[0].settings.peers |= del(.[$index])
  ' "$file")"
  write_inbound_candidate "$file" "$json" \
    "已删除 WireGuard 入站 $tag 的客户端 $index" || return 1
  rm -f "$profile"
}

add_inbound_user() {
  need_xray || return
  local tag file protocol count label credential flow method json username
  tag="$(choose_inbound_tag "选择要添加用户的入站" "${1:-}")" || return 1
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到 Tag：$tag"; return; }
  protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
  inbound_supports_user_management "$protocol" || {
    err "$protocol 入站不支持此用户管理器。"
    return 1
  }
  if [[ "$protocol" == "wireguard" ]]; then
    add_wireguard_peer "$tag" "$file"
    return
  fi
  count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"

  if [[ "$protocol" == "shadowsocks" ]]; then
    method="$(jq -r '.inbounds[0].settings.method // empty' "$file")"
    if [[ "$method" == 2022-* && "$method" != 2022-blake3-aes-128-gcm &&
          "$method" != 2022-blake3-aes-256-gcm ]]; then
      err "$method 当前只支持单用户；Xray 的 SS2022 多用户仅支持 AES-128/AES-256。"
      return 1
    fi
    if (( count == 0 )); then
      warn "添加第一个用户会将 Shadowsocks 从单用户切换到多用户，原单用户链接将失效。"
      confirm "确认切换到多用户模式？" || return 1
    fi
  fi

  case "$protocol" in
    vless|vmess|trojan|hysteria|shadowsocks)
      label="$(ask_default "用户备注/email（需唯一）" "${tag}-user$((count + 1))@xray.local")"
      inbound_user_label_exists "$file" "$label" && {
        err "用户备注/email 已存在：$label"
        return 1
      }
      ;;
  esac

  case "$protocol" in
    vless)
      credential="$(ask_default "UUID" "$(generate_uuid)")"
      flow="$(jq -r '.inbounds[0].settings.users[0].flow // .inbounds[0].settings.flow // ""' "$file")"
      flow="$(ask_default "Flow（可留空）" "$flow")"
      json="$(jq --arg id "$credential" --arg email "$label" --arg flow "$flow" '
        .inbounds[0].settings.users = ((.inbounds[0].settings.users // []) +
          [{id:$id,level:0,email:$email,flow:$flow}])
      ' "$file")"
      ;;
    vmess)
      credential="$(ask_default "UUID / ID" "$(generate_uuid)")"
      json="$(jq --arg id "$credential" --arg email "$label" '
        .inbounds[0].settings.users = ((.inbounds[0].settings.users // []) +
          [{id:$id,level:0,email:$email}])
      ' "$file")"
      ;;
    trojan)
      credential="$(ask_default "Trojan 密码" "$(random_secret)")"
      json="$(jq --arg password "$credential" --arg email "$label" '
        .inbounds[0].settings.users = ((.inbounds[0].settings.users // []) +
          [{password:$password,level:0,email:$email}])
      ' "$file")"
      ;;
    hysteria)
      credential="$(ask_default "Hysteria2 auth" "$(random_secret)")"
      json="$(jq --arg auth "$credential" --arg email "$label" '
        .inbounds[0].settings.users = ((.inbounds[0].settings.users // []) +
          [{auth:$auth,level:0,email:$email}])
      ' "$file")"
      ;;
    shadowsocks)
      credential="$(ask_default "用户密码/PSK" "$(generate_shadowsocks_user_secret "$method")")"
      if [[ "$method" == 2022-* ]]; then
        json="$(jq --arg password "$credential" --arg email "$label" '
          .inbounds[0].settings.users = ((.inbounds[0].settings.users // []) +
            [{password:$password,level:0,email:$email}])
        ' "$file")"
      else
        json="$(jq --arg method "$method" --arg password "$credential" --arg email "$label" '
          .inbounds[0].settings.users = ((.inbounds[0].settings.users // []) +
            [{method:$method,password:$password,level:0,email:$email}])
        ' "$file")"
      fi
      ;;
    socks|http)
      username="$(ask_default "用户名" "user$((count + 1))")"
      inbound_user_label_exists "$file" "$username" && {
        err "用户名已存在：$username"
        return 1
      }
      credential="$(ask_default "密码" "$(random_secret)")"
      json="$(jq --arg user "$username" --arg pass "$credential" '
        .inbounds[0].settings.users = ((.inbounds[0].settings.users // []) +
          [{user:$user,pass:$pass}]) |
        (if .inbounds[0].protocol == "socks" then .inbounds[0].settings.auth = "password" else . end)
      ' "$file")"
      label="$username"
      ;;
  esac

  write_inbound_candidate "$file" "$json" "已向入站 $tag 添加用户：$label"
}

edit_inbound_user() {
  need_xray || return
  local tag file protocol count index array_index c current value json method
  tag="$(choose_inbound_tag "选择要编辑用户的入站" "${1:-}")" || return 1
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到 Tag：$tag"; return; }
  protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
  inbound_supports_user_management "$protocol" || { err "$protocol 不支持此用户管理器。"; return 1; }
  if [[ "$protocol" == "wireguard" ]]; then
    edit_wireguard_peer "$tag" "$file"
    return
  fi
  count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"
  list_inbound_users_file "$file" 0
  if [[ "$protocol" == "shadowsocks" ]] && (( count > 0 )); then
    method="$(jq -r '.inbounds[0].settings.method // empty' "$file")"
    [[ "$method" != 2022-* ]] || info "输入 0 可单独修改服务器主 PSK；它不是可分享用户。"
  fi
  index="$(ask_default "用户 INDEX" "1")"
  [[ "$index" =~ ^[0-9]+$ ]] || { err "INDEX 必须是数字。"; return 1; }

  if [[ "$protocol" == "shadowsocks" && "$index" == "0" ]]; then
    method="$(jq -r '.inbounds[0].settings.method // empty' "$file")"
    if (( count > 0 )); then
      [[ "$method" == 2022-* ]] || {
        err "旧版 Shadowsocks 多用户模式不使用顶层默认密码。"
        return 1
      }
      echo "1) 修改服务器主 PSK（将使全部现有链接失效）"
    else
      echo "1) 修改默认密码/PSK"
      echo "2) 修改默认 email"
    fi
    read -r -p "请选择: " c || true
    case "$c" in
      1)
        current="$(jq -r '.inbounds[0].settings.password' "$file")"
        if (( count > 0 )); then
          warn "修改 Shadowsocks 主密码会同时使全部 SS2022 多用户分享链接失效。"
        fi
        value="$(ask_default "新密码/PSK" "$current")"
        json="$(jq --arg value "$value" '.inbounds[0].settings.password = $value' "$file")"
        ;;
      2)
        (( count == 0 )) || { err "多用户模式没有独立的默认用户 email。"; return 1; }
        current="$(jq -r '.inbounds[0].settings.email // "default"' "$file")"
        value="$(ask_default "新 email" "$current")"
        json="$(jq --arg value "$value" '.inbounds[0].settings.email = $value' "$file")"
        ;;
      *) err "无效选择。"; return 1 ;;
    esac
  else
    (( index >= 1 && index <= count )) || { err "用户 INDEX 不存在。"; return 1; }
    array_index=$((index - 1))
    case "$protocol" in
      vless)
        echo "1) 修改 UUID  2) 修改 email  3) 修改 Flow"
        read -r -p "请选择: " c || true
        case "$c" in
          1) current="$(jq -r --argjson i "$array_index" '.inbounds[0].settings.users[$i].id' "$file")";
             value="$(ask_default "新 UUID" "$current")";
             json="$(jq --argjson i "$array_index" --arg value "$value" '.inbounds[0].settings.users[$i].id=$value' "$file")" ;;
          2) current="$(jq -r --argjson i "$array_index" '.inbounds[0].settings.users[$i].email // ""' "$file")";
             value="$(ask_default "新 email" "$current")";
             inbound_user_label_exists "$file" "$value" "$array_index" && { err "email 已存在。"; return 1; };
             json="$(jq --argjson i "$array_index" --arg value "$value" '.inbounds[0].settings.users[$i].email=$value' "$file")" ;;
          3) current="$(jq -r --argjson i "$array_index" '.inbounds[0].settings.users[$i].flow // ""' "$file")";
             value="$(ask_default "新 Flow（可留空）" "$current")";
             json="$(jq --argjson i "$array_index" --arg value "$value" '.inbounds[0].settings.users[$i].flow=$value' "$file")" ;;
          *) err "无效选择。"; return 1 ;;
        esac
        ;;
      vmess|trojan|hysteria|shadowsocks)
        echo "1) 修改凭据  2) 修改 email"
        read -r -p "请选择: " c || true
        if [[ "$c" == "1" ]]; then
          current="$(jq -r --argjson i "$array_index" '
            .inbounds[0].settings.users[$i] | (.id // .password // .auth // empty)
          ' "$file")"
          value="$(ask_default "新凭据" "$current")"
          case "$protocol" in
            vmess) json="$(jq --argjson i "$array_index" --arg value "$value" '.inbounds[0].settings.users[$i].id=$value' "$file")" ;;
            trojan|shadowsocks) json="$(jq --argjson i "$array_index" --arg value "$value" '.inbounds[0].settings.users[$i].password=$value' "$file")" ;;
            hysteria) json="$(jq --argjson i "$array_index" --arg value "$value" '.inbounds[0].settings.users[$i].auth=$value' "$file")" ;;
          esac
        elif [[ "$c" == "2" ]]; then
          current="$(jq -r --argjson i "$array_index" '.inbounds[0].settings.users[$i].email // ""' "$file")"
          value="$(ask_default "新 email" "$current")"
          inbound_user_label_exists "$file" "$value" "$array_index" && { err "email 已存在。"; return 1; }
          json="$(jq --argjson i "$array_index" --arg value "$value" '.inbounds[0].settings.users[$i].email=$value' "$file")"
        else
          err "无效选择。"; return 1
        fi
        ;;
      socks|http)
        echo "1) 修改用户名  2) 修改密码"
        read -r -p "请选择: " c || true
        if [[ "$c" == "1" ]]; then
          current="$(jq -r --argjson i "$array_index" '.inbounds[0].settings.users[$i].user' "$file")"
          value="$(ask_default "新用户名" "$current")"
          inbound_user_label_exists "$file" "$value" "$array_index" && { err "用户名已存在。"; return 1; }
          json="$(jq --argjson i "$array_index" --arg value "$value" '.inbounds[0].settings.users[$i].user=$value' "$file")"
        elif [[ "$c" == "2" ]]; then
          current="$(jq -r --argjson i "$array_index" '.inbounds[0].settings.users[$i].pass' "$file")"
          value="$(ask_default "新密码" "$current")"
          json="$(jq --argjson i "$array_index" --arg value "$value" '.inbounds[0].settings.users[$i].pass=$value' "$file")"
        else
          err "无效选择。"; return 1
        fi
        ;;
    esac
  fi
  write_inbound_candidate "$file" "$json" "已更新入站 $tag 的用户 $index"
}

delete_inbound_user() {
  need_xray || return
  local tag file protocol count index array_index json
  tag="$(choose_inbound_tag "选择要删除用户的入站" "${1:-}")" || return 1
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到 Tag：$tag"; return; }
  protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
  inbound_supports_user_management "$protocol" || { err "$protocol 不支持此用户管理器。"; return 1; }
  if [[ "$protocol" == "wireguard" ]]; then
    delete_wireguard_peer "$tag" "$file"
    return
  fi
  count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"
  list_inbound_users_file "$file" 0
  index="$(ask_default "要删除的用户 INDEX" "1")"
  [[ "$index" =~ ^[0-9]+$ ]] || { err "INDEX 必须是数字。"; return 1; }
  if [[ "$protocol" == "shadowsocks" && "$index" == "0" ]]; then
    err "Shadowsocks 默认主密码不能删除；可以修改，或删除整个入站。"
    return 1
  fi
  (( index >= 1 && index <= count )) || { err "用户 INDEX 不存在。"; return 1; }
  if [[ "$protocol" != "shadowsocks" ]] && (( count <= 1 )); then
    err "拒绝删除最后一个用户；请添加替代用户，或删除整个入站。"
    return 1
  fi
  if [[ "$protocol" == "shadowsocks" ]] && (( count == 1 )); then
    warn "删除最后一个用户会恢复 Shadowsocks 单用户模式，现有多用户链接将失效。"
    confirm "确认恢复单用户模式？" || return 1
  fi
  array_index=$((index - 1))
  json="$(jq --argjson i "$array_index" '
    .inbounds[0].settings.users |= del(.[$i]) |
    if .inbounds[0].protocol == "shadowsocks" and
       ((.inbounds[0].settings.users // []) | length) == 0
    then del(.inbounds[0].settings.users)
    else . end
  ' "$file")"
  write_inbound_candidate "$file" "$json" "已删除入站 $tag 的用户 $index"
}

inbound_user_management_menu() {
  local selected_tag="${1:-}"
  while true; do
    clear || true
    echo "========== 入站用户管理 =========="
    [[ -z "$selected_tag" ]] || echo "当前入站：$selected_tag"
    echo "1) 查看用户"
    echo "2) 添加用户"
    echo "3) 编辑用户"
    echo "4) 删除用户"
    echo "5) 设置用户流量配额 / 到期时间"
    echo "6) 禁用 / 重新启用用户"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) list_inbound_users "$selected_tag"; pause ;;
      2) add_inbound_user "$selected_tag"; pause ;;
      3) edit_inbound_user "$selected_tag"; pause ;;
      4) delete_inbound_user "$selected_tag"; pause ;;
      5) interactive_set_user_limit "$selected_tag" || true; pause ;;
      6) interactive_toggle_user_disabled "$selected_tag" || true; pause ;;
      0) return ;;
    esac
  done
}

urlencode() {
  jq -rn --arg value "$1" '$value | @uri'
}

base64_urlsafe() {
  base64 | tr -d '\n=' | tr '+/' '-_'
}

uri_host() {
  local host="$1"
  if [[ "$host" == *:* && "$host" != \[*\] ]]; then
    printf '[%s]' "$host"
  else
    printf '%s' "$host"
  fi
}

SHARE_QUERY=""
query_add() {
  local key="$1" value="$2" encoded
  [[ -n "$value" ]] || return 0
  encoded="$(urlencode "$value")"
  if [[ -n "$SHARE_QUERY" ]]; then
    SHARE_QUERY+="&"
  fi
  SHARE_QUERY+="${key}=${encoded}"
}

link_transport_name() {
  case "$1" in
    raw|'') printf 'tcp' ;;
    websocket) printf 'ws' ;;
    mkcp) printf 'kcp' ;;
    *) printf '%s' "$1" ;;
  esac
}

reality_public_from_file() {
  local file="$1" private out public
  private="$(jq -r '.inbounds[0].streamSettings.realitySettings.privateKey // empty' "$file")"
  [[ -n "$private" && -x "$XRAY_BIN" ]] || return 1
  out="$("$XRAY_BIN" x25519 -i "$private" 2>/dev/null || true)"
  public="$(printf '%s\n' "$out" | awk -F': *' 'tolower($1) ~ /(password|public)/ {print $2; exit}')"
  [[ -n "$public" ]] || return 1
  printf '%s' "$public"
}

add_stream_link_parameters() {
  local file="$1" method type security sni alpn path host service mode mtu public sid
  method="$(jq -r '.inbounds[0].streamSettings.method // "raw"' "$file")"
  type="$(link_transport_name "$method")"
  security="$(jq -r '.inbounds[0].streamSettings.security // "none"' "$file")"
  query_add "type" "$type"
  query_add "security" "$security"

  case "$method" in
    xhttp)
      path="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path // empty' "$file")"
      host="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.host // empty' "$file")"
      mode="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.mode // empty' "$file")"
      query_add "path" "$path"; query_add "host" "$host"; query_add "mode" "$mode"
      path="$(jq -c '.inbounds[0].streamSettings.xhttpSettings.extra // empty' "$file")"
      query_add "extra" "$path"
      ;;
    grpc)
      service="$(jq -r '.inbounds[0].streamSettings.grpcSettings.serviceName // empty' "$file")"
      mode="$(jq -r '.inbounds[0].streamSettings.grpcSettings.mode // empty' "$file")"
      host="$(jq -r '.inbounds[0].streamSettings.grpcSettings.authority // empty' "$file")"
      query_add "serviceName" "$service"; query_add "mode" "$mode"; query_add "authority" "$host"
      ;;
    websocket)
      path="$(jq -r '.inbounds[0].streamSettings.wsSettings.path // empty' "$file")"
      host="$(jq -r '.inbounds[0].streamSettings.wsSettings.host // empty' "$file")"
      query_add "path" "$path"; query_add "host" "$host"
      ;;
    httpupgrade)
      path="$(jq -r '.inbounds[0].streamSettings.httpupgradeSettings.path // empty' "$file")"
      host="$(jq -r '.inbounds[0].streamSettings.httpupgradeSettings.host // empty' "$file")"
      query_add "path" "$path"; query_add "host" "$host"
      ;;
    mkcp)
      mtu="$(jq -r '.inbounds[0].streamSettings.kcpSettings.mtu // empty' "$file")"
      query_add "mtu" "$mtu"
      ;;
  esac

  case "$security" in
    tls)
      sni="$(jq -r '.inbounds[0].streamSettings.tlsSettings.serverName // empty' "$file")"
      alpn="$(jq -r '.inbounds[0].streamSettings.tlsSettings.alpn // [] | join(",")' "$file")"
      query_add "sni" "$sni"; query_add "alpn" "$alpn"
      ;;
    reality)
      sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0] // empty' "$file")"
      sid="$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0] // empty' "$file")"
      public="$(reality_public_from_file "$file" || true)"
      [[ -n "$public" ]] || {
        err "无法由 REALITY 私钥推导客户端 pbk/password，不能生成完整链接。"
        return 1
      }
      query_add "sni" "$sni"; query_add "fp" "chrome"; query_add "pbk" "$public"; query_add "sid" "$sid"
      ;;
  esac
}

SHARE_LINK=""
build_share_link() {
  local file="$1" user_index="$2" server_host="$3" remark="$4"
  local protocol port host index id password auth flow method master user_password user_method
  local tls sni path transport_host vmess_json username user_count
  protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
  port="$(jq -r '.inbounds[0].port // empty' "$file")"
  [[ "$port" =~ ^[0-9]+$ ]] || { err "该入站没有可分享的普通端口。"; return 1; }
  host="$(uri_host "$server_host")"
  [[ "$user_index" =~ ^[0-9]+$ ]] || return 1
  index=$((user_index - 1))
  SHARE_QUERY=""

  case "$protocol" in
    vless)
      id="$(jq -r --argjson i "$index" '.inbounds[0].settings.users[$i].id // empty' "$file")"
      flow="$(jq -r --argjson i "$index" '
        .inbounds[0] as $inbound |
        ($inbound.settings.users[$i].flow // $inbound.settings.flow // "")
      ' "$file")"
      [[ -n "$id" ]] || { err "用户 INDEX 不存在。"; return 1; }
      query_add "encryption" "none"
      query_add "flow" "$flow"
      add_stream_link_parameters "$file" || return 1
      SHARE_LINK="vless://$(urlencode "$id")@${host}:${port}?${SHARE_QUERY}#$(urlencode "$remark")"
      ;;
    vmess)
      id="$(jq -r --argjson i "$index" '.inbounds[0].settings.users[$i].id // empty' "$file")"
      [[ -n "$id" ]] || { err "用户 INDEX 不存在。"; return 1; }
      method="$(jq -r '.inbounds[0].streamSettings.method // "raw"' "$file")"
      method="$(link_transport_name "$method")"
      tls="$(jq -r '.inbounds[0].streamSettings.security // "none"' "$file")"
      [[ "$tls" == "none" ]] && tls=""
      sni="$(jq -r '.inbounds[0].streamSettings.tlsSettings.serverName // empty' "$file")"
      path="$(jq -r '
        .inbounds[0].streamSettings |
        (.xhttpSettings.path // .grpcSettings.serviceName // .wsSettings.path // .httpupgradeSettings.path // "")
      ' "$file")"
      transport_host="$(jq -r '
        .inbounds[0].streamSettings |
        (.xhttpSettings.host // .grpcSettings.authority // .wsSettings.host // .httpupgradeSettings.host // "")
      ' "$file")"
      vmess_json="$(jq -cn --arg ps "$remark" --arg add "$server_host" --arg port "$port" \
        --arg id "$id" --arg net "$method" --arg host "$transport_host" --arg path "$path" \
        --arg tls "$tls" --arg sni "$sni" '
        {v:"2",ps:$ps,add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:$net,
         type:"none",host:$host,path:$path,tls:$tls,sni:$sni}
      ')"
      SHARE_LINK="vmess://$(printf '%s' "$vmess_json" | base64 | tr -d '\n')"
      ;;
    trojan)
      password="$(jq -r --argjson i "$index" '.inbounds[0].settings.users[$i].password // empty' "$file")"
      [[ -n "$password" ]] || { err "用户 INDEX 不存在。"; return 1; }
      add_stream_link_parameters "$file" || return 1
      SHARE_LINK="trojan://$(urlencode "$password")@${host}:${port}?${SHARE_QUERY}#$(urlencode "$remark")"
      ;;
    shadowsocks)
      method="$(jq -r '.inbounds[0].settings.method // empty' "$file")"
      master="$(jq -r '.inbounds[0].settings.password // empty' "$file")"
      user_count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"
      if (( user_index == 0 )); then
        (( user_count == 0 )) || {
          err "多用户模式下服务器主密码不是独立用户，不能单独生成链接。"
          return 1
        }
        password="$master"
      else
        user_password="$(jq -r --argjson i "$index" '.inbounds[0].settings.users[$i].password // empty' "$file")"
        [[ -n "$user_password" ]] || { err "用户 INDEX 不存在。"; return 1; }
        user_method="$(jq -r --argjson i "$index" '.inbounds[0].settings.users[$i].method // empty' "$file")"
        if [[ "$method" == 2022-* ]]; then
          password="${master}:${user_password}"
        else
          password="$user_password"
          method="${user_method:-$method}"
        fi
      fi
      SHARE_LINK="ss://$(printf '%s' "${method}:${password}" | base64_urlsafe)@${host}:${port}#$(urlencode "$remark")"
      ;;
    hysteria)
      auth="$(jq -r --argjson i "$index" '.inbounds[0].settings.users[$i].auth // empty' "$file")"
      [[ -n "$auth" ]] || { err "用户 INDEX 不存在。"; return 1; }
      sni="$(jq -r '.inbounds[0].streamSettings.tlsSettings.serverName // empty' "$file")"
      query_add "sni" "$sni"
      SHARE_LINK="hysteria2://$(urlencode "$auth")@${host}:${port}?${SHARE_QUERY}#$(urlencode "$remark")"
      ;;
    socks|http)
      username="$(jq -r --argjson i "$index" '.inbounds[0].settings.users[$i].user // empty' "$file")"
      password="$(jq -r --argjson i "$index" '.inbounds[0].settings.users[$i].pass // empty' "$file")"
      [[ -n "$username" ]] || { err "用户 INDEX 不存在或该入站没有密码用户。"; return 1; }
      if [[ "$protocol" == "socks" ]]; then
        protocol="socks5"
      fi
      SHARE_LINK="${protocol}://$(urlencode "$username"):$(urlencode "$password")@${host}:${port}#$(urlencode "$remark")"
      ;;
    *)
      err "$protocol 暂无通用分享链接标准，请查看配置并手动配置客户端。"
      return 1
      ;;
  esac
}

ensure_qrencode() {
  command -v qrencode >/dev/null 2>&1 && return 0
  warn "终端二维码需要 qrencode。"
  confirm "现在安装 qrencode？" || return 1
  pkg_install_optional qrencode || return 1
  command -v qrencode >/dev/null 2>&1
}

show_wireguard_client_config() {
  local tag="$1" file="$2" count index config
  list_inbound_users_file "$file" 0
  count="$(jq -r '(.inbounds[0].settings.peers // []) | length' "$file")"
  index="$(ask_default "要导出的客户端 INDEX" "1")"
  [[ "$index" =~ ^[0-9]+$ ]] && (( 10#$index >= 1 && 10#$index <= count )) || {
    err "WireGuard 客户端 INDEX 不存在。"
    return 1
  }
  config="$(render_wireguard_client_config "$tag" "$((10#$index))")" || return 1
  warn "WireGuard 客户端配置与二维码包含客户端私钥；不要截图或发送到公开位置。"
  confirm "确认在终端显示完整客户端配置？" || return 1
  printf '\n%sWireGuard 客户端配置%s\n%s\n' "$C_BOLD" "$C_RESET" "$config"
  if confirm "在终端显示可供 WireGuard App 扫描的二维码？"; then
    if ensure_qrencode; then
      printf '\n'
      printf '%s\n' "$config" | qrencode -t ANSIUTF8
    else
      warn "未生成二维码，配置仍可复制保存为 .conf 导入。"
    fi
  fi
}

show_inbound_share_link() {
  local tag file protocol count user_index listen server_host remark default_index
  tag="$(choose_inbound_tag "选择要分享的入站" "${1:-}")" || return 1
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到 Tag：$tag"; return; }
  protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
  if [[ "$protocol" == "wireguard" ]]; then
    show_wireguard_client_config "$tag" "$file"
    return
  fi
  inbound_supports_user_management "$protocol" || {
    err "$protocol 暂无通用分享链接。"
    return 1
  }
  list_inbound_users_file "$file" 0
  count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"
  default_index=1
  if [[ "$protocol" == "shadowsocks" ]] && (( count == 0 )); then
    default_index=0
  fi
  user_index="$(ask_default "要分享的用户 INDEX" "$default_index")"
  [[ "$user_index" =~ ^[0-9]+$ ]] || { err "INDEX 必须是数字。"; return 1; }
  if [[ "$protocol" == "shadowsocks" ]]; then
    if (( count == 0 )); then
      (( user_index == 0 )) || { err "单用户 Shadowsocks 请选择 INDEX 0。"; return 1; }
    else
      (( user_index >= 1 && user_index <= count )) || {
        err "多用户 Shadowsocks 请选择实际用户 INDEX 1-$count；主 PSK 不是用户。"
        return 1
      }
    fi
  else
    (( user_index >= 1 && user_index <= count )) || { err "用户 INDEX 不存在。"; return 1; }
  fi

  listen="$(jq -r '.inbounds[0].listen // empty' "$file")"
  case "$listen" in 0.0.0.0|::|'') listen="" ;; esac
  if [[ -n "$listen" ]]; then
    server_host="$(ask_default "客户端连接域名/IP（不加方括号）" "$listen")"
  else
    server_host="$(ask_required "客户端连接域名/IP（不加方括号）")"
  fi
  remark="$(ask_default "节点名称" "$tag")"

  warn "分享链接和二维码包含完整认证凭据，任何拿到的人都可以使用该节点。"
  confirm "确认在终端显示完整链接？" || return
  build_share_link "$file" "$user_index" "$server_host" "$remark" || return
  echo
  printf "${C_BOLD}分享链接${C_RESET}\n%s\n" "$SHARE_LINK"
  if confirm "在终端显示二维码？"; then
    if ensure_qrencode; then
      echo
      qrencode -t ANSIUTF8 "$SHARE_LINK"
    else
      warn "未生成二维码，链接仍可复制导入。"
    fi
  fi
}

delete_inbound() {
  need_xray || return
  local requested="${1:-}" tag file backup tmp old_port
  tag="$(choose_inbound_tag "选择要删除的入站" "$requested")" || return 1
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到 Tag：$tag"; return; }
  old_port="$(jq -r '.inbounds[0].port // empty' "$file")"

  confirm "确认删除 $tag？" || return
  backup="$(backup_now)"
  tmp="$(mktemp)"
  rm -f "$tmp"
  mv "$file" "$tmp"

  if test_config && service_restart; then
    rm -f "$tmp"
    ok "已删除：$tag"
    info "备份：$backup"
    if [[ -d "$(wireguard_profile_directory "$tag")" ]]; then
      rm -rf "$(wireguard_profile_directory "$tag")"
      info "已清理对应 WireGuard 客户端私钥和配置资料。"
    fi
    [[ "$old_port" =~ ^[0-9]+$ ]] && remove_managed_ufw_rules "$tag" "$old_port"
    if ! remove_managed_route_tag "forward-$(sanitize_tag "$tag")"; then
      warn "入站已删除，但对应的自动路由清理失败，请在路由菜单中检查。"
    fi
  else
    err "删除后配置/服务异常，正在回滚。"
    mv "$tmp" "$file"
    service_restart || true
  fi
}

validate_shadowsocks_2022_secret() {
  local method="$1" secret="$2" expected decoded
  case "$method" in
    2022-blake3-aes-128-gcm) expected=16 ;;
    2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) expected=32 ;;
    *) return 0 ;;
  esac
  decoded="$(printf '%s' "$secret" | base64 --decode 2>/dev/null |
    wc -c | tr -d '[:space:]')" || return 1
  [[ "$decoded" == "$expected" ]]
}

diagnose_inbound() {
  local tag file inbound protocol port listen method count credential network status item
  local failures=0 warnings=0 index sync cert outbound
  tag="$(choose_inbound_tag "选择要诊断的入站" "${1:-}" any)" || return 1
  file="$(find_any_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到入站：$tag"; return 1; }
  inbound="$(jq -ce --arg tag "$tag" 'first(.inbounds[]? | select(.tag == $tag))' "$file")"
  protocol="$(jq -r '.protocol // ""' <<<"$inbound")"
  port="$(jq -r '.port // ""' <<<"$inbound")"
  listen="$(jq -r '.listen // ""' <<<"$inbound")"
  network="$(inbound_networks "$file" "$tag")"

  echo
  printf "${C_BOLD}入站诊断：%s${C_RESET}\n" "$tag"
  if test_config >/dev/null 2>&1; then
    ok "完整 Xray 配置测试通过。"
  else
    err "完整 Xray 配置测试失败。"
    failures=$((failures + 1))
  fi

  case "$INIT_SYS" in
    systemd)
      if systemctl is-active --quiet xray 2>/dev/null; then
        ok "Xray systemd 服务正在运行。"
      else
        warn "Xray systemd 服务未处于 active 状态。"
        warnings=$((warnings + 1))
      fi
      ;;
    openrc)
      if rc-service xray status >/dev/null 2>&1; then
        ok "Xray OpenRC 服务正在运行。"
      else
        warn "Xray OpenRC 服务未处于运行状态。"
        warnings=$((warnings + 1))
      fi
      ;;
  esac

  if [[ "$port" =~ ^[0-9]+$ ]]; then
    if port_in_use "$port"; then
      ok "监听端口 $port 已被监听。"
    else
      warn "监听端口 $port 当前未检测到监听。"
      warnings=$((warnings + 1))
    fi
  fi

  if [[ "$protocol" == "shadowsocks" ]]; then
    method="$(jq -r '.settings.method // ""' <<<"$inbound")"
    count="$(jq -r '(.settings.users // []) | length' <<<"$inbound")"
    if [[ "$method" == 2022-* ]]; then
      credential="$(jq -r '.settings.password // ""' <<<"$inbound")"
      if validate_shadowsocks_2022_secret "$method" "$credential"; then
        ok "SS2022 服务器 PSK 的 Base64 和密钥长度正常。"
      else
        err "SS2022 服务器 PSK 不是与 $method 匹配的有效 Base64 密钥。"
        failures=$((failures + 1))
      fi
      if (( count > 0 )) && [[ "$method" != 2022-blake3-aes-128-gcm &&
                                "$method" != 2022-blake3-aes-256-gcm ]]; then
        err "$method 不支持 Xray SS2022 多用户模式。"
        failures=$((failures + 1))
      fi
      for ((index = 0; index < count; index++)); do
        credential="$(jq -r --argjson index "$index" '
          .settings.users[$index].password // ""' <<<"$inbound")"
        if ! validate_shadowsocks_2022_secret "$method" "$credential"; then
          err "SS2022 用户 $((index + 1)) 的 PSK 长度或 Base64 编码无效。"
          failures=$((failures + 1))
        fi
      done
    fi
  fi

  if [[ "$protocol" == "wireguard" ]]; then
    credential="$(jq -r '.settings.secretKey // empty' <<<"$inbound")"
    if validate_wireguard_key "$credential"; then
      ok "WireGuard 服务端私钥的 Base64 和长度正常。"
    else
      err "WireGuard 服务端私钥不是有效的 Base64 32 字节密钥。"
      failures=$((failures + 1))
    fi
    count="$(jq -r '(.settings.peers // []) | length' <<<"$inbound")"
    (( count > 0 )) || { err "WireGuard 入站没有配置客户端 Peer。"; failures=$((failures + 1)); }
    for ((index = 0; index < count; index++)); do
      credential="$(jq -r --argjson index "$index" '
        .settings.peers[$index].publicKey // ""' <<<"$inbound")"
      if ! validate_wireguard_key "$credential"; then
        err "WireGuard 客户端 $((index + 1)) 的公钥格式无效。"
        failures=$((failures + 1))
      fi
      while IFS= read -r item; do
        if ! validate_wireguard_cidr "$item"; then
          err "WireGuard 客户端 $((index + 1)) 的地址无效：$item"
          failures=$((failures + 1))
        fi
      done < <(jq -r --argjson index "$index" '
        .settings.peers[$index].allowedIPs[]?' <<<"$inbound")
    done
    if jq -e '
      ((.settings.peers // []) | map(.publicKey) | length) !=
      ((.settings.peers // []) | map(.publicKey) | unique | length)
    ' <<<"$inbound" >/dev/null 2>&1; then
      err "WireGuard 入站存在重复的客户端公钥。"
      failures=$((failures + 1))
    fi
  fi

  if [[ "$protocol" == "vmess" ||
        ( "$protocol" == "shadowsocks" && "${method:-}" == 2022-* ) ]]; then
    if command -v timedatectl >/dev/null 2>&1; then
      sync="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
      case "$sync" in
        yes) ok "系统时钟已经同步。" ;;
        no)
          warn "系统时钟未同步，可能导致 $protocol 握手或时间戳校验失败。"
          warnings=$((warnings + 1))
          ;;
        *) info "当前环境无法读取 NTP 同步状态。" ;;
      esac
    fi
  fi

  if [[ "$protocol" == "socks" || "$protocol" == "http" ]] &&
     [[ "$listen" != "127.0.0.1" && "$listen" != "::1" ]]; then
    if [[ "$protocol" == "socks" &&
          "$(jq -r '.settings.auth // ""' <<<"$inbound")" == "noauth" ]]; then
      err "无认证 SOCKS 入站暴露在非本机地址。"
      failures=$((failures + 1))
    else
      warn "$protocol 入站暴露在非本机地址，请确认来源防火墙限制。"
      warnings=$((warnings + 1))
    fi
  fi

  while IFS= read -r outbound; do
    [[ -n "$outbound" ]] || continue
    if outbound_tag_exists "$outbound"; then
      ok "关联路由引用的出站存在：$outbound"
    else
      err "关联路由引用了不存在的出站：$outbound"
      failures=$((failures + 1))
    fi
  done < <(
    for item in "$CONF_DIR"/*.json; do
      [[ -f "$item" ]] || continue
      jq -r --arg tag "$tag" '
        .routing.rules[]? |
        select((.inboundTag // []) | index($tag)) |
        .outboundTag // empty
      ' "$item" 2>/dev/null || true
    done
  )

  while IFS= read -r cert; do
    [[ -n "$cert" ]] || continue
    if [[ ! -r "$cert" ]]; then
      err "TLS 证书不可读取：$cert"
      failures=$((failures + 1))
    elif openssl x509 -checkend 604800 -noout -in "$cert" >/dev/null 2>&1; then
      ok "TLS 证书有效期超过 7 天：$cert"
    else
      warn "TLS 证书已过期、7 天内到期或无法解析：$cert"
      warnings=$((warnings + 1))
    fi
  done < <(jq -r '
    .streamSettings.tlsSettings.certificates[]?.certificateFile // empty
  ' <<<"$inbound")

  if command -v ufw >/dev/null 2>&1 && [[ "$port" =~ ^[0-9]+$ ]]; then
    status="$(ufw status 2>/dev/null || true)"
    if [[ "$status" == *"Status: active"* && "$listen" != "127.0.0.1" && "$listen" != "::1" ]]; then
      for item in tcp udp; do
        [[ ",$network," == *",$item,"* ]] || continue
        if printf '%s\n' "$status" | grep -Eq "(^|[[:space:]])${port}/${item}([[:space:]]|$)"; then
          ok "UFW 已放行 $port/$item。"
        else
          warn "UFW 未发现 $port/$item 的放行规则。"
          warnings=$((warnings + 1))
        fi
      done
    fi
  fi

  if [[ "$protocol" != "tunnel" && "$protocol" != "dokodemo-door" ]]; then
    if has_private_ip_block_rule "$tag"; then
      ok "路由已拦截私有/本机地址（geoip:private → block）。"
    else
      warn "未检测到私有地址拦截规则（geoip:private → block），客户端可能通过代理访问本机 127.0.0.1 或内网服务。"
      warnings=$((warnings + 1))
    fi
  fi

  printf '\n诊断结果：%s 项错误，%s 项警告。\n' "$failures" "$warnings"
  (( failures == 0 ))
}

show_inbound_routes() {
  local tag routes
  tag="$(choose_inbound_tag "选择要查看路由的入站" "${1:-}" any)" || return 1
  routes="$(inbound_matching_routes "$tag")"
  echo
  printf '入站 Tag：%s\n' "$tag"
  printf '默认出口：%s\n' "$(inbound_default_outbound)"
  if [[ -n "$routes" ]]; then
    printf '关联路由：\n%s\n' "$routes"
  else
    echo "关联路由：没有专门匹配此入站的规则。"
  fi
}

inbound_detail_menu() {
  local tag file choice managed
  tag="$(choose_inbound_tag "选择要管理的入站" "" any)" || return 1

  while true; do
    file="$(find_any_inbound_file "$tag" || true)"
    [[ -n "$file" ]] || return 0
    managed=0
    [[ "$file" == "$CONF_DIR/"10_inbound_*.json ]] && managed=1
    clear || true
    show_inbound_summary_file "$file" "$tag"
    if (( managed )); then
      echo "1) 查看用户"
      echo "2) 分享链接 / WireGuard 客户端配置与二维码"
      echo "3) 编辑入站"
      echo "4) 用户管理"
    else
      echo "此入站来自迁移/外部配置，只支持安全查看和诊断。"
    fi
    echo "5) 查看关联路由"
    echo "6) 运行入站诊断"
    echo "7) 查看原始 JSON"
    (( managed == 0 )) || echo "8) 删除入站"
    echo "0) 返回"
    read -r -p "请选择: " choice || true
    case "$choice" in
      1) (( managed )) && list_inbound_users "$tag"; pause ;;
      2) (( managed )) && show_inbound_share_link "$tag"; pause ;;
      3) (( managed )) && edit_inbound "$tag"; pause ;;
      4) (( managed )) && inbound_user_management_menu "$tag" ;;
      5) show_inbound_routes "$tag"; pause ;;
      6) diagnose_inbound "$tag" || true; pause ;;
      7) show_inbound_raw_config "$tag"; pause ;;
      8)
        if (( managed )) && delete_inbound "$tag"; then
          pause
          return 0
        fi
        pause
        ;;
      0) return 0 ;;
      *) warn "无效选择。"; pause ;;
    esac
  done
}

csv_to_json_array() {
  local value="$1"
  jq -cn --arg value "$value" '
    $value
    | split(",")
    | map(gsub("^[[:space:]]+|[[:space:]]+$"; ""))
    | map(select(length > 0))
  '
}

outbound_tag_exists() {
  local tag="$1" f
  shopt -s nullglob
  for f in "$CONF_DIR"/*.json; do
    if jq -e --arg tag "$tag" '.outbounds[]? | select(.tag == $tag)' "$f" >/dev/null 2>&1; then
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

inbound_tag_exists() {
  local tag="$1" f
  shopt -s nullglob
  for f in "$CONF_DIR"/*.json; do
    if jq -e --arg tag "$tag" '.inbounds[]? | select(.tag == $tag)' "$f" >/dev/null 2>&1; then
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

find_outbound_file() {
  local tag="$1" f
  shopt -s nullglob
  for f in "$CONF_DIR"/*.json; do
    if jq -e --arg tag "$tag" '.outbounds[]? | select(.tag == $tag)' "$f" >/dev/null 2>&1; then
      printf '%s' "$f"
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

list_outbounds() {
  ensure_layout
  local found=0 f
  printf "\n%-24s %-14s %-30s %-8s %-18s\n" "TAG" "PROTOCOL" "SERVER / ENDPOINT" "PORT" "DIALER"
  printf "%-24s %-14s %-30s %-8s %-18s\n" "------------------------" "--------------" "------------------------------" "--------" "------------------"
  shopt -s nullglob
  for f in "$CONF_DIR"/*.json; do
    if jq -e '.outbounds | type == "array"' "$f" >/dev/null 2>&1; then
      found=1
      jq -r '
        .outbounds[]? |
        [
          (.tag // "-"),
          (.protocol // "-"),
          (
            .settings.peers[0].endpoint //
            (
              if (.settings.address | type) == "array"
              then (.settings.address | join(","))
              else (.settings.address // .settings.vnext[0].address // .settings.servers[0].address)
              end
            ) //
            "-"
          ),
          ((.settings.port // .settings.vnext[0].port // .settings.servers[0].port // "-") | tostring),
          (.streamSettings.sockopt.dialerProxy // "-")
        ] | @tsv
      ' "$f" 2>/dev/null |
      while IFS=$'\t' read -r tag protocol server port dialer; do
        printf "%-24s %-14s %-30s %-8s %-18s\n" "$tag" "$protocol" "$server" "$port" "$dialer"
      done
    fi
  done
  shopt -u nullglob
  (( found )) || echo "暂无出站。"
  echo
}

choose_outbound_tag() {
  local prompt="${1:-选择目标出站}" default="${2:-direct}" tag
  list_outbounds >&2
  while true; do
    tag="$(ask_default "$prompt" "$default")"
    if outbound_tag_exists "$tag"; then
      printf '%s' "$tag"
      return 0
    fi
    warn "未找到出站 Tag：$tag"
  done
}

safe_write_outbound() {
  local tag="$1" json="$2"
  safe_write_config_file \
    "20_outbound_$(sanitize_tag "$tag")_tail.json" \
    "$json" \
    "已添加出站：$tag"
}

add_freedom_outbound() {
  need_xray || return
  local tag c strategy send_through json
  tag="$(ask_named_tag "出站" "direct-v4")"
  echo "1) 自动/保持域名（AsIs）"
  echo "2) 强制使用 IPv4（UseIPv4）"
  echo "3) 强制使用 IPv6（UseIPv6）"
  c="$(ask_default "请选择" "2")"
  case "$c" in
    1) strategy="AsIs" ;;
    3) strategy="UseIPv6" ;;
    *) strategy="UseIPv4" ;;
  esac
  send_through="$(ask_default "指定源 IP/CIDR（留空自动选择）" "")"
  json="$(jq -cn \
    --arg tag "$tag" --arg strategy "$strategy" --arg send "$send_through" '
    {
      outbounds:[
        (
          {
            tag:$tag,
            protocol:"freedom",
            settings:{domainStrategy:$strategy}
          }
          + (if $send == "" then {} else {sendThrough:$send} end)
        )
      ]
    }
  ')"
  safe_write_outbound "$tag" "$json"
}

add_plain_proxy_outbound() {
  local protocol="$1"
  need_xray || return
  local tag address port auth user="" pass="" json
  tag="$(ask_named_tag "出站" "${protocol}-out")"
  address="$(ask_required "代理服务器域名/IP")"
  if [[ "$protocol" == "http" ]]; then
    port="$(ask_port "代理服务器端口" "3128")"
    warn "HTTP 出站只支持 TCP；不要把明文 HTTP 代理暴露在不可信公网。"
  else
    port="$(ask_port "代理服务器端口" "1080")"
  fi
  auth="$(ask_default "是否需要用户名密码 y / n" "n")"
  if [[ "${auth,,}" == "y" || "${auth,,}" == "yes" ]]; then
    user="$(ask_required "用户名")"
    pass="$(ask_required "密码")"
  fi
  json="$(jq -cn \
    --arg tag "$tag" --arg protocol "$protocol" \
    --arg address "$address" --argjson port "$port" \
    --arg user "$user" --arg pass "$pass" '
    {
      outbounds:[
        {
          tag:$tag,
          protocol:$protocol,
          settings:
            (
              {address:$address,port:$port}
              + (if $user == "" then {} else {user:$user,pass:$pass,level:0} end)
            )
        }
      ]
    }
  ')"
  safe_write_outbound "$tag" "$json"
}

add_shadowsocks_outbound() {
  need_xray || return
  local tag address port method password json
  tag="$(ask_named_tag "出站" "ss-out")"
  address="$(ask_required "Shadowsocks 服务器域名/IP")"
  port="$(ask_port "服务器端口" "443")"
  echo "推荐方法：2022-blake3-aes-128-gcm / 2022-blake3-aes-256-gcm"
  method="$(ask_default "加密方法" "2022-blake3-aes-128-gcm")"
  password="$(ask_required "密码/预共享密钥")"
  json="$(jq -cn \
    --arg tag "$tag" --arg address "$address" --argjson port "$port" \
    --arg method "$method" --arg password "$password" '
    {
      outbounds:[
        {
          tag:$tag,
          protocol:"shadowsocks",
          settings:{
            address:$address,
            port:$port,
            method:$method,
            password:$password,
            level:0
          }
        }
      ]
    }
  ')"
  safe_write_outbound "$tag" "$json"
}

wireguard_reserved_json() {
  local value="$1" result
  if [[ -z "$value" ]]; then
    printf '[]'
    return 0
  fi
  value="${value#[}"
  value="${value%]}"
  result="$(jq -cn --arg value "$value" '
    $value | split(",") | map(gsub("[[:space:]]"; "") | tonumber)
  ' 2>/dev/null)" || {
    err "Reserved 必须是逗号分隔的数字。"
    return 1
  }
  if ! jq -e 'length == 3 and all(type == "number" and . == floor and . >= 0 and . <= 255)' \
       >/dev/null <<<"$result"; then
    err "Reserved 必须正好包含 3 个 0-255 的整数。"
    return 1
  fi
  printf '%s' "$result"
}

wireguard_validate_strategy() {
  local addresses="$1" strategy="$2" value ipv4=0 ipv6=0
  case "$strategy" in
    ForceIP|ForceIPv4|ForceIPv6|ForceIPv6v4|ForceIPv4v6) ;;
    *) err "无效的 WireGuard 域名解析策略：$strategy"; return 1 ;;
  esac
  while IFS= read -r value; do
    [[ -n "$value" ]] || continue
    if [[ "$value" == *:* ]]; then ipv6=1; else ipv4=1; fi
  done < <(jq -r '.[]' <<<"$(csv_to_json_array "$addresses")")
  if [[ "$strategy" == "ForceIPv4" && "$ipv4" != "1" ]]; then
    err "ForceIPv4 需要客户端地址中包含 IPv4 地址。"
    return 1
  fi
  if [[ "$strategy" == "ForceIPv6" && "$ipv6" != "1" ]]; then
    err "ForceIPv6 需要客户端地址中包含 IPv6 地址。"
    return 1
  fi
}

build_wireguard_outbound_json() {
  local tag="$1" secret="$2" addresses="$3" endpoint="$4" public_key="$5"
  local allowed="$6" preshared="$7" reserved="$8" mtu="$9" keepalive="${10}"
  local strategy="${11}" no_kernel="${12}" reserved_json
  validate_wireguard_key "$secret" || { err "客户端 PrivateKey 格式无效。"; return 1; }
  validate_wireguard_key "$public_key" || { err "服务端 PublicKey 格式无效。"; return 1; }
  if [[ -n "$preshared" ]] && ! validate_wireguard_key "$preshared"; then
    err "PresharedKey 必须是标准 Base64 32 字节密钥。"
    return 1
  fi
  validate_wireguard_cidr_list "$addresses" || { err "客户端地址/CIDR 无效。"; return 1; }
  validate_wireguard_cidr_list "$allowed" || { err "AllowedIPs 包含无效 CIDR。"; return 1; }
  validate_wireguard_endpoint "$endpoint" || { err "服务端 Endpoint 格式无效。"; return 1; }
  [[ "$mtu" =~ ^[0-9]+$ ]] && (( 10#$mtu >= 576 && 10#$mtu <= 9000 )) || {
    err "WireGuard MTU 必须在 576-9000 之间。"
    return 1
  }
  [[ "$keepalive" =~ ^[0-9]+$ ]] && (( 10#$keepalive <= 65535 )) || {
    err "KeepAlive 必须在 0-65535 之间。"
    return 1
  }
  [[ "$no_kernel" == "true" || "$no_kernel" == "false" ]] || return 1
  wireguard_validate_strategy "$addresses" "$strategy" || return 1
  reserved_json="$(wireguard_reserved_json "$reserved")" || return 1
  jq -cn \
    --arg tag "$tag" --arg secret "$secret" --arg endpoint "$endpoint" \
    --arg public "$public_key" --arg preshared "$preshared" --arg strategy "$strategy" \
    --argjson addresses "$(csv_to_json_array "$addresses")" \
    --argjson allowed "$(csv_to_json_array "$allowed")" \
    --argjson reserved "$reserved_json" --argjson mtu "$((10#$mtu))" \
    --argjson keepalive "$((10#$keepalive))" --argjson no_kernel "$no_kernel" '
    {
      outbounds:[{
        tag:$tag,
        protocol:"wireguard",
        settings:(
          {
            secretKey:$secret,
            address:$addresses,
            peers:[(
              {
                endpoint:$endpoint,publicKey:$public,
                allowedIPs:$allowed,keepAlive:$keepalive
              } + (if $preshared == "" then {} else {preSharedKey:$preshared} end)
            )],
            noKernelTun:$no_kernel,mtu:$mtu,domainStrategy:$strategy
          } + (if ($reserved | length) == 0 then {} else {reserved:$reserved} end)
        )
      }]
    }
  '
}

wireguard_userspace_choice() {
  local kernel
  kernel="$(ask_default \
    "使用内核 TUN（性能高，但可能受容器权限/路由表影响）y / n" "n")"
  if [[ "${kernel,,}" == "y" || "${kernel,,}" == "yes" ]]; then
    printf 'false'
  else
    printf 'true'
  fi
}

add_wireguard_outbound() {
  need_xray || return
  local tag secret addresses endpoint public_key allowed preshared reserved
  local mtu keepalive strategy no_kernel json client_public
  tag="$(ask_named_tag "出站" "warp")"
  secret="$(ask_required "客户端 PrivateKey（输入 auto 可生成并登记到自建服务端）")"
  if [[ "${secret,,}" == "auto" ]]; then
    install_wireguard_tools || { err "需要 wireguard-tools 才能生成客户端密钥。"; return 1; }
    secret="$(wg genkey)"
    client_public="$(printf '%s' "$secret" | wg pubkey)"
    info "新生成的客户端 PublicKey：$client_public"
    warn "必须先把该公钥登记到对端服务端；WARP 账号不能直接使用未注册的随机密钥。"
  elif ! validate_wireguard_key "$secret"; then
    err "客户端 PrivateKey 不是有效的 Base64 32 字节密钥。"
    return 1
  fi
  addresses="$(ask_wireguard_cidrs "客户端地址/CIDR，多个用逗号分隔" "172.16.0.2/32")"
  endpoint="$(ask_wireguard_endpoint "服务端 Endpoint" "engage.cloudflareclient.com:2408")"
  public_key="$(ask_wireguard_key "服务端 PublicKey（必须由服务端提供）")"
  preshared="$(ask_default "PresharedKey（没有请留空）" "")"
  if [[ -n "$preshared" ]] && ! validate_wireguard_key "$preshared"; then
    err "PresharedKey 不是有效的 Base64 32 字节密钥。"
    return 1
  fi
  allowed="$(ask_wireguard_cidrs "AllowedIPs，多个用逗号分隔" "0.0.0.0/0,::/0")"
  reserved="$(ask_default "Reserved 三个字节，普通 WireGuard 留空" "")"
  mtu="$(ask_wireguard_mtu "MTU" "1280")"
  keepalive="$(ask_wireguard_keepalive "KeepAlive 秒数" "0")"
  strategy="$(ask_default "域名策略 ForceIP / ForceIPv4 / ForceIPv6" "ForceIP")"
  no_kernel="$(wireguard_userspace_choice)"
  json="$(build_wireguard_outbound_json "$tag" "$secret" "$addresses" "$endpoint" \
    "$public_key" "$allowed" "$preshared" "$reserved" "$mtu" "$keepalive" \
    "$strategy" "$no_kernel")" || return 1
  safe_write_outbound "$tag" "$json"
}

wireguard_trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

parse_wireguard_config() {
  local file="$1" raw line section="" key value peers=0
  WIREGUARD_IMPORTED_SECRET=""
  WIREGUARD_IMPORTED_ADDRESS=""
  WIREGUARD_IMPORTED_DNS=""
  WIREGUARD_IMPORTED_MTU=""
  WIREGUARD_IMPORTED_PUBLIC=""
  WIREGUARD_IMPORTED_PRESHARED=""
  WIREGUARD_IMPORTED_ENDPOINT=""
  WIREGUARD_IMPORTED_ALLOWED=""
  WIREGUARD_IMPORTED_KEEPALIVE="0"
  WIREGUARD_IMPORTED_RESERVED=""
  while IFS= read -r raw || [[ -n "$raw" ]]; do
    line="${raw%$'\r'}"
    line="${line%%#*}"
    line="${line%%;*}"
    line="$(wireguard_trim "$line")"
    [[ -n "$line" ]] || continue
    if [[ "$line" =~ ^\[([^]]+)\]$ ]]; then
      section="${BASH_REMATCH[1],,}"
      case "$section" in
        interface) ;;
        peer)
          peers=$((peers + 1))
          (( peers == 1 )) || {
            err "一个 Xray WireGuard 出站配置导入暂时只支持一个 [Peer]。"
            return 1
          }
          ;;
        *) err "不支持的 WireGuard 配置区段：[$section]"; return 1 ;;
      esac
      continue
    fi
    [[ "$line" == *=* && -n "$section" ]] || {
      err "WireGuard 配置行无效：$line"
      return 1
    }
    key="$(wireguard_trim "${line%%=*}")"
    value="$(wireguard_trim "${line#*=}")"
    case "${section}:${key,,}" in
      interface:privatekey) WIREGUARD_IMPORTED_SECRET="$value" ;;
      interface:address)
        if [[ -n "$WIREGUARD_IMPORTED_ADDRESS" ]]; then
          WIREGUARD_IMPORTED_ADDRESS="${WIREGUARD_IMPORTED_ADDRESS},${value}"
        else
          WIREGUARD_IMPORTED_ADDRESS="$value"
        fi
        ;;
      interface:dns) WIREGUARD_IMPORTED_DNS="$value" ;;
      interface:mtu) WIREGUARD_IMPORTED_MTU="$value" ;;
      interface:reserved|peer:reserved) WIREGUARD_IMPORTED_RESERVED="$value" ;;
      peer:publickey) WIREGUARD_IMPORTED_PUBLIC="$value" ;;
      peer:presharedkey) WIREGUARD_IMPORTED_PRESHARED="$value" ;;
      peer:endpoint) WIREGUARD_IMPORTED_ENDPOINT="$value" ;;
      peer:allowedips)
        if [[ -n "$WIREGUARD_IMPORTED_ALLOWED" ]]; then
          WIREGUARD_IMPORTED_ALLOWED="${WIREGUARD_IMPORTED_ALLOWED},${value}"
        else
          WIREGUARD_IMPORTED_ALLOWED="$value"
        fi
        ;;
      peer:persistentkeepalive|peer:keepalive) WIREGUARD_IMPORTED_KEEPALIVE="$value" ;;
      interface:listenport|interface:table|interface:fwmark|\
      interface:preup|interface:postup|interface:predown|interface:postdown|\
      interface:saveconfig) info "Xray WireGuard 出站忽略宿主机 wg-quick 字段：$key" ;;
      *) warn "未识别的 WireGuard 配置字段将被忽略：$key" ;;
    esac
  done <"$file"
  (( peers == 1 )) || { err "WireGuard 配置缺少 [Peer] 区段。"; return 1; }
  [[ -n "$WIREGUARD_IMPORTED_SECRET" ]] || { err "[Interface] 缺少 PrivateKey。"; return 1; }
  [[ -n "$WIREGUARD_IMPORTED_ADDRESS" ]] || { err "[Interface] 缺少 Address。"; return 1; }
  [[ -n "$WIREGUARD_IMPORTED_PUBLIC" ]] || { err "[Peer] 缺少 PublicKey。"; return 1; }
  [[ -n "$WIREGUARD_IMPORTED_ENDPOINT" ]] || { err "[Peer] 缺少 Endpoint。"; return 1; }
  WIREGUARD_IMPORTED_ALLOWED="${WIREGUARD_IMPORTED_ALLOWED:-0.0.0.0/0,::/0}"
  WIREGUARD_IMPORTED_MTU="${WIREGUARD_IMPORTED_MTU:-1280}"
}

import_wireguard_outbound() {
  need_xray || return
  local tag source_path tmp line strategy no_kernel reserved json
  tag="$(ask_named_tag "出站" "wireguard-import")"
  source_path="$(ask_default "WireGuard .conf 文件路径（留空后粘贴配置）" "")"
  tmp="$(mktemp)"
  chmod 600 "$tmp"
  if [[ -n "$source_path" ]]; then
    [[ -f "$source_path" && -r "$source_path" ]] || {
      rm -f "$tmp"
      err "WireGuard 配置文件不存在或不可读取：$source_path"
      return 1
    }
    cat "$source_path" >"$tmp"
  else
    info "粘贴完整 WireGuard 配置；单独输入 END 结束。"
    while IFS= read -r line; do
      [[ "$line" != "END" ]] || break
      printf '%s\n' "$line" >>"$tmp"
    done
  fi
  if ! parse_wireguard_config "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  [[ -z "$WIREGUARD_IMPORTED_DNS" ]] || \
    info "配置中的 DNS=$WIREGUARD_IMPORTED_DNS 不会修改宿主机 DNS；Xray 使用自身 DNS 配置。"
  reserved="$(ask_default "Reserved 三个字节，普通 WireGuard 留空" \
    "$WIREGUARD_IMPORTED_RESERVED")"
  strategy="$(ask_default "域名策略 ForceIP / ForceIPv4 / ForceIPv6" "ForceIP")"
  no_kernel="$(wireguard_userspace_choice)"
  json="$(build_wireguard_outbound_json "$tag" "$WIREGUARD_IMPORTED_SECRET" \
    "$WIREGUARD_IMPORTED_ADDRESS" "$WIREGUARD_IMPORTED_ENDPOINT" \
    "$WIREGUARD_IMPORTED_PUBLIC" "$WIREGUARD_IMPORTED_ALLOWED" \
    "$WIREGUARD_IMPORTED_PRESHARED" "$reserved" "$WIREGUARD_IMPORTED_MTU" \
    "$WIREGUARD_IMPORTED_KEEPALIVE" "$strategy" "$no_kernel")" || return 1
  safe_write_outbound "$tag" "$json"
}

import_custom_outbound() {
  need_xray || return
  local tag tmp input json
  tag="$(ask_named_tag "出站" "custom-out")"
  echo
  echo '请粘贴单个 OutboundObject JSON，例如：'
  echo '{"tag":"custom","protocol":"freedom","settings":{}}'
  echo "输入完成后按 Ctrl-D："
  tmp="$(mktemp)"
  cat >"$tmp"
  input="$(cat "$tmp")"
  rm -f "$tmp"
  jq -e 'type == "object" and (.protocol | type == "string")' >/dev/null <<<"$input" || {
    err "输入不是有效的 OutboundObject。"
    return
  }
  json="$(jq -cn --argjson outbound "$input" --arg tag "$tag" '
    {outbounds:[($outbound + {tag:$tag})]}
  ')"
  safe_write_outbound "$tag" "$json"
}

urldecode() {
  local raw="$1" i=0 len hex byte out=""
  len=${#raw}
  while (( i < len )); do
    if [[ "${raw:i:1}" == "%" && $((i + 2)) -lt len ]] &&
       [[ "${raw:i+1:2}" =~ ^[0-9A-Fa-f]{2}$ ]]; then
      hex="${raw:i+1:2}"
      [[ "${hex,,}" != "00" ]] || return 1
      printf -v byte '%b' "\\x${hex}"
      out+="$byte"
      i=$((i + 3))
    else
      out+="${raw:i:1}"
      i=$((i + 1))
    fi
  done
  printf '%s' "$out"
}

base64_decode_flexible() {
  local input="$1" rem
  input="${input//[[:space:]]/}"
  [[ -n "$input" ]] || return 1
  input="${input//-/+}"
  input="${input//_//}"
  rem=$(( ${#input} % 4 ))
  case "$rem" in
    0) ;;
    2) input+="==" ;;
    3) input+="=" ;;
    *) return 1 ;;
  esac
  printf '%s' "$input" | base64 -d 2>/dev/null
}

PARSED_URI_HOST=""
PARSED_URI_PORT=""
split_uri_host_port() {
  local hostport="${1%/}" host="" port=""
  PARSED_URI_HOST=""
  PARSED_URI_PORT=""
  if [[ "$hostport" == \[* ]]; then
    [[ "$hostport" =~ ^\[([^]]+)\]:([0-9]+)$ ]] || return 1
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]}"
  elif [[ "$hostport" == *:* ]]; then
    host="${hostport%%:*}"
    port="${hostport#*:}"
    [[ "$host" != *[* && "$host" != *]* ]] || return 1
  else
    return 1
  fi
  [[ -n "$host" ]] || return 1
  if ! [[ "$port" =~ ^[0-9]+$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
    return 1
  fi
  PARSED_URI_HOST="$host"
  PARSED_URI_PORT="$((10#$port))"
}

outbound_get_dialer_proxy() {
  local tag="$1" file
  file="$(find_outbound_file "$tag" || true)"
  [[ -n "$file" ]] || return 0
  jq -r --arg tag "$tag" '
    .outbounds[]? | select(.tag == $tag) | .streamSettings.sockopt.dialerProxy // empty
  ' "$file" 2>/dev/null | head -n1
}

outbound_dialer_would_cycle() {
  local tag="$1" current="$2" next depth=0
  local -a visited=("$tag")
  while [[ -n "$current" ]]; do
    local seen
    for seen in "${visited[@]}"; do
      [[ "$seen" == "$current" ]] && return 0
    done
    visited+=("$current")
    depth=$((depth + 1))
    (( depth <= 32 )) || return 0
    next="$(outbound_get_dialer_proxy "$current")"
    current="$next"
  done
  return 1
}

validate_outbound_dialer_proxy() {
  local tag="$1" dialer="$2"
  [[ -n "$dialer" ]] || return 0
  if [[ "$dialer" == "block" ]]; then
    err "dialerProxy 不能指向 block 出站。"
    return 1
  fi
  if [[ -n "$tag" && "$dialer" == "$tag" ]]; then
    err "dialerProxy 不能指向当前出站自身（$tag）。"
    return 1
  fi
  if ! outbound_tag_exists "$dialer"; then
    err "未找到前置链式出站：$dialer"
    return 1
  fi
  if [[ -n "$tag" ]] && outbound_dialer_would_cycle "$tag" "$dialer"; then
    err "dialerProxy 配置会形成环形依赖（$tag -> $dialer）。"
    return 1
  fi
}

apply_outbound_dialer_proxy_json() {
  local json="$1" dialer="$2"
  jq -cn --argjson cfg "$json" --arg dialer "$dialer" '
    $cfg | .outbounds[0] |= (
      if $dialer != "" then
        .streamSettings = (
          (.streamSettings // {})
          | .sockopt = ((.sockopt // {}) + {dialerProxy: $dialer})
        )
      else
        if (.streamSettings? | type) == "object" then
          (if (.streamSettings.sockopt? | type) == "object" then
            .streamSettings.sockopt |= del(.dialerProxy)
          else . end)
          | (if (.streamSettings.sockopt? | type) == "object" and (.streamSettings.sockopt | length) == 0 then
              .streamSettings |= del(.sockopt)
            else . end)
          | (if (.streamSettings | length) == 0 then
              del(.streamSettings)
            else . end)
        else . end
      end
    )
  '
}

ask_outbound_dialer_proxy() {
  local self_tag="$1" dialer
  while true; do
    dialer="$(ask_default "前置链式出站 dialerProxy（留空直连）" "")"
    [[ -n "$dialer" ]] || { printf ''; return 0; }
    if validate_outbound_dialer_proxy "$self_tag" "$dialer"; then
      printf '%s' "$dialer"
      return 0
    fi
  done
}

# shellcheck disable=SC2120
configure_outbound_dialer_proxy() {
  need_xray || return 1
  local tag="${1:-}" dialer="${2:-}" file current next outbound_obj
  if [[ -z "$tag" ]]; then
    list_outbounds >&2
    tag="$(ask_required "输入要配置链式代理的出站 Tag")"
  fi
  case "$tag" in
    direct|block)
      err "direct / block 是基础出站，不能配置 dialerProxy。"
      return 1
      ;;
  esac
  file="$(find_outbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到出站：$tag"; return 1; }
  [[ "$(basename "$file")" == 20_outbound_*_tail.json ]] || {
    err "该出站不是由新版出站管理器创建，拒绝自动修改：$file"
    return 1
  }

  current="$(outbound_get_dialer_proxy "$tag")"
  if (( $# < 2 )); then
    info "当前出站 $tag 的 dialerProxy：${current:-<未设置>}"
    list_outbounds >&2
    dialer="$(ask_default "输入前置出站 Tag（输入 none 清除）" "${current:-none}")"
  fi
  if [[ "${dialer,,}" == "none" || "$dialer" == "-" ]]; then
    dialer=""
  fi
  if [[ -n "$dialer" ]]; then
    validate_outbound_dialer_proxy "$tag" "$dialer" || return 1
  fi

  outbound_obj="$(jq -c --arg tag "$tag" '{outbounds:[(.outbounds[] | select(.tag == $tag))]}' "$file")"
  next="$(apply_outbound_dialer_proxy_json "$outbound_obj" "$dialer")"
  if [[ -n "$dialer" ]]; then
    safe_write_config_file "$(basename "$file")" "$next" "已设置出站 $tag 的 dialerProxy -> $dialer"
  else
    safe_write_config_file "$(basename "$file")" "$next" "已清除出站 $tag 的 dialerProxy"
  fi
}

normalize_outbound_transport() {
  case "${1,,}" in
    ""|tcp|raw) printf 'raw' ;;
    ws|websocket) printf 'websocket' ;;
    splithttp|xhttp) printf 'xhttp' ;;
    grpc) printf 'grpc' ;;
    httpupgrade) printf 'httpupgrade' ;;
    *) return 1 ;;
  esac
}

build_outbound_stream_json() {
  local raw_transport="${1:-raw}" security="${2:-none}" sni="${3:-}" fp="${4:-}"
  local alpn_csv="${5:-}" allow_insecure="${6:-false}" pbk="${7:-}" sid="${8:-}"
  local spx="${9:-}" path="${10:-}" host="${11:-}" mode="${12:-}"
  local service_name="${13:-}" authority="${14:-}" xhttp_extra="${15:-}" dialer="${16:-}"
  local transport alpn_json extra_json

  transport="$(normalize_outbound_transport "$raw_transport")" || {
    err "不支持的出站传输协议：$raw_transport"
    return 1
  }
  security="${security,,}"
  [[ -n "$security" ]] || security="none"
  case "$security" in
    none|tls|reality) ;;
    *)
      err "不支持的出站传输安全：$security"
      return 1
      ;;
  esac
  [[ "$allow_insecure" == "true" || "$allow_insecure" == "false" ]] || allow_insecure="false"

  alpn_json="[]"
  if [[ -n "$alpn_csv" ]]; then
    alpn_json="$(csv_to_json_array "$alpn_csv")"
  fi

  extra_json="null"
  if [[ -n "$xhttp_extra" ]]; then
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$xhttp_extra" || {
      err "XHTTP extra 参数不是有效的 JSON 对象。"
      return 1
    }
    extra_json="$xhttp_extra"
  fi

  if [[ "$security" == "reality" ]]; then
    [[ -n "$pbk" ]] || { err "REALITY 出站缺少公钥 pbk/publicKey。"; return 1; }
    [[ -n "$sni" ]] || { err "REALITY 出站缺少 serverName / sni。"; return 1; }
    [[ -n "$fp" ]] || fp="chrome"
  fi

  jq -cn \
    --arg transport "$transport" \
    --arg security "$security" \
    --arg sni "$sni" \
    --arg fp "$fp" \
    --argjson alpn "$alpn_json" \
    --argjson insecure "$allow_insecure" \
    --arg pbk "$pbk" \
    --arg sid "$sid" \
    --arg spx "$spx" \
    --arg path "${path:-/}" \
    --arg host "$host" \
    --arg mode "$mode" \
    --arg service "$service_name" \
    --arg authority "$authority" \
    --argjson extra "$extra_json" \
    --arg dialer "$dialer" '
    {
      network: $transport,
      security: $security
    }
    + (
      if $transport == "xhttp" then
        {
          xhttpSettings: (
            {path: $path}
            + (if $host == "" then {} else {host: $host} end)
            + (if $mode == "" then {} else {mode: $mode} end)
            + (if $extra == null then {} else {extra: $extra} end)
          )
        }
      elif $transport == "grpc" then
        {
          grpcSettings: (
            (if $service == "" then {} else {serviceName: $service} end)
            + (if $mode == "multi" then {multiMode: true} else {} end)
            + (if $authority == "" then {} else {authority: $authority} end)
          )
        }
      elif $transport == "websocket" then
        {
          wsSettings: (
            {path: $path}
            + (if $host == "" then {} else {host: $host} end)
          )
        }
      elif $transport == "httpupgrade" then
        {
          httpupgradeSettings: (
            {path: $path}
            + (if $host == "" then {} else {host: $host} end)
          )
        }
      else {} end
    )
    + (
      if $security == "tls" then
        {
          tlsSettings: (
            {}
            + (if $sni == "" then {} else {serverName: $sni} end)
            + (if $fp == "" then {} else {fingerprint: $fp} end)
            + (if ($alpn | length) == 0 then {} else {alpn: $alpn} end)
            + (if $insecure then {allowInsecure: true} else {} end)
          )
        }
      elif $security == "reality" then
        {
          realitySettings: (
            {
              serverName: $sni,
              fingerprint: $fp,
              publicKey: $pbk,
              shortId: $sid
            }
            + (if $spx == "" then {} else {spiderX: $spx} end)
          )
        }
      else {} end
    )
    + (if $dialer == "" then {} else {sockopt: {dialerProxy: $dialer}} end)
  '
}

OUTBOUND_STREAM_JSON="{}"
OUTBOUND_TRANSPORT="raw"
OUTBOUND_SECURITY="none"
choose_outbound_stream_interactive() {
  local protocol="$1" address="$2"
  local t_choice s_choice path="" host="" mode="" service="" authority=""
  local sni="" fp="" alpn="" insecure_choice allow_insecure="false" pbk="" sid="" spx=""

  echo
  echo "传输方式："
  echo "1) RAW (TCP)"
  echo "2) XHTTP"
  echo "3) gRPC"
  echo "4) WebSocket"
  echo "5) HTTPUpgrade"
  read -r -p "请选择 [1]: " t_choice || true
  case "${t_choice:-1}" in
    2)
      OUTBOUND_TRANSPORT="xhttp"
      path="$(ask_default "XHTTP Path" "/")"
      host="$(ask_default "XHTTP Host（留空不设）" "")"
      mode="$(ask_default "XHTTP mode（auto/packet-up/stream-up，可留空）" "")"
      ;;
    3)
      OUTBOUND_TRANSPORT="grpc"
      service="$(ask_required "gRPC serviceName")"
      authority="$(ask_default "gRPC authority（留空不设）" "")"
      ;;
    4)
      OUTBOUND_TRANSPORT="websocket"
      path="$(ask_default "WebSocket Path" "/")"
      host="$(ask_default "WebSocket Host（留空不设）" "")"
      ;;
    5)
      OUTBOUND_TRANSPORT="httpupgrade"
      path="$(ask_default "HTTPUpgrade Path" "/")"
      host="$(ask_default "HTTPUpgrade Host（留空不设）" "")"
      ;;
    *)
      OUTBOUND_TRANSPORT="raw"
      ;;
  esac

  echo
  if [[ "$protocol" == "vless" && ( "$OUTBOUND_TRANSPORT" == "raw" || "$OUTBOUND_TRANSPORT" == "xhttp" || "$OUTBOUND_TRANSPORT" == "grpc" ) ]]; then
    echo "传输安全："
    echo "1) REALITY"
    echo "2) TLS"
    echo "3) none"
    read -r -p "请选择 [1]: " s_choice || true
    s_choice="${s_choice:-1}"
  else
    echo "传输安全："
    echo "1) TLS"
    echo "2) none"
    read -r -p "请选择 [1]: " s_choice || true
    s_choice="${s_choice:-1}"
    if [[ "$s_choice" == "1" ]]; then
      s_choice="2"
    elif [[ "$s_choice" == "2" ]]; then
      s_choice="3"
    fi
  fi

  case "$s_choice" in
    1)
      OUTBOUND_SECURITY="reality"
      sni="$(ask_default "REALITY SNI (serverName)" "$address")"
      pbk="$(ask_required "REALITY PublicKey (pbk)")"
      sid="$(ask_default "REALITY ShortId (sid，可留空)" "")"
      fp="$(ask_default "uTLS 指纹 fingerprint" "chrome")"
      spx="$(ask_default "REALITY spiderX（可留空）" "")"
      ;;
    2)
      OUTBOUND_SECURITY="tls"
      sni="$(ask_default "TLS SNI (serverName)" "$address")"
      fp="$(ask_default "uTLS 指纹 fingerprint（可留空）" "chrome")"
      alpn="$(ask_default "ALPN（逗号分隔，可留空）" "")"
      insecure_choice="$(ask_default "跳过 TLS 证书校验（allowInsecure）y / n" "n")"
      if [[ "${insecure_choice,,}" == "y" || "${insecure_choice,,}" == "yes" ]]; then
        allow_insecure="true"
        warn "已启用 allowInsecure=true，请仅用于测试或自签证书节点。"
      fi
      ;;
    3)
      OUTBOUND_SECURITY="none"
      ;;
    *)
      err "无效安全选项。"
      return 1
      ;;
  esac

  OUTBOUND_STREAM_JSON="$(build_outbound_stream_json \
    "$OUTBOUND_TRANSPORT" "$OUTBOUND_SECURITY" \
    "$sni" "$fp" "$alpn" "$allow_insecure" \
    "$pbk" "$sid" "$spx" "$path" "$host" "$mode" "$service" "$authority" "" "")"
}

build_vless_outbound_json() {
  local tag="$1" address="$2" port="$3" uuid="$4"
  local encryption="${5:-none}" flow="${6:-}" stream_json="${7:-}"
  [[ -n "$stream_json" ]] || stream_json='{"network":"raw","security":"none"}'
  [[ -n "$address" ]] || { err "VLESS 出站地址不能为空。"; return 1; }
  [[ "$port" =~ ^[0-9]+$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    err "VLESS 出站端口无效：$port"
    return 1
  }
  [[ -n "$uuid" ]] || { err "VLESS 出站 UUID 不能为空。"; return 1; }
  [[ -n "$encryption" ]] || encryption="none"
  jq -cn \
    --arg tag "$tag" \
    --arg address "$address" \
    --argjson port "$((10#$port))" \
    --arg id "$uuid" \
    --arg encryption "$encryption" \
    --arg flow "$flow" \
    --argjson stream "$stream_json" '
    {
      outbounds: [
        {
          tag: $tag,
          protocol: "vless",
          settings: (
            {
              address: $address,
              port: $port,
              id: $id,
              encryption: $encryption
            }
            + (if $flow == "" then {} else {flow: $flow} end)
          ),
          streamSettings: $stream
        }
      ]
    }
  '
}

add_vless_outbound() {
  need_xray || return 1
  local tag address port uuid encryption flow="" dialer stream json
  tag="$(ask_named_tag "出站" "vless-out")"
  address="$(ask_required "对端服务器域名/IP")"
  port="$(ask_port "对端端口" "443")"
  uuid="$(ask_required "用户 UUID")"
  encryption="$(ask_default "VLESS encryption" "none")"
  choose_outbound_stream_interactive "vless" "$address" || return 1
  if [[ "$OUTBOUND_TRANSPORT" == "raw" && ( "$OUTBOUND_SECURITY" == "reality" || "$OUTBOUND_SECURITY" == "tls" ) ]]; then
    flow="$(ask_default "流控 flow（无需留空或输 none）" "xtls-rprx-vision")"
    [[ "${flow,,}" == "none" ]] && flow=""
  fi
  dialer="$(ask_outbound_dialer_proxy "$tag")" || return 1
  stream="$OUTBOUND_STREAM_JSON"
  json="$(build_vless_outbound_json "$tag" "$address" "$port" "$uuid" "$encryption" "$flow" "$stream")" || return 1
  if [[ -n "$dialer" ]]; then
    json="$(apply_outbound_dialer_proxy_json "$json" "$dialer")"
  fi
  safe_write_outbound "$tag" "$json"
}

build_vmess_outbound_json() {
  local tag="$1" address="$2" port="$3" uuid="$4"
  local cipher="${5:-auto}" stream_json="${6:-}"
  [[ -n "$stream_json" ]] || stream_json='{"network":"raw","security":"none"}'
  [[ -n "$address" ]] || { err "VMess 出站地址不能为空。"; return 1; }
  [[ "$port" =~ ^[0-9]+$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    err "VMess 出站端口无效：$port"
    return 1
  }
  [[ -n "$uuid" ]] || { err "VMess 出站 UUID 不能为空。"; return 1; }
  [[ -n "$cipher" ]] || cipher="auto"
  jq -cn \
    --arg tag "$tag" \
    --arg address "$address" \
    --argjson port "$((10#$port))" \
    --arg id "$uuid" \
    --arg cipher "$cipher" \
    --argjson stream "$stream_json" '
    {
      outbounds: [
        {
          tag: $tag,
          protocol: "vmess",
          settings: {
            address: $address,
            port: $port,
            id: $id,
            security: $cipher
          },
          streamSettings: $stream
        }
      ]
    }
  '
}

add_vmess_outbound() {
  need_xray || return 1
  local tag address port uuid cipher dialer stream json
  tag="$(ask_named_tag "出站" "vmess-out")"
  address="$(ask_required "对端服务器域名/IP")"
  port="$(ask_port "对端端口" "443")"
  uuid="$(ask_required "用户 UUID")"
  cipher="$(ask_default "加密方式（auto/aes-128-gcm/chacha20-poly1305/none）" "auto")"
  choose_outbound_stream_interactive "vmess" "$address" || return 1
  dialer="$(ask_outbound_dialer_proxy "$tag")" || return 1
  stream="$OUTBOUND_STREAM_JSON"
  json="$(build_vmess_outbound_json "$tag" "$address" "$port" "$uuid" "$cipher" "$stream")" || return 1
  if [[ -n "$dialer" ]]; then
    json="$(apply_outbound_dialer_proxy_json "$json" "$dialer")"
  fi
  safe_write_outbound "$tag" "$json"
}

build_trojan_outbound_json() {
  local tag="$1" address="$2" port="$3" password="$4"
  local stream_json="${5:-}"
  [[ -n "$stream_json" ]] || stream_json='{"network":"raw","security":"tls"}'
  [[ -n "$address" ]] || { err "Trojan 出站地址不能为空。"; return 1; }
  [[ "$port" =~ ^[0-9]+$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    err "Trojan 出站端口无效：$port"
    return 1
  }
  [[ -n "$password" ]] || { err "Trojan 出站密码不能为空。"; return 1; }
  jq -cn \
    --arg tag "$tag" \
    --arg address "$address" \
    --argjson port "$((10#$port))" \
    --arg password "$password" \
    --argjson stream "$stream_json" '
    {
      outbounds: [
        {
          tag: $tag,
          protocol: "trojan",
          settings: {
            address: $address,
            port: $port,
            password: $password
          },
          streamSettings: $stream
        }
      ]
    }
  '
}

add_trojan_outbound() {
  need_xray || return 1
  local tag address port password dialer stream json
  tag="$(ask_named_tag "出站" "trojan-out")"
  address="$(ask_required "对端服务器域名/IP")"
  port="$(ask_port "对端端口" "443")"
  password="$(ask_required "Trojan 密码")"
  choose_outbound_stream_interactive "trojan" "$address" || return 1
  dialer="$(ask_outbound_dialer_proxy "$tag")" || return 1
  stream="$OUTBOUND_STREAM_JSON"
  json="$(build_trojan_outbound_json "$tag" "$address" "$port" "$password" "$stream")" || return 1
  if [[ -n "$dialer" ]]; then
    json="$(apply_outbound_dialer_proxy_json "$json" "$dialer")"
  fi
  safe_write_outbound "$tag" "$json"
}

build_hysteria2_outbound_json() {
  local tag="$1" address="$2" port="$3" auth="$4"
  local sni="${5:-}" up="${6:-}" down="${7:-}" allow_insecure="${8:-false}" dialer="${9:-}"
  [[ -n "$address" ]] || { err "Hysteria2 出站地址不能为空。"; return 1; }
  [[ "$port" =~ ^[0-9]+$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    err "Hysteria2 出站端口无效：$port"
    return 1
  }
  [[ -n "$auth" ]] || { err "Hysteria2 auth 密码不能为空。"; return 1; }
  [[ -n "$sni" ]] || sni="$address"
  [[ "$allow_insecure" == "true" || "$allow_insecure" == "false" ]] || allow_insecure="false"
  [[ "$up" =~ ^[0-9]+$ ]] && up="${up} mbps"
  [[ "$down" =~ ^[0-9]+$ ]] && down="${down} mbps"

  jq -cn \
    --arg tag "$tag" \
    --arg address "$address" \
    --argjson port "$((10#$port))" \
    --arg auth "$auth" \
    --arg sni "$sni" \
    --arg up "$up" \
    --arg down "$down" \
    --argjson insecure "$allow_insecure" \
    --arg dialer "$dialer" '
    {
      outbounds: [
        {
          tag: $tag,
          protocol: "hysteria",
          settings: {
            version: 2,
            address: $address,
            port: $port
          },
          streamSettings: (
            {
              network: "hysteria",
              security: "tls",
              tlsSettings: (
                {
                  serverName: $sni,
                  alpn: ["h3"]
                }
                + (if $insecure then {allowInsecure: true} else {} end)
              ),
              hysteriaSettings: {
                version: 2,
                auth: $auth
              }
            }
            + (
              if ($up != "" or $down != "") then
                {
                  finalmask: {
                    quicParams: (
                      {congestion: "brutal"}
                      + (if $up == "" then {} else {brutalUp: $up} end)
                      + (if $down == "" then {} else {brutalDown: $down} end)
                    )
                  }
                }
              else {} end
            )
            + (if $dialer == "" then {} else {sockopt: {dialerProxy: $dialer}} end)
          )
        }
      ]
    }
  '
}

add_hysteria2_outbound() {
  need_xray || return 1
  local tag address port auth sni up down insecure_choice allow_insecure="false" dialer json
  tag="$(ask_named_tag "出站" "hy2-out")"
  address="$(ask_required "Hysteria2 服务器域名/IP")"
  port="$(ask_port "对端 UDP 端口" "443")"
  auth="$(ask_required "Hysteria2 auth 密码")"
  sni="$(ask_default "TLS SNI (serverName)" "$address")"
  up="$(ask_default "Brutal 上行速率（留空不限）" "100 mbps")"
  down="$(ask_default "Brutal 下行速率（留空不限）" "100 mbps")"
  insecure_choice="$(ask_default "跳过 TLS 证书校验（allowInsecure）y / n" "n")"
  if [[ "${insecure_choice,,}" == "y" || "${insecure_choice,,}" == "yes" ]]; then
    allow_insecure="true"
    warn "已启用 allowInsecure=true，请仅用于测试或自签证书节点。"
  fi
  dialer="$(ask_outbound_dialer_proxy "$tag")" || return 1
  json="$(build_hysteria2_outbound_json "$tag" "$address" "$port" "$auth" "$sni" "$up" "$down" "$allow_insecure" "$dialer")" || return 1
  safe_write_outbound "$tag" "$json"
}

SHARE_LINK_IMPORT_REMARK=""
SHARE_LINK_IMPORT_INSECURE=0
SHARE_LINK_IMPORT_SCHEME=""
parse_share_link_to_outbound_json() {
  local uri="$1" tag="$2" dialer="${3:-}"
  local trimmed scheme rest remark_enc="" query="" userinfo="" hostport=""
  local pair raw_k raw_v k v address port stream_json
  local transport="tcp" security="" sni="" fp="" alpn="" allow_insecure="false"
  local pbk="" sid="" spx="" path="" host="" mode="" service_name="" authority="" extra=""
  local uuid="" encryption="none" flow="" cipher="auto" password="" method="" auth=""
  local up="" down="" obfs="" plugin="" decoded creds user="" pass="" vmess_json

  SHARE_LINK_IMPORT_REMARK=""
  SHARE_LINK_IMPORT_INSECURE=0
  SHARE_LINK_IMPORT_SCHEME=""

  trimmed="${uri#"${uri%%[![:space:]]*}"}"
  trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
  trimmed="${trimmed%$'\r'}"
  [[ "$trimmed" =~ ^([A-Za-z0-9+.-]+)://(.*)$ ]] || {
    err "分享链接格式无效，必须包含协议前缀（如 vless://）。"
    return 1
  }
  scheme="${BASH_REMATCH[1],,}"
  rest="${BASH_REMATCH[2]}"
  SHARE_LINK_IMPORT_SCHEME="$scheme"

  if [[ "$rest" == *#* ]]; then
    remark_enc="${rest#*#}"
    rest="${rest%%#*}"
    SHARE_LINK_IMPORT_REMARK="$(urldecode "$remark_enc" || printf '%s' "$remark_enc")"
  fi

  case "$scheme" in
    vless|trojan)
      if [[ "$rest" == *\?* ]]; then
        query="${rest#*\?}"
        rest="${rest%%\?*}"
      fi
      [[ "$rest" == *@* ]] || { err "${scheme}:// 链接缺少认证信息或服务器地址。"; return 1; }
      userinfo="${rest%@*}"
      hostport="${rest##*@}"
      split_uri_host_port "$hostport" || { err "${scheme}:// 服务器地址或端口无效：$hostport"; return 1; }
      address="$PARSED_URI_HOST"
      port="$PARSED_URI_PORT"

      if [[ -n "$query" ]]; then
        IFS='&' read -r -a pairs <<<"$query"
        for pair in "${pairs[@]}"; do
          [[ -n "$pair" ]] || continue
          raw_k="${pair%%=*}"
          raw_v=""
          [[ "$pair" == *=* ]] && raw_v="${pair#*=}"
          k="$(urldecode "$raw_k" || printf '%s' "$raw_k")"
          v="$(urldecode "$raw_v" || printf '%s' "$raw_v")"
          case "$k" in
            type) transport="$v" ;;
            security) security="$v" ;;
            sni|peer) sni="$v" ;;
            fp|fingerprint) fp="$v" ;;
            alpn) alpn="$v" ;;
            allowInsecure|insecure)
              if [[ "$v" == "1" || "${v,,}" == "true" ]]; then
                allow_insecure="true"
                SHARE_LINK_IMPORT_INSECURE=1
              fi
              ;;
            pbk|publicKey) pbk="$v" ;;
            sid|shortId) sid="$v" ;;
            spx|spiderX) spx="$v" ;;
            path) path="$v" ;;
            host) host="$v" ;;
            mode) mode="$v" ;;
            serviceName) service_name="$v" ;;
            authority) authority="$v" ;;
            extra) extra="$v" ;;
            encryption) encryption="${v:-none}" ;;
            flow) flow="$v" ;;
          esac
        done
      fi

      if [[ "$scheme" == "vless" ]]; then
        uuid="$(urldecode "$userinfo")" || { err "VLESS UUID URL 解码失败。"; return 1; }
        [[ -n "$security" ]] || security="none"
        stream_json="$(build_outbound_stream_json \
          "$transport" "$security" "$sni" "$fp" "$alpn" "$allow_insecure" \
          "$pbk" "$sid" "$spx" "$path" "$host" "$mode" "$service_name" "$authority" "$extra" "$dialer")" || return 1
        build_vless_outbound_json "$tag" "$address" "$port" "$uuid" "$encryption" "$flow" "$stream_json"
      else
        password="$(urldecode "$userinfo")" || { err "Trojan 密码 URL 解码失败。"; return 1; }
        [[ -n "$security" ]] || security="tls"
        if [[ "$security" == "tls" && -z "$sni" ]]; then
          sni="$address"
        fi
        stream_json="$(build_outbound_stream_json \
          "$transport" "$security" "$sni" "$fp" "$alpn" "$allow_insecure" \
          "$pbk" "$sid" "$spx" "$path" "$host" "$mode" "$service_name" "$authority" "$extra" "$dialer")" || return 1
        build_trojan_outbound_json "$tag" "$address" "$port" "$password" "$stream_json"
      fi
      ;;

    vmess)
      vmess_json="$(base64_decode_flexible "$rest" || true)"
      jq -e 'type == "object"' >/dev/null 2>&1 <<<"$vmess_json" || {
        err "vmess:// Base64 JSON 解码失败。"
        return 1
      }
      address="$(jq -r '.add // empty' <<<"$vmess_json")"
      port="$(jq -r '.port // empty | tostring' <<<"$vmess_json")"
      uuid="$(jq -r '.id // empty' <<<"$vmess_json")"
      cipher="$(jq -r '.scy // "auto"' <<<"$vmess_json")"
      transport="$(jq -r '.net // "tcp"' <<<"$vmess_json")"
      host="$(jq -r '.host // empty' <<<"$vmess_json")"
      path="$(jq -r '.path // empty' <<<"$vmess_json")"
      security="$(jq -r '.tls // empty' <<<"$vmess_json")"
      sni="$(jq -r '.sni // empty' <<<"$vmess_json")"
      alpn="$(jq -r '.alpn // empty' <<<"$vmess_json")"
      fp="$(jq -r '.fp // empty' <<<"$vmess_json")"
      if [[ -z "$SHARE_LINK_IMPORT_REMARK" ]]; then
        SHARE_LINK_IMPORT_REMARK="$(jq -r '.ps // empty' <<<"$vmess_json")"
      fi
      if jq -e '(.allowInsecure == true or .allowInsecure == 1 or .insecure == true or .insecure == 1)' >/dev/null 2>&1 <<<"$vmess_json"; then
        allow_insecure="true"
        SHARE_LINK_IMPORT_INSECURE=1
      fi
      [[ "${security,,}" == "tls" ]] || security="none"
      if [[ "${transport,,}" == "grpc" ]]; then
        service_name="$path"
        authority="$host"
        path=""
        host=""
      fi
      stream_json="$(build_outbound_stream_json \
        "$transport" "$security" "$sni" "$fp" "$alpn" "$allow_insecure" \
        "" "" "" "$path" "$host" "" "$service_name" "$authority" "" "$dialer")" || return 1
      build_vmess_outbound_json "$tag" "$address" "$port" "$uuid" "$cipher" "$stream_json"
      ;;

    ss)
      if [[ "$rest" == *\?* ]]; then
        query="${rest#*\?}"
        rest="${rest%%\?*}"
        IFS='&' read -r -a pairs <<<"$query"
        for pair in "${pairs[@]}"; do
          [[ -n "$pair" ]] || continue
          raw_k="${pair%%=*}"
          raw_v=""
          [[ "$pair" == *=* ]] && raw_v="${pair#*=}"
          k="$(urldecode "$raw_k" || printf '%s' "$raw_k")"
          v="$(urldecode "$raw_v" || printf '%s' "$raw_v")"
          [[ "$k" == "plugin" ]] && plugin="$v"
        done
      fi
      [[ -z "$plugin" ]] || {
        err "暂不支持带 SIP003 plugin 参数的 ss:// 链接导入：$plugin"
        return 1
      }
      rest="${rest%/}"
      if [[ "$rest" == *@* ]]; then
        userinfo="${rest%@*}"
        hostport="${rest##*@}"
        if [[ "$userinfo" == *:* ]]; then
          creds="$(urldecode "$userinfo" || true)"
        else
          creds="$(base64_decode_flexible "$userinfo" || true)"
          if [[ "$creds" != *:* ]]; then
            creds="$(urldecode "$userinfo" || true)"
          fi
        fi
      else
        decoded="$(base64_decode_flexible "$rest" || true)"
        [[ "$decoded" == *@* ]] || { err "ss:// 链接无法解析。"; return 1; }
        creds="${decoded%@*}"
        hostport="${decoded##*@}"
      fi
      [[ "$creds" == *:* ]] || { err "ss:// 缺少加密方式或密码。"; return 1; }
      method="${creds%%:*}"
      password="${creds#*:}"
      [[ -n "$method" && -n "$password" ]] || { err "ss:// 加密方式或密码为空。"; return 1; }
      split_uri_host_port "$hostport" || { err "ss:// 服务器地址或端口无效：$hostport"; return 1; }
      address="$PARSED_URI_HOST"
      port="$PARSED_URI_PORT"

      jq -cn \
        --arg tag "$tag" \
        --arg address "$address" \
        --argjson port "$port" \
        --arg method "$method" \
        --arg password "$password" \
        --arg dialer "$dialer" '
        {
          outbounds: [
            (
              {
                tag: $tag,
                protocol: "shadowsocks",
                settings: {
                  address: $address,
                  port: $port,
                  method: $method,
                  password: $password,
                  level: 0
                }
              }
              + (if $dialer == "" then {} else {streamSettings: {sockopt: {dialerProxy: $dialer}}} end)
            )
          ]
        }
      '
      ;;

    hysteria2|hy2)
      if [[ "$rest" == *\?* ]]; then
        query="${rest#*\?}"
        rest="${rest%%\?*}"
      fi
      [[ "$rest" == *@* ]] || { err "${scheme}:// 链接缺少认证密码或服务器地址。"; return 1; }
      userinfo="${rest%@*}"
      hostport="${rest##*@}"
      auth="$(urldecode "$userinfo")" || { err "Hysteria2 认证密码 URL 解码失败。"; return 1; }
      split_uri_host_port "$hostport" || { err "${scheme}:// 服务器地址或端口无效：$hostport"; return 1; }
      address="$PARSED_URI_HOST"
      port="$PARSED_URI_PORT"

      if [[ -n "$query" ]]; then
        IFS='&' read -r -a pairs <<<"$query"
        for pair in "${pairs[@]}"; do
          [[ -n "$pair" ]] || continue
          raw_k="${pair%%=*}"
          raw_v=""
          [[ "$pair" == *=* ]] && raw_v="${pair#*=}"
          k="$(urldecode "$raw_k" || printf '%s' "$raw_k")"
          v="$(urldecode "$raw_v" || printf '%s' "$raw_v")"
          case "$k" in
            sni) sni="$v" ;;
            insecure|allowInsecure)
              if [[ "$v" == "1" || "${v,,}" == "true" ]]; then
                allow_insecure="true"
                SHARE_LINK_IMPORT_INSECURE=1
              fi
              ;;
            upmbps|up) up="$v" ;;
            downmbps|down) down="$v" ;;
            obfs) obfs="$v" ;;
          esac
        done
      fi

      if [[ -n "$obfs" && "${obfs,,}" != "none" ]]; then
        err "Hysteria2 分享链接包含 obfs=$obfs，当前向导暂不支持自动导入，请使用自定义 JSON。"
        return 1
      fi
      build_hysteria2_outbound_json "$tag" "$address" "$port" "$auth" "$sni" "$up" "$down" "$allow_insecure" "$dialer"
      ;;

    socks5|socks|http)
      rest="${rest%%\?*}"
      rest="${rest%/}"
      if [[ "$rest" == *@* ]]; then
        userinfo="${rest%@*}"
        hostport="${rest##*@}"
        if [[ "$userinfo" != *:* ]]; then
          creds="$(base64_decode_flexible "$userinfo" || true)"
          [[ "$creds" == *:* ]] && userinfo="$creds"
        fi
        if [[ "$userinfo" == *:* ]]; then
          user="$(urldecode "${userinfo%%:*}" || printf '%s' "${userinfo%%:*}")"
          pass="$(urldecode "${userinfo#*:}" || printf '%s' "${userinfo#*:}")"
        else
          user="$(urldecode "$userinfo" || printf '%s' "$userinfo")"
        fi
      else
        hostport="$rest"
      fi
      split_uri_host_port "$hostport" || { err "${scheme}:// 服务器地址或端口无效：$hostport"; return 1; }
      address="$PARSED_URI_HOST"
      port="$PARSED_URI_PORT"
      local proto="$scheme"
      [[ "$proto" == "socks5" ]] && proto="socks"
      jq -cn \
        --arg tag "$tag" \
        --arg protocol "$proto" \
        --arg address "$address" \
        --argjson port "$port" \
        --arg user "$user" \
        --arg pass "$pass" \
        --arg dialer "$dialer" '
        {
          outbounds: [
            (
              {
                tag: $tag,
                protocol: $protocol,
                settings: (
                  {address: $address, port: $port}
                  + (if $user == "" then {} else {user: $user, pass: $pass, level: 0} end)
                )
              }
              + (if $dialer == "" then {} else {streamSettings: {sockopt: {dialerProxy: $dialer}}} end)
            )
          ]
        }
      '
      ;;

    *)
      err "不支持的分享链接协议：${scheme}://"
      return 1
      ;;
  esac
}

import_share_link_outbound() {
  need_xray || return 1
  local uri default_tag tag dialer json
  info "支持协议：vless://、vmess://、trojan://、ss://、hysteria2:// / hy2://、socks5://、http://"
  uri="$(ask_required "粘贴节点分享链接")"
  parse_share_link_to_outbound_json "$uri" "probe" >/dev/null || return 1

  if (( SHARE_LINK_IMPORT_INSECURE )); then
    warn "该分享链接开启了 allowInsecure/insecure（跳过 TLS 证书校验），存在中间人劫持风险。"
    confirm "仍导入跳过 TLS 证书校验（allowInsecure=true）的出站？" || return 1
  fi

  default_tag="${SHARE_LINK_IMPORT_SCHEME}-import"
  if [[ -n "$SHARE_LINK_IMPORT_REMARK" ]]; then
    local candidate
    candidate="$(sanitize_tag "$SHARE_LINK_IMPORT_REMARK")"
    [[ -n "$candidate" && "$candidate" != "inbound" ]] && default_tag="$candidate"
  fi

  tag="$(ask_named_tag "出站" "$default_tag")"
  dialer="$(ask_outbound_dialer_proxy "$tag")" || return 1
  json="$(parse_share_link_to_outbound_json "$uri" "$tag" "$dialer")" || return 1
  safe_write_outbound "$tag" "$json"
}

show_outbound_details() {
  list_outbounds
  local tag file
  tag="$(ask_required "输入要查看的出站 Tag")"
  file="$(find_outbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到出站：$tag"; return; }
  if confirm "显示完整敏感信息（密码、UUID、WireGuard 私钥等）？"; then
    warn "请勿把完整输出粘贴到公开位置。"
    jq --arg tag "$tag" '.outbounds[]? | select(.tag == $tag)' "$file"
  else
    jq --arg tag "$tag" '
      .outbounds[]? | select(.tag == $tag) |
      walk(
        if type == "object" then
          with_entries(
            if (.key | ascii_downcase) as $key |
              ($key == "password" or $key == "pass" or $key == "auth" or $key == "id" or
               $key == "secretkey" or $key == "presharedkey" or $key == "privatekey")
            then .value = "<redacted>" else . end
          )
        else . end
      )
    ' "$file"
  fi
}

outbound_is_referenced() {
  local tag="$1" f
  shopt -s nullglob
  for f in "$CONF_DIR"/*.json; do
    if jq -e --arg tag "$tag" '
      .. | objects |
      select(
        .outboundTag? == $tag or
        .proxySettings?.tag? == $tag or
        .streamSettings?.sockopt?.dialerProxy? == $tag
      )
    ' "$f" >/dev/null 2>&1; then
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

delete_outbound() {
  need_xray || return
  list_outbounds
  local tag file
  tag="$(ask_required "输入要删除的出站 Tag")"
  case "$tag" in
    direct|block)
      err "direct / block 是基础出站，不能删除。"
      return 1
      ;;
  esac
  file="$(find_outbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到出站：$tag"; return 1; }
  [[ "$(basename "$file")" == 20_outbound_*_tail.json ]] || {
    err "该出站不是由新版出站管理器创建，拒绝自动删除：$file"
    return 1
  }
  if outbound_is_referenced "$tag"; then
    err "仍有路由或链式出站引用 $tag，请先删除相关规则。"
    return 1
  fi
  confirm "确认删除出站 $tag？" || return 1
  safe_remove_config_file "$file" "已删除出站：$tag"
}

add_outbound_menu() {
  while true; do
    clear || true
    echo "========== 添加 Xray 出站 =========="
    echo "1) Freedom 直连（自动 / 强制 IPv4 / 强制 IPv6 / 指定源 IP）"
    echo "2) SOCKS5（适合连接本机 WARP 或远程代理）"
    echo "3) HTTP Proxy（仅 TCP）"
    echo "4) WireGuard / WARP"
    echo "5) Shadowsocks"
    echo "6) VLESS（REALITY / TLS，支持链式 dialerProxy）"
    echo "7) VMess（支持链式 dialerProxy）"
    echo "8) Trojan（支持链式 dialerProxy）"
    echo "9) Hysteria2（支持链式 dialerProxy）"
    echo "10) 从分享链接导入出站（vless/vmess/trojan/ss/hy2/socks5/http）"
    echo "11) 导入标准 WireGuard / WARP .conf"
    echo "12) 自定义 Outbound JSON"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) add_freedom_outbound; pause ;;
      2) add_plain_proxy_outbound "socks"; pause ;;
      3) add_plain_proxy_outbound "http"; pause ;;
      4) add_wireguard_outbound; pause ;;
      5) add_shadowsocks_outbound; pause ;;
      6) add_vless_outbound; pause ;;
      7) add_vmess_outbound; pause ;;
      8) add_trojan_outbound; pause ;;
      9) add_hysteria2_outbound; pause ;;
      10) import_share_link_outbound; pause ;;
      11) import_wireguard_outbound; pause ;;
      12) import_custom_outbound; pause ;;
      0) return ;;
    esac
  done
}

outbound_menu() {
  while true; do
    clear || true
    echo "========== 出站管理 =========="
    echo "1) 添加出站"
    echo "2) 查看出站列表"
    echo "3) 查看某出站配置"
    echo "4) 设置 / 清除链式代理（dialerProxy）"
    echo "5) 删除出站"
    echo "6) 测试完整 Xray 配置"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) add_outbound_menu ;;
      2) list_outbounds; pause ;;
      3) show_outbound_details || true; pause ;;
      4) configure_outbound_dialer_proxy || true; pause ;;
      5) delete_outbound || true; pause ;;
      6) test_config || true; pause ;;
      0) return ;;
    esac
  done
}

has_private_ip_block_rule() {
  local inbound_tag="${1:-}"
  local -a files=()
  shopt -s nullglob
  files=("$CONF_DIR"/*.json)
  shopt -u nullglob
  (( ${#files[@]} > 0 )) || return 1
  jq -se --arg tag "$inbound_tag" '
    (["block"] + [.[].outbounds[]? | select(.protocol == "blackhole") | .tag // empty]) as $blocks |
    any(.[].routing.rules[]?;
      ((.outboundTag // "") as $ot | $blocks | index($ot) != null) and
      ((.ip // []) | index("geoip:private") != null) and
      ((.domain // []) | length == 0) and ((.port // "") == "") and ((.protocol // []) | length == 0) and
      (((.inboundTag // []) | length == 0) or ($tag != "" and ((.inboundTag // []) | index($tag) != null)))
    )
  ' "${files[@]}" >/dev/null 2>&1
}

routing_conflict_files() {
  local f
  shopt -s nullglob
  for f in "$CONF_DIR"/*.json; do
    [[ "$f" == "$ROUTING_FILE" ]] && continue
    if jq -e 'has("routing")' "$f" >/dev/null 2>&1; then
      printf '%s\n' "$f"
    fi
  done
  shopt -u nullglob
}

routing_ready() {
  local conflicts
  conflicts="$(routing_conflict_files)"
  if [[ -n "$conflicts" ]]; then
    err "检测到其他配置文件已经定义 routing，自动管理可能覆盖旧规则："
    printf '%s\n' "$conflicts" >&2
    warn "请先手动合并/移除旧 routing；本脚本不会擅自接管。"
    return 1
  fi
}

current_routing_json() {
  if [[ -f "$ROUTING_FILE" ]]; then
    cat "$ROUTING_FILE"
  else
    jq -cn '{routing:{domainStrategy:"IPIfNonMatch",rules:[]}}'
  fi
}

route_tag_exists() {
  local tag="$1"
  [[ -f "$ROUTING_FILE" ]] &&
    jq -e --arg tag "$tag" '.routing.rules[]? | select(.ruleTag == $tag)' "$ROUTING_FILE" >/dev/null 2>&1
}

ask_route_tag() {
  local default="$1" tag
  while true; do
    tag="$(ask_default "规则名称/RuleTag" "$default")"
    tag="$(sanitize_tag "$tag")"
    if ! route_tag_exists "$tag"; then
      printf '%s' "$tag"
      return
    fi
    warn "路由规则 $tag 已存在，请换一个名称。"
  done
}

write_routing_json() {
  local json="$1" message="$2"
  routing_ready || return
  safe_write_config_file "$(basename "$ROUTING_FILE")" "$json" "$message"
}

append_route_rule() {
  local rule="$1" message="$2" current next
  routing_ready || return
  current="$(current_routing_json)"
  next="$(jq -c --argjson rule "$rule" '
    .routing.rules = (
      [(.routing.rules // [])[] | select(.ruleTag != "manager-default")]
      + [$rule]
      + [(.routing.rules // [])[] | select(.ruleTag == "manager-default")]
    )
  ' <<<"$current")"
  write_routing_json "$next" "$message"
}

add_inbound_route_rule() {
  local inbound="$1" outbound="$2" rule_tag rule
  [[ "$outbound" != "direct" ]] || return 0
  rule_tag="forward-$(sanitize_tag "$inbound")"
  if route_tag_exists "$rule_tag"; then
    warn "已存在端口转发路由：$rule_tag"
    return 0
  fi
  rule="$(jq -cn \
    --arg rule_tag "$rule_tag" --arg inbound "$inbound" --arg outbound "$outbound" '
    {
      type:"field",
      ruleTag:$rule_tag,
      inboundTag:[$inbound],
      outboundTag:$outbound
    }
  ')"
  append_route_rule "$rule" "已将入站 $inbound 路由到出站 $outbound"
}

list_routing_rules() {
  routing_ready || return
  if [[ ! -f "$ROUTING_FILE" ]]; then
    echo "暂无由本脚本管理的路由规则。"
    return
  fi
  echo
  printf "%-5s %-24s %-48s %-20s\n" "序号" "RULE TAG" "MATCH" "TARGET"
  printf "%-5s %-24s %-48s %-20s\n" "-----" "------------------------" "------------------------------------------------" "--------------------"
  jq -r '
    .routing.rules // [] |
    to_entries[] |
    .key as $index | .value as $rule |
    [
      (($index + 1) | tostring),
      ($rule.ruleTag // ("rule-" + (($index + 1) | tostring))),
      (
        [
          (if $rule.inboundTag then "in=" + ($rule.inboundTag | join(",")) else empty end),
          (if $rule.domain then "domain=" + ($rule.domain | join(",")) else empty end),
          (if $rule.ip then "ip=" + ($rule.ip | join(",")) else empty end),
          (if $rule.port then "port=" + ($rule.port | tostring) else empty end),
          (if $rule.network then "net=" + $rule.network else empty end),
          (if $rule.protocol then "proto=" + ($rule.protocol | join(",")) else empty end)
        ] | join(";")
      ),
      ($rule.outboundTag // ("balancer:" + ($rule.balancerTag // "-")))
    ] | @tsv
  ' "$ROUTING_FILE" |
  while IFS=$'\t' read -r index tag match target; do
    printf "%-5s %-24s %-48s %-20s\n" "$index" "$tag" "${match:--}" "$target"
  done
  echo
  printf "Domain strategy: %s\n\n" "$(jq -r '.routing.domainStrategy // "AsIs"' "$ROUTING_FILE")"
}

add_domain_route() {
  local tag domains outbound domains_json rule
  tag="$(ask_route_tag "domain-route")"
  domains="$(ask_required "域名规则，逗号分隔（如 geosite:google,domain:example.com）")"
  domains_json="$(csv_to_json_array "$domains")"
  outbound="$(choose_outbound_tag)"
  rule="$(jq -cn \
    --arg tag "$tag" --arg outbound "$outbound" --argjson domains "$domains_json" '
    {type:"field",ruleTag:$tag,domain:$domains,outboundTag:$outbound}
  ')"
  append_route_rule "$rule" "已添加域名路由：$tag"
}

add_ip_route() {
  local tag ips outbound ips_json rule
  tag="$(ask_route_tag "ip-route")"
  ips="$(ask_required "IP/CIDR/GeoIP，逗号分隔（如 geoip:telegram,1.1.1.0/24）")"
  ips_json="$(csv_to_json_array "$ips")"
  outbound="$(choose_outbound_tag)"
  rule="$(jq -cn \
    --arg tag "$tag" --arg outbound "$outbound" --argjson ips "$ips_json" '
    {type:"field",ruleTag:$tag,ip:$ips,outboundTag:$outbound}
  ')"
  append_route_rule "$rule" "已添加 IP 路由：$tag"
}

add_inbound_route() {
  local tag inbound outbound rule
  list_inbounds
  tag="$(ask_route_tag "inbound-route")"
  inbound="$(ask_required "入站 Tag")"
  inbound_tag_exists "$inbound" || { err "未找到入站 Tag：$inbound"; return; }
  outbound="$(choose_outbound_tag)"
  rule="$(jq -cn \
    --arg tag "$tag" --arg inbound "$inbound" --arg outbound "$outbound" '
    {type:"field",ruleTag:$tag,inboundTag:[$inbound],outboundTag:$outbound}
  ')"
  append_route_rule "$rule" "已添加入站路由：$tag"
}

add_ip_family_route() {
  local family="$1" tag outbound cidr rule
  if [[ "$family" == "4" ]]; then
    tag="$(ask_route_tag "ipv4-route")"
    cidr="0.0.0.0/0"
  else
    tag="$(ask_route_tag "ipv6-route")"
    cidr="::/0"
  fi
  outbound="$(choose_outbound_tag)"
  rule="$(jq -cn \
    --arg tag "$tag" --arg cidr "$cidr" --arg outbound "$outbound" '
    {type:"field",ruleTag:$tag,ip:[$cidr],outboundTag:$outbound}
  ')"
  append_route_rule "$rule" "已添加 IPv${family} 全局路由：$tag"
}

add_china_direct_preset() {
  local current next
  routing_ready || return
  if route_tag_exists "cn-domain-direct" || route_tag_exists "cn-ip-direct"; then
    err "中国大陆直连预设已经存在。"
    return
  fi
  current="$(current_routing_json)"
  next="$(jq -c '
    .routing.rules = (
      [(.routing.rules // [])[] | select(.ruleTag != "manager-default")]
      + [
      {
        type:"field",
        ruleTag:"cn-domain-direct",
        domain:["geosite:cn"],
        outboundTag:"direct"
      },
      {
        type:"field",
        ruleTag:"cn-ip-direct",
        ip:["geoip:cn"],
        outboundTag:"direct"
      }
      ]
      + [(.routing.rules // [])[] | select(.ruleTag == "manager-default")]
    )
  ' <<<"$current")"
  write_routing_json "$next" "已添加中国大陆域名/IP直连预设"
}

add_service_route_preset() {
  local choice service geosite geoip="" outbound domain_tag ip_tag current next
  echo "1) Google"
  echo "2) Telegram（域名 + IP）"
  echo "3) OpenAI"
  echo "4) Netflix（域名 + IP）"
  echo "5) YouTube"
  choice="$(ask_default "请选择" "3")"
  case "$choice" in
    1) service="google"; geosite="geosite:google" ;;
    2) service="telegram"; geosite="geosite:telegram"; geoip="geoip:telegram" ;;
    4) service="netflix"; geosite="geosite:netflix"; geoip="geoip:netflix" ;;
    5) service="youtube"; geosite="geosite:youtube" ;;
    *) service="openai"; geosite="geosite:openai" ;;
  esac
  outbound="$(choose_outbound_tag)"
  domain_tag="service-${service}-domain"
  ip_tag="service-${service}-ip"
  if route_tag_exists "$domain_tag" || { [[ -n "$geoip" ]] && route_tag_exists "$ip_tag"; }; then
    err "${service} 预设已经存在。"
    return
  fi
  current="$(current_routing_json)"
  next="$(jq -c \
    --arg domain_tag "$domain_tag" --arg ip_tag "$ip_tag" \
    --arg geosite "$geosite" --arg geoip "$geoip" --arg outbound "$outbound" '
    .routing.rules = (
      [(.routing.rules // [])[] | select(.ruleTag != "manager-default")]
      + [{
          type:"field",
          ruleTag:$domain_tag,
          domain:[$geosite],
          outboundTag:$outbound
        }]
      + (
          if $geoip == "" then []
          else [{
            type:"field",
            ruleTag:$ip_tag,
            ip:[$geoip],
            outboundTag:$outbound
          }]
          end
        )
      + [(.routing.rules // [])[] | select(.ruleTag == "manager-default")]
    )
  ' <<<"$current")"
  write_routing_json "$next" "已添加 ${service} 分流预设 → $outbound"
}

add_block_preset() {
  local kind="$1" tag rule current next
  case "$kind" in
    ads)
      tag="$(ask_route_tag "block-ads")"
      rule="$(jq -cn --arg tag "$tag" '
        {type:"field",ruleTag:$tag,domain:["geosite:category-ads-all"],outboundTag:"block"}
      ')"
      ;;
    bittorrent)
      tag="$(ask_route_tag "block-bittorrent")"
      rule="$(jq -cn --arg tag "$tag" '
        {type:"field",ruleTag:$tag,protocol:["bittorrent"],outboundTag:"block"}
      ')"
      warn "BT 识别依赖入站 sniffing，且加密/混淆 BT 可能无法完全识别。"
      ;;
    private)
      routing_ready || return 1
      if route_tag_exists "block-private" || has_private_ip_block_rule; then
        warn "私有地址拦截规则已存在。"
        return 0
      fi
      rule='{"type":"field","ruleTag":"block-private","ip":["geoip:private"],"outboundTag":"block"}'
      current="$(current_routing_json)"
      next="$(jq -c --argjson rule "$rule" '
        .routing.rules = ([$rule] + [(.routing.rules // [])[] | select(.ruleTag != "manager-default")] + [(.routing.rules // [])[] | select(.ruleTag == "manager-default")])
      ' <<<"$current")"
      write_routing_json "$next" "已添加私有地址拦截预设：block-private" || return 1
      info "已将 block-private 置顶；若端口转发目标为本机/内网地址，可在路由菜单调整规则顺序。"
      return 0
      ;;
    *)
      return 1
      ;;
  esac
  append_route_rule "$rule" "已添加拦截规则：$tag"
}

set_default_outbound_route() {
  local outbound current next
  outbound="$(choose_outbound_tag "最终默认出站" "direct")"
  current="$(current_routing_json)"
  next="$(jq -c --arg outbound "$outbound" '
    .routing.rules = (
      [(.routing.rules // [])[] | select(.ruleTag != "manager-default")]
      + [{
          type:"field",
          ruleTag:"manager-default",
          network:"tcp,udp",
          outboundTag:$outbound
        }]
    )
  ' <<<"$current")"
  write_routing_json "$next" "已设置最终默认出站：$outbound"
}

remove_managed_route_tag() {
  local tag="$1" current next
  [[ -f "$ROUTING_FILE" ]] || return 0
  route_tag_exists "$tag" || return 0
  routing_ready || return 1
  current="$(current_routing_json)"
  next="$(jq -c --arg tag "$tag" '
    .routing.rules = [(.routing.rules // [])[] | select(.ruleTag != $tag)]
  ' <<<"$current")"
  write_routing_json "$next" "已清理关联路由：$tag"
}

import_custom_route_rule() {
  local tmp input tag rule
  tag="$(ask_route_tag "custom-route")"
  echo '请粘贴单个 RuleObject JSON，输入完成后按 Ctrl-D：'
  tmp="$(mktemp)"
  cat >"$tmp"
  input="$(cat "$tmp")"
  rm -f "$tmp"
  jq -e '
    type == "object" and
    ((.outboundTag? | type == "string") or (.balancerTag? | type == "string"))
  ' >/dev/null <<<"$input" || {
    err "规则必须是 JSON 对象，并包含 outboundTag 或 balancerTag。"
    return
  }
  rule="$(jq -c --arg tag "$tag" '. + {type:"field",ruleTag:$tag}' <<<"$input")"
  append_route_rule "$rule" "已添加自定义路由：$tag"
}

delete_routing_rule() {
  routing_ready || return
  [[ -f "$ROUTING_FILE" ]] || { warn "暂无路由规则。"; return; }
  list_routing_rules
  local number count current next name
  number="$(ask_required "要删除的规则序号")"
  [[ "$number" =~ ^[0-9]+$ ]] || { err "序号无效。"; return; }
  count="$(jq '.routing.rules | length' "$ROUTING_FILE")"
  (( number >= 1 && number <= count )) || { err "序号超出范围。"; return; }
  name="$(jq -r --argjson index "$((number - 1))" '.routing.rules[$index].ruleTag // "unnamed"' "$ROUTING_FILE")"
  confirm "确认删除路由 $name？" || return
  current="$(current_routing_json)"
  next="$(jq -c --argjson index "$((number - 1))" '
    .routing.rules |= del(.[$index])
  ' <<<"$current")"
  write_routing_json "$next" "已删除路由：$name"
}

move_routing_rule() {
  routing_ready || return
  [[ -f "$ROUTING_FILE" ]] || { warn "暂无路由规则。"; return; }
  list_routing_rules
  local number direction count index target current next
  number="$(ask_required "要移动的规则序号")"
  [[ "$number" =~ ^[0-9]+$ ]] || { err "序号无效。"; return; }
  count="$(jq '.routing.rules | length' "$ROUTING_FILE")"
  (( number >= 1 && number <= count )) || { err "序号超出范围。"; return; }
  direction="$(ask_default "方向 u=上移 / d=下移" "u")"
  index=$((number - 1))
  if [[ "${direction,,}" == "d" ]]; then
    target=$((index + 1))
  else
    target=$((index - 1))
  fi
  (( target >= 0 && target < count )) || { warn "已经在最前或最后。"; return; }
  current="$(current_routing_json)"
  next="$(jq -c --argjson index "$index" --argjson target "$target" '
    .routing.rules as $rules |
    .routing.rules[$index] = $rules[$target] |
    .routing.rules[$target] = $rules[$index]
  ' <<<"$current")"
  write_routing_json "$next" "已调整路由优先级"
}

set_routing_domain_strategy() {
  local strategy current next
  echo "1) AsIs（只按域名规则匹配，不为 IP 规则额外解析）"
  echo "2) IPIfNonMatch（域名未命中时再解析 IP，推荐）"
  echo "3) IPOnDemand（遇到 IP 规则立即解析）"
  strategy="$(ask_default "请选择" "2")"
  case "$strategy" in
    1) strategy="AsIs" ;;
    3) strategy="IPOnDemand" ;;
    *) strategy="IPIfNonMatch" ;;
  esac
  current="$(current_routing_json)"
  next="$(jq -c --arg strategy "$strategy" '.routing.domainStrategy = $strategy' <<<"$current")"
  write_routing_json "$next" "已设置路由域名策略：$strategy"
}

add_routing_rule_menu() {
  while true; do
    clear || true
    echo "========== 添加路由/分流 =========="
    echo "1) 常用服务（Google / Telegram / OpenAI / Netflix / YouTube）"
    echo "2) 域名 / GeoSite → 指定出站"
    echo "3) IP / CIDR / GeoIP → 指定出站"
    echo "4) 指定入站的全部流量 → 指定出站"
    echo "5) 所有 IPv4 目标 → 指定出站"
    echo "6) 所有 IPv6 目标 → 指定出站"
    echo "7) 中国大陆域名 + IP 直连预设"
    echo "8) 广告域名拦截预设"
    echo "9) BitTorrent 拦截预设"
    echo "10) 私有地址拦截预设（geoip:private → block，推荐）"
    echo "11) 设置最终默认出站"
    echo "12) 自定义 RuleObject JSON"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) add_service_route_preset; pause ;;
      2) add_domain_route; pause ;;
      3) add_ip_route; pause ;;
      4) add_inbound_route; pause ;;
      5) add_ip_family_route "4"; pause ;;
      6) add_ip_family_route "6"; pause ;;
      7) add_china_direct_preset; pause ;;
      8) add_block_preset "ads"; pause ;;
      9) add_block_preset "bittorrent"; pause ;;
      10) add_block_preset "private"; pause ;;
      11) set_default_outbound_route; pause ;;
      12) import_custom_route_rule; pause ;;
      0) return ;;
    esac
  done
}

routing_menu() {
  local prompted_private=0 ans priv_status
  while true; do
    clear || true
    if (( ! prompted_private )) && [[ ! -f "$ROUTING_FILE" ]] &&
       routing_ready >/dev/null 2>&1 && ! has_private_ip_block_rule; then
      prompted_private=1
      read -r -p "尚未初始化路由，是否默认启用私有地址拦截（geoip:private → block，推荐）？ [Y/n]: " ans || true
      if [[ -z "$ans" || "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
        add_block_preset "private" || true
      fi
    fi
    if has_private_ip_block_rule; then priv_status="已启用"; else priv_status="未启用"; fi
    echo "========== 路由与分流 =========="
    echo "规则从上到下匹配，命中第一条后停止。私有地址拦截：$priv_status"
    echo "1) 添加规则 / 常用预设"
    echo "2) 查看规则顺序"
    echo "3) 删除规则"
    echo "4) 上移 / 下移规则"
    echo "5) 设置 Domain Strategy"
    echo "6) 查看完整 routing JSON"
    echo "7) 一键启用私有地址拦截（geoip:private → block）"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) routing_ready && add_routing_rule_menu ;;
      2) list_routing_rules; pause ;;
      3) delete_routing_rule; pause ;;
      4) move_routing_rule; pause ;;
      5) routing_ready && set_routing_domain_strategy; pause ;;
      6)
        routing_ready && {
          if [[ -f "$ROUTING_FILE" ]]; then jq . "$ROUTING_FILE"; else echo "暂无路由配置。"; fi
        }
        pause
        ;;
      7) routing_ready && add_block_preset "private"; pause ;;
      0) return ;;
    esac
  done
}

xray_version_normalize() {
  local input="$1" trimmed
  trimmed="${input#"${input%%[![:space:]]*}"}"
  trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
  [[ "$trimmed" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf 'v%s' "${trimmed#v}"
}

# Numeric three-segment comparison; prints '>', '<' or '='. Never uses string
# ordering so v26.10.0 > v26.9.9.
xray_version_compare() {
  local a="$1" b="$2" a_part b_part index
  a="${a#v}"
  b="${b#v}"
  [[ "$a" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 2
  [[ "$b" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 2
  local -a a_parts b_parts
  IFS=. read -r -a a_parts <<<"$a"
  IFS=. read -r -a b_parts <<<"$b"
  for index in 0 1 2; do
    a_part="${a_parts[$index]}"
    b_part="${b_parts[$index]}"
    if (( 10#$a_part > 10#$b_part )); then
      printf '>'
      return 0
    elif (( 10#$a_part < 10#$b_part )); then
      printf '<'
      return 0
    fi
  done
  printf '='
}

xray_version_action() {
  local cmp
  cmp="$(xray_version_compare "$1" "$2")" || return 1
  case "$cmp" in
    '>') printf 'downgrade' ;;
    '<') printf 'upgrade' ;;
    '=') printf 'reinstall' ;;
  esac
}

xray_current_version() {
  local line
  xray_exists || return 1
  line="$(
    "$XRAY_BIN" version 2>/dev/null | head -n 1 ||
      "$XRAY_BIN" -version 2>/dev/null | head -n 1 || true
  )"
  [[ "$line" =~ Xray[[:space:]]+([^[:space:]]+) ]] || return 1
  xray_version_normalize "${BASH_REMATCH[1]}" || return 1
}

# GitHub core release asset for the current CPU architecture.
xray_github_asset_name() {
  case "$(uname -m)" in
    x86_64|amd64) printf 'Xray-linux-64.zip' ;;
    aarch64|arm64) printf 'Xray-linux-arm64-v8a.zip' ;;
    *)
      err "当前架构暂无对应的 GitHub Xray 资产：$(uname -m)"
      return 1
      ;;
  esac
}

xray_github_api() {
  local path="$1" out="$2"
  curl_net -fsSL --retry 3 --connect-timeout 12 --max-time 60 \
    -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/XTLS/Xray-core$path" -o "$out"
}

# Download the release list and validate it is a JSON array.
xray_github_fetch_releases() {
  local out="$1"
  xray_github_api "/releases?per_page=100" "$out" || return 1
  jq -ce 'type == "array"' "$out" >/dev/null 2>&1 || {
    err "GitHub Releases 返回了无法解析的内容。"
    return 1
  }
}

# Latest published release (drafts excluded, prereleases allowed) that ships
# the asset for this architecture. Prints one line: tag<TAB>prerelease.
# GitHub's /releases/latest only tracks stable, so this intentionally uses
# the list endpoint.
xray_github_latest_published() {
  local releases_file="$1" asset_name="$2"
  jq -r --arg asset "$asset_name" '
    def has_asset:
      ([.assets[]? | select(.name == $asset)] | length) == 1;
    [.[] | select(
        (.draft // false) != true and
        (.tag_name | type == "string") and
        ((.published_at // null) | type == "string") and
        has_asset
      )]
    | sort_by(.published_at)
    | last
    | if . == null then empty else
        "\(.tag_name)\t\(.prerelease // false)"
      end
  ' "$releases_file" 2>/dev/null
}

# Latest stable release (draft=false, prerelease=false) with our asset.
xray_github_latest_stable() {
  local releases_file="$1" asset_name="$2"
  jq -r --arg asset "$asset_name" '
    def has_asset:
      ([.assets[]? | select(.name == $asset)] | length) == 1;
    [.[] | select(
        (.draft // false) != true and
        (.prerelease // false) != true and
        (.tag_name | type == "string") and
        ((.published_at // null) | type == "string") and
        has_asset
      )]
    | sort_by(.published_at)
    | last
    | if . == null then empty else
        "\(.tag_name)\tfalse"
      end
  ' "$releases_file" 2>/dev/null
}

# Installable history entries, newest first, drafts excluded, our asset
# required. Prints one "tag<TAB>prerelease<TAB>date" line per release.
xray_github_release_history() {
  local releases_file="$1" asset_name="$2" limit="${3:-15}"
  jq -r --arg asset "$asset_name" --argjson limit "$limit" '
    def has_asset:
      ([.assets[]? | select(.name == $asset)] | length) == 1;
    [.[] | select(
        (.draft // false) != true and
        (.tag_name | type == "string") and
        ((.published_at // null) | type == "string") and
        has_asset
      )]
    | sort_by(.published_at)
    | reverse
    | .[0:$limit]
    | .[]
    | "\(.tag_name)\t\(.prerelease // false)\t\(.published_at[0:10])"
  ' "$releases_file" 2>/dev/null
}

# Verify that a normalized tag exists, is published (non-draft), and ships the
# asset for this architecture. Prints "tag<TAB>prerelease" on success.
xray_github_lookup_tag() {
  local releases_file="$1" tag="$2" asset_name="$3"
  jq -re --arg tag "$tag" --arg asset "$asset_name" '
    def has_asset:
      ([.assets[]? | select(.name == $asset)] | length) == 1;
    [.[] | select(
        (.draft // false) != true and
        .tag_name == $tag and
        (.tag_name | type == "string") and
        ((.published_at // null) | type == "string") and
        has_asset
      )]
    | if length != 1 then empty else
        "\($tag)\t\(.[0].prerelease // false)"
      end
  ' "$releases_file" 2>/dev/null
}

xray_release_label() {
  local prerelease="$1"
  if [[ "$prerelease" == "true" ]]; then
    printf 'Pre-release'
  else
    printf 'Stable'
  fi
}

# Interactively normalize a user-supplied version and validate it against the
# fetched release list. Prints "tag<TAB>prerelease" on success.
xray_ask_manual_version() {
  local releases_file="$1" input tag
  input="$(ask_required "输入 Xray 版本（例如 v26.9.9）")" || return 1
  tag="$(xray_version_normalize "$input" 2>/dev/null)" || {
    warn "版本格式无效，仅接受 vX.Y.Z（例如 v26.9.9）。"
    return 1
  }
  xray_github_lookup_tag "$releases_file" "$tag" "$(xray_github_asset_name)" || {
    warn "GitHub 上没有找到可安装的 Release：$tag（不存在、Draft 或缺少当前架构 ZIP）。"
    return 1
  }
}

# Shown when the GitHub Releases API cannot be reached at all.
# rc 0 + output "tag<TAB>prerelease": a validated manual version was chosen.
# rc 0 + no output: retry succeeded, the release list file is populated and
# the caller should continue with the normal menu.
# rc 1: cancelled.
xray_release_fetch_failure_menu() {
  local releases_file="$1" tag
  while true; do
    err "无法获取 Xray Release 列表（网络、GitHub API 限额或 JSON 异常）。"
    echo "1) 重试"
    echo "2) 手动输入版本"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1)
        if xray_github_fetch_releases "$releases_file"; then
          return 0
        fi
        ;;
      2)
        # Manual input still needs the tag metadata, so one targeted fetch is
        # attempted; without it we refuse to install blindly.
        if xray_github_fetch_releases "$releases_file"; then
          tag="$(xray_ask_manual_version "$releases_file")" || continue
          printf '%s' "$tag"
          return 0
        else
          err "无法验证手动输入的版本元数据，拒绝盲目安装。"
        fi
        ;;
      0) return 1 ;;
      *) warn "无效选择。" ;;
    esac
  done
}

xray_confirm_downgrade() {
  local current="$1" target="$2"
  warn "检测到这是降级操作。"
  echo "当前版本：$current"
  echo "目标版本：$target"
  echo
  echo "降级可能导致现有配置与旧 Core 不兼容。"
  confirm "确认继续？"
}

xray_report_target_action() {
  local current="$1" target="$2" action
  action="$(xray_version_action "$current" "$target")" || return 1
  echo "当前版本：$current"
  echo "目标版本：$target"
  case "$action" in
    upgrade) echo "操作类型：升级" ;;
    downgrade) echo "操作类型：降级" ;;
    reinstall) echo "操作类型：重装（版本相同）" ;;
  esac
}

# Backup the live xray binary into the managed backup tree; prints the
# backup directory path on success.
xray_backup_core() {
  local stamp backup n=0
  [[ -f "$XRAY_BIN" ]] || return 1
  ensure_layout
  stamp="$(date +%Y%m%d-%H%M%S)"
  backup="$BACKUP_DIR/xray-core-$stamp"
  while [[ -e "$backup" ]]; do
    n=$((n + 1))
    backup="$BACKUP_DIR/xray-core-$stamp-$n"
  done
  mkdir -p "$backup" || return 1
  cp -a "$XRAY_BIN" "$backup/xray" || {
    rm -rf "$backup"
    return 1
  }
  printf '%s' "$backup"
}

# Restore a backup made by xray_backup_core; atomic rename into place.
xray_restore_core() {
  local backup="$1"
  [[ -f "$backup/xray" ]] || return 1
  mkdir -p "$(dirname "$XRAY_BIN")"
  install -m 755 "$backup/xray" "${XRAY_BIN}.restore" || return 1
  mv -f "${XRAY_BIN}.restore" "$XRAY_BIN" || {
    rm -f "${XRAY_BIN}.restore"
    return 1
  }
}

xray_service_active() {
  case "$INIT_SYS" in
    systemd) systemctl is-active --quiet xray ;;
    openrc) rc-service xray status >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

# Restore the pre-update binary and bring the old version back up.
xray_rollback_after_failure() {
  local backup="$1"
  [[ -n "$backup" ]] || return 1
  err "正在恢复更新前的 Xray Core..."
  if xray_restore_core "$backup"; then
    warn "已恢复旧 Xray：$backup"
  else
    err "恢复旧 Xray 失败，请手动检查 $backup。"
    return 1
  fi
  service_restart >/dev/null 2>&1 || true
}

# Post-install verification: binary runs, current config tests, service comes
# up. Rolls back to $backup on any failure. Returns 0 only if all checks pass.
xray_verify_new_core() {
  local backup="$1" rc=0

  ensure_layout
  if ! "$XRAY_BIN" version >/dev/null 2>&1 && ! "$XRAY_BIN" -version >/dev/null 2>&1; then
    err "新安装的 Xray 无法执行。"
    rc=1
  elif ! test_config; then
    err "新 Xray 无法通过当前配置测试。"
    rc=1
  fi

  if (( rc == 0 )); then
    if ! service_restart; then
      err "服务重启失败。"
      rc=1
    elif ! xray_service_active; then
      err "服务启动后未进入运行状态。"
      rc=1
    fi
  fi

  if (( rc != 0 )); then
    xray_rollback_after_failure "$backup" || true
    return 1
  fi
  return 0
}

xray_install_selected_version() {
  # Install an exact version. Backs up the live binary first and rolls back
  # automatically if the installer, binary check, config test or service
  # restart fails. Returns 0 only when everything succeeded.
  local target="$1" current backup=""
  current="$(xray_current_version 2>/dev/null || printf '未安装')"

  if [[ "$current" != "未安装" ]]; then
    backup="$(xray_backup_core)" || {
      err "无法备份当前 Xray，已停止更新。"
      return 1
    }
    info "已备份当前 Xray：$backup"
  fi

  local tmp
  tmp="$(mktemp -d)"

  if [[ "$INIT_SYS" == "systemd" ]]; then
    info "使用 XTLS 官方 systemd 安装器安装 Xray $target..."
    if ! download_to_tmp "$OFFICIAL_INSTALLER" "$tmp/install-release.sh" ||
       ! run_systemd_installer "$tmp/install-release.sh" install --version "$target"; then
      err "官方安装器未能安装 Xray $target。"
      xray_rollback_after_failure "$backup" || true
      rm -rf "$tmp"
      return 1
    fi
  elif [[ "$INIT_SYS" == "openrc" && "$PKG_MGR" == "apk" ]]; then
    # The XTLS Alpine installer does not support --version, so fetch the
    # verified release asset here and reuse the offline import logic.
    info "为 Alpine 获取并校验 Xray $target 官方 ZIP..."
    if ! xray_openrc_install_version "$target" "$tmp"; then
      err "Alpine 安装 Xray $target 失败。"
      xray_rollback_after_failure "$backup" || true
      rm -rf "$tmp"
      return 1
    fi
    configure_openrc_confdir
  else
    err "当前系统无法自动安装指定版本。"
    rm -rf "$tmp"
    return 1
  fi

  rm -rf "$tmp"
  xray_verify_new_core "$backup"
}

# Fallback for CPU architectures without a version-selectable asset: use the
# official installer default version, but keep the backup + post-install
# rollback guarantees of the versioned path.
xray_install_official_default() {
  local current backup="" tmp
  current="$(xray_current_version 2>/dev/null || printf '未安装')"

  if [[ "$current" != "未安装" ]]; then
    backup="$(xray_backup_core)" || {
      err "无法备份当前 Xray，已停止更新。"
      return 1
    }
    info "已备份当前 Xray：$backup"
  fi

  tmp="$(mktemp -d)"
  if [[ "$INIT_SYS" == "systemd" ]]; then
    if ! download_to_tmp "$OFFICIAL_INSTALLER" "$tmp/install-release.sh" ||
       ! run_systemd_installer "$tmp/install-release.sh" install; then
      err "官方安装器未能更新 Xray。"
      xray_rollback_after_failure "$backup" || true
      rm -rf "$tmp"
      return 1
    fi
  elif [[ "$INIT_SYS" == "openrc" && "$PKG_MGR" == "apk" ]]; then
    if ! download_to_tmp "$OFFICIAL_ALPINE_INSTALLER" "$tmp/install-release.sh" ||
       ! run_alpine_installer "$tmp/install-release.sh"; then
      err "官方 Alpine 安装器未能更新 Xray。"
      xray_rollback_after_failure "$backup" || true
      rm -rf "$tmp"
      return 1
    fi
    configure_openrc_confdir
  else
    err "当前系统无法自动更新。"
    rm -rf "$tmp"
    return 1
  fi

  rm -rf "$tmp"
  xray_verify_new_core "$backup"
}

# Alpine/OpenRC cannot use the official installer with --version, so download
# the exact verified release ZIP and import it through the same offline path
# used by Cloudflare and offline installs.
xray_openrc_install_version() {
  local target="$1" tmp="$2"
  local releases_file release_json asset_name url dgst_url dgst_file="" verify_status

  releases_file="$tmp/releases.json"
  xray_github_fetch_releases "$releases_file" || return 1

  asset_name="$(xray_github_asset_name)" || return 1
  release_json="$(xray_github_release_for_tag "$releases_file" "$target" "$asset_name")" || {
    err "GitHub 上没有找到 $target 的可安装资产。"
    return 1
  }

  url="$(jq -r '.assets[0].browser_download_url' <<<"$release_json")"
  [[ "$url" == "https://github.com/XTLS/Xray-core/releases/download/$target/$asset_name" ]] || {
    err "拒绝非官方下载地址：$url"
    return 1
  }

  download_to_tmp "$url" "$tmp/$asset_name" || return 1

  # Fetch the official .dgst when the release publishes it, for cross-checking
  # against the GitHub API digest.
  dgst_url="$(
    jq -r --arg tag "$target" --arg asset "${asset_name}.dgst" '
      [.[] | select((.draft // false) != true and .tag_name == $tag)]
      | if length == 1 then
          [.[0].assets[]? | select(.name == $asset)
           | select(.browser_download_url ==
                    "https://github.com/XTLS/Xray-core/releases/download/\($tag)/\($asset)")]
          | .[0].browser_download_url // empty
        else empty end
    ' "$releases_file" 2>/dev/null
  )"
  if [[ -n "$dgst_url" ]] && [[ "$dgst_url" == "https://github.com/XTLS/Xray-core/releases/download/$target/${asset_name}.dgst" ]]; then
    if download_to_tmp "$dgst_url" "$tmp/$asset_name.dgst"; then
      dgst_file="$tmp/$asset_name.dgst"
    fi
  fi

  verify_status="$(xray_verify_downloaded_asset "$releases_file" "$target" "$asset_name" "$tmp/$asset_name" "$dgst_file")" || {
    err "$asset_name SHA256 校验失败，拒绝安装。"
    return 1
  }
  info "已通过官方摘要校验：$asset_name ($verify_status)"

  # Keep the current geodata; only the core binary is being replaced here.
  [[ -f "$ASSET_DIR/geoip.dat" && -f "$ASSET_DIR/geosite.dat" ]] || {
    err "Alpine 指定版本安装需要现有 geoip.dat / geosite.dat；请先通过菜单 7 更新 GeoData。"
    return 1
  }

  offline_import_xray "$tmp/$asset_name" "$ASSET_DIR/geoip.dat" "$ASSET_DIR/geosite.dat"
}

# Locate scripts/verify-xray-asset.sh relative to the installed Core, then run
# it against the downloaded ZIP. Prints the verified SHA256.
xray_verify_downloaded_asset() {
  local releases_file="$1" tag="$2" asset_name="$3" downloaded="$4" dgst_file="${5:-}"
  local verify_script="${XRAY_MANAGER_VERIFY_ASSET_SCRIPT:-}" dgst_args=()

  if [[ -n "$dgst_file" ]]; then
    dgst_args=(--dgst "$dgst_file")
  fi

  if [[ -z "$verify_script" ]]; then
    local candidate
    for candidate in \
      "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")")/../scripts/verify-xray-asset.sh" \
      "/usr/local/lib/xray-manager/current/scripts/verify-xray-asset.sh"
    do
      if [[ -f "$candidate" ]]; then
        verify_script="$candidate"
        break
      fi
    done
  fi

  if [[ -n "$verify_script" && -f "$verify_script" ]] && command -v jq >/dev/null 2>&1; then
    # verify-xray-asset.sh expects a JSON that contains exactly one
    # non-prerelease release for the tag; extract it from the full list.
    # Pre-release picks deliberately skip this branch and use the API digest.
    jq -ce --arg tag "$tag" '
      [.[] | select(
          (.draft // false) != true and
          (.prerelease // false) != true and
          .tag_name == $tag
        )][0:1]
    ' "$releases_file" >"$releases_file.stable" 2>/dev/null || true
    if [[ -s "$releases_file.stable" ]] &&
       jq -e 'type == "array" and length == 1' >/dev/null 2>&1 <"$releases_file.stable"; then
      if bash "$verify_script" \
        --json "$releases_file.stable" \
        --tag "$tag" \
        --name "$asset_name" \
        --file "$downloaded" \
        "${dgst_args[@]}"; then
        rm -f "$releases_file.stable"
        return 0
      fi
      rm -f "$releases_file.stable"
      return 1
    fi
    rm -f "$releases_file.stable"
  fi

  # Fallback for pre-releases (the verify script is stable-only) and for
  # installs where the script is not shipped: require the GitHub API digest
  # and/or the official .dgst and compare locally. No unverifiable download
  # is ever accepted.
  xray_verify_api_digest "$releases_file" "$tag" "$asset_name" "$downloaded" "$dgst_file"
}

# Parse "SHA2-256= <64hex>" from an official Xray .dgst file.
xray_parse_dgst_sha256() {
  local file="$1" line value seen=""
  [[ -f "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^SHA2-256=[[:space:]]*([0-9A-Fa-f]{64})[[:space:]]*$ ]] || continue
    value="${BASH_REMATCH[1],,}"
    if [[ -n "$seen" && "$seen" != "$value" ]]; then
      err "dgst 文件包含互相冲突的 SHA2-256：$file"
      return 1
    fi
    seen="$value"
  done <"$file"
  [[ -n "$seen" ]] || return 1
  printf '%s' "$seen"
}

# Verify the downloaded ZIP against the GitHub Release API digest
# (sha256:<64hex>) and/or the official .dgst. Both sources, when available,
# must agree. Prints the verified SHA256.
xray_verify_api_digest() {
  local releases_file="$1" tag="$2" asset_name="$3" downloaded="$4" dgst_file="${5:-}"
  local api_expected="" dgst_expected="" expected actual

  api_expected="$(
    jq -re --arg tag "$tag" --arg asset "$asset_name" '
      [.[] | select(
          (.draft // false) != true and
          .tag_name == $tag
        )]
      | if length != 1 then empty else
          .[0] as $rel
          | [$rel.assets[]? | select(.name == $asset)]
          | if length != 1 then empty else
              .[0].digest // empty
            end
        end
    ' "$releases_file" 2>/dev/null || true
  )"
  if [[ -n "$api_expected" ]]; then
    [[ "$api_expected" =~ ^sha256:([0-9a-fA-F]{64})$ ]] || {
      err "GitHub API 摘要格式异常：$api_expected"
      return 1
    }
    api_expected="${BASH_REMATCH[1],,}"
  fi

  if [[ -n "$dgst_file" ]]; then
    dgst_expected="$(xray_parse_dgst_sha256 "$dgst_file")" || {
      err "官方 .dgst 缺少有效 SHA2-256：$dgst_file"
      return 1
    }
  fi

  if [[ -n "$api_expected" && -n "$dgst_expected" && "$api_expected" != "$dgst_expected" ]]; then
    err "GitHub API 摘要与官方 .dgst 不一致。"
    return 1
  fi
  expected="${api_expected:-$dgst_expected}"
  [[ -n "$expected" ]] || {
    err "GitHub API 与 .dgst 均未提供 $asset_name 的 SHA256，拒绝安装。"
    return 1
  }

  actual="$(offline_sha256_file "$downloaded")"
  [[ "$actual" != "unavailable" ]] || {
    err "本机无法计算 SHA256。"
    return 1
  }
  [[ "$actual" == "$expected" ]] || {
    err "SHA256 不匹配：期望 $expected，实际 $actual。"
    return 1
  }
  printf '%s' "$expected"
}

# Resolve the exact release JSON (tag, prerelease, published_at, asset URL,
# digest) for an already-normalized version tag.
xray_github_release_for_tag() {
  local releases_file="$1" tag="$2" asset_name="$3" release_json
  release_json="$(
    jq -ce --arg tag "$tag" --arg asset "$asset_name" '
      [.[] | select(
          (.draft // false) != true and
          .tag_name == $tag and
          (.tag_name | type == "string") and
          ((.published_at // null) | type == "string")
        )]
      | if length != 1 then empty else .[0] end
      | . + {
          assets: [.assets[]? | select(.name == $asset)],
          prerelease: (.prerelease // false)
        }
    ' "$releases_file" 2>/dev/null
  )"
  [[ -n "$release_json" ]] || return 1
  jq -e '
    (.tag_name | type == "string") and
    (.prerelease | type == "boolean") and
    (.published_at | type == "string") and
    (.assets | length) == 1 and
    (.assets[0].browser_download_url | type == "string")
  ' >/dev/null 2>&1 <<<"$release_json" || return 1
  printf '%s' "$release_json"
}

# Historical version picker. Prints "tag<TAB>prerelease" or empty on cancel.
xray_history_menu() {
  local releases_file="$1" asset_name="$2"
  local -a history=()
  local line count index c tag prerelease history_file

  history_file="$(mktemp)"
  xray_github_release_history "$releases_file" "$asset_name" >"$history_file" || true
  while IFS= read -r line; do
    [[ -n "$line" ]] && history+=("$line")
  done <"$history_file"
  rm -f "$history_file"

  (( ${#history[@]} > 0 )) || {
    warn "没有可安装的历史版本。"
    return 1
  }
  count="${#history[@]}"

  while true; do
    echo >&2
    echo "========== 选择历史版本 ==========" >&2
    for index in "${!history[@]}"; do
      IFS=$'\t' read -r tag prerelease _date <<<"${history[$index]}"
      printf '%2d) %-12s %s  [%s]\n' \
        "$((index + 1))" "$tag" "$_date" "$(xray_release_label "$prerelease")" >&2
    done
    echo " 0) 取消" >&2
    read -r -p "请选择 [1-$count]: " c || true
    case "$c" in
      0) return 1 ;;
      ''|*[!0-9]*)
        warn "请输入 0-$count 之间的编号。"
        ;;
      *)
        if (( c >= 1 && c <= count )); then
          IFS=$'\t' read -r tag prerelease _date <<<"${history[$((c - 1))]}"
          printf '%s\t%s' "$tag" "$prerelease"
          return 0
        fi
        warn "编号超出范围，请输入 0-$count。"
        ;;
    esac
  done
}

# Post-install success summary shared by all GitHub install paths.
xray_print_update_summary() {
  local current="$1" target="$2" prerelease="$3"
  ok "Xray 更新完成。"
  echo
  echo "Xray Core 更新完成"
  echo
  echo "旧版本：$current"
  echo "新版本：$(xray_current_version 2>/dev/null || printf '%s' "$target")"
  echo "来源：GitHub"
  echo "类型：$(xray_release_label "$prerelease")"
  echo
  echo "配置测试：通过"
  if xray_service_active; then
    echo "服务状态：正常"
  else
    echo "服务状态：未知"
  fi
}

# Confirm pre-release, downgrade and reinstall policy for a chosen target.
# Downgrades are refused unless the user explicitly confirms.
xray_confirm_install_target() {
  local current="$1" target="$2" prerelease="$3" action

  xray_report_target_action "$current" "$target" || return 1
  if [[ "$(xray_release_label "$prerelease")" == "Pre-release" ]]; then
    warn "$target 是 Pre-release 版本，可能不如稳定版可靠。"
    confirm "继续安装 Pre-release？" || return 1
  fi
  if [[ "$current" != "未安装" ]]; then
    action="$(xray_version_action "$current" "$target")" || return 1
    case "$action" in
      downgrade) xray_confirm_downgrade "$current" "$target" || return 1 ;;
      reinstall) confirm "版本相同，重新安装 $target？" || return 1 ;;
    esac
  fi
}

update_xray() {
  need_xray || return
  ensure_layout
  load_network_state
  prepare_download_network || return 1
  pkg_install_base

  local current="" target="" tag="" prerelease="false" action="" manual_result=""
  current="$(xray_current_version 2>/dev/null || printf '未安装')"

  local releases_file asset_name latest_pub latest_stable manual_pick=0
  releases_file="$(mktemp)"
  if ! xray_github_fetch_releases "$releases_file"; then
    # Failure menu: rc 1 = cancelled. rc 0 with output = validated manual pick
    # (tag<TAB>prerelease). rc 0 with no output = retry succeeded.
    manual_result="$(xray_release_fetch_failure_menu "$releases_file")" || {
      rm -f "$releases_file"
      return 1
    }
    if [[ "$manual_result" == v* ]]; then
      IFS=$'\t' read -r target prerelease <<<"$manual_result"
      manual_pick=1
      rm -f "$releases_file"
    fi
  fi

  asset_name="$(xray_github_asset_name 2>/dev/null)" || {
    # Other architectures keep the official installer behaviour, but the
    # target version cannot be pinned; never change it silently.
    warn "当前架构（$(uname -m)）暂不支持版本选择，无法固定目标版本。"
    rm -f "$releases_file"
    if ! confirm "将使用官方安装器默认版本继续？"; then
      return 1
    fi
    if ! xray_install_official_default; then
      err "Xray 更新未完成，已按上述日志处理。"
      return 1
    fi
    ok "Xray 更新完成。"
    return 0
  }
  latest_pub="$(xray_github_latest_published "$releases_file" "$asset_name" || true)"
  latest_stable="$(xray_github_latest_stable "$releases_file" "$asset_name" || true)"

  if (( manual_pick == 0 )); then
    target=""
    prerelease="false"
    while [[ -z "$target" ]]; do
    echo
    echo "========== Xray Core 版本选择 =========="
    echo
    echo "当前版本      : $current"
    if [[ -n "$latest_pub" ]]; then
      IFS=$'\t' read -r tag prerelease <<<"$latest_pub"
      echo "最新发布版    : $tag [$(xray_release_label "$prerelease")]"
    else
      echo "最新发布版    : 未知"
    fi
    if [[ -n "$latest_stable" ]]; then
      IFS=$'\t' read -r tag prerelease <<<"$latest_stable"
      echo "最新稳定版    : $tag [$(xray_release_label "$prerelease")]"
    else
      echo "最新稳定版    : 未知"
    fi
    echo
    echo "1) 最新发布版 [默认]"
    echo "2) 最新稳定版"
    echo "3) 选择历史版本"
    echo "4) 手动输入版本"
    echo "0) 取消"
    local c
    read -r -p "请选择 [1]: " c || true
    case "${c:-1}" in
      1)
        if [[ -n "$latest_pub" ]]; then
          IFS=$'\t' read -r target prerelease <<<"$latest_pub"
        else
          warn "没有可安装的最新发布版。"
        fi
        ;;
      2)
        if [[ -n "$latest_stable" ]]; then
          IFS=$'\t' read -r target prerelease <<<"$latest_stable"
        else
          warn "没有可安装的最新稳定版。"
        fi
        ;;
      3)
        if manual_result="$(xray_history_menu "$releases_file" "$asset_name")"; then
          IFS=$'\t' read -r target prerelease <<<"$manual_result"
        fi
        ;;
      4)
        if manual_result="$(xray_ask_manual_version "$releases_file")"; then
          IFS=$'\t' read -r target prerelease <<<"$manual_result"
        fi
        ;;
      0)
        rm -f "$releases_file"
        return 1
        ;;
      *) warn "无效选择。" ;;
    esac
    done
    rm -f "$releases_file"
  fi

  xray_confirm_install_target "$current" "$target" "$prerelease" || return 1

  if ! xray_install_selected_version "$target"; then
    err "Xray 更新未完成，已按上述日志处理。"
    return 1
  fi

  xray_print_update_summary "$current" "$target" "$prerelease"
}

update_geodata() {
  need_xray || return
  ensure_layout
  load_network_state
  prepare_download_network || return 1
  local tmp
  tmp="$(mktemp -d)"

  if [[ "$INIT_SYS" == "systemd" ]]; then
    download_to_tmp "$OFFICIAL_INSTALLER" "$tmp/install-release.sh"
    run_systemd_installer "$tmp/install-release.sh" install-geodata
  elif [[ "$INIT_SYS" == "openrc" && "$PKG_MGR" == "apk" ]]; then
    warn "XTLS 的 Alpine 安装器没有单独 install-geodata 动作，将更新 Xray + GeoIP + GeoSite。"
    download_to_tmp "$OFFICIAL_ALPINE_INSTALLER" "$tmp/install-release.sh"
    run_alpine_installer "$tmp/install-release.sh"
    configure_openrc_confdir
  else
    err "当前系统无法自动更新 GeoData。"
    return 1
  fi

  service_restart || true
  rm -rf "$tmp"
  ok "GeoIP / GeoSite 更新完成。"
  ls -lh "$ASSET_DIR/geoip.dat" "$ASSET_DIR/geosite.dat" 2>/dev/null || true
}

detect_ssh_port() {
  local p=""
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    p="$(awk '{print $4}' <<<"$SSH_CONNECTION" 2>/dev/null || true)"
  fi
  if [[ -z "$p" ]] && command -v sshd >/dev/null 2>&1; then
    p="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}' || true)"
  fi
  [[ "$p" =~ ^[0-9]+$ ]] || p=22
  printf '%s' "$p"
}

install_ufw() {
  if command -v ufw >/dev/null 2>&1; then
    return 0
  fi

  info "安装 UFW..."
  case "$PKG_MGR" in
    apt) pkg_install_optional ufw ;;
    pacman) pkg_install_optional ufw ;;
    apk) pkg_install_optional ufw ;;
    zypper) pkg_install_optional ufw ;;
    dnf|yum)
      if ! pkg_install_optional ufw; then
        err "当前 RPM 软件源没有 UFW。请配置发行版合适的软件源，或继续使用 firewalld。"
        return 1
      fi
      ;;
    *) return 1 ;;
  esac
}

ufw_allow_if_active() {
  local port="$1" proto="${2:-tcp}" tag="${3:-}"
  command -v ufw >/dev/null 2>&1 || return 0
  ufw status 2>/dev/null | grep -q '^Status: active' || return 0
  if [[ -n "$tag" ]]; then
    managed_ufw_allow "$port" "$proto" "$tag"
  else
    ufw allow "$port/$proto" >/dev/null 2>&1 || true
  fi
}

ufw_safe_enable() {
  install_ufw || return
  local ssh_port
  ssh_port="$(detect_ssh_port)"

  if has_global_ipv6 && [[ -f /etc/default/ufw ]]; then
    if grep -q '^IPV6=no' /etc/default/ufw 2>/dev/null; then
      sed -i 's/^IPV6=no/IPV6=yes/' /etc/default/ufw
      info "检测到 IPv6 网络，已将 UFW 的 IPV6=yes 打开。"
    fi
  fi

  if [[ "$INIT_SYS" == "systemd" ]] && systemctl is-active --quiet firewalld 2>/dev/null; then
    warn "检测到 firewalld 正在运行。UFW 与 firewalld 同时管理规则容易冲突。"
    if confirm "停止并禁用 firewalld，改用 UFW？"; then
      systemctl disable --now firewalld
    else
      warn "已取消启用 UFW。"
      return
    fi
  fi

  info "先放行当前 SSH 端口：$ssh_port/tcp"
  ufw allow "$ssh_port/tcp"
  ufw default deny incoming
  ufw default allow outgoing

  if confirm "现在启用 UFW？"; then
    ufw --force enable
    ok "UFW 已启用。"
    ufw status verbose
  fi
}

ufw_add_rule() {
  install_ufw || return
  local port proto
  port="$(ask_port "端口" "443")"
  proto="$(ask_default "协议 tcp / udp" "tcp")"
  [[ "$proto" == "tcp" || "$proto" == "udp" ]] || proto="tcp"
  ufw allow "$port/$proto"
  ufw status numbered
}

ufw_delete_rule() {
  command -v ufw >/dev/null 2>&1 || { warn "未安装 UFW。"; return; }
  ufw status numbered
  local n
  n="$(ask_required "输入要删除的规则编号")"
  [[ "$n" =~ ^[0-9]+$ ]] || { err "编号无效。"; return; }
  ufw --force delete "$n"
}

ufw_menu() {
  while true; do
    clear || true
    echo "========== UFW =========="
    echo "1) 安装并安全启用（先放行当前 SSH）"
    echo "2) 查看状态/规则"
    echo "3) 放行端口"
    echo "4) 删除规则"
    echo "5) 禁用 UFW"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) ufw_safe_enable; pause ;;
      2) command -v ufw >/dev/null && ufw status verbose || warn "未安装 UFW"; pause ;;
      3) ufw_add_rule; pause ;;
      4) ufw_delete_rule; pause ;;
      5)
        if command -v ufw >/dev/null && confirm "确认禁用 UFW？"; then ufw disable; fi
        pause
        ;;
      0) return ;;
    esac
  done
}

enable_bbr() {
  local available current
  command -v sysctl >/dev/null 2>&1 || { err "缺少 sysctl/procps。"; return 1; }

  modprobe tcp_bbr 2>/dev/null || true
  available="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
  if ! grep -qw bbr <<<"$available"; then
    err "当前内核没有提供 BBR。"
    uname -a
    warn "本脚本不会为兼容性而自动更换内核；请先升级到发行版支持 BBR 的内核。"
    return 1
  fi

  cat >/etc/sysctl.d/99-xray-bbr.conf <<'EOF'
# Managed by xray-manager
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
  sysctl --system >/dev/null

  current="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  if [[ "$current" == "bbr" ]]; then
    ok "BBR 已启用。"
  else
    warn "已写入 sysctl，但当前算法为：$current"
  fi
  printf "qdisc: %s\n" "$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '?')"
  printf "available: %s\n" "$available"
}

bbr_status() {
  echo "Kernel: $(uname -r)"
  echo "Current CC : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')"
  echo "Available  : $(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo '?')"
  echo "Qdisc      : $(sysctl -n net.core.default_qdisc 2>/dev/null || echo '?')"
  lsmod 2>/dev/null | grep -E '^tcp_bbr\b' || true
}

validate_backup_archive() {
  local archive="$1" listing verbose member normalized type saw_conf=0
  listing="$(mktemp)"
  verbose="$(mktemp)"

  if ! LC_ALL=C tar -tzf "$archive" >"$listing" 2>/dev/null ||
      ! LC_ALL=C tar -tvzf "$archive" >"$verbose" 2>/dev/null; then
    rm -f "$listing" "$verbose"
    err "备份压缩包损坏或无法读取。"
    return 1
  fi

  while IFS= read -r member; do
    normalized="${member#./}"
    normalized="${normalized%/}"
    [[ -n "$normalized" && "$normalized" != "." ]] || continue

    if [[ "$normalized" == /* || "$normalized" == *\\* ]] ||
       [[ ! "$normalized" =~ ^(conf\.d|certs|wireguard)(/[A-Za-z0-9._-]+)*$ &&
          "$normalized" != "backup-manifest.json" ]]; then
      rm -f "$listing" "$verbose"
      err "备份包含不安全或未知路径：$member"
      return 1
    fi
    [[ "$normalized" == "conf.d" || "$normalized" == conf.d/* ]] && saw_conf=1
  done <"$listing"

  while IFS= read -r member; do
    type="${member:0:1}"
    case "$type" in
      -|d) ;;
      *)
        rm -f "$listing" "$verbose"
        err "备份包含不允许的链接或特殊文件。"
        return 1
        ;;
    esac
  done <"$verbose"

  rm -f "$listing" "$verbose"
  (( saw_conf )) || {
    err "备份缺少 conf.d 配置目录。"
    return 1
  }
}

rollback_restored_directories() {
  local stage_root="$1" rollback_root="$2" stage_state="$3" rollback_state="$4"
  local swapped_conf="$5" had_conf="$6" touched_certs="$7" had_certs="$8"
  local touched_wireguard="$9" had_wireguard="${10}"
  local wireguard_dir="${STATE_DIR}/wireguard"

  if (( swapped_conf )); then
    [[ ! -e "$CONF_DIR" ]] || mv "$CONF_DIR" "$stage_root/failed-conf.d"
    (( ! had_conf )) || mv "$rollback_root/conf.d" "$CONF_DIR"
  fi
  if (( touched_certs )); then
    [[ ! -e "$CERT_DIR" ]] || mv "$CERT_DIR" "$stage_root/failed-certs"
    (( ! had_certs )) || mv "$rollback_root/certs" "$CERT_DIR"
  fi
  if (( touched_wireguard )); then
    [[ ! -e "$wireguard_dir" ]] || mv "$wireguard_dir" "$stage_state/failed-wireguard"
    (( ! had_wireguard )) || mv "$rollback_state/wireguard" "$wireguard_dir"
  fi

  ensure_layout
}

restore_backup_transaction() (
  local extracted="$1"
  local conf_name cert_name wireguard_dir stage_root rollback_root stage_state rollback_state
  local swapped_conf=0 had_conf=0 touched_certs=0 had_certs=0
  local touched_wireguard=0 had_wireguard=0 rollback_needed=0 committed=0

  conf_name="$(basename "$CONF_DIR")"
  cert_name="$(basename "$CERT_DIR")"
  wireguard_dir="${STATE_DIR}/wireguard"
  ensure_layout

  stage_root="$(mktemp -d "${XRAY_ROOT}/.restore-stage.XXXXXX")"
  rollback_root="$(mktemp -d "${XRAY_ROOT}/.restore-rollback.XXXXXX")"
  stage_state="$(mktemp -d "${STATE_DIR}/.restore-stage.XXXXXX")"
  rollback_state="$(mktemp -d "${STATE_DIR}/.restore-rollback.XXXXXX")"

  cleanup_restore_transaction() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    if (( rollback_needed && ! committed )); then
      err "恢复后的配置或服务异常，正在自动回滚..."
      if rollback_restored_directories \
          "$stage_root" "$rollback_root" "$stage_state" "$rollback_state" \
          "$swapped_conf" "$had_conf" "$touched_certs" "$had_certs" \
          "$touched_wireguard" "$had_wireguard" && service_restart; then
        warn "恢复失败，已自动回到操作前配置。"
      else
        err "自动回滚后 Xray 仍无法启动，请使用 VPS 控制台检查。"
        rc=2
      fi
    fi
    rm -rf "$stage_root" "$rollback_root" "$stage_state" "$rollback_state"
    exit "$rc"
  }
  trap cleanup_restore_transaction EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  cp -a "$extracted/$conf_name" "$stage_root/$conf_name"
  if [[ -d "$extracted/$cert_name" ]]; then
    cp -a "$extracted/$cert_name" "$stage_root/$cert_name"
    touched_certs=1
  fi
  touched_wireguard=1
  [[ ! -d "$extracted/wireguard" ]] || cp -a "$extracted/wireguard" "$stage_state/wireguard"

  rollback_needed=1
  if [[ -e "$CONF_DIR" ]]; then
    mv "$CONF_DIR" "$rollback_root/conf.d"
    had_conf=1
  fi
  mv "$stage_root/$conf_name" "$CONF_DIR"
  swapped_conf=1

  if (( touched_certs )); then
    if [[ -e "$CERT_DIR" ]]; then
      mv "$CERT_DIR" "$rollback_root/certs"
      had_certs=1
    fi
    mv "$stage_root/$cert_name" "$CERT_DIR"
  fi

  if [[ -e "$wireguard_dir" ]]; then
    mv "$wireguard_dir" "$rollback_state/wireguard"
    had_wireguard=1
  fi
  [[ ! -d "$stage_state/wireguard" ]] || mv "$stage_state/wireguard" "$wireguard_dir"

  ensure_layout
  if (( touched_certs )) && [[ -d "$CERT_DIR" ]]; then
    chown -R root:"$XRAY_RUN_GROUP" "$CERT_DIR" 2>/dev/null || true
    find "$CERT_DIR" -type d -exec chmod 750 {} \;
    find "$CERT_DIR" -type f -exec chmod 640 {} \;
  fi
  if [[ -d "$wireguard_dir" ]]; then
    chown -R root:root "$wireguard_dir" 2>/dev/null || true
    find "$wireguard_dir" -type d -exec chmod 700 {} \;
    find "$wireguard_dir" -type f -exec chmod 600 {} \;
  fi
  if test_config && service_restart; then
    committed=1
    ok "恢复完成。"
    return 0
  fi
  return 1
)

restore_backup() (
  need_xray || return
  local files=() f i choice selected tmp safety_backup rc
  tmp=""
  cleanup_restore_extract() {
    [[ -z "$tmp" ]] || rm -rf "$tmp"
  }
  trap cleanup_restore_extract EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  shopt -s nullglob
  for f in "$BACKUP_DIR"/xray-config-*.tar.gz; do files+=("$f"); done
  shopt -u nullglob

  ((${#files[@]} > 0)) || { warn "没有备份。"; return; }

  for i in "${!files[@]}"; do
    printf "%d) %s\n" "$((i+1))" "$(basename "${files[$i]}")"
  done
  choice="$(ask_required "选择备份编号")"
  [[ "$choice" =~ ^[0-9]+$ ]] || { err "无效编号。"; return; }
  (( choice >= 1 && choice <= ${#files[@]} )) || { err "超出范围。"; return; }
  selected="${files[$((choice-1))]}"

  validate_backup_archive "$selected" || return 1
  tmp="$(mktemp -d)"
  tar -xzf "$selected" -C "$tmp"
  [[ -d "$tmp/$(basename "$CONF_DIR")" ]] || { err "备份结构无效。"; return 1; }

  if ! test_config_dir "$tmp/$(basename "$CONF_DIR")"; then
    err "备份中的配置测试失败，拒绝恢复。"
    return 1
  fi

  confirm "确认恢复 $(basename "$selected")？当前配置会先再备份一次。" || return 0
  safety_backup="$(backup_now)" || {
    err "无法为当前配置创建安全备份，恢复已取消。"
    return 1
  }
  info "恢复前安全备份：$safety_backup"

  if restore_backup_transaction "$tmp"; then
    return 0
  else
    rc=$?
    return "$rc"
  fi
)

list_backups_summary() {
  local -a files=() special=()
  local f size idx=0 lim lim_label
  while IFS= read -r f; do
    [[ -n "$f" ]] && files+=("$f")
  done < <(list_config_backups_newest_first)

  lim="$(backup_retention_limit)"
  if (( lim == 0 )); then lim_label="不限制"; else lim_label="${lim} 份"; fi

  echo
  if (( ${#files[@]} == 0 )); then
    echo "暂无配置备份。"
  else
    printf "配置备份共 %d 份（自动保留上限：%s）：\n" "${#files[@]}" "$lim_label"
    for f in "${files[@]}"; do
      idx=$((idx + 1))
      size="$(du -h "$f" 2>/dev/null | awk '{print $1}' || printf '?')"
      printf "  %2d) %-44s (%s)\n" "$idx" "$(basename "$f")" "$size"
    done
  fi

  if [[ -d "$BACKUP_DIR" ]]; then
    shopt -s nullglob
    for f in "$BACKUP_DIR"/pre-migration-* "$BACKUP_DIR"/xray-core-*; do
      [[ -e "$f" ]] && special+=("$f")
    done
    shopt -u nullglob
  fi
  if (( ${#special[@]} > 0 )); then
    echo
    echo "受保护的历史快照（不参与自动清理）："
    for f in "${special[@]}"; do
      printf "  - %s\n" "$(basename "$f")"
    done
  fi
}

cleanup_old_backups() {
  local -a files=()
  local f cur default_keep keep to_delete
  while IFS= read -r f; do
    [[ -n "$f" ]] && files+=("$f")
  done < <(list_config_backups_newest_first)

  if (( ${#files[@]} <= 1 )); then
    info "当前只有 ${#files[@]} 份配置备份，无需清理。"
    return 0
  fi

  cur="$(backup_retention_limit)"
  default_keep="$cur"
  (( default_keep == 0 )) && default_keep=10
  keep="$(ask_default "保留最近多少份配置备份（1-1000）" "$default_keep")"
  if [[ ! "$keep" =~ ^[0-9]+$ ]] || (( keep < 1 || keep > 1000 )); then
    err "保留数量必须是 1-1000 的整数。"
    return 1
  fi
  if (( ${#files[@]} <= keep )); then
    info "当前共有 ${#files[@]} 份配置备份，不超过 ${keep} 份，无需清理。"
    return 0
  fi

  to_delete=$(( ${#files[@]} - keep ))
  warn "将删除最旧的 ${to_delete} 份配置备份（不影响 pre-migration-* 与 xray-core-* 快照）。"
  confirm "确认清理？" || return 0
  prune_old_backups "$keep"
}

set_backup_retention_limit() {
  local cur val f tmp
  cur="$(backup_retention_limit)"
  echo
  echo "当前自动保留配置备份数量：$(if (( cur == 0 )); then echo '0（不限制）'; else echo "$cur"; fi)"
  echo "输入 1-1000 表示自动保留最近 N 份 xray-config-*.tar.gz，输入 0 表示不自动清理。"
  val="$(ask_default "新的保留数量" "$cur")"
  if [[ ! "$val" =~ ^[0-9]+$ ]] || (( val < 0 || val > 1000 )); then
    err "请输入 0-1000 的整数。"
    return 1
  fi

  ensure_layout
  f="$(backup_retention_file)"
  tmp="$(mktemp "${STATE_DIR}/.retention.XXXXXX")"
  printf '%s\n' "$val" >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$f"
  ok "自动保留数量已设置为：$(if (( val == 0 )); then echo '不限制'; else echo "$val 份"; fi)"

  if (( val > 0 )); then
    local total=0
    local _b
    while IFS= read -r _b; do
      [[ -n "$_b" ]] && total=$((total + 1))
    done < <(list_config_backups_newest_first)
    if (( total > val )) && confirm "当前已有 ${total} 份备份，是否立即按新上限清理旧备份？"; then
      prune_old_backups "$val"
    fi
  fi
}

backup_menu() {
  while true; do
    clear || true
    local lim lim_label
    lim="$(backup_retention_limit)"
    if (( lim == 0 )); then lim_label="不限制"; else lim_label="最近 ${lim} 份"; fi
    echo "========== 备份 / 恢复 =========="
    printf "自动保留策略：%s（迁移/Core 快照始终保留）\n" "$lim_label"
    echo "1) 立即备份"
    echo "2) 查看备份"
    echo "3) 恢复备份"
    echo "4) 清理旧备份"
    echo "5) 设置自动保留数量"
    echo "0) 返回"
    local c f
    read -r -p "请选择: " c || true
    case "$c" in
      1) f="$(backup_now)"; ok "已备份：$f"; pause ;;
      2) list_backups_summary; pause ;;
      3) restore_backup; pause ;;
      4) cleanup_old_backups || true; pause ;;
      5) set_backup_retention_limit || true; pause ;;
      0) return ;;
    esac
  done
}

service_menu() {
  while true; do
    clear || true
    echo "========== Xray 服务 / 诊断 =========="
    echo "1) 配置测试"
    echo "2) 重启 Xray"
    echo "3) 启动 Xray"
    echo "4) 停止 Xray"
    echo "5) 服务状态"
    echo "6) 日志查看 / 日志级别 / 轮转管理"
    echo "7) 查看版本"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) need_xray && test_config; pause ;;
      2) need_xray && service_restart && ok "已重启"; pause ;;
      3) need_xray && service_start && ok "已启动"; pause ;;
      4) need_xray && service_stop && ok "已停止"; pause ;;
      5) service_status; pause ;;
      6) log_menu ;;
      7) "$XRAY_BIN" version 2>/dev/null || "$XRAY_BIN" -version 2>/dev/null || true; pause ;;
      0) return ;;
    esac
  done
}

log_conflict_files() {
  local f
  shopt -s nullglob
  for f in "$CONF_DIR"/*.json; do
    [[ "$f" == "$BASE_FILE" ]] && continue
    if jq -e 'has("log")' "$f" >/dev/null 2>&1; then
      printf '%s\n' "$f"
    fi
  done
  shopt -u nullglob
}

base_log_level() {
  if [[ -f "$BASE_FILE" ]]; then
    jq -r '.log.loglevel // "warning"' "$BASE_FILE" 2>/dev/null || printf 'warning'
  else
    printf 'warning'
  fi
}

base_access_log() {
  if [[ -f "$BASE_FILE" ]]; then
    jq -r '.log.access // ""' "$BASE_FILE" 2>/dev/null || true
  fi
}

log_file_size_label() {
  local path="$1"
  if [[ -f "$path" ]]; then
    du -h "$path" 2>/dev/null | awk '{print $1}' || printf '?'
  else
    printf '未创建'
  fi
}

set_base_loglevel() {
  ensure_layout
  [[ -f "$BASE_FILE" ]] || { err "未找到基础配置文件：$BASE_FILE"; return 1; }
  local level="${1:-}" conflicts c next
  conflicts="$(log_conflict_files)"
  if [[ -n "$conflicts" ]]; then
    warn "检测到其他配置文件也定义了 log，可能会覆盖 $BASE_FILE 的设置："
    printf '%s\n' "$conflicts" >&2
  fi

  if [[ -z "$level" ]]; then
    echo
    echo "当前日志级别：$(base_log_level)"
    echo "1) debug（排查问题用，日志较大）"
    echo "2) info"
    echo "3) warning（默认推荐）"
    echo "4) error"
    echo "5) none（关闭日志输出）"
    read -r -p "请选择 [3]: " c || true
    case "${c:-3}" in
      1) level="debug" ;;
      2) level="info" ;;
      3) level="warning" ;;
      4) level="error" ;;
      5) level="none" ;;
      *) err "无效选择。"; return 1 ;;
    esac
  fi

  case "$level" in
    debug|info|warning|error|none) ;;
    *) err "不支持的日志级别：$level"; return 1 ;;
  esac

  next="$(jq -c --arg level "$level" '.log = ((.log // {}) + {loglevel: $level})' "$BASE_FILE")"
  safe_write_config_file "$(basename "$BASE_FILE")" "$next" "已更新日志级别：$level"
}

toggle_base_access_log() {
  ensure_layout
  [[ -f "$BASE_FILE" ]] || { err "未找到基础配置文件：$BASE_FILE"; return 1; }
  local mode="${1:-}" cur target conflicts next msg
  conflicts="$(log_conflict_files)"
  if [[ -n "$conflicts" ]]; then
    warn "检测到其他配置文件也定义了 log，可能会覆盖 $BASE_FILE 的设置："
    printf '%s\n' "$conflicts" >&2
  fi

  cur="$(base_access_log)"
  if [[ -z "$mode" ]]; then
    if [[ "$cur" == "none" ]]; then
      mode="on"
    else
      mode="off"
    fi
  fi

  case "$mode" in
    off)
      target="none"
      msg="已关闭 Xray 访问日志（access.log）"
      ;;
    on)
      target="${LOG_DIR}/access.log"
      msg="已开启 Xray 访问日志：$target"
      ;;
    *)
      err "无效的访问日志模式：$mode"
      return 1
      ;;
  esac

  next="$(jq -c --arg access "$target" '.log = ((.log // {}) + {access: $access})' "$BASE_FILE")"
  safe_write_config_file "$(basename "$BASE_FILE")" "$next" "$msg"
}

configure_logrotate() {
  local dir tmp
  if [[ "$INIT_SYS" == "openrc" ]] ||
     [[ ! -d "$(dirname "$LOGROTATE_FILE")" && -d "$(dirname "$CRON_LOGROTATE_FILE")" ]]; then
    dir="$(dirname "$CRON_LOGROTATE_FILE")"
    mkdir -p "$dir" || return 1
    [[ -w "$dir" ]] || { warn "没有写入权限：$dir"; return 1; }
    tmp="$(mktemp "$dir/.xray-manager-logrotate.XXXXXX")"
    cat >"$tmp" <<EOF
#!/bin/sh
for f in '${LOG_DIR}/access.log' '${LOG_DIR}/error.log'; do
  [ -f "\$f" ] && [ ! -L "\$f" ] || continue
  [ -s "\$f" ] || continue
  i=6
  while [ "\$i" -ge 1 ]; do
    next=\$((i + 1))
    [ -f "\$f.\$i.gz" ] && mv -f "\$f.\$i.gz" "\$f.\$next.gz"
    i=\$((i - 1))
  done
  if gzip -c "\$f" >"\$f.1.gz.tmp" 2>/dev/null; then
    chmod 600 "\$f.1.gz.tmp" 2>/dev/null || true
    mv -f "\$f.1.gz.tmp" "\$f.1.gz"
    : >"\$f"
  else
    rm -f "\$f.1.gz.tmp"
  fi
done
EOF
    chmod 755 "$tmp"
    mv "$tmp" "$CRON_LOGROTATE_FILE"
    ok "已配置 OpenRC 每日日志轮转：$CRON_LOGROTATE_FILE"
    if [[ "$INIT_SYS" == "openrc" ]] && command -v rc-service >/dev/null 2>&1; then
      if ! rc-service crond status >/dev/null 2>&1; then
        warn "检测到 crond 未运行，Alpine 每日日志轮转需要启用：rc-update add crond default && rc-service crond start"
      fi
    fi
    return 0
  fi

  dir="$(dirname "$LOGROTATE_FILE")"
  if [[ ! -d "$dir" ]]; then
    if [[ -n "${XRAY_MANAGER_LOGROTATE_FILE:-}" ]]; then
      mkdir -p "$dir" || return 1
    else
      warn "未检测到 logrotate 目录（$dir），跳过自动配置。请确认已安装 logrotate。"
      return 1
    fi
  fi
  [[ -w "$dir" ]] || { warn "没有写入权限：$dir"; return 1; }

  tmp="$(mktemp "$dir/.xray-manager.XXXXXX")"
  cat >"$tmp" <<EOF
"${LOG_DIR}/access.log" "${LOG_DIR}/error.log" {
    daily
    rotate 7
    maxsize 20M
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
}
EOF
  chmod 644 "$tmp"
  mv "$tmp" "$LOGROTATE_FILE"
  ok "已配置日志轮转：$LOGROTATE_FILE"
}

follow_logs() {
  echo
  echo "实时跟踪日志（按 Ctrl-C 返回日志菜单）："
  echo "1) systemd 服务日志（journalctl -f）"
  echo "2) Xray error.log"
  echo "3) Xray access.log"
  local c
  read -r -p "请选择 [2]: " c || true
  case "${c:-2}" in
    1)
      if [[ "$INIT_SYS" == "systemd" ]]; then
        ( trap 'exit 0' INT; journalctl -u xray -f --no-pager ) || true
      else
        warn "当前非 systemd 环境，改用 error.log 跟踪。"
        ( trap 'exit 0' INT; tail -n 50 -f "$LOG_DIR/error.log" ) || true
      fi
      ;;
    2)
      [[ -f "$LOG_DIR/error.log" ]] || { warn "日志文件不存在：$LOG_DIR/error.log"; return 0; }
      ( trap 'exit 0' INT; tail -n 50 -f "$LOG_DIR/error.log" ) || true
      ;;
    3)
      [[ -f "$LOG_DIR/access.log" ]] || { warn "日志文件不存在：$LOG_DIR/access.log"; return 0; }
      ( trap 'exit 0' INT; tail -n 50 -f "$LOG_DIR/access.log" ) || true
      ;;
    *) warn "无效选择。" ;;
  esac
}

filter_logs() {
  echo
  echo "按关键字过滤最近日志："
  echo "1) Xray error.log"
  echo "2) Xray access.log"
  echo "3) systemd 服务日志"
  local c kw
  read -r -p "请选择 [1]: " c || true
  kw="$(ask_required "搜索关键字")"
  echo
  case "${c:-1}" in
    1) grep -F -- "$kw" "$LOG_DIR/error.log" 2>/dev/null | tail -n 100 || echo "无匹配记录。" ;;
    2) grep -F -- "$kw" "$LOG_DIR/access.log" 2>/dev/null | tail -n 100 || echo "无匹配记录。" ;;
    3)
      if [[ "$INIT_SYS" == "systemd" ]]; then
        journalctl -u xray --no-pager -n 500 2>/dev/null | grep -F -- "$kw" | tail -n 100 || echo "无匹配记录。"
      else
        warn "当前非 systemd 环境。"
      fi
      ;;
    *) warn "无效选择。" ;;
  esac
}

log_menu() {
  while true; do
    clear || true
    local lvl acc acc_label rot_label
    lvl="$(base_log_level)"
    acc="$(base_access_log)"
    if [[ "$acc" == "none" ]]; then
      acc_label="已关闭 (none)"
    elif [[ -n "$acc" ]]; then
      acc_label="已开启 (${acc}, $(log_file_size_label "$acc"))"
    else
      acc_label="未显式配置"
    fi
    if [[ -f "$LOGROTATE_FILE" ]]; then
      rot_label="已配置 ($LOGROTATE_FILE)"
    elif [[ -x "$CRON_LOGROTATE_FILE" ]]; then
      rot_label="已配置 ($CRON_LOGROTATE_FILE)"
    else
      rot_label="未配置"
    fi

    echo "========== 日志管理 =========="
    printf "日志级别 : %s | error.log: %s\n" "$lvl" "$(log_file_size_label "$LOG_DIR/error.log")"
    printf "访问日志 : %s\n" "$acc_label"
    printf "日志轮转 : %s\n" "$rot_label"
    echo "1) 最近 80 行 systemd/OpenRC 服务日志"
    echo "2) 查看 Xray error.log（最近 100 行）"
    echo "3) 查看 Xray access.log（最近 100 行）"
    echo "4) 实时跟踪日志（Ctrl-C 返回）"
    echo "5) 按关键字过滤日志"
    echo "6) 调整日志级别（debug/info/warning/error/none）"
    echo "7) 开启 / 关闭访问日志（access.log）"
    echo "8) 配置 / 检查自动日志轮转"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1)
        if [[ "$INIT_SYS" == "systemd" ]]; then
          journalctl -u xray --no-pager -n 80 || true
        else
          tail -n 80 "$LOG_DIR/error.log" 2>/dev/null || true
        fi
        pause
        ;;
      2) tail -n 100 "$LOG_DIR/error.log" 2>/dev/null || true; pause ;;
      3) tail -n 100 "$LOG_DIR/access.log" 2>/dev/null || true; pause ;;
      4) follow_logs; pause ;;
      5) filter_logs; pause ;;
      6) need_xray && set_base_loglevel || true; pause ;;
      7) need_xray && toggle_base_access_log || true; pause ;;
      8) configure_logrotate || true; pause ;;
      0) return ;;
    esac
  done
}

certificate_menu() {
  while true; do
    clear || true
    echo "========== TLS 证书管理 =========="
    echo "证书目录：$CERT_DIR"
    echo "1) 查看已管理证书（域名 / 到期天数 / 引用入站）"
    echo "2) 签发 / 导入证书（已有证书 / HTTP-01 / Cloudflare DNS-01）"
    echo "3) 手动续期证书（acme.sh）"
    echo "4) 删除未被引用的证书"
    echo "0) 返回"
    local c tag
    read -r -p "请选择: " c || true
    case "$c" in
      1) list_managed_certificates || true; pause ;;
      2)
        need_xray || { pause; continue; }
        tag="$(ask_default "证书目录名称" "shared-tls")"
        if tls_certificate_wizard "$tag"; then
          echo
          ok "证书准备完成："
          echo "Cert: $MANAGED_CERT"
          echo "Key : $MANAGED_KEY"
        fi
        pause
        ;;
      3) renew_managed_certificate || true; pause ;;
      4) delete_managed_certificate || true; pause ;;
      0) return ;;
    esac
  done
}

# ==================== Stats API / Quota / Expiry ====================

stats_api_file() {
  printf '%s' "${XRAY_MANAGER_STATS_API_FILE:-${CONF_DIR}/05_stats_api.json}"
}

user_limits_file() {
  printf '%s' "${XRAY_MANAGER_USER_LIMITS_FILE:-${STATE_DIR}/user-limits.json}"
}

quota_systemd_service_file() {
  printf '%s' "${XRAY_MANAGER_QUOTA_SYSTEMD_SERVICE:-/etc/systemd/system/xray-manager-quota.service}"
}

quota_systemd_timer_file() {
  printf '%s' "${XRAY_MANAGER_QUOTA_SYSTEMD_TIMER:-/etc/systemd/system/xray-manager-quota.timer}"
}

quota_cron_file() {
  printf '%s' "${XRAY_MANAGER_QUOTA_CRON_FILE:-/etc/cron.d/xray-manager-quota}"
}

quota_alpine_cron_file() {
  printf '%s' "${XRAY_MANAGER_QUOTA_ALPINE_CRON_FILE:-/etc/periodic/15min/xray-manager-quota}"
}

stats_api_conflict_files() {
  local api_file f
  api_file="$(stats_api_file)"
  shopt -s nullglob
  for f in "$CONF_DIR"/*.json; do
    [[ "$f" == "$api_file" ]] && continue
    if jq -e 'has("api") or has("stats") or has("policy")' "$f" >/dev/null 2>&1; then
      printf '%s\n' "$f"
    fi
  done
  shopt -u nullglob
}

stats_api_ready() {
  local conflicts
  conflicts="$(stats_api_conflict_files)"
  if [[ -n "$conflicts" ]]; then
    err "检测到其他配置文件已经定义 api/stats/policy，自动管理可能冲突："
    printf '%s\n' "$conflicts" >&2
    warn "请先手动合并/移除旧配置；本脚本不会擅自覆盖。"
    return 1
  fi
}

stats_api_enabled() {
  local api_file listen
  api_file="$(stats_api_file)"
  [[ -f "$api_file" ]] || return 1
  listen="$(jq -r '.api.listen // empty' "$api_file" 2>/dev/null || true)"
  [[ "$listen" =~ ^127\.0\.0\.1:[0-9]+$ ]]
}

stats_api_listen_addr() {
  local api_file
  api_file="$(stats_api_file)"
  [[ -f "$api_file" ]] || return 0
  jq -r '.api.listen // empty' "$api_file" 2>/dev/null || true
}

enable_stats_api() {
  local port="${1:-}" api_file json
  need_xray || return 1
  stats_api_ready || return 1

  if [[ -z "$port" ]]; then
    if [[ -t 0 ]]; then
      port="$(ask_port "Stats API 本机监听端口（仅绑定 127.0.0.1）" "10085")"
    else
      read -r port || true
      port="${port:-10085}"
    fi
  fi
  if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
    err "Stats API 端口必须是 1-65535 的整数：$port"
    return 1
  fi

  api_file="$(stats_api_file)"
  json="$(jq -cn --arg listen "127.0.0.1:${port}" '
    {
      stats: {},
      api: {
        tag: "api",
        listen: $listen,
        services: ["StatsService"]
      },
      policy: {
        levels: {
          "0": {
            statsUserUplink: true,
            statsUserDownlink: true
          }
        },
        system: {
          statsInboundUplink: true,
          statsInboundDownlink: true,
          statsOutboundUplink: true,
          statsOutboundDownlink: true
        }
      }
    }
  ')"
  safe_write_config_file "$(basename "$api_file")" "$json" "已启用本机 Stats API：127.0.0.1:${port}"
}

disable_stats_api() {
  local api_file
  api_file="$(stats_api_file)"
  if [[ ! -f "$api_file" ]]; then
    info "Stats API 尚未启用。"
    return 0
  fi
  safe_remove_config_file "$api_file" "已关闭 Stats API"
}

stats_query_raw_json() {
  local listen raw
  stats_api_enabled || {
    err "Stats API 未启用（缺少受管 127.0.0.1 API 配置）。"
    return 1
  }
  xray_exists || {
    err "未找到 Xray 二进制：$XRAY_BIN"
    return 1
  }
  listen="$(stats_api_listen_addr)"
  raw="$("$XRAY_BIN" api statsquery --server="$listen" 2>/dev/null || true)"
  if [[ -z "$raw" ]]; then
    printf '{}'
    return 0
  fi
  jq -e . >/dev/null 2>&1 <<<"$raw" || {
    err "无法解析 xray api statsquery 输出。"
    return 1
  }
  printf '%s' "$raw"
}

stats_parse_summary_json() {
  local raw="${1:-}"
  [[ -n "$raw" ]] || raw='{}'
  jq -c '
    reduce (.stat // [])[] as $item (
      {users:{}, inbounds:{}, outbounds:{}};
      ($item.name // "" | split(">>>")) as $parts |
      (($item.value // 0) | tonumber? // 0) as $val |
      if ($parts | length) >= 4 and $parts[2] == "traffic" and ($parts[3] == "uplink" or $parts[3] == "downlink") then
        (if $parts[0] == "user" then "users"
         elif $parts[0] == "inbound" then "inbounds"
         elif $parts[0] == "outbound" then "outbounds"
         else "" end) as $bucket |
        if $bucket != "" and $parts[1] != "" then
          .[$bucket][$parts[1]] = (
            (.[$bucket][$parts[1]] // {uplink:0, downlink:0, total:0})
            | .[$parts[3]] = $val
            | .total = (.uplink + .downlink)
          )
        else . end
      else . end
    )
  ' <<<"$raw"
}

parse_size_to_bytes() {
  local spec="$1" trimmed lower num unit mult result
  trimmed="$(printf '%s' "$spec" | tr -d '[:space:]')"
  [[ -n "$trimmed" ]] || { err "流量配额不能为空。"; return 1; }
  lower="${trimmed,,}"
  case "$lower" in
    0|none|unlimited|不限)
      printf '0'
      return 0
      ;;
  esac
  if [[ "$trimmed" =~ ^([0-9]+([.][0-9]+)?)([bBkKmMgGtT]|[kKmMgGtT][bB]|[kKmMgGtT][iI][bB])?$ ]]; then
    num="${BASH_REMATCH[1]}"
    unit="${BASH_REMATCH[3]:-b}"
    case "${unit,,}" in
      b) mult=1 ;;
      k|kb|kib) mult=1024 ;;
      m|mb|mib) mult=1048576 ;;
      g|gb|gib) mult=1073741824 ;;
      t|tb|tib) mult=1099511627776 ;;
      *) err "未知流量单位：$unit"; return 1 ;;
    esac
    result="$(awk -v n="$num" -v m="$mult" 'BEGIN { printf "%.0f", n * m }')"
    [[ "$result" =~ ^[0-9]+$ ]] || { err "无法计算流量字节数：$spec"; return 1; }
    printf '%s' "$result"
    return 0
  fi
  err "无效流量配额：$spec（示例：500M、10G、1.5T 或 0/none）"
  return 1
}

format_bytes() {
  local bytes="${1:-0}"
  [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
  awk -v b="$bytes" 'BEGIN {
    if (b < 1024) printf "%d B", b;
    else if (b < 1048576) printf "%.2f KiB", b / 1024;
    else if (b < 1073741824) printf "%.2f MiB", b / 1048576;
    else if (b < 1099511627776) printf "%.2f GiB", b / 1073741824;
    else printf "%.2f TiB", b / 1099511627776;
  }'
}

utc_epoch_to_iso() {
  local epoch="$1"
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
  date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
    date -u -D %s -d "$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null
}

parse_expiry_to_iso() {
  local spec="$1" trimmed lower days now_epoch target_epoch check_date
  trimmed="$(printf '%s' "$spec" | tr -d '[:space:]')"
  lower="${trimmed,,}"
  case "$lower" in
    ""|none|never|0|unlimited|永久)
      printf ''
      return 0
      ;;
  esac
  if [[ "$trimmed" =~ ^\+([1-9][0-9]*)[dD]$ ]]; then
    days="${BASH_REMATCH[1]}"
    now_epoch="$(date -u +%s)"
    target_epoch=$(( now_epoch + days * 86400 ))
    utc_epoch_to_iso "$target_epoch" || {
      err "无法计算到期时间：+$days 天"
      return 1
    }
    return 0
  fi
  if [[ "$trimmed" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]]; then
    check_date="$(
      date -u -d "${trimmed}T23:59:59Z" +%Y-%m-%d 2>/dev/null ||
        date -u -D '%Y-%m-%dT%H:%M:%SZ' -d "${trimmed}T23:59:59Z" +%Y-%m-%d 2>/dev/null ||
        true
    )"
    [[ "$check_date" == "$trimmed" ]] || {
      err "无效日期：$spec"
      return 1
    }
    printf '%sT23:59:59Z' "$trimmed"
    return 0
  fi
  if [[ "$trimmed" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    check_date="$(
      date -u -d "$trimmed" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
        date -u -D '%Y-%m-%dT%H:%M:%SZ' -d "$trimmed" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
        true
    )"
    [[ "$check_date" == "$trimmed" ]] || {
      err "无效 UTC 时间：$spec"
      return 1
    }
    printf '%s' "$trimmed"
    return 0
  fi
  err "无效到期时间格式：$spec（支持 +30d、YYYY-MM-DD、YYYY-MM-DDTHH:MM:SSZ 或 none）"
  return 1
}

user_limits_read_json() {
  local limits_file
  limits_file="$(user_limits_file)"
  if [[ -f "$limits_file" ]]; then
    jq -e . "$limits_file" >/dev/null 2>&1 || {
      err "配额状态文件 JSON 已损坏：$limits_file"
      return 1
    }
    cat "$limits_file"
  else
    jq -cn '{version:1, updatedAt:null, users:{}}'
  fi
}

user_limits_write_json() {
  local json="$1" limits_file tmp
  jq -e . >/dev/null <<<"$json" || {
    err "拒绝写入无效的 user-limits JSON。"
    return 1
  }
  limits_file="$(user_limits_file)"
  mkdir -p "$(dirname "$limits_file")"
  chmod 700 "$(dirname "$limits_file")" 2>/dev/null || true
  tmp="$(mktemp "$(dirname "$limits_file")/.user-limits.XXXXXX")"
  jq . <<<"$json" >"$tmp"
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv "$tmp" "$limits_file"
}

user_limit_key() {
  printf '%s::%s' "$1" "$2"
}

find_active_inbound_user_json() {
  local file="$1" label="$2"
  jq -ec --arg label "$label" '
    (.inbounds[0].settings.users // [])[]?
    | select((.email // .user // "") == $label)
  ' "$file" 2>/dev/null | head -n 1
}

user_record_exists() {
  local tag="$1" label="$2" file key limits
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || return 1
  if find_active_inbound_user_json "$file" "$label" >/dev/null 2>&1; then
    return 0
  fi
  limits="$(user_limits_read_json)" || return 1
  key="$(user_limit_key "$tag" "$label")"
  jq -e --arg key "$key" '.users[$key].disabled == true' <<<"$limits" >/dev/null 2>&1
}

set_user_limit() {
  local tag="$1" label="$2" quota_spec="${3:--}" expire_spec="${4:--}"
  local file protocol key limits now_iso quota_set=0 quota_val=0 expire_set=0 expire_val="" next

  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到入站 Tag：$tag"; return 1; }
  [[ "$file" == "$CONF_DIR/"10_inbound_*.json ]] || {
    err "外部/迁移入站不支持用户配额管理：$tag"
    return 1
  }
  protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
  case "$protocol" in
    vless|vmess|trojan|shadowsocks|hysteria|socks|http) ;;
    *)
      err "$protocol 入站不支持基于用户的流量配额/到期管理。"
      return 1
      ;;
  esac
  user_record_exists "$tag" "$label" || {
    err "未在入站 $tag 找到用户：$label"
    return 1
  }

  if [[ "$quota_spec" != "-" ]]; then
    quota_val="$(parse_size_to_bytes "$quota_spec")" || return 1
    quota_set=1
  fi
  if [[ "$expire_spec" != "-" ]]; then
    expire_val="$(parse_expiry_to_iso "$expire_spec")" || return 1
    expire_set=1
  fi

  limits="$(user_limits_read_json)" || return 1
  key="$(user_limit_key "$tag" "$label")"
  now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  next="$(jq -c \
    --arg key "$key" \
    --arg tag "$tag" \
    --arg email "$label" \
    --arg now "$now_iso" \
    --argjson qset "$quota_set" \
    --argjson qval "$quota_val" \
    --argjson eset "$expire_set" \
    --arg eval "$expire_val" '
    .version = 1 |
    .updatedAt = $now |
    .users[$key] = (
      ({
        tag: $tag,
        email: $email,
        quotaBytes: 0,
        expiresAt: "",
        usedUplink: 0,
        usedDownlink: 0,
        lastSeenUplink: 0,
        lastSeenDownlink: 0,
        disabled: false,
        disabledReason: "",
        disabledAt: "",
        disabledUser: null
      } + (.users[$key] // {}))
      | (if $qset == 1 then .quotaBytes = $qval else . end)
      | (if $eset == 1 then .expiresAt = $eval else . end)
    )
  ' <<<"$limits")"
  user_limits_write_json "$next" || return 1
  ok "已更新用户 $tag/$label 配额与到期策略。"
}

reset_user_traffic() {
  local tag="$1" label="$2"
  local file key limits now_iso live_up=0 live_down=0 raw summary next

  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到入站 Tag：$tag"; return 1; }
  user_record_exists "$tag" "$label" || {
    err "未在入站 $tag 找到用户：$label"
    return 1
  }

  if stats_api_enabled; then
    raw="$(stats_query_raw_json || true)"
    if [[ -n "$raw" ]]; then
      summary="$(stats_parse_summary_json "$raw")"
      live_up="$(jq -r --arg email "$label" '.users[$email].uplink // 0' <<<"$summary")"
      live_down="$(jq -r --arg email "$label" '.users[$email].downlink // 0' <<<"$summary")"
    fi
  fi

  limits="$(user_limits_read_json)" || return 1
  key="$(user_limit_key "$tag" "$label")"
  now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  next="$(jq -c \
    --arg key "$key" \
    --arg tag "$tag" \
    --arg email "$label" \
    --arg now "$now_iso" \
    --argjson lu "$live_up" \
    --argjson ld "$live_down" '
    .version = 1 |
    .updatedAt = $now |
    .users[$key] = (
      ({
        tag: $tag,
        email: $email,
        quotaBytes: 0,
        expiresAt: "",
        usedUplink: 0,
        usedDownlink: 0,
        lastSeenUplink: 0,
        lastSeenDownlink: 0,
        disabled: false,
        disabledReason: "",
        disabledAt: "",
        disabledUser: null
      } + (.users[$key] // {}))
      | .usedUplink = 0
      | .usedDownlink = 0
      | .lastSeenUplink = $lu
      | .lastSeenDownlink = $ld
    )
  ' <<<"$limits")"
  user_limits_write_json "$next" || return 1
  ok "已重置用户 $tag/$label 的累计流量。"
}

sync_traffic_stats() {
  local raw summary limits now_iso active_pairs next
  raw="$(stats_query_raw_json)" || return 1
  summary="$(stats_parse_summary_json "$raw")" || return 1
  limits="$(user_limits_read_json)" || return 1
  now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  active_pairs="$(
    shopt -s nullglob
    for f in "$CONF_DIR"/10_inbound_*.json; do
      jq -c '
        .inbounds[0] as $in |
        ($in.tag // empty) as $tag |
        ($in.settings.users // [])[]? |
        (.email // .user // "") as $email |
        select($tag != "" and $email != "") |
        {key: ($tag + "::" + $email), tag: $tag, email: $email}
      ' "$f" 2>/dev/null || true
    done | jq -cs .
  )"

  next="$(jq -c \
    --argjson summary "$summary" \
    --argjson active "$active_pairs" \
    --arg now "$now_iso" '
    ($active | reduce .[] as $a (
      .;
      .
    )) as $active_list |
    .version = 1 |
    .updatedAt = $now |
    .users = (
      (.users // {}) as $existing |
      (
        reduce $active_list[] as $a (
          $existing;
          if has($a.key) then .
          elif ($summary.users | has($a.email)) then
            .[$a.key] = {
              tag: $a.tag,
              email: $a.email,
              quotaBytes: 0,
              expiresAt: "",
              usedUplink: 0,
              usedDownlink: 0,
              lastSeenUplink: 0,
              lastSeenDownlink: 0,
              disabled: false,
              disabledReason: "",
              disabledAt: "",
              disabledUser: null
            }
          else . end
        )
      )
      | with_entries(
          .value as $rec |
          ($summary.users[$rec.email] // null) as $live |
          if $live == null then .
          else
            ($live.uplink // 0) as $lu |
            ($live.downlink // 0) as $ld |
            ($rec.lastSeenUplink // 0) as $pu |
            ($rec.lastSeenDownlink // 0) as $pd |
            (if $lu >= $pu then $lu - $pu else $lu end) as $du |
            (if $ld >= $pd then $ld - $pd else $ld end) as $dd |
            .value = ($rec + {
              usedUplink: (($rec.usedUplink // 0) + $du),
              usedDownlink: (($rec.usedDownlink // 0) + $dd),
              lastSeenUplink: $lu,
              lastSeenDownlink: $ld
            })
          end
        )
    )
  ' <<<"$limits")"
  user_limits_write_json "$next" || return 1
}

disable_inbound_users_batch() {
  local tag="$1" pairs_tsv="$2"
  local file protocol next_json labels_json limits now_iso updates_json next_limits
  local label reason user_obj

  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到入站 Tag：$tag"; return 1; }
  [[ "$file" == "$CONF_DIR/"10_inbound_*.json ]] || {
    err "外部/迁移入站不支持自动停用用户：$tag"
    return 1
  }
  protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
  case "$protocol" in
    vless|vmess|trojan|shadowsocks|hysteria|socks|http) ;;
    *) err "$protocol 不支持停用用户。"; return 1 ;;
  esac

  labels_json='[]'
  updates_json='[]'
  now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  while IFS=$'\t' read -r label reason; do
    [[ -n "$label" ]] || continue
    user_obj="$(find_active_inbound_user_json "$file" "$label" || true)"
    [[ -n "$user_obj" ]] || {
      err "入站 $tag 中不存在启用用户：$label"
      return 1
    }
    labels_json="$(jq -c --arg l "$label" '. + [$l]' <<<"$labels_json")"
    updates_json="$(jq -c \
      --arg key "$(user_limit_key "$tag" "$label")" \
      --arg tag "$tag" \
      --arg email "$label" \
      --arg reason "${reason:-manual}" \
      --arg now "$now_iso" \
      --argjson user "$user_obj" '
      . + [{key:$key, tag:$tag, email:$email, reason:$reason, now:$now, user:$user}]
    ' <<<"$updates_json")"
  done <<<"$pairs_tsv"

  [[ "$(jq -r 'length' <<<"$labels_json")" -gt 0 ]] || return 0

  next_json="$(jq -c --argjson labels "$labels_json" '
    .inbounds[0].settings.users = [
      (.inbounds[0].settings.users // [])[]
      | select(((.email // .user // "") as $l | ($labels | index($l)) | not))
    ]
  ' "$file")"

  safe_write_config_file "$(basename "$file")" "$next_json" "已停用入站 $tag 的用户" || return 1

  limits="$(user_limits_read_json)" || return 1
  next_limits="$(jq -c --arg now "$now_iso" --argjson updates "$updates_json" '
    .version = 1 |
    .updatedAt = $now |
    reduce $updates[] as $u (
      .;
      .users[$u.key] = (
        ({
          tag: $u.tag,
          email: $u.email,
          quotaBytes: 0,
          expiresAt: "",
          usedUplink: 0,
          usedDownlink: 0,
          lastSeenUplink: 0,
          lastSeenDownlink: 0,
          disabled: false,
          disabledReason: "",
          disabledAt: "",
          disabledUser: null
        } + (.users[$u.key] // {}))
        | .disabled = true
        | .disabledReason = $u.reason
        | .disabledAt = $u.now
        | .disabledUser = $u.user
      )
    )
  ' <<<"$limits")"
  user_limits_write_json "$next_limits"
}

disable_inbound_user_by_label() {
  local tag="$1" label="$2" reason="${3:-manual}"
  local limits key
  limits="$(user_limits_read_json)" || return 1
  key="$(user_limit_key "$tag" "$label")"
  if jq -e --arg key "$key" '.users[$key].disabled == true' <<<"$limits" >/dev/null 2>&1; then
    info "用户 $tag/$label 已经处于禁用状态。"
    return 0
  fi
  disable_inbound_users_batch "$tag" "${label}"$'\t'"${reason}"
}

enable_inbound_user_by_label() {
  local tag="$1" label="$2" reset_usage="${3:-0}" expire_spec="${4:-}"
  local file limits key user_obj next_json now_iso expire_set=0 expire_val=""
  local live_up=0 live_down=0 raw summary next_limits

  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || { err "未找到入站 Tag：$tag"; return 1; }
  limits="$(user_limits_read_json)" || return 1
  key="$(user_limit_key "$tag" "$label")"

  if ! jq -e --arg key "$key" '.users[$key].disabled == true and .users[$key].disabledUser != null' <<<"$limits" >/dev/null 2>&1; then
    err "未找到可恢复的已禁用用户记录：$tag/$label"
    return 1
  fi
  if find_active_inbound_user_json "$file" "$label" >/dev/null 2>&1; then
    err "入站 $tag 中已存在同名启用用户：$label"
    return 1
  fi

  if [[ -n "$expire_spec" && "$expire_spec" != "-" ]]; then
    expire_val="$(parse_expiry_to_iso "$expire_spec")" || return 1
    expire_set=1
  fi

  user_obj="$(jq -c --arg key "$key" '.users[$key].disabledUser' <<<"$limits")"
  next_json="$(jq -c --argjson user "$user_obj" '
    .inbounds[0].settings.users = ((.inbounds[0].settings.users // []) + [$user])
  ' "$file")"
  safe_write_config_file "$(basename "$file")" "$next_json" "已重新启用入站 $tag 用户：$label" || return 1

  if [[ "$reset_usage" == "1" ]] && stats_api_enabled; then
    raw="$(stats_query_raw_json || true)"
    if [[ -n "$raw" ]]; then
      summary="$(stats_parse_summary_json "$raw")"
      live_up="$(jq -r --arg email "$label" '.users[$email].uplink // 0' <<<"$summary")"
      live_down="$(jq -r --arg email "$label" '.users[$email].downlink // 0' <<<"$summary")"
    fi
  fi

  now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  next_limits="$(jq -c \
    --arg key "$key" \
    --arg now "$now_iso" \
    --argjson reset "$reset_usage" \
    --argjson lu "$live_up" \
    --argjson ld "$live_down" \
    --argjson eset "$expire_set" \
    --arg eval "$expire_val" '
    .version = 1 |
    .updatedAt = $now |
    .users[$key] = (
      .users[$key]
      | .disabled = false
      | .disabledReason = ""
      | .disabledAt = ""
      | .disabledUser = null
      | (if $reset == 1 then .usedUplink = 0 | .usedDownlink = 0 | .lastSeenUplink = $lu | .lastSeenDownlink = $ld else . end)
      | (if $eset == 1 then .expiresAt = $eval else . end)
    )
  ' <<<"$limits")"
  user_limits_write_json "$next_limits"
}

ENFORCE_RESULT_JSON='{"dryRun":false,"checked":0,"disabledCount":0,"disabled":[]}'

enforce_user_limits() {
  local dry_run="${1:-0}"
  local limits now_iso violations_json checked=0 disabled_count=0 disabled_list='[]'
  local tag pairs_tsv label reason file

  if stats_api_enabled; then
    if ! sync_traffic_stats; then
      warn "Stats API 同步失败，本次仅检查已记录用量与到期时间。"
    fi
  fi

  limits="$(user_limits_read_json)" || return 1
  now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  checked="$(jq -r '(.users // {}) | length' <<<"$limits")"

  violations_json="$(jq -c --arg now "$now_iso" '
    [
      (.users // {}) | to_entries[]
      | .value as $u
      | select(($u.disabled // false) == false)
      | (($u.usedUplink // 0) + ($u.usedDownlink // 0)) as $used
      | (if (($u.expiresAt // "") != "" and ($u.expiresAt <= $now)) then "expired"
         elif (($u.quotaBytes // 0) > 0 and $used >= ($u.quotaBytes // 0)) then "quota"
         else "" end) as $reason
      | select($reason != "")
      | {tag:$u.tag, email:$u.email, reason:$reason, usedBytes:$used, quotaBytes:($u.quotaBytes // 0), expiresAt:($u.expiresAt // "")}
    ]
  ' <<<"$limits")"

  while IFS= read -r tag; do
    [[ -n "$tag" ]] || continue
    file="$(find_inbound_file "$tag" || true)"
    [[ -n "$file" ]] || {
      warn "入站 $tag 不存在，跳过配额检查。"
      continue
    }
    pairs_tsv=""
    while IFS=$'\t' read -r label reason; do
      [[ -n "$label" ]] || continue
      if find_active_inbound_user_json "$file" "$label" >/dev/null 2>&1; then
        pairs_tsv+="${label}"$'\t'"${reason}"$'\n'
        disabled_list="$(jq -c --arg tag "$tag" --arg email "$label" --arg reason "$reason" \
          '. + [{tag:$tag, email:$email, reason:$reason}]' <<<"$disabled_list")"
      fi
    done < <(jq -r --arg tag "$tag" '.[] | select(.tag == $tag) | [.email, .reason] | @tsv' <<<"$violations_json")

    [[ -n "$pairs_tsv" ]] || continue
    if (( dry_run == 1 )); then
      info "[dry-run] 将停用入站 $tag 超限/到期用户：$(printf '%s' "$pairs_tsv" | awk -F '\t' '{printf "%s(%s) ", $1, $2}')"
    else
      disable_inbound_users_batch "$tag" "$pairs_tsv" || return 1
    fi
  done < <(jq -r '[.[].tag] | unique[]?' <<<"$violations_json")

  disabled_count="$(jq -r 'length' <<<"$disabled_list")"
  ENFORCE_RESULT_JSON="$(jq -cn \
    --argjson dry "$([[ "$dry_run" == "1" ]] && printf true || printf false)" \
    --arg now "$now_iso" \
    --argjson checked "$checked" \
    --argjson count "$disabled_count" \
    --argjson items "$disabled_list" '
    {dryRun:$dry, checkedAt:$now, checked:$checked, disabledCount:$count, disabled:$items}
  ')"
  if (( dry_run == 0 )); then
    ok "配额与到期检查完成：共检查 $checked 条记录，本次禁用 $disabled_count 个用户。"
  else
    ok "[dry-run] 检查完成：共检查 $checked 条记录，命中 $disabled_count 个待禁用用户。"
  fi
}

quota_schedule_status() {
  local svc timer cron_f alpine_f active=0
  svc="$(quota_systemd_service_file)"
  timer="$(quota_systemd_timer_file)"
  cron_f="$(quota_cron_file)"
  alpine_f="$(quota_alpine_cron_file)"

  if [[ -f "$timer" && -f "$svc" ]]; then
    active=1
    echo "systemd timer : $timer"
    echo "systemd unit  : $svc"
    if [[ "${XRAY_MANAGER_SKIP_INIT_CONTROL:-0}" != "1" ]] && command -v systemctl >/dev/null 2>&1; then
      systemctl is-enabled "$(basename "$timer")" 2>/dev/null || true
    fi
  fi
  if [[ -f "$alpine_f" ]]; then
    active=1
    echo "Alpine cron   : $alpine_f"
  fi
  if [[ -f "$cron_f" ]]; then
    active=1
    echo "Cron job      : $cron_f"
  fi
  if (( active == 0 )); then
    echo "定时配额检查：未配置"
  fi
}

install_quota_schedule() {
  local interval="${1:-5}" launcher svc timer cron_f alpine_f backend
  [[ "$interval" =~ ^[0-9]+$ ]] && (( interval >= 1 && interval <= 59 )) || {
    err "检查间隔必须是 1-59 分钟：$interval"
    return 1
  }
  launcher="${XRAY_MANAGER_LAUNCHER_PATH:-/usr/local/sbin/xraym}"
  svc="$(quota_systemd_service_file)"
  timer="$(quota_systemd_timer_file)"
  cron_f="$(quota_cron_file)"
  alpine_f="$(quota_alpine_cron_file)"
  backend="${XRAY_MANAGER_QUOTA_SCHEDULE_BACKEND:-auto}"

  if [[ "$backend" == "systemd" || ( "$backend" == "auto" && "${INIT_SYS:-}" == "systemd" && -d "$(dirname "$svc")" ) ]]; then
    mkdir -p "$(dirname "$svc")" "$(dirname "$timer")"
    cat >"$svc" <<EOF
[Unit]
Description=Xray Manager Quota and Expiry Enforcement
After=xray.service

[Service]
Type=oneshot
ExecStart=$launcher stats enforce
EOF
    cat >"$timer" <<EOF
[Unit]
Description=Run Xray Manager Quota Check Every ${interval} Minutes

[Timer]
OnCalendar=*:0/${interval}
Persistent=true

[Install]
WantedBy=timers.target
EOF
    chmod 644 "$svc" "$timer"
    if [[ "${XRAY_MANAGER_SKIP_INIT_CONTROL:-0}" != "1" ]] &&
       command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      systemctl daemon-reload
      systemctl enable --now "$(basename "$timer")"
    fi
    ok "已安装 systemd 定时配额检查（每 ${interval} 分钟）：$timer"
    return 0
  fi

  if [[ "$backend" == "alpine" || ( "$backend" == "auto" && ( "${INIT_SYS:-}" == "openrc" || -d "$(dirname "$alpine_f")" ) ) ]]; then
    mkdir -p "$(dirname "$alpine_f")"
    cat >"$alpine_f" <<EOF
#!/bin/sh
# Managed by xray-manager
exec "$launcher" stats enforce >/dev/null 2>&1
EOF
    chmod 755 "$alpine_f"
    ok "已安装 Alpine 周期配额检查脚本：$alpine_f"
    return 0
  fi

  mkdir -p "$(dirname "$cron_f")"
  cat >"$cron_f" <<EOF
# Managed by xray-manager
*/${interval} * * * * root $launcher stats enforce >/dev/null 2>&1
EOF
  chmod 644 "$cron_f"
  ok "已安装 cron 定时配额检查（每 ${interval} 分钟）：$cron_f"
}

remove_quota_schedule() {
  local svc timer cron_f alpine_f
  svc="$(quota_systemd_service_file)"
  timer="$(quota_systemd_timer_file)"
  cron_f="$(quota_cron_file)"
  alpine_f="$(quota_alpine_cron_file)"

  if [[ "${XRAY_MANAGER_SKIP_INIT_CONTROL:-0}" != "1" ]] &&
     command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl disable --now "$(basename "$timer")" >/dev/null 2>&1 || true
  fi
  rm -f "$timer" "$svc" "$cron_f" "$alpine_f"
  if [[ "${XRAY_MANAGER_SKIP_INIT_CONTROL:-0}" != "1" ]] &&
     command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  ok "已移除定时配额检查任务。"
}

show_traffic_stats_table() {
  local limits summary="{}" raw key tag email used_up used_down used quota_bytes quota_str exp_str status
  if stats_api_enabled; then
    if sync_traffic_stats 2>/dev/null; then
      raw="$(stats_query_raw_json 2>/dev/null || true)"
      [[ -z "$raw" ]] || summary="$(stats_parse_summary_json "$raw" 2>/dev/null || printf '{}')"
    fi
  fi
  limits="$(user_limits_read_json)" || return 1

  echo
  printf 'Stats API : %s\n' "$(stats_api_enabled && printf '已启用 (%s)' "$(stats_api_listen_addr)" || printf '未启用')"
  printf '\n%-18s %-26s %-12s %-12s %-12s %-12s %-20s %-10s\n' \
    "INBOUND" "USER / EMAIL" "UPLINK" "DOWNLINK" "USED" "QUOTA" "EXPIRES" "STATUS"
  printf '%-18s %-26s %-12s %-12s %-12s %-12s %-20s %-10s\n' \
    "------------------" "--------------------------" "------------" "------------" "------------" "------------" "--------------------" "----------"

  local rows=0
  while IFS=$'\t' read -r key tag email used_up used_down quota_bytes exp_str status; do
    [[ -n "$key" ]] || continue
    rows=1
    used=$(( used_up + used_down ))
    if (( quota_bytes > 0 )); then
      quota_str="$(format_bytes "$quota_bytes")"
    else
      quota_str="unlimited"
    fi
    [[ -n "$exp_str" ]] || exp_str="never"
    printf '%-18s %-26s %-12s %-12s %-12s %-12s %-20s %-10s\n' \
      "$tag" "$email" "$(format_bytes "$used_up")" "$(format_bytes "$used_down")" \
      "$(format_bytes "$used")" "$quota_str" "$exp_str" "$status"
  done < <(jq -r '
    (.users // {}) | to_entries[] |
    [
      .key,
      .value.tag,
      .value.email,
      ((.value.usedUplink // 0) | tostring),
      ((.value.usedDownlink // 0) | tostring),
      ((.value.quotaBytes // 0) | tostring),
      (.value.expiresAt // ""),
      (if (.value.disabled // false) then "disabled:" + (.value.disabledReason // "manual") else "active" end)
    ] | @tsv
  ' <<<"$limits")
  (( rows )) || echo "暂无用户流量或配额记录。"

  local in_rows=0 in_tag in_up in_down
  if jq -e '(.inbounds // {}) | length > 0' <<<"$summary" >/dev/null 2>&1; then
    echo
    printf '%-20s %-14s %-14s %-14s\n' "INBOUND" "UPLINK" "DOWNLINK" "LIVE TOTAL"
    printf '%-20s %-14s %-14s %-14s\n' "--------------------" "--------------" "--------------" "--------------"
    while IFS=$'\t' read -r in_tag in_up in_down; do
      [[ -n "$in_tag" ]] || continue
      in_rows=1
      printf '%-20s %-14s %-14s %-14s\n' \
        "$in_tag" "$(format_bytes "$in_up")" "$(format_bytes "$in_down")" "$(format_bytes "$((in_up + in_down))")"
    done < <(jq -r '(.inbounds // {}) | to_entries[] | [.key, (.value.uplink|tostring), (.value.downlink|tostring)] | @tsv' <<<"$summary")
  fi
  (( in_rows )) || true
  echo
}

choose_user_label_for_tag() {
  local tag="$1" file limits
  file="$(find_inbound_file "$tag" || true)"
  [[ -n "$file" ]] || return 1
  list_inbound_users_file "$file" 0
  limits="$(user_limits_read_json)" || return 1
  jq -r --arg tag "$tag" '
    (.users // {}) | to_entries[]
    | select(.value.tag == $tag and .value.disabled == true)
    | "  [已禁用] " + .value.email + " (原因: " + (.value.disabledReason // "manual") + ")"
  ' <<<"$limits"
  ask_required "请输入目标用户备注/email（或用户名）"
}

interactive_set_user_limit() {
  local selected_tag="${1:-}" tag label quota_spec expire_spec
  tag="$(choose_inbound_tag "选择入站" "$selected_tag")" || return 1
  label="$(choose_user_label_for_tag "$tag")" || return 1
  quota_spec="$(ask_default "流量配额（如 50G、500M、0=不限，- 保持不变）" "-")"
  expire_spec="$(ask_default "到期时间（如 +30d、2026-12-31、none=永久，- 保持不变）" "-")"
  set_user_limit "$tag" "$label" "$quota_spec" "$expire_spec"
}

interactive_toggle_user_disabled() {
  local selected_tag="${1:-}" tag label mode reset_ans=0 limits key
  tag="$(choose_inbound_tag "选择入站" "$selected_tag")" || return 1
  label="$(choose_user_label_for_tag "$tag")" || return 1
  limits="$(user_limits_read_json)" || return 1
  key="$(user_limit_key "$tag" "$label")"
  if jq -e --arg key "$key" '.users[$key].disabled == true' <<<"$limits" >/dev/null 2>&1; then
    echo "检测到用户当前已禁用。"
    confirm "确认重新启用 $tag/$label？" || return 0
    if confirm "启用时是否顺便清零累计流量？"; then
      reset_ans=1
    fi
    enable_inbound_user_by_label "$tag" "$label" "$reset_ans" ""
  else
    mode="$(ask_default "停用原因备注" "manual")"
    disable_inbound_user_by_label "$tag" "$label" "$mode"
  fi
}

traffic_quota_menu() {
  while true; do
    clear || true
    echo "========== 流量统计 / 用户配额与到期 =========="
    echo "Stats API ：$(stats_api_enabled && printf '已启用 (%s)' "$(stats_api_listen_addr)" || printf '未启用')"
    echo "1) 启用 / 修改本机 Stats API（仅 127.0.0.1）"
    echo "2) 关闭 Stats API"
    echo "3) 查看流量统计与配额状态"
    echo "4) 设置用户流量配额 / 到期时间"
    echo "5) 禁用 / 重新启用用户"
    echo "6) 重置用户累计流量"
    echo "7) 立即检查并禁用超限/到期用户"
    echo "8) 预演检查（Dry-run，不修改配置）"
    echo "9) 安装自动定时检查（systemd timer / cron）"
    echo "10) 移除自动定时检查"
    echo "11) 查看定时检查状态"
    echo "0) 返回"
    local c interval tag label
    read -r -p "请选择: " c || true
    case "$c" in
      1) enable_stats_api || true; pause ;;
      2) disable_stats_api || true; pause ;;
      3) show_traffic_stats_table || true; pause ;;
      4) interactive_set_user_limit || true; pause ;;
      5) interactive_toggle_user_disabled || true; pause ;;
      6)
        tag="$(choose_inbound_tag "选择入站")" && label="$(choose_user_label_for_tag "$tag")" && reset_user_traffic "$tag" "$label" || true
        pause
        ;;
      7) enforce_user_limits 0 || true; pause ;;
      8) enforce_user_limits 1 || true; pause ;;
      9)
        interval="$(ask_default "自动检查间隔（分钟 1-59）" "5")"
        install_quota_schedule "$interval" || true
        pause
        ;;
      10) remove_quota_schedule || true; pause ;;
      11) quota_schedule_status; pause ;;
      0) return ;;
    esac
  done
}

# ==================== Subscription Export ====================

subscription_resolve_host() {
  local file="$1" explicit_host="${2:-}" listen sni
  if [[ -n "$explicit_host" ]]; then
    printf '%s' "$explicit_host"
    return 0
  fi
  listen="$(jq -r '.inbounds[0].listen // empty' "$file")"
  case "$listen" in
    ""|0.0.0.0|::) ;;
    *) printf '%s' "$listen"; return 0 ;;
  esac
  sni="$(jq -r '
    .inbounds[0].streamSettings.tlsSettings.serverName //
    empty
  ' "$file")"
  if [[ -n "$sni" ]]; then
    printf '%s' "$sni"
    return 0
  fi
  err "无法自动推断入站 $(jq -r '.inbounds[0].tag // empty' "$file") 的公网域名/IP，请通过 --host 指定。"
  return 1
}

subscription_collect_entries_json() {
  local host_override="${1:-}" filter_tag="${2:-}" filter_user="${3:-}"
  local entries_json='[]' found_file=0 file tag protocol port user_count idx_list i
  local label flow id password auth method master user_method transport security sni alpn
  local path host service_name mode reality_sni reality_sid reality_pbk host_resolved link remark

  shopt -s nullglob
  for file in "$CONF_DIR"/10_inbound_*.json; do
    tag="$(jq -r '.inbounds[0].tag // empty' "$file")"
    [[ -n "$tag" ]] || continue
    if [[ -n "$filter_tag" && "$tag" != "$filter_tag" ]]; then
      continue
    fi
    found_file=1
    protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
    case "$protocol" in
      vless|vmess|trojan|shadowsocks|hysteria|socks|http) ;;
      *) continue ;;
    esac
    port="$(jq -r '.inbounds[0].port // empty' "$file")"
    [[ "$port" =~ ^[0-9]+$ ]] || continue
    host_resolved="$(subscription_resolve_host "$file" "$host_override")" || return 1

    transport="$(jq -r '.inbounds[0].streamSettings.method // .inbounds[0].streamSettings.network // "raw"' "$file")"
    security="$(jq -r '.inbounds[0].streamSettings.security // "none"' "$file")"
    if [[ "$protocol" == "hysteria" ]]; then
      transport="hysteria"
      [[ "$security" == "none" ]] && security="tls"
    fi
    sni="$(jq -r '.inbounds[0].streamSettings.tlsSettings.serverName // empty' "$file")"
    alpn="$(jq -c '.inbounds[0].streamSettings.tlsSettings.alpn // []' "$file")"
    path="$(jq -r '
      .inbounds[0].streamSettings |
      (.xhttpSettings.path // .wsSettings.path // .httpupgradeSettings.path // "")
    ' "$file")"
    host="$(jq -r '
      .inbounds[0].streamSettings |
      (.xhttpSettings.host // .wsSettings.host // .httpupgradeSettings.host // .grpcSettings.authority // "")
    ' "$file")"
    service_name="$(jq -r '.inbounds[0].streamSettings.grpcSettings.serviceName // empty' "$file")"
    mode="$(jq -r '
      .inbounds[0].streamSettings |
      (.xhttpSettings.mode // .grpcSettings.mode // "")
    ' "$file")"
    reality_sni=""
    reality_sid=""
    reality_pbk=""
    if [[ "$security" == "reality" ]]; then
      reality_sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0] // empty' "$file")"
      reality_sid="$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0] // empty' "$file")"
      reality_pbk="$(reality_public_from_file "$file" || true)"
      [[ -n "$reality_pbk" ]] || {
        err "入站 $tag 的 REALITY 公钥推导失败，无法导出订阅。"
        return 1
      }
    fi

    user_count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"
    idx_list=()
    if [[ "$protocol" == "shadowsocks" ]] && (( user_count == 0 )); then
      idx_list=(0)
    else
      for ((i = 1; i <= user_count; i++)); do
        idx_list+=("$i")
      done
    fi

    for i in "${idx_list[@]}"; do
      if (( i == 0 )); then
        label="$(jq -r '.inbounds[0].settings.email // "default"' "$file")"
        method="$(jq -r '.inbounds[0].settings.method // empty' "$file")"
        password="$(jq -r '.inbounds[0].settings.password // empty' "$file")"
        id=""
        flow=""
        auth=""
      else
        local arr_i=$((i - 1))
        label="$(jq -r --argjson idx "$arr_i" '.inbounds[0].settings.users[$idx] | (.email // .user // ("user-" + (($idx + 1) | tostring)))' "$file")"
        id="$(jq -r --argjson idx "$arr_i" '.inbounds[0].settings.users[$idx].id // empty' "$file")"
        flow="$(jq -r --argjson idx "$arr_i" '.inbounds[0] as $in | ($in.settings.users[$idx].flow // $in.settings.flow // "")' "$file")"
        auth="$(jq -r --argjson idx "$arr_i" '.inbounds[0].settings.users[$idx].auth // empty' "$file")"
        if [[ "$protocol" == "shadowsocks" ]]; then
          method="$(jq -r '.inbounds[0].settings.method // empty' "$file")"
          master="$(jq -r '.inbounds[0].settings.password // empty' "$file")"
          password="$(jq -r --argjson idx "$arr_i" '.inbounds[0].settings.users[$idx].password // empty' "$file")"
          user_method="$(jq -r --argjson idx "$arr_i" '.inbounds[0].settings.users[$idx].method // empty' "$file")"
          if [[ "$method" == 2022-* ]]; then
            password="${master}:${password}"
          else
            method="${user_method:-$method}"
          fi
        else
          method=""
          password="$(jq -r --argjson idx "$arr_i" '.inbounds[0].settings.users[$idx] | (.password // .pass // empty)' "$file")"
        fi
      fi

      if [[ -n "$filter_user" ]]; then
        if [[ "$filter_user" =~ ^[0-9]+$ ]]; then
          [[ "$i" == "$filter_user" ]] || continue
        else
          [[ "$label" == "$filter_user" ]] || continue
        fi
      fi

      if (( ${#idx_list[@]} > 1 )) || [[ -n "$label" && "$label" != "default" ]]; then
        remark="${tag}:${label}"
      else
        remark="$tag"
      fi

      build_share_link "$file" "$i" "$host_resolved" "$remark" || return 1
      link="$SHARE_LINK"
      entries_json="$(jq -c \
        --arg tag "$tag" \
        --arg remark "$remark" \
        --arg protocol "$protocol" \
        --arg server "$host_resolved" \
        --argjson port "$port" \
        --arg label "$label" \
        --arg id "$id" \
        --arg flow "$flow" \
        --arg password "$password" \
        --arg auth "$auth" \
        --arg method "$method" \
        --arg transport "$transport" \
        --arg security "$security" \
        --arg sni "$sni" \
        --argjson alpn "$alpn" \
        --arg path "$path" \
        --arg host "$host" \
        --arg service "$service_name" \
        --arg mode "$mode" \
        --arg rsni "$reality_sni" \
        --arg rsid "$reality_sid" \
        --arg rpbk "$reality_pbk" \
        --arg link "$link" '
        . + [{
          tag: $tag,
          remark: $remark,
          protocol: $protocol,
          server: $server,
          port: $port,
          label: $label,
          id: $id,
          flow: $flow,
          password: $password,
          auth: $auth,
          method: $method,
          transport: $transport,
          security: $security,
          sni: $sni,
          alpn: $alpn,
          path: $path,
          host: $host,
          serviceName: $service,
          mode: $mode,
          realitySni: $rsni,
          realityShortId: $rsid,
          realityPublicKey: $rpbk,
          link: $link
        }]
      ' <<<"$entries_json")"
    done
  done
  shopt -u nullglob

  if [[ -n "$filter_tag" ]] && (( found_file == 0 )); then
    err "未找到受管入站：$filter_tag"
    return 1
  fi
  if [[ "$(jq -r 'length' <<<"$entries_json")" -eq 0 ]]; then
    err "没有符合条件的可导出节点。"
    return 1
  fi
  printf '%s' "$entries_json"
}

render_subscription_base64() {
  local entries_json="$1"
  jq -r '.[].link' <<<"$entries_json" | base64 | tr -d '\n'
  printf '\n'
}

render_subscription_singbox() {
  local entries_json="$1" node outbounds='[]' tags='[]'
  local proto transport security remark
  while IFS= read -r node; do
    [[ -n "$node" ]] || continue
    proto="$(jq -r '.protocol' <<<"$node")"
    transport="$(jq -r '.transport' <<<"$node")"
    security="$(jq -r '.security' <<<"$node")"
    remark="$(jq -r '.remark' <<<"$node")"

    case "$proto" in
      socks|http)
        warn "sing-box 订阅跳过 $remark（不支持直接作为代理订阅导出 $proto）。"
        continue
        ;;
    esac
    case "$transport" in
      mkcp|xhttp)
        warn "sing-box 订阅跳过 $remark（不支持传输 $transport）。"
        continue
        ;;
    esac
    if [[ "$proto" == "vless" || "$proto" == "vmess" || "$proto" == "trojan" ]]; then
      :
    elif [[ "$proto" != "shadowsocks" && "$proto" != "hysteria" ]]; then
      warn "sing-box 订阅跳过 $remark（不支持协议 $proto）。"
      continue
    fi

    local sb_tls='null' sb_transport='null' sb_node
    case "$security" in
      tls)
        sb_tls="$(jq -c '
          {enabled:true, server_name:(if .sni != "" then .sni else .server end)} +
          (if (.alpn | length) > 0 then {alpn:.alpn} else {} end)
        ' <<<"$node")"
        ;;
      reality)
        sb_tls="$(jq -c '
          {
            enabled: true,
            server_name: (if .realitySni != "" then .realitySni else .server end),
            utls: {enabled:true, fingerprint:"chrome"},
            reality: {enabled:true, public_key:.realityPublicKey, short_id:.realityShortId}
          }
        ' <<<"$node")"
        ;;
    esac

    case "$transport" in
      websocket)
        sb_transport="$(jq -c '
          {type:"ws", path:(if .path != "" then .path else "/" end)} +
          (if .host != "" then {headers:{Host:.host}} else {} end)
        ' <<<"$node")"
        ;;
      grpc)
        sb_transport="$(jq -c '
          {type:"grpc", service_name:.serviceName}
        ' <<<"$node")"
        ;;
      httpupgrade)
        sb_transport="$(jq -c '
          {type:"httpupgrade", path:(if .path != "" then .path else "/" end)} +
          (if .host != "" then {host:.host} else {} end)
        ' <<<"$node")"
        ;;
    esac

    case "$proto" in
      vless)
        sb_node="$(jq -c --argjson tls "$sb_tls" --argjson tr "$sb_transport" '
          {
            type:"vless",
            tag:.remark,
            server:.server,
            server_port:.port,
            uuid:.id
          } +
          (if .flow != "" then {flow:.flow} else {} end) +
          (if $tls != null then {tls:$tls} else {} end) +
          (if $tr != null then {transport:$tr} else {} end)
        ' <<<"$node")"
        ;;
      vmess)
        sb_node="$(jq -c --argjson tls "$sb_tls" --argjson tr "$sb_transport" '
          {
            type:"vmess",
            tag:.remark,
            server:.server,
            server_port:.port,
            uuid:.id,
            security:"auto",
            alter_id:0
          } +
          (if $tls != null then {tls:$tls} else {} end) +
          (if $tr != null then {transport:$tr} else {} end)
        ' <<<"$node")"
        ;;
      trojan)
        sb_node="$(jq -c --argjson tls "$sb_tls" --argjson tr "$sb_transport" '
          {
            type:"trojan",
            tag:.remark,
            server:.server,
            server_port:.port,
            password:.password
          } +
          (if $tls != null then {tls:$tls} else {} end) +
          (if $tr != null then {transport:$tr} else {} end)
        ' <<<"$node")"
        ;;
      shadowsocks)
        sb_node="$(jq -c '
          {
            type:"shadowsocks",
            tag:.remark,
            server:.server,
            server_port:.port,
            method:.method,
            password:.password
          }
        ' <<<"$node")"
        ;;
      hysteria)
        sb_node="$(jq -c --argjson tls "$sb_tls" '
          {
            type:"hysteria2",
            tag:.remark,
            server:.server,
            server_port:.port,
            password:.auth,
            tls:(if $tls != null then $tls else {enabled:true, server_name:.server} end)
          }
        ' <<<"$node")"
        ;;
    esac

    outbounds="$(jq -c --argjson n "$sb_node" '. + [$n]' <<<"$outbounds")"
    tags="$(jq -c --arg t "$remark" '. + [$t]' <<<"$tags")"
  done < <(jq -c '.[]' <<<"$entries_json")

  if [[ "$(jq -r 'length' <<<"$tags")" -eq 0 ]]; then
    err "没有可写入 sing-box 订阅的兼容节点。"
    return 1
  fi

  jq -n --argjson nodes "$outbounds" --argjson tags "$tags" '
    {
      log: {level:"warn"},
      inbounds: [
        {type:"mixed", tag:"mixed-in", listen:"127.0.0.1", listen_port:2080}
      ],
      outbounds: (
        [
          {type:"selector", tag:"proxy", outbounds:(["auto"] + $tags + ["direct"]), default:"auto"},
          {type:"urltest", tag:"auto", outbounds:$tags, url:"https://www.gstatic.com/generate_204", interval:"5m"}
        ] + $nodes + [
          {type:"direct", tag:"direct"}
        ]
      ),
      route: {
        final: "proxy",
        rules: [
          {ip_is_private:true, outbound:"direct"}
        ]
      }
    }
  '
}

yaml_quote() {
  jq -rn --arg v "$1" '$v | @json'
}

render_subscription_mihomo() {
  local entries_json="$1" node proto transport security remark server port
  local id flow password auth method sni path host service_name rsni rsid rpbk
  local proxies_yaml="" proxy_names=()

  while IFS= read -r node; do
    [[ -n "$node" ]] || continue
    proto="$(jq -r '.protocol' <<<"$node")"
    transport="$(jq -r '.transport' <<<"$node")"
    security="$(jq -r '.security' <<<"$node")"
    remark="$(jq -r '.remark' <<<"$node")"
    server="$(jq -r '.server' <<<"$node")"
    port="$(jq -r '.port' <<<"$node")"
    id="$(jq -r '.id' <<<"$node")"
    flow="$(jq -r '.flow' <<<"$node")"
    password="$(jq -r '.password' <<<"$node")"
    auth="$(jq -r '.auth' <<<"$node")"
    method="$(jq -r '.method' <<<"$node")"
    sni="$(jq -r '.sni' <<<"$node")"
    path="$(jq -r '.path' <<<"$node")"
    host="$(jq -r '.host' <<<"$node")"
    service_name="$(jq -r '.serviceName' <<<"$node")"
    rsni="$(jq -r '.realitySni' <<<"$node")"
    rsid="$(jq -r '.realityShortId' <<<"$node")"
    rpbk="$(jq -r '.realityPublicKey' <<<"$node")"

    case "$proto" in
      socks|http)
        warn "Mihomo 订阅跳过 $remark（不支持导出 $proto）。"
        continue
        ;;
    esac
    case "$transport" in
      mkcp|xhttp)
        warn "Mihomo 订阅跳过 $remark（不支持传输 $transport）。"
        continue
        ;;
    esac

    proxy_names+=("$remark")
    case "$proto" in
      vless|vmess|trojan)
        proxies_yaml+="  - name: $(yaml_quote "$remark")"$'\n'
        proxies_yaml+="    type: $proto"$'\n'
        proxies_yaml+="    server: $(yaml_quote "$server")"$'\n'
        proxies_yaml+="    port: $port"$'\n'
        proxies_yaml+="    udp: true"$'\n'
        if [[ "$proto" == "vless" || "$proto" == "vmess" ]]; then
          proxies_yaml+="    uuid: $(yaml_quote "$id")"$'\n'
          if [[ "$proto" == "vless" && -n "$flow" ]]; then
            proxies_yaml+="    flow: $(yaml_quote "$flow")"$'\n'
          fi
          if [[ "$proto" == "vmess" ]]; then
            proxies_yaml+="    alterId: 0"$'\n'
            proxies_yaml+="    cipher: auto"$'\n'
          fi
        else
          proxies_yaml+="    password: $(yaml_quote "$password")"$'\n'
        fi

        if [[ "$security" == "tls" || "$security" == "reality" ]]; then
          if [[ "$proto" == "trojan" ]]; then
            proxies_yaml+="    sni: $(yaml_quote "${sni:-$server}")"$'\n'
          else
            proxies_yaml+="    tls: true"$'\n'
            if [[ "$security" == "reality" ]]; then
              proxies_yaml+="    servername: $(yaml_quote "${rsni:-$server}")"$'\n'
              proxies_yaml+="    client-fingerprint: chrome"$'\n'
              proxies_yaml+="    reality-opts:"$'\n'
              proxies_yaml+="      public-key: $(yaml_quote "$rpbk")"$'\n'
              [[ -z "$rsid" ]] || proxies_yaml+="      short-id: $(yaml_quote "$rsid")"$'\n'
            else
              proxies_yaml+="    servername: $(yaml_quote "${sni:-$server}")"$'\n'
            fi
          fi
        fi

        case "$transport" in
          websocket)
            proxies_yaml+="    network: ws"$'\n'
            proxies_yaml+="    ws-opts:"$'\n'
            proxies_yaml+="      path: $(yaml_quote "${path:-/}")"$'\n'
            if [[ -n "$host" ]]; then
              proxies_yaml+="      headers:"$'\n'
              proxies_yaml+="        Host: $(yaml_quote "$host")"$'\n'
            fi
            ;;
          grpc)
            proxies_yaml+="    network: grpc"$'\n'
            proxies_yaml+="    grpc-opts:"$'\n'
            proxies_yaml+="      grpc-service-name: $(yaml_quote "$service_name")"$'\n'
            ;;
          httpupgrade)
            proxies_yaml+="    network: ws"$'\n'
            proxies_yaml+="    ws-opts:"$'\n'
            proxies_yaml+="      path: $(yaml_quote "${path:-/}")"$'\n'
            proxies_yaml+="      v2ray-http-upgrade: true"$'\n'
            if [[ -n "$host" ]]; then
              proxies_yaml+="      headers:"$'\n'
              proxies_yaml+="        Host: $(yaml_quote "$host")"$'\n'
            fi
            ;;
        esac
        ;;
      shadowsocks)
        proxies_yaml+="  - name: $(yaml_quote "$remark")"$'\n'
        proxies_yaml+="    type: ss"$'\n'
        proxies_yaml+="    server: $(yaml_quote "$server")"$'\n'
        proxies_yaml+="    port: $port"$'\n'
        proxies_yaml+="    cipher: $(yaml_quote "$method")"$'\n'
        proxies_yaml+="    password: $(yaml_quote "$password")"$'\n'
        proxies_yaml+="    udp: true"$'\n'
        ;;
      hysteria)
        proxies_yaml+="  - name: $(yaml_quote "$remark")"$'\n'
        proxies_yaml+="    type: hysteria2"$'\n'
        proxies_yaml+="    server: $(yaml_quote "$server")"$'\n'
        proxies_yaml+="    port: $port"$'\n'
        proxies_yaml+="    password: $(yaml_quote "$auth")"$'\n'
        proxies_yaml+="    sni: $(yaml_quote "${sni:-$server}")"$'\n'
        proxies_yaml+="    skip-cert-verify: false"$'\n'
        ;;
      *)
        warn "Mihomo 订阅跳过 $remark（不支持协议 $proto）。"
        continue
        ;;
    esac
  done < <(jq -c '.[]' <<<"$entries_json")

  if (( ${#proxy_names[@]} == 0 )); then
    err "没有可写入 Mihomo 订阅的兼容节点。"
    return 1
  fi

  cat <<'YAML'
mixed-port: 7890
allow-lan: false
mode: rule
log-level: warning
proxies:
YAML
  printf '%s' "$proxies_yaml"
  echo "proxy-groups:"
  echo "  - name: PROXY"
  echo "    type: select"
  echo "    proxies:"
  echo "      - AUTO"
  local pname
  for pname in "${proxy_names[@]}"; do
    printf '      - %s\n' "$(yaml_quote "$pname")"
  done
  echo "      - DIRECT"
  echo "  - name: AUTO"
  echo "    type: url-test"
  echo "    url: https://www.gstatic.com/generate_204"
  echo "    interval: 300"
  echo "    proxies:"
  for pname in "${proxy_names[@]}"; do
    printf '      - %s\n' "$(yaml_quote "$pname")"
  done
  cat <<'YAML'
rules:
  - GEOIP,LAN,DIRECT,no-resolve
  - MATCH,PROXY
YAML
}

export_subscription() {
  local format="${1:-base64}" host="${2:-}" filter_tag="${3:-}" filter_user="${4:-}" output_file="${5:-}"
  local entries_json rendered tmp out_dir

  case "$format" in
    base64|sing-box|mihomo) ;;
    *)
      err "不支持的订阅格式：$format（支持 base64、sing-box、mihomo）"
      return 1
      ;;
  esac

  entries_json="$(subscription_collect_entries_json "$host" "$filter_tag" "$filter_user")" || return 1
  case "$format" in
    base64) rendered="$(render_subscription_base64 "$entries_json")" || return 1 ;;
    sing-box) rendered="$(render_subscription_singbox "$entries_json")" || return 1 ;;
    mihomo) rendered="$(render_subscription_mihomo "$entries_json")" || return 1 ;;
  esac

  if [[ -n "$output_file" ]]; then
    out_dir="$(dirname "$output_file")"
    mkdir -p "$out_dir"
    tmp="$(mktemp "${out_dir}/.sub-export.XXXXXX")"
    printf '%s\n' "$rendered" >"$tmp"
    chmod 600 "$tmp"
    chown root:root "$tmp" 2>/dev/null || true
    mv "$tmp" "$output_file"
    ok "订阅已导出到文件（权限 600）：$output_file"
  else
    printf '%s\n' "$rendered"
  fi
}

subscription_export_menu() {
  local scope tag="" host format_choice format dest output_file=""
  clear || true
  echo "========== 订阅导出（Base64 / sing-box / mihomo）=========="
  info "为遵守安全基线，本功能仅导出到终端或本地 mode 600 文件，不开启公网无认证订阅端口。"
  echo "1) 导出全部受管入站节点"
  echo "2) 仅导出指定入站"
  echo "0) 返回"
  read -r -p "请选择 [1]: " scope || true
  case "${scope:-1}" in
    1) tag="" ;;
    2) tag="$(choose_inbound_tag "选择要导出的入站")" || return 1 ;;
    0) return 0 ;;
    *) err "无效选择：$scope"; return 1 ;;
  esac

  host="$(ask_default "客户端连接域名/IP（留空则尝试从 listen/SNI 推断）" "")"
  echo
  echo "导出格式："
  echo "1) base64（通用 v2rayN / Shadowrocket 订阅文本）"
  echo "2) sing-box（完整 JSON 配置）"
  echo "3) mihomo（Clash Meta YAML 配置）"
  read -r -p "请选择 [1]: " format_choice || true
  case "${format_choice:-1}" in
    1) format="base64" ;;
    2) format="sing-box" ;;
    3) format="mihomo" ;;
    *) err "无效选择：$format_choice"; return 1 ;;
  esac

  echo
  echo "输出方式："
  echo "1) 保存到本地文件（chmod 600）"
  echo "2) 直接在终端打印"
  read -r -p "请选择 [1]: " dest || true
  if [[ "${dest:-1}" == "1" ]]; then
    output_file="$(ask_default "保存路径" "${STATE_DIR}/exports/subscription-${format}.txt")"
    export_subscription "$format" "$host" "$tag" "" "$output_file"
  else
    warn "导出内容包含完整节点认证凭据，请勿粘贴到公开位置。"
    confirm "确认在终端打印？" || return 0
    export_subscription "$format" "$host" "$tag" "" ""
  fi
}

# ==================== Non-Interactive CLI ====================

cli_usage() {
  cat <<'EOF'
Xray Manager CLI 子命令：
  xraym status [--json]
  xraym inbound list [--json]
  xraym inbound show <tag> [--json]
  xraym user list [<tag>] [--reveal] [--json]
  xraym user add <tag> [--email <email>] [--credential <secret>] [--flow <flow>] [--quota <size>] [--expire <date|+Nd>] [--yes] [--json]
  xraym user remove <tag> <email> [--yes] [--json]
  xraym user disable <tag> <email> [--reason <reason>] [--json]
  xraym user enable <tag> <email> [--reset-usage] [--expire <date|+Nd>] [--json]
  xraym user limit <tag> <email> [--quota <size|0|none>] [--expire <date|+Nd|none>] [--reset-usage] [--json]
  xraym stats [--json]
  xraym stats enable [--port <10085>] [--json]
  xraym stats disable [--json]
  xraym stats sync [--json]
  xraym stats enforce [--dry-run] [--json]
  xraym stats schedule <install|remove|status> [--interval <min>] [--json]
  xraym link [<tag>] [--user <email|index>] [--host <host>] [--remark <name>] [--all] [--json]
  xraym sub export --format <base64|sing-box|mihomo> [--host <host>] [--tag <tag>] [--user <email|index>] [--output <file>]
  xraym backup [create|list|prune] [--keep <N>] [--json]
EOF
}

cli_inbound_json_array() {
  local tag protocol listen port transport security users source file rows='[]'
  while IFS=$'\t' read -r tag protocol listen port transport security users source file; do
    [[ -n "$file" ]] || continue
    rows="$(jq -c \
      --arg tag "$tag" \
      --arg protocol "$protocol" \
      --arg listen "$listen" \
      --arg port "$port" \
      --arg transport "$transport" \
      --arg security "$security" \
      --arg users "$users" \
      --arg source "$source" \
      --arg file "$file" '
      . + [{
        tag: $tag,
        protocol: $protocol,
        listen: $listen,
        port: ($port | tonumber? // $port),
        transport: $transport,
        security: $security,
        usersSummary: $users,
        source: $source,
        file: $file
      }]
    ' <<<"$rows")"
  done < <(inbound_inventory_rows)
  printf '%s' "$rows"
}

cli_status() {
  local json_mode=0 arg
  while (($#)); do
    arg="$1"
    case "$arg" in
      --json) json_mode=1; shift ;;
      *) err "未知参数：$arg"; return 2 ;;
    esac
  done

  if (( json_mode == 0 )); then
    system_info
    return 0
  fi

  local xray_ver="" svc_state="inactive" inbounds_json stats_listen="" limits_json tracked_count disabled_count
  if xray_exists; then
    xray_ver="$(xray_current_version 2>/dev/null || "$XRAY_BIN" version 2>/dev/null | head -n 1 || true)"
  fi
  if xray_service_active; then
    svc_state="active"
  fi
  inbounds_json="$(cli_inbound_json_array)"
  stats_listen="$(stats_api_listen_addr)"
  limits_json="$(user_limits_read_json)" || return 1
  tracked_count="$(jq -r '(.users // {}) | length' <<<"$limits_json")"
  disabled_count="$(jq -r '[(.users // {})[] | select(.disabled == true)] | length' <<<"$limits_json")"

  jq -n \
    --arg scriptVersion "$SCRIPT_VERSION" \
    --arg xrayVersion "$xray_ver" \
    --arg serviceState "$svc_state" \
    --arg os "$OS_ID" \
    --arg init "$INIT_SYS" \
    --arg confDir "$CONF_DIR" \
    --argjson statsEnabled "$(stats_api_enabled && printf true || printf false)" \
    --arg statsListen "$stats_listen" \
    --argjson trackedUsers "$tracked_count" \
    --argjson disabledUsers "$disabled_count" \
    --argjson inbounds "$inbounds_json" '
    {
      scriptVersion: $scriptVersion,
      xrayVersion: $xrayVersion,
      serviceState: $serviceState,
      os: $os,
      init: $init,
      confDir: $confDir,
      statsApi: {
        enabled: $statsEnabled,
        listen: $statsListen
      },
      quota: {
        trackedUsers: $trackedUsers,
        disabledUsers: $disabledUsers
      },
      inboundCount: ($inbounds | length),
      inbounds: $inbounds
    }
  '
}

cli_inbound() {
  local sub="${1:-list}" json_mode=0 tag="" file arg
  if [[ "$sub" == -* ]]; then
    sub="list"
  else
    shift || true
  fi

  case "$sub" in
    list)
      while (($#)); do
        arg="$1"
        case "$arg" in
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      if (( json_mode )); then
        cli_inbound_json_array | jq .
      else
        list_inbounds
      fi
      ;;
    show)
      tag="${1:-}"
      [[ -n "$tag" && "$tag" != -* ]] || { err "用法：xraym inbound show <tag> [--json]"; return 2; }
      shift
      while (($#)); do
        arg="$1"
        case "$arg" in
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      file="$(find_inbound_file "$tag" || true)"
      [[ -n "$file" ]] || { err "未找到入站 Tag：$tag"; return 1; }
      if (( json_mode )); then
        jq --arg file "$file" '{file:$file, inbound:.inbounds[0]}' "$file"
      else
        show_inbound_summary_file "$file"
      fi
      ;;
    *)
      err "未知 inbound 子命令：$sub"
      return 2
      ;;
  esac
}

cli_collect_users_json() {
  local filter_tag="${1:-}" reveal="${2:-0}"
  local limits rows='[]' file tag protocol count i label cred cred_out flow key rec status quota used exp
  limits="$(user_limits_read_json)" || return 1

  shopt -s nullglob
  for file in "$CONF_DIR"/*.json; do
    tag="$(jq -r '.inbounds[0].tag // empty' "$file" 2>/dev/null || true)"
    [[ -n "$tag" ]] || continue
    [[ -z "$filter_tag" || "$tag" == "$filter_tag" ]] || continue
    protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
    count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"
    for ((i = 0; i < count; i++)); do
      label="$(jq -r --argjson i "$i" '.inbounds[0].settings.users[$i] | (.email // .user // ("user-" + (($i + 1)|tostring)))' "$file")"
      cred="$(jq -r --argjson i "$i" '.inbounds[0].settings.users[$i] | (.id // .password // .auth // .pass // "")' "$file")"
      flow="$(jq -r --argjson i "$i" '.inbounds[0].settings.users[$i] | (.flow // .method // "")' "$file")"
      cred_out="$cred"
      (( reveal == 1 )) || cred_out="$(mask_credential "$cred")"
      key="$(user_limit_key "$tag" "$label")"
      rec="$(jq -c --arg k "$key" '.users[$k] // {}' <<<"$limits")"
      quota="$(jq -r '.quotaBytes // 0' <<<"$rec")"
      used="$(jq -r '((.usedUplink // 0) + (.usedDownlink // 0))' <<<"$rec")"
      exp="$(jq -r '.expiresAt // ""' <<<"$rec")"
      rows="$(jq -c \
        --arg tag "$tag" \
        --arg protocol "$protocol" \
        --arg email "$label" \
        --arg credential "$cred_out" \
        --arg flow "$flow" \
        --arg status "active" \
        --argjson quota "$quota" \
        --argjson used "$used" \
        --arg exp "$exp" '
        . + [{
          tag:$tag, protocol:$protocol, email:$email, credential:$credential,
          flow:$flow, status:$status, quotaBytes:$quota, usedBytes:$used, expiresAt:$exp
        }]
      ' <<<"$rows")"
    done
  done
  shopt -u nullglob

  while IFS=$'\t' read -r tag label cred flow status quota used exp; do
    [[ -n "$tag" ]] || continue
    [[ -z "$filter_tag" || "$tag" == "$filter_tag" ]] || continue
    cred_out="$cred"
    (( reveal == 1 )) || cred_out="$(mask_credential "$cred")"
    rows="$(jq -c \
      --arg tag "$tag" \
      --arg protocol "" \
      --arg email "$label" \
      --arg credential "$cred_out" \
      --arg flow "$flow" \
      --arg status "$status" \
      --argjson quota "$quota" \
      --argjson used "$used" \
      --arg exp "$exp" '
      . + [{
        tag:$tag, protocol:$protocol, email:$email, credential:$credential,
        flow:$flow, status:$status, quotaBytes:$quota, usedBytes:$used, expiresAt:$exp
      }]
    ' <<<"$rows")"
  done < <(jq -r '
    (.users // {}) | to_entries[]
    | select(.value.disabled == true)
    | [
        .value.tag,
        .value.email,
        (.value.disabledUser.id // .value.disabledUser.password // .value.disabledUser.auth // .value.disabledUser.pass // ""),
        (.value.disabledUser.flow // .value.disabledUser.method // ""),
        ("disabled:" + (.value.disabledReason // "manual")),
        ((.value.quotaBytes // 0) | tostring),
        (((.value.usedUplink // 0) + (.value.usedDownlink // 0)) | tostring),
        (.value.expiresAt // "")
      ] | @tsv
  ' <<<"$limits")

  printf '%s' "$rows"
}

cli_user() {
  local sub="${1:-list}" json_mode=0 reveal=0 assume_yes=0 arg
  if [[ "$sub" == -* ]]; then
    sub="list"
  else
    shift || true
  fi

  case "$sub" in
    list)
      local filter_tag="" rows
      if [[ $# -gt 0 && "${1:-}" != -* ]]; then
        filter_tag="$1"
        shift
      fi
      while (($#)); do
        arg="$1"
        case "$arg" in
          --reveal) reveal=1; shift ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      rows="$(cli_collect_users_json "$filter_tag" "$reveal")" || return 1
      if (( json_mode )); then
        jq . <<<"$rows"
      else
        printf '\n%-18s %-26s %-24s %-16s %-18s\n' "TAG" "USER/EMAIL" "CREDENTIAL" "STATUS" "USED/QUOTA"
        printf '%-18s %-26s %-24s %-16s %-18s\n' "------------------" "--------------------------" "------------------------" "----------------" "------------------"
        local t e c st u q
        while IFS=$'\t' read -r t e c st u q; do
          [[ -n "$t" ]] || continue
          printf '%-18s %-26s %-24s %-16s %s/%s\n' "$t" "$e" "$c" "$st" "$(format_bytes "$u")" "$( ((q > 0)) && format_bytes "$q" || printf unlimited )"
        done < <(jq -r '.[] | [.tag, .email, .credential, .status, (.usedBytes|tostring), (.quotaBytes|tostring)] | @tsv' <<<"$rows")
        echo
      fi
      ;;
    add)
      local tag="${1:-}" email="" cred="" flow="" quota="-" expire="-"
      [[ -n "$tag" && "$tag" != -* ]] || { err "用法：xraym user add <tag> [options]"; return 2; }
      shift
      while (($#)); do
        arg="$1"
        case "$arg" in
          --email) email="${2:-}"; shift 2 ;;
          --credential) cred="${2:-}"; shift 2 ;;
          --flow) flow="${2:-}"; shift 2 ;;
          --quota) quota="${2:-}"; shift 2 ;;
          --expire) expire="${2:-}"; shift 2 ;;
          --yes|-y) assume_yes=1; shift ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done

      local file protocol count method next_json
      file="$(find_inbound_file "$tag" || true)"
      [[ -n "$file" && "$file" == "$CONF_DIR/"10_inbound_*.json ]] || {
        err "未找到可修改的受管入站：$tag"
        return 1
      }
      protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
      case "$protocol" in
        vless|vmess|trojan|shadowsocks|hysteria|socks|http) ;;
        *) err "$protocol 入站不支持 CLI 添加用户。"; return 1 ;;
      esac
      count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"
      if [[ "$protocol" == "shadowsocks" ]]; then
        method="$(jq -r '.inbounds[0].settings.method // empty' "$file")"
        if [[ "$method" == 2022-* && "$method" != 2022-blake3-aes-128-gcm && "$method" != 2022-blake3-aes-256-gcm ]]; then
          err "$method 仅支持单用户模式。"
          return 1
        fi
        if (( count == 0 && assume_yes == 0 )); then
          err "从 Shadowsocks 单用户切换到多用户会使原链接失效，请添加 --yes 确认。"
          return 1
        fi
      fi
      if [[ -z "$email" ]]; then
        if [[ "$protocol" == "socks" || "$protocol" == "http" ]]; then
          email="user$((count + 1))"
        else
          email="${tag}-user$((count + 1))@xray.local"
        fi
      fi
      if user_record_exists "$tag" "$email"; then
        err "用户已存在（启用或已禁用）：$tag/$email"
        return 1
      fi
      if [[ -z "$cred" ]]; then
        case "$protocol" in
          vless|vmess) cred="$(generate_uuid)" ;;
          shadowsocks) cred="$(generate_shadowsocks_user_secret "$method")" ;;
          *) cred="$(random_secret)" ;;
        esac
      fi
      case "$protocol" in
        vless)
          [[ -n "$flow" ]] || flow="$(jq -r '.inbounds[0].settings.users[0].flow // .inbounds[0].settings.flow // ""' "$file")"
          next_json="$(jq -c --arg id "$cred" --arg email "$email" --arg flow "$flow" \
            '.inbounds[0].settings.users = ((.inbounds[0].settings.users // []) + [{id:$id,level:0,email:$email,flow:$flow}])' "$file")"
          ;;
        vmess)
          next_json="$(jq -c --arg id "$cred" --arg email "$email" \
            '.inbounds[0].settings.users = ((.inbounds[0].settings.users // []) + [{id:$id,level:0,email:$email}])' "$file")"
          ;;
        trojan)
          next_json="$(jq -c --arg password "$cred" --arg email "$email" \
            '.inbounds[0].settings.users = ((.inbounds[0].settings.users // []) + [{password:$password,level:0,email:$email}])' "$file")"
          ;;
        hysteria)
          next_json="$(jq -c --arg auth "$cred" --arg email "$email" \
            '.inbounds[0].settings.users = ((.inbounds[0].settings.users // []) + [{auth:$auth,level:0,email:$email}])' "$file")"
          ;;
        shadowsocks)
          if [[ "$method" == 2022-* ]]; then
            next_json="$(jq -c --arg password "$cred" --arg email "$email" \
              '.inbounds[0].settings.users = ((.inbounds[0].settings.users // []) + [{password:$password,level:0,email:$email}])' "$file")"
          else
            next_json="$(jq -c --arg method "$method" --arg password "$cred" --arg email "$email" \
              '.inbounds[0].settings.users = ((.inbounds[0].settings.users // []) + [{method:$method,password:$password,level:0,email:$email}])' "$file")"
          fi
          ;;
        socks|http)
          next_json="$(jq -c --arg user "$email" --arg pass "$cred" '
            .inbounds[0].settings.users = ((.inbounds[0].settings.users // []) + [{user:$user,pass:$pass}]) |
            (if .inbounds[0].protocol == "socks" then .inbounds[0].settings.auth = "password" else . end)
          ' "$file")"
          ;;
      esac

      {
        safe_write_config_file "$(basename "$file")" "$next_json" "已向入站 $tag 添加用户：$email" || return 1
        if [[ "$quota" != "-" || "$expire" != "-" ]]; then
          set_user_limit "$tag" "$email" "$quota" "$expire" || return 1
        fi
      } >&2

      if (( json_mode )); then
        jq -n --arg tag "$tag" --arg protocol "$protocol" --arg email "$email" --arg flow "$flow" \
          '{action:"add", tag:$tag, protocol:$protocol, email:$email, flow:$flow}'
      fi
      ;;
    remove)
      local tag="${1:-}" email="${2:-}" file protocol count limits key next_json next_limits
      [[ -n "$tag" && -n "$email" && "$tag" != -* && "$email" != -* ]] || {
        err "用法：xraym user remove <tag> <email> [--yes] [--json]"
        return 2
      }
      shift 2
      while (($#)); do
        arg="$1"
        case "$arg" in
          --yes|-y) assume_yes=1; shift ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      file="$(find_inbound_file "$tag" || true)"
      [[ -n "$file" && "$file" == "$CONF_DIR/"10_inbound_*.json ]] || { err "未找到受管入站：$tag"; return 1; }
      protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
      limits="$(user_limits_read_json)" || return 1
      key="$(user_limit_key "$tag" "$email")"

      if find_active_inbound_user_json "$file" "$email" >/dev/null 2>&1; then
        count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"
        if [[ "$protocol" != "shadowsocks" ]] && (( count <= 1 )); then
          err "拒绝删除最后一个用户；请先添加替代用户或删除入站。"
          return 1
        fi
        if [[ "$protocol" == "shadowsocks" ]] && (( count == 1 && assume_yes == 0 )); then
          err "删除最后一个用户将恢复 Shadowsocks 单用户模式，请添加 --yes 确认。"
          return 1
        fi
        next_json="$(jq -c --arg label "$email" '
          .inbounds[0].settings.users |= map(select((.email // .user // "") != $label)) |
          if .inbounds[0].protocol == "shadowsocks" and ((.inbounds[0].settings.users // []) | length) == 0
          then del(.inbounds[0].settings.users) else . end
        ' "$file")"
        { safe_write_config_file "$(basename "$file")" "$next_json" "已删除入站 $tag 用户：$email" || return 1; } >&2
      elif ! jq -e --arg key "$key" '.users[$key] != null' <<<"$limits" >/dev/null 2>&1; then
        err "未在入站 $tag 找到用户：$email"
        return 1
      fi

      if jq -e --arg key "$key" '.users[$key] != null' <<<"$limits" >/dev/null 2>&1; then
        next_limits="$(jq -c --arg key "$key" 'del(.users[$key])' <<<"$limits")"
        user_limits_write_json "$next_limits" || return 1
      fi
      if (( json_mode )); then
        jq -n --arg tag "$tag" --arg email "$email" '{action:"remove", tag:$tag, email:$email}'
      else
        ok "已移除用户记录：$tag/$email"
      fi
      ;;
    disable)
      local tag="${1:-}" email="${2:-}" reason="manual"
      [[ -n "$tag" && -n "$email" && "$tag" != -* && "$email" != -* ]] || {
        err "用法：xraym user disable <tag> <email> [--reason <reason>] [--json]"
        return 2
      }
      shift 2
      while (($#)); do
        arg="$1"
        case "$arg" in
          --reason) reason="${2:-manual}"; shift 2 ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      { disable_inbound_user_by_label "$tag" "$email" "$reason" || return 1; } >&2
      if (( json_mode )); then
        jq -n --arg tag "$tag" --arg email "$email" --arg reason "$reason" \
          '{action:"disable", tag:$tag, email:$email, reason:$reason}'
      fi
      ;;
    enable)
      local tag="${1:-}" email="${2:-}" reset_usage=0 expire=""
      [[ -n "$tag" && -n "$email" && "$tag" != -* && "$email" != -* ]] || {
        err "用法：xraym user enable <tag> <email> [--reset-usage] [--expire <date|+Nd>] [--json]"
        return 2
      }
      shift 2
      while (($#)); do
        arg="$1"
        case "$arg" in
          --reset-usage) reset_usage=1; shift ;;
          --expire) expire="${2:-}"; shift 2 ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      { enable_inbound_user_by_label "$tag" "$email" "$reset_usage" "$expire" || return 1; } >&2
      if (( json_mode )); then
        jq -n --arg tag "$tag" --arg email "$email" --argjson reset "$([[ "$reset_usage" == "1" ]] && printf true || printf false)" \
          '{action:"enable", tag:$tag, email:$email, resetUsage:$reset}'
      fi
      ;;
    limit)
      local tag="${1:-}" email="${2:-}" quota="-" expire="-" reset_usage=0
      [[ -n "$tag" && -n "$email" && "$tag" != -* && "$email" != -* ]] || {
        err "用法：xraym user limit <tag> <email> [--quota <size|0|none>] [--expire <date|+Nd|none>] [--reset-usage] [--json]"
        return 2
      }
      shift 2
      while (($#)); do
        arg="$1"
        case "$arg" in
          --quota) quota="${2:-}"; shift 2 ;;
          --expire) expire="${2:-}"; shift 2 ;;
          --reset-usage) reset_usage=1; shift ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      {
        if [[ "$quota" != "-" || "$expire" != "-" ]]; then
          set_user_limit "$tag" "$email" "$quota" "$expire" || return 1
        fi
        if (( reset_usage == 1 )); then
          reset_user_traffic "$tag" "$email" || return 1
        fi
      } >&2
      if (( json_mode )); then
        local key
        key="$(user_limit_key "$tag" "$email")"
        user_limits_read_json | jq --arg key "$key" '.users[$key]'
      fi
      ;;
    *)
      err "未知 user 子命令：$sub"
      return 2
      ;;
  esac
}

cli_stats() {
  local sub="${1:-show}" json_mode=0 arg
  case "$sub" in
    --sync) sub="sync"; shift ;;
    --enforce) sub="enforce"; shift ;;
    --*) sub="show" ;;
    enable|disable|sync|enforce|schedule|show) shift ;;
    *) err "未知 stats 子命令：$sub"; return 2 ;;
  esac

  case "$sub" in
    show)
      while (($#)); do
        arg="$1"
        case "$arg" in
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      if (( json_mode )); then
        local summary="{}" limits raw
        if stats_api_enabled; then
          raw="$(stats_query_raw_json 2>/dev/null || true)"
          [[ -z "$raw" ]] || summary="$(stats_parse_summary_json "$raw" 2>/dev/null || printf '{}')"
        fi
        limits="$(user_limits_read_json)" || return 1
        jq -n \
          --argjson enabled "$(stats_api_enabled && printf true || printf false)" \
          --arg listen "$(stats_api_listen_addr)" \
          --argjson live "$summary" \
          --argjson limits "$limits" '
          {statsApi:{enabled:$enabled, listen:$listen}, live:$live, limits:$limits}
        '
      else
        show_traffic_stats_table
      fi
      ;;
    enable)
      local port="10085"
      while (($#)); do
        arg="$1"
        case "$arg" in
          --port) port="${2:-}"; shift 2 ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      { enable_stats_api "$port" || return 1; } >&2
      if (( json_mode )); then
        jq -n --arg listen "$(stats_api_listen_addr)" '{action:"enable", enabled:true, listen:$listen}'
      fi
      ;;
    disable)
      while (($#)); do
        arg="$1"
        case "$arg" in
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      { disable_stats_api || return 1; } >&2
      if (( json_mode )); then
        jq -n '{action:"disable", enabled:false}'
      fi
      ;;
    sync)
      while (($#)); do
        arg="$1"
        case "$arg" in
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      { sync_traffic_stats || return 1; } >&2
      if (( json_mode )); then
        user_limits_read_json | jq '{action:"sync", updatedAt:.updatedAt, userCount:(.users|length), users:.users}'
      else
        ok "已完成 Stats API 流量同步。"
      fi
      ;;
    enforce)
      local dry_run=0
      while (($#)); do
        arg="$1"
        case "$arg" in
          --dry-run) dry_run=1; shift ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      { enforce_user_limits "$dry_run" || return 1; } >&2
      if (( json_mode )); then
        jq . <<<"$ENFORCE_RESULT_JSON"
      fi
      ;;
    schedule)
      local act="${1:-status}" interval="5"
      [[ "$act" == -* ]] && act="status" || shift || true
      while (($#)); do
        arg="$1"
        case "$arg" in
          --interval) interval="${2:-}"; shift 2 ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      case "$act" in
        install)
          { install_quota_schedule "$interval" || return 1; } >&2
          if (( json_mode )); then
            jq -n --argjson interval "$interval" '{action:"install", intervalMinutes:$interval}'
          fi
          ;;
        remove)
          { remove_quota_schedule || return 1; } >&2
          if (( json_mode )); then
            jq -n '{action:"remove", removed:true}'
          fi
          ;;
        status)
          if (( json_mode )); then
            jq -n \
              --arg timer "$( [[ -f "$(quota_systemd_timer_file)" ]] && quota_systemd_timer_file )" \
              --arg cron "$( [[ -f "$(quota_cron_file)" ]] && quota_cron_file )" \
              --arg alpine "$( [[ -f "$(quota_alpine_cron_file)" ]] && quota_alpine_cron_file )" \
              '{systemdTimer:$timer, cronFile:$cron, alpineCronFile:$alpine}'
          else
            quota_schedule_status
          fi
          ;;
        *)
          err "未知 stats schedule 操作：$act"
          return 2
          ;;
      esac
      ;;
  esac
}

cli_link() {
  local tag="" user_arg="" host="" remark="" all_users=0 json_mode=0 arg
  if [[ $# -gt 0 && "${1:-}" != -* ]]; then
    tag="$1"
    shift
  fi
  while (($#)); do
    arg="$1"
    case "$arg" in
      --user) user_arg="${2:-}"; shift 2 ;;
      --host) host="${2:-}"; shift 2 ;;
      --remark) remark="${2:-}"; shift 2 ;;
      --all) all_users=1; shift ;;
      --json) json_mode=1; shift ;;
      *) err "未知参数：$arg"; return 2 ;;
    esac
  done

  if (( all_users == 0 )) && [[ -n "$tag" && -n "$remark" ]]; then
    local file protocol host_resolved idx count i label
    file="$(find_inbound_file "$tag" || true)"
    [[ -n "$file" && "$file" == "$CONF_DIR/"10_inbound_*.json ]] || { err "未找到受管入站：$tag"; return 1; }
    protocol="$(jq -r '.inbounds[0].protocol // empty' "$file")"
    host_resolved="$(subscription_resolve_host "$file" "$host")" || return 1
    count="$(jq -r '(.inbounds[0].settings.users // []) | length' "$file")"
    if [[ "$protocol" == "shadowsocks" ]] && (( count == 0 )); then
      idx=0
    elif [[ "$user_arg" =~ ^[0-9]+$ ]]; then
      idx="$user_arg"
    elif [[ -n "$user_arg" ]]; then
      idx=""
      for ((i = 1; i <= count; i++)); do
        label="$(jq -r --argjson k "$((i - 1))" '.inbounds[0].settings.users[$k] | (.email // .user // "")' "$file")"
        if [[ "$label" == "$user_arg" ]]; then
          idx="$i"
          break
        fi
      done
      [[ -n "$idx" ]] || { err "未找到用户：$user_arg"; return 1; }
    else
      idx=1
    fi
    build_share_link "$file" "$idx" "$host_resolved" "$remark" || return 1
    if (( json_mode )); then
      jq -n --arg tag "$tag" --arg remark "$remark" --arg link "$SHARE_LINK" \
        '[{tag:$tag, remark:$remark, link:$link}]'
    else
      printf '%s\n' "$SHARE_LINK"
    fi
    return 0
  fi

  local entries_json
  entries_json="$(subscription_collect_entries_json "$host" "$tag" "$user_arg")" || return 1
  if (( json_mode )); then
    jq '[.[] | {tag, protocol, label, remark, link}]' <<<"$entries_json"
  else
    jq -r '.[].link' <<<"$entries_json"
  fi
}

cli_sub() {
  local sub="${1:-export}" format="base64" host="" tag="" user="" output="" arg
  [[ "$sub" == "export" ]] || { err "用法：xraym sub export --format <base64|sing-box|mihomo> ..."; return 2; }
  shift || true
  while (($#)); do
    arg="$1"
    case "$arg" in
      --format) format="${2:-}"; shift 2 ;;
      --host) host="${2:-}"; shift 2 ;;
      --tag) tag="${2:-}"; shift 2 ;;
      --user) user="${2:-}"; shift 2 ;;
      --output) output="${2:-}"; shift 2 ;;
      *) err "未知参数：$arg"; return 2 ;;
    esac
  done
  export_subscription "$format" "$host" "$tag" "$user" "$output"
}

cli_backup() {
  local sub="${1:-list}" keep="" json_mode=0 arg
  if [[ "$sub" == -* ]]; then
    sub="list"
  else
    shift || true
  fi
  case "$sub" in
    create)
      while (($#)); do
        arg="$1"
        case "$arg" in
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      local created
      created="$(backup_now)" || return 1
      if (( json_mode )); then
        jq -n --arg file "$created" '{action:"create", file:$file}'
      else
        ok "已创建备份：$created"
      fi
      ;;
    list)
      while (($#)); do
        arg="$1"
        case "$arg" in
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      if (( json_mode )); then
        local lim f items='[]'
        lim="$(backup_retention_limit)"
        while IFS= read -r f; do
          [[ -n "$f" ]] || continue
          items="$(jq -c --arg path "$f" --arg name "$(basename "$f")" '. + [{name:$name, path:$path}]' <<<"$items")"
        done < <(list_config_backups_newest_first)
        jq -n --argjson retention "$lim" --argjson backups "$items" \
          '{retentionLimit:$retention, count:($backups|length), backups:$backups}'
      else
        list_backups_summary
      fi
      ;;
    prune)
      while (($#)); do
        arg="$1"
        case "$arg" in
          --keep) keep="${2:-}"; shift 2 ;;
          --json) json_mode=1; shift ;;
          *) err "未知参数：$arg"; return 2 ;;
        esac
      done
      [[ -n "$keep" ]] || keep="$(backup_retention_limit)"
      [[ "$keep" =~ ^[0-9]+$ ]] || { err "--keep 必须是非负整数：$keep"; return 2; }
      { prune_old_backups "$keep" || return 1; } >&2
      if (( json_mode )); then
        jq -n --argjson keep "$keep" '{action:"prune", keep:$keep}'
      fi
      ;;
    *)
      err "未知 backup 子命令：$sub"
      return 2
      ;;
  esac
}

cli_dispatch() {
  local cmd="${1:-}" sub="" needs_lock=0
  [[ -n "$cmd" ]] || { cli_usage; return 2; }
  shift
  sub="${1:-}"

  case "$cmd" in
    help|--help|-h)
      cli_usage
      return 0
      ;;
    status)
      needs_lock=0
      ;;
    inbound|link|sub)
      needs_lock=0
      ;;
    user)
      case "$sub" in
        add|remove|disable|enable|limit) needs_lock=1 ;;
        *) needs_lock=0 ;;
      esac
      ;;
    stats)
      case "$sub" in
        enable|disable|sync|enforce|--sync|--enforce|schedule) needs_lock=1 ;;
        *) needs_lock=0 ;;
      esac
      if [[ "$sub" == "schedule" && "${2:-status}" != "install" && "${2:-status}" != "remove" ]]; then
        needs_lock=0
      fi
      ;;
    backup)
      case "$sub" in
        create|prune) needs_lock=1 ;;
        *) needs_lock=0 ;;
      esac
      ;;
    *)
      err "未知命令：$cmd"
      cli_usage >&2
      return 2
      ;;
  esac

  if (( needs_lock == 1 )) && [[ "${XRAY_MANAGER_CLI_SKIP_LOCK:-0}" != "1" ]]; then
    with_manager_lock "CLI:${cmd}" "cli_${cmd}" "$@"
  else
    "cli_${cmd}" "$@"
  fi
}

system_info() {
  echo "Script       : $SCRIPT_VERSION"
  echo "OS           : $OS_ID ${OS_LIKE:+($OS_LIKE)}"
  echo "Init         : $INIT_SYS"
  echo "Package mgr  : $PKG_MGR"
  echo "Kernel       : $(uname -r)"
  echo "Arch         : $(uname -m)"
  echo "Config dir   : $CONF_DIR"
  echo "Asset dir    : $ASSET_DIR"
  echo "Run group    : $XRAY_RUN_GROUP"
  echo "Network      : $(network_stack_label)"
  echo "DNS64        : $([[ -s "$DNS64_STATE_FILE" ]] && echo enabled-by-script || echo default)"
  echo "Dl proxy     : $([[ -n "${DOWNLOAD_PROXY:-}" ]] && echo configured || echo none)"
  echo "Dl source    : GitHub"
  if xray_exists; then
    "$XRAY_BIN" version 2>/dev/null | head -n 1 || "$XRAY_BIN" -version 2>/dev/null | head -n 1 || true
  else
    echo "Xray         : 未安装"
  fi
  echo "BBR          : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')"
  if command -v ufw >/dev/null 2>&1; then
    ufw status | head -n 1
  else
    echo "UFW          : 未安装"
  fi
}

update_manager_script() {
  local launcher="${XRAY_MANAGER_LAUNCHER_PATH:-/usr/local/sbin/xraym}"

  if [[ ! -x "$launcher" ]]; then
    launcher="$(command -v xraym 2>/dev/null || true)"
  fi
  if [[ -z "$launcher" || ! -x "$launcher" ]]; then
    err "未找到 Xray Manager Launcher，无法从菜单自更新。"
    warn "请重新运行 Cloudflare 或私有 GitHub 安装入口。"
    return 1
  fi

  info "按当前安装来源更新 Xray Manager Launcher + Core..."
  "$launcher" --self-update || {
    err "Xray Manager 更新失败。"
    return 1
  }

  ok "Xray Manager 更新流程已完成。"
  if confirm "立即重新载入新版菜单？"; then
    exec "$launcher"
  fi
  warn "当前仍是更新前的菜单进程；退出后重新运行 sudo xraym 即可载入新版。"
}

uninstall_manager_script() {
  local launcher="${XRAY_MANAGER_LAUNCHER_PATH:-/usr/local/sbin/xraym}"
  if [[ ! -x "$launcher" ]]; then
    launcher="$(command -v xraym 2>/dev/null || true)"
  fi
  if [[ -z "$launcher" || ! -x "$launcher" ]]; then
    err "未找到 Xray Manager Launcher，无法从菜单执行卸载。"
    warn "请直接运行 sudo /usr/local/sbin/xraym --uninstall。"
    return 1
  fi

  "$launcher" --uninstall || return 1
  if [[ ! -e "$launcher" ]]; then
    exit 0
  fi
}

inbound_management_menu() {
  while true; do
    clear || true
    echo "========== 入站管理 =========="
    echo "1) 添加入站协议"
    echo "2) 查看入站列表（支持编号选择）"
    echo "3) 入站详情 / 快捷管理"
    echo "4) 编辑入站"
    echo "5) 用户管理"
    echo "6) 分享链接 / WireGuard 客户端配置与二维码"
    echo "7) 删除入站"
    echo "8) 查看入站原始 JSON"
    echo "9) 入站健康诊断"
    echo "10) 订阅导出（Base64 / sing-box / mihomo）"
    echo "配置目录：$CONF_DIR"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) add_inbound_menu ;;
      2) list_inbounds; pause ;;
      3) inbound_detail_menu ;;
      4) edit_inbound; pause ;;
      5) inbound_user_management_menu ;;
      6) show_inbound_share_link; pause ;;
      7) delete_inbound; pause ;;
      8) show_inbound_raw_config; pause ;;
      9) diagnose_inbound || true; pause ;;
      10) subscription_export_menu || true; pause ;;
      0) return ;;
    esac
  done
}

list_port_forwards() {
  ensure_layout
  local found=0 f
  printf "\n%-24s %-24s %-8s %-36s %-10s\n" "TAG" "LISTEN" "PORT" "TARGET" "NETWORK"
  printf "%-24s %-24s %-8s %-36s %-10s\n" "------------------------" "------------------------" "--------" "------------------------------------" "----------"
  shopt -s nullglob
  for f in "$CONF_DIR"/10_inbound_*.json; do
    if jq -e '.inbounds[]? | select(.protocol == "tunnel")' "$f" >/dev/null 2>&1; then
      found=1
      jq -r '
        .inbounds[]? | select(.protocol == "tunnel") |
        [
          (.tag // "-"),
          (.listen // "-"),
          ((.port // "-") | tostring),
          ((.settings.rewriteAddress // "-") + ":" + ((.settings.rewritePort // "-") | tostring)),
          (.settings.allowedNetwork // "tcp")
        ] | @tsv
      ' "$f" |
      while IFS=$'\t' read -r tag listen port target network; do
        printf "%-24s %-24s %-8s %-36s %-10s\n" "$tag" "$listen" "$port" "$target" "$network"
      done
    fi
  done
  shopt -u nullglob
  (( found )) || echo "暂无端口转发。"
  echo
}

delete_port_forward() {
  list_port_forwards
  local tag file
  tag="$(ask_required "输入要删除的端口转发 Tag")"
  file="$(grep -Rl --include='10_inbound_*.json' "\"tag\"[[:space:]]*:[[:space:]]*\"$tag\"" "$CONF_DIR" 2>/dev/null | head -n 1 || true)"
  [[ -n "$file" ]] || { err "未找到端口转发：$tag"; return; }
  jq -e --arg tag "$tag" '.inbounds[]? | select(.tag == $tag and .protocol == "tunnel")' "$file" >/dev/null 2>&1 || {
    err "$tag 不是 Tunnel 端口转发。"
    return
  }
  delete_inbound "$tag"
}

port_forward_menu() {
  while true; do
    clear || true
    echo "========== 端口转发 =========="
    echo "1) 新增端口转发"
    echo "2) 查看端口转发列表"
    echo "3) 删除端口转发"
    echo "0) 返回"
    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) add_tunnel; pause ;;
      2) list_port_forwards; pause ;;
      3) delete_port_forward; pause ;;
      0) return ;;
    esac
  done
}

bbr_menu_action() {
  local choice
  echo "1) 启用/修复 BBR  2) 查看 BBR 状态"
  read -r -p "请选择 [1]: " choice || true
  if [[ "${choice:-1}" == "2" ]]; then
    bbr_status
  else
    enable_bbr
  fi
}

main_menu() {
  while true; do
    clear || true
    printf "${C_CYAN}${C_BOLD}Xray Manager %s${C_RESET}\n" "$SCRIPT_VERSION"
    echo "=================================================="
    echo "1) 一键安装 / 修复 Xray"
    echo "2) 入站管理"
    echo "3) 出站管理"
    echo "4) 路由与分流"
    echo "5) 端口转发"
    echo "6) 更新 Xray-core"
    echo "7) 更新 GeoIP / GeoSite"
    echo "8) Xray 服务 / 配置测试 / 日志"
    echo "9) 备份 / 恢复"
    echo "10) UFW 防火墙"
    echo "11) BBR"
    echo "12) TLS 证书管理"
    echo "13) IPv6-only / NAT64 网络助手"
    echo "14) 完全离线安装 / 导入 Xray + GeoData"
    echo "15) 系统信息"
    echo "16) 更新 Xray Manager 脚本"
    echo "17) 卸载 Xray / Xray Manager"
    echo "18) 流量统计 / 用户配额与到期"
    echo "19) 订阅导出（Base64 / sing-box / mihomo）"
    echo "0) 退出"
    echo "=================================================="

    local c
    read -r -p "请选择: " c || true
    case "$c" in
      1) with_manager_lock "安装或修复 Xray" install_or_repair_xray || true; pause ;;
      2) with_manager_lock "入站管理" inbound_management_menu || { pause; continue; } ;;
      3) with_manager_lock "出站管理" outbound_menu || { pause; continue; } ;;
      4) with_manager_lock "路由管理" routing_menu || { pause; continue; } ;;
      5) with_manager_lock "端口转发管理" port_forward_menu || { pause; continue; } ;;
      6) with_manager_lock "更新 Xray-core" update_xray || true; pause ;;
      7) with_manager_lock "更新 GeoData" update_geodata || true; pause ;;
      8) with_manager_lock "服务与配置管理" service_menu || { pause; continue; } ;;
      9) with_manager_lock "备份与恢复" backup_menu || { pause; continue; } ;;
      10) with_manager_lock "UFW 管理" ufw_menu || { pause; continue; } ;;
      11) with_manager_lock "BBR 管理" bbr_menu_action || true; pause ;;
      12) with_manager_lock "TLS 证书管理" certificate_menu || { pause; continue; } ;;
      13) with_manager_lock "IPv6-only 网络管理" ipv6_only_menu || { pause; continue; } ;;
      14) with_manager_lock "离线导入" offline_import_menu || true; pause ;;
      15) system_info; pause ;;
      16) update_manager_script; pause ;;
      17) uninstall_manager_script || true; pause ;;
      18) with_manager_lock "流量与配额管理" traffic_quota_menu || { pause; continue; } ;;
      19) with_manager_lock "订阅导出" subscription_export_menu || true; pause ;;
      0) echo "Bye."; exit 0 ;;
      *) warn "无效选择。"; sleep 1 ;;
    esac
  done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-}" in
    help|--help|-h)
      cli_usage
      exit 0
      ;;
  esac
  require_root
  case "${1:-}" in
    --install-dependencies)
      [[ $# -eq 1 ]] || die "--install-dependencies 不接受其他参数。"
      detect_platform
      load_network_state
      pkg_install_base
      ok "Xray Manager 基础依赖已安装。"
      ;;
    status|inbound|user|stats|link|sub|backup)
      detect_platform
      load_network_state
      {
        ensure_runtime_dependencies
        ensure_layout
      } >&2
      cli_dispatch "$@"
      ;;
    "")
      detect_platform
      load_network_state
      ensure_runtime_dependencies
      ensure_layout
      main_menu
      ;;
    *)
      die "未知参数：$1"
      ;;
  esac
fi
