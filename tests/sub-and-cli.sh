#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=../lib/xray-manager-core.sh
source "$ROOT_DIR/lib/xray-manager-core.sh"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

XRAY_RUN_USER="$(id -un)"
XRAY_RUN_GROUP="$(id -gn)"
INIT_SYS="systemd"
OS_ID="ubuntu"
service_restart() { return 0; }
confirm() { return 0; }
test_config_dir() { return 0; }
test_config() { return 0; }
xray_service_active() { return 0; }

export XRAY_MANAGER_CLI_SKIP_LOCK=1
export XRAY_MANAGER_SKIP_INIT_CONTROL=1
export XRAY_MANAGER_QUOTA_SYSTEMD_SERVICE="$TEST_ROOT/systemd/xray-manager-quota.service"
export XRAY_MANAGER_QUOTA_SYSTEMD_TIMER="$TEST_ROOT/systemd/xray-manager-quota.timer"
export XRAY_MANAGER_QUOTA_CRON_FILE="$TEST_ROOT/cron.d/xray-manager-quota"
export XRAY_MANAGER_QUOTA_ALPINE_CRON_FILE="$TEST_ROOT/periodic/xray-manager-quota"

MOCK_XRAY="$TEST_ROOT/mock-xray"
cat >"$MOCK_XRAY" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  version|-version)
    echo "Xray 26.3.27 (mock)"
    ;;
  uuid)
    echo "99999999-9999-4999-8999-999999999999"
    ;;
  x25519)
    echo "PrivateKey: test-priv"
    echo "PublicKey: test-pub-key-123"
    echo "Password: test-pub-key-123"
    ;;
  api)
    echo '{"stat":[{"name":"user>>>vless-main-user1@xray.local>>>traffic>>>downlink","value":"4096"}]}'
    ;;
  run)
    exit 0
    ;;
esac
EOF
chmod +x "$MOCK_XRAY"
XRAY_BIN="$MOCK_XRAY"

XRAY_ROOT="$TEST_ROOT/xray"
CONF_DIR="$XRAY_ROOT/conf.d"
CERT_DIR="$XRAY_ROOT/certs"
ASSET_DIR="$TEST_ROOT/assets"
LOG_DIR="$TEST_ROOT/log"
STATE_DIR="$TEST_ROOT/state"
BACKUP_DIR="$STATE_DIR/backups"
BASE_FILE="$CONF_DIR/00_base.json"
ROUTING_FILE="$CONF_DIR/30_routing.json"
DOWNLOAD_PROXY_FILE="$STATE_DIR/download_proxy"
DNS64_STATE_FILE="$STATE_DIR/dns64.state"

ensure_layout

