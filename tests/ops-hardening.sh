#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
unset CF_Token CF_Zone_ID

# shellcheck source=../lib/xray-manager-core.sh
source "$ROOT_DIR/lib/xray-manager-core.sh"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

XRAY_BIN="/bin/true"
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
LOGROTATE_FILE="$TEST_ROOT/etc/logrotate.d/xray-manager"
CRON_LOGROTATE_FILE="$TEST_ROOT/etc/periodic/daily/xray-manager-logrotate"
ACME_BIN="$TEST_ROOT/acme/acme.sh"
INIT_SYS="systemd"
XRAY_RUN_USER="$(id -un)"
XRAY_RUN_GROUP="$(id -gn)"

test_config_dir() { return 0; }
test_config() { return 0; }
service_restart() { return 0; }
confirm() { return 0; }

ensure_layout

# 1. Logrotate (systemd & OpenRC) + log settings
XRAY_MANAGER_LOGROTATE_FILE="$LOGROTATE_FILE" configure_logrotate >/dev/null 2>&1
[[ -f "$LOGROTATE_FILE" ]]
grep -Fq 'copytruncate' "$LOGROTATE_FILE"
grep -Fq 'maxsize 20M' "$LOGROTATE_FILE"
grep -Fq 'rotate 7' "$LOGROTATE_FILE"
grep -Fq "${LOG_DIR}/access.log" "$LOGROTATE_FILE"

INIT_SYS="openrc"
XRAY_MANAGER_CRON_LOGROTATE_FILE="$CRON_LOGROTATE_FILE" configure_logrotate >/dev/null 2>&1
[[ -x "$CRON_LOGROTATE_FILE" ]]
sh -n "$CRON_LOGROTATE_FILE"
printf 'sample access log line\n' >"$LOG_DIR/access.log"
ln -s /etc/passwd "$LOG_DIR/error.log.link"
rm -f "$LOG_DIR/error.log"
ln -s "$TEST_ROOT/outside-target" "$LOG_DIR/error.log"
printf 'untouched\n' >"$TEST_ROOT/outside-target"
sh "$CRON_LOGROTATE_FILE"
[[ -f "$LOG_DIR/access.log.1.gz" ]]
[[ ! -s "$LOG_DIR/access.log" ]]
[[ "$(cat "$TEST_ROOT/outside-target")" == "untouched" ]]
rm -f "$LOG_DIR/error.log" "$LOG_DIR/error.log.link"
touch "$LOG_DIR/error.log"
INIT_SYS="systemd"

set_base_loglevel "debug" >/dev/null 2>&1
[[ "$(base_log_level)" == "debug" ]]
toggle_base_access_log "off" >/dev/null 2>&1
[[ "$(base_access_log)" == "none" ]]
toggle_base_access_log "on" >/dev/null 2>&1
[[ "$(base_access_log)" == "${LOG_DIR}/access.log" ]]

printf '{"log":{"loglevel":"info"}}\n' >"$CONF_DIR/40_override.json"
conflict_out="$(log_conflict_files)"
grep -Fq '40_override.json' <<<"$conflict_out"
rm -f "$CONF_DIR/40_override.json"

# 2. TLS certificate listing, reference guard, safe delete
mkdir -p "$CERT_DIR/used-site" "$CERT_DIR/unused-site"
openssl req -x509 -newkey rsa:2048 -nodes -days 60 \
  -subj "/CN=used.example.com" \
  -addext "subjectAltName=DNS:used.example.com" \
  -keyout "$CERT_DIR/used-site/key.pem" \
  -out "$CERT_DIR/used-site/fullchain.pem" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -days 15 \
  -subj "/CN=unused.example.com" \
  -addext "subjectAltName=DNS:unused.example.com" \
  -keyout "$CERT_DIR/unused-site/key.pem" \
  -out "$CERT_DIR/unused-site/fullchain.pem" >/dev/null 2>&1

