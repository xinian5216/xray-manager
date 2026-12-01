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
INIT_SYS=""
service_restart() { return 0; }
confirm() { return 0; }
test_config_dir() { jq -e . "$1"/05_stats_api.json >/dev/null 2>&1 || true; return 0; }
test_config() { return 0; }
backup_now() { printf '%s' "$TEST_ROOT/dummy-backup.tar.gz"; }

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

STATS_FIXTURE="$TEST_ROOT/stats.json"
cat >"$STATS_FIXTURE" <<'JSON'
{
  "stat": [
    {"name": "user>>>alice@xray.local>>>traffic>>>uplink", "value": "2000"},
    {"name": "user>>>alice@xray.local>>>traffic>>>downlink", "value": "3000"},
    {"name": "user>>>bob@xray.local>>>traffic>>>uplink", "value": "100"},
    {"name": "user>>>bob@xray.local>>>traffic>>>downlink", "value": "200"},
    {"name": "inbound>>>vless-main>>>traffic>>>uplink", "value": "2100"},
    {"name": "inbound>>>vless-main>>>traffic>>>downlink", "value": "3200"}
  ]
}
JSON

MOCK_XRAY="$TEST_ROOT/mock-xray"
cat >"$MOCK_XRAY" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  version|-version)
    echo "Xray 26.3.27 (mock)"
    ;;
  api)
    if [[ "${2:-}" == "statsquery" ]]; then
      cat "${MOCK_STATS_FIXTURE:?}"
    fi
    ;;
  run)
    exit 0
    ;;
esac
EOF
chmod +x "$MOCK_XRAY"
export MOCK_STATS_FIXTURE="$STATS_FIXTURE"
XRAY_BIN="$MOCK_XRAY"

ensure_layout

# 1. Size & expiry parsers
[[ "$(parse_size_to_bytes "0")" == "0" ]]
[[ "$(parse_size_to_bytes "none")" == "0" ]]
[[ "$(parse_size_to_bytes "10K")" == "10240" ]]
[[ "$(parse_size_to_bytes "2.5G")" == "2684354560" ]]
[[ "$(format_bytes 512)" == "512 B" ]]
[[ "$(format_bytes 2048)" == "2.00 KiB" ]]

if parse_size_to_bytes "-5G" >/dev/null 2>&1; then
  echo "negative quota unexpectedly succeeded" >&2
  exit 1
fi
if parse_size_to_bytes "abc" >/dev/null 2>&1; then
  echo "invalid quota unexpectedly succeeded" >&2
  exit 1
fi