cat >"$CONF_DIR/10_inbound_vless-main.json" <<'JSON'
{
  "inbounds": [
    {
      "tag": "vless-main",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "vless",
      "settings": {
        "users": [
          {"id": "11111111-1111-4111-8111-111111111111", "level": 0, "email": "vless-main-user1@xray.local", "flow": "xtls-rprx-vision"}
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "method": "raw",
        "security": "reality",
        "realitySettings": {
          "privateKey": "test-priv",
          "serverNames": ["example.com"],
          "shortIds": ["abcd1234"]
        }
      }
    }
  ]
}
JSON

cat >"$CONF_DIR/10_inbound_vmess-ws.json" <<'JSON'
{
  "inbounds": [
    {
      "tag": "vmess-ws",
      "listen": "0.0.0.0",
      "port": 8443,
      "protocol": "vmess",
      "settings": {
        "users": [
          {"id": "22222222-2222-4222-8222-222222222222", "level": 0, "email": "vmess@xray.local"}
        ]
      },
      "streamSettings": {
        "method": "websocket",
        "wsSettings": {"path": "/ws", "host": "ws.example.com"},
        "security": "tls",
        "tlsSettings": {"serverName": "ws.example.com"}
      }
    }
  ]
}
JSON

cat >"$CONF_DIR/10_inbound_ss2022.json" <<'JSON'
{
  "inbounds": [
    {
      "tag": "ss2022",
      "listen": "0.0.0.0",
      "port": 8388,
      "protocol": "shadowsocks",
      "settings": {
        "method": "2022-blake3-aes-128-gcm",
        "password": "master-secret-key",
        "users": [
          {"password": "user-secret-key", "level": 0, "email": "ss-u1@xray.local"}
        ]
      }
    }
  ]
}
JSON

cat >"$CONF_DIR/10_inbound_hy2.json" <<'JSON'
{
  "inbounds": [
    {
      "tag": "hy2-in",
      "listen": "0.0.0.0",
      "port": 9443,
      "protocol": "hysteria",
      "settings": {
        "users": [
          {"auth": "hy2:pw#special", "level": 0, "email": "hy2@xray.local"}
        ]
      },
      "streamSettings": {
        "security": "tls",
        "tlsSettings": {"serverName": "hy2.example.com"}
      }
    }
  ]
}
JSON

cat >"$CONF_DIR/10_inbound_vless-xhttp.json" <<'JSON'
{
  "inbounds": [
    {
      "tag": "vless-xhttp",
      "listen": "0.0.0.0",
      "port": 10443,
      "protocol": "vless",
      "settings": {
        "users": [
          {"id": "33333333-3333-4333-8333-333333333333", "level": 0, "email": "xhttp@xray.local"}
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "method": "xhttp",
        "xhttpSettings": {"path": "/xhttp", "host": "xhttp.example.com"},
        "security": "tls",
        "tlsSettings": {"serverName": "xhttp.example.com"}
      }
    }
  ]
}
JSON

# 1. Subscription exports (base64, sing-box, mihomo, and file permission 600)
b64_out="$(cli_dispatch sub export --format base64 --host sub.example.com)"
decoded="$(printf '%s' "$b64_out" | base64 -d)"
grep -Fq 'vless://11111111-1111-4111-8111-111111111111@sub.example.com:443?' <<<"$decoded"
grep -Fq 'pbk=test-pub-key-123' <<<"$decoded"
grep -Fq 'vmess://' <<<"$decoded"
grep -Fq 'ss://' <<<"$decoded"
grep -Fq 'hysteria2://' <<<"$decoded"

sb_err="$TEST_ROOT/sb.stderr"
sb_json="$(cli_dispatch sub export --format sing-box --host sub.example.com 2>"$sb_err")"
jq -e '
  .inbounds[0].listen == "127.0.0.1" and
  ([.outbounds[].type] | index("vless") != null and index("vmess") != null and index("shadowsocks") != null and index("hysteria2") != null) and
  (.outbounds[] | select(.tag | startswith("vless-main:")) | .tls.reality.public_key == "test-pub-key-123") and
  (.outbounds[] | select(.tag | startswith("ss2022:")) | .password == "master-secret-key:user-secret-key")
' <<<"$sb_json" >/dev/null
grep -Fq '不支持传输 xhttp' "$sb_err"

mihomo_file="$TEST_ROOT/exports/mihomo.yaml"
cli_dispatch sub export --format mihomo --host sub.example.com --output "$mihomo_file" >/dev/null 2>&1
[[ "$(stat -c '%a' "$mihomo_file")" == "600" ]]
grep -Fq 'allow-lan: false' "$mihomo_file"
grep -Fq 'type: hysteria2' "$mihomo_file"
grep -Fq '"hy2:pw#special"' "$mihomo_file"

# 2. Non-interactive CLI status/inbound/user/stats/link/backup with pure --json stdout
status_json="$(cli_dispatch status --json)"
jq -e '.inboundCount == 5 and .statsApi.enabled == false' <<<"$status_json" >/dev/null

inbounds_json="$(cli_dispatch inbound list --json)"
jq -e 'length == 5' <<<"$inbounds_json" >/dev/null
cli_dispatch inbound show vless-main --json | jq -e '.inbound.tag == "vless-main"' >/dev/null

cli_dispatch user add vless-main --email cli@xray.local --quota 5G --expire +30d --json |
  jq -e '.action == "add" and .email == "cli@xray.local"' >/dev/null

cli_dispatch user list vless-main --json |
  jq -e 'length == 2 and any(.[]; .email == "cli@xray.local" and .quotaBytes == 5368709120 and .status == "active")' >/dev/null

cli_dispatch user limit vless-main cli@xray.local --quota 10G --json |
  jq -e '.quotaBytes == 10737418240' >/dev/null

cli_dispatch user disable vless-main cli@xray.local --reason audit --json |
  jq -e '.action == "disable" and .reason == "audit"' >/dev/null

cli_dispatch user list vless-main --json |
  jq -e 'any(.[]; .email == "cli@xray.local" and .status == "disabled:audit")' >/dev/null

cli_dispatch user enable vless-main cli@xray.local --reset-usage --json |
  jq -e '.action == "enable" and .resetUsage == true' >/dev/null

cli_dispatch user remove vless-main cli@xray.local --json |
  jq -e '.action == "remove" and .email == "cli@xray.local"' >/dev/null

cli_dispatch stats enable --port 10085 --json |
  jq -e '.enabled == true and .listen == "127.0.0.1:10085"' >/dev/null
cli_dispatch stats sync --json |
  jq -e '.action == "sync" and .users["vless-main::vless-main-user1@xray.local"].usedDownlink == 4096' >/dev/null
cli_dispatch stats enforce --dry-run --json |
  jq -e '.dryRun == true' >/dev/null
cli_dispatch stats disable --json |
  jq -e '.enabled == false' >/dev/null

cli_dispatch link vless-main --host sub.example.com --json |
  jq -e 'length == 1 and .[0].tag == "vless-main"' >/dev/null

cli_dispatch backup create --json | jq -e '.action == "create" and (.file | length > 0)' >/dev/null
cli_dispatch backup create --json >/dev/null
cli_dispatch backup list --json | jq -e '.count >= 2' >/dev/null
cli_dispatch backup prune --keep 1 --json | jq -e '.action == "prune" and .keep == 1' >/dev/null

# Invalid subcommand exits with code 2
set +e
cli_dispatch unknown-cmd >/dev/null 2>&1
bad_rc=$?
set -e
[[ "$bad_rc" -eq 2 ]]

echo "Subscription export and CLI tests passed."