jq -n --arg cert "$CERT_DIR/used-site/fullchain.pem" --arg key "$CERT_DIR/used-site/key.pem" '
  {
    inbounds:[{
      tag:"tls-node",
      protocol:"trojan",
      listen:"0.0.0.0",
      port:443,
      settings:{clients:[]},
      streamSettings:{
        method:"raw",
        security:"tls",
        tlsSettings:{
          serverName:"used.example.com",
          certificates:[{usage:"encipherment",certificateFile:$cert,keyFile:$key}]
        }
      }
    }]
  }
' >"$CONF_DIR/10_inbound_tls-node.json"

cert_table="$(list_managed_certificates)"
grep -Fq 'used-site' <<<"$cert_table"
grep -Fq 'used.example.com' <<<"$cert_table"
grep -Fq 'tls-node' <<<"$cert_table"
grep -Fq 'unused-site' <<<"$cert_table"
grep -Fq '即将到期' <<<"$cert_table"

if delete_managed_certificate "used-site" >/dev/null 2>&1; then
  echo "delete_managed_certificate unexpectedly deleted a referenced cert" >&2
  exit 1
fi
[[ -d "$CERT_DIR/used-site" ]]

delete_managed_certificate "unused-site" >/dev/null 2>&1
[[ ! -d "$CERT_DIR/unused-site" ]]

# 3. Cloudflare DNS-01 + manual renew with stub acme.sh
mkdir -p "$TEST_ROOT/acme/dnsapi"
: >"$TEST_ROOT/acme/dnsapi/dns_cf.sh"
printf 'SAVED_CF_Token=old\n' >"$TEST_ROOT/acme/account.conf"
chmod 644 "$TEST_ROOT/acme/account.conf"
ACME_CALLS="$TEST_ROOT/acme-calls"
cat >"$ACME_BIN" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'ARGS=%s|CF_Token=%s|CF_Zone_ID=%s\n' "\$*" "\${CF_Token:-}" "\${CF_Zone_ID:-}" >>"$ACME_CALLS"
if [[ "\${1:-}" == "--install-cert" ]]; then
  key_file=""
  fullchain_file=""
  while [[ \$# -gt 0 ]]; do
    case "\$1" in
      --key-file) key_file="\$2"; shift 2 ;;
      --fullchain-file) fullchain_file="\$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  printf 'stub-key\n' >"\$key_file"
  printf 'stub-cert\n' >"\$fullchain_file"
fi
EOF
chmod +x "$ACME_BIN"

dns_out="$(
  acme_issue_certificate_dns_cf "cf-wildcard" <<< $'*.example.com\nadmin@example.com\nsuper-secret-cf-token\nzone123\n' 2>&1
)"
if grep -Fq 'super-secret-cf-token' <<<"$dns_out"; then
  echo "CF_Token leaked to command output" >&2
  exit 1
fi
grep -Fq 'ARGS=--issue --dns dns_cf -d *.example.com --server letsencrypt|CF_Token=super-secret-cf-token|CF_Zone_ID=zone123' "$ACME_CALLS"
grep -Fq 'ARGS=--install-cert -d *.example.com' "$ACME_CALLS"
[[ -f "$CERT_DIR/cf-wildcard/fullchain.pem" ]]
[[ "$(stat -c '%a' "$CERT_DIR/cf-wildcard/key.pem")" == "640" ]]
[[ "$(stat -c '%a' "$TEST_ROOT/acme/account.conf")" == "600" ]]

: >"$ACME_CALLS"
renew_managed_certificate <<< $'a\n' >/dev/null 2>&1
grep -Fq 'ARGS=--cron|' "$ACME_CALLS"

: >"$ACME_CALLS"
renew_managed_certificate <<< $'used-site\ny\n' >/dev/null 2>&1
grep -Fq 'ARGS=--renew -d used.example.com --force|' "$ACME_CALLS"

echo "Operational hardening regression tests passed."