[[ "$(parse_expiry_to_iso "none")" == "" ]]
[[ "$(parse_expiry_to_iso "2028-02-29")" == "2028-02-29T23:59:59Z" ]]
plus_iso="$(parse_expiry_to_iso "+7d")"
[[ "$plus_iso" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]

if parse_expiry_to_iso "2026-02-30" >/dev/null 2>&1; then
  echo "invalid calendar date unexpectedly succeeded" >&2
  exit 1
fi
if parse_expiry_to_iso "not-a-date" >/dev/null 2>&1; then
  echo "malformed expiry unexpectedly succeeded" >&2
  exit 1
fi

# 2. Stats API conflict guard, enable, and loopback assertion
printf '{"stats":{}}\n' >"$CONF_DIR/99_conflict.json"
if enable_stats_api 10085 >/dev/null 2>&1; then
  echo "enable_stats_api unexpectedly succeeded despite conflict" >&2
  exit 1
fi
rm -f "$CONF_DIR/99_conflict.json"

if enable_stats_api 99999 >/dev/null 2>&1; then
  echo "enable_stats_api accepted invalid port" >&2
  exit 1
fi

enable_stats_api 10086 >/dev/null
stats_api_enabled
[[ "$(stats_api_listen_addr)" == "127.0.0.1:10086" ]]
jq -e '.api.listen == "127.0.0.1:10086" and .policy.levels["0"].statsUserUplink == true' \
  "$CONF_DIR/05_stats_api.json" >/dev/null

# 3. Inbound fixture with multiple users -> test sync across counter reset & enforce
cat >"$CONF_DIR/10_inbound_vless-main.json" <<'JSON'
{
  "inbounds": [
    {
      "tag": "vless-main",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "vless",
      "settings": {
        "clients": [],
        "users": [
          {"id": "11111111-1111-4111-8111-111111111111", "level": 0, "email": "alice@xray.local", "flow": "xtls-rprx-vision"},
          {"id": "22222222-2222-4222-8222-222222222222", "level": 0, "email": "bob@xray.local", "flow": "xtls-rprx-vision"},
          {"id": "33333333-3333-4333-8333-333333333333", "level": 0, "email": "carol@xray.local", "flow": "xtls-rprx-vision"}
        ],
        "decryption": "none"
      }
    }
  ]
}
JSON

set_user_limit "vless-main" "alice@xray.local" "6000" "+30d" >/dev/null
set_user_limit "vless-main" "bob@xray.local" "0" "2020-01-01" >/dev/null
set_user_limit "vless-main" "carol@xray.local" "10G" "+30d" >/dev/null

# First sync: alice 2000 + 3000 = 5000 (under 6000)
sync_traffic_stats
alice_used="$(user_limits_read_json | jq -r '.users["vless-main::alice@xray.local"] | (.usedUplink + .usedDownlink)')"
[[ "$alice_used" == "5000" ]]
[[ "$(stat -c '%a' "$STATE_DIR/user-limits.json")" == "600" ]]

# Simulate Xray restart resetting counters to 1000/1000 -> total becomes 5000 + 2000 = 7000 (over 6000)
cat >"$STATS_FIXTURE" <<'JSON'
{
  "stat": [
    {"name": "user>>>alice@xray.local>>>traffic>>>uplink", "value": "1000"},
    {"name": "user>>>alice@xray.local>>>traffic>>>downlink", "value": "1000"},
    {"name": "user>>>bob@xray.local>>>traffic>>>uplink", "value": "100"},
    {"name": "user>>>bob@xray.local>>>traffic>>>downlink", "value": "200"}
  ]
}
JSON

# Dry-run checks and accumulates traffic but must not modify inbound users
enforce_user_limits 1 >/dev/null
jq -e '.disabledCount == 2' <<<"$ENFORCE_RESULT_JSON" >/dev/null
[[ "$(jq -r '.inbounds[0].settings.users | length' "$CONF_DIR/10_inbound_vless-main.json")" == "3" ]]

# Real enforce disables alice (quota) and bob (expired) in batch while preserving carol
enforce_user_limits 0 >/dev/null
jq -e '.disabledCount == 2' <<<"$ENFORCE_RESULT_JSON" >/dev/null
[[ "$(jq -r '.inbounds[0].settings.users | length' "$CONF_DIR/10_inbound_vless-main.json")" == "1" ]]
[[ "$(jq -r '.inbounds[0].settings.users[0].email' "$CONF_DIR/10_inbound_vless-main.json")" == "carol@xray.local" ]]

limits_now="$(user_limits_read_json)"
[[ "$(jq -r '.users["vless-main::alice@xray.local"].disabledReason' <<<"$limits_now")" == "quota" ]]
[[ "$(jq -r '.users["vless-main::bob@xray.local"].disabledReason' <<<"$limits_now")" == "expired" ]]
[[ "$(jq -r '.users["vless-main::alice@xray.local"].disabledUser.id' <<<"$limits_now")" == "11111111-1111-4111-8111-111111111111" ]]

# Re-enable alice with reset_usage=1 and confirm live lastSeen matches mock fixture
enable_inbound_user_by_label "vless-main" "alice@xray.local" 1 "+60d" >/dev/null
[[ "$(jq -r '.inbounds[0].settings.users | length' "$CONF_DIR/10_inbound_vless-main.json")" == "2" ]]
limits_after="$(user_limits_read_json)"
[[ "$(jq -r '.users["vless-main::alice@xray.local"].disabled' <<<"$limits_after")" == "false" ]]
[[ "$(jq -r '.users["vless-main::alice@xray.local"] | (.usedUplink + .usedDownlink)' <<<"$limits_after")" == "0" ]]
[[ "$(jq -r '.users["vless-main::alice@xray.local"].lastSeenUplink' <<<"$limits_after")" == "1000" ]]

# 4. Schedule installation/status/removal (cron and systemd backends)
export XRAY_MANAGER_SKIP_INIT_CONTROL=1
export XRAY_MANAGER_QUOTA_SYSTEMD_SERVICE="$TEST_ROOT/systemd/xray-manager-quota.service"
export XRAY_MANAGER_QUOTA_SYSTEMD_TIMER="$TEST_ROOT/systemd/xray-manager-quota.timer"
export XRAY_MANAGER_QUOTA_CRON_FILE="$TEST_ROOT/cron.d/xray-manager-quota"
export XRAY_MANAGER_QUOTA_ALPINE_CRON_FILE="$TEST_ROOT/periodic/xray-manager-quota"

XRAY_MANAGER_QUOTA_SCHEDULE_BACKEND=systemd install_quota_schedule 10 >/dev/null
[[ -f "$XRAY_MANAGER_QUOTA_SYSTEMD_SERVICE" && -f "$XRAY_MANAGER_QUOTA_SYSTEMD_TIMER" ]]
grep -Fq 'OnCalendar=*:0/10' "$XRAY_MANAGER_QUOTA_SYSTEMD_TIMER"
quota_schedule_status | grep -Fq 'xray-manager-quota.timer'
remove_quota_schedule >/dev/null
[[ ! -e "$XRAY_MANAGER_QUOTA_SYSTEMD_SERVICE" && ! -e "$XRAY_MANAGER_QUOTA_SYSTEMD_TIMER" ]]

XRAY_MANAGER_QUOTA_SCHEDULE_BACKEND=cron install_quota_schedule 15 >/dev/null
[[ -f "$XRAY_MANAGER_QUOTA_CRON_FILE" ]]
grep -Fq '*/15 * * * * root' "$XRAY_MANAGER_QUOTA_CRON_FILE"
remove_quota_schedule >/dev/null
[[ ! -e "$XRAY_MANAGER_QUOTA_CRON_FILE" ]]

# 5. Disable Stats API cleanly
disable_stats_api >/dev/null
[[ ! -f "$CONF_DIR/05_stats_api.json" ]]

echo "Stats API, quota, and expiry tests passed."
