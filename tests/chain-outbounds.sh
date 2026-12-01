#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=../lib/xray-manager-core.sh
source "$ROOT_DIR/lib/xray-manager-core.sh"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

XRAY_BIN="/bin/true"
XRAY_ROOT="$TEST_ROOT/xray"
CONF_DIR="$XRAY_ROOT/conf.d"
CERT_DIR="$XRAY_ROOT/certs"
ASSET_DIR="$TEST_ROOT/assets"
LOG_DIR="$XRAY_ROOT/log"
STATE_DIR="$XRAY_ROOT/state"
BACKUP_DIR="$STATE_DIR/backups"
BASE_FILE="$CONF_DIR/00_base.json"
ROUTING_FILE="$CONF_DIR/30_routing.json"
DOWNLOAD_PROXY_FILE="$STATE_DIR/download_proxy"
DNS64_STATE_FILE="$STATE_DIR/dns64.state"
LOCK_DIR="$TEST_ROOT/manager.lock"
XRAY_RUN_USER="$(id -un)"
XRAY_RUN_GROUP="$(id -gn)"
INIT_SYS=""

need_xray() { return 0; }
test_config_dir() { return 0; }
test_config() { return 0; }
service_restart() { return 0; }
backup_now() { printf '%s' "$TEST_ROOT/dummy-backup.tar.gz"; }

ensure_layout

# 1. Decoding helpers: UTF-8, '+', backslashes, %00 rejection, flexible base64
decoded="$(urldecode '%E6%89%8B%E6%9C%BA%20a%2Bb%3A1+2')"
[[ "$decoded" == "手机 a+b:1+2" ]] || { echo "urldecode mismatch: $decoded" >&2; exit 1; }
decoded_bs="$(urldecode 'foo%5Cbar%25baz')"
[[ "$decoded_bs" == 'foo\bar%baz' ]] || { echo "urldecode backslash mismatch: $decoded_bs" >&2; exit 1; }
if urldecode 'bad%00null' >/dev/null 2>&1; then
  echo "urldecode unexpectedly accepted %00" >&2
  exit 1
fi
[[ "$(base64_decode_flexible 'SGVsbG8td29ybGRfIQ')" == "Hello-world_!" ]]

# 2. Direct JSON builders
stream_reality="$(build_outbound_stream_json "tcp" "reality" "cdn.example.net" "chrome" "" "false" "PUBKEY123" "abcd1234" "/" "" "" "" "" "" "" "")"
vless_json="$(build_vless_outbound_json "hop1" "198.51.100.10" 443 "11111111-1111-4111-8111-111111111111" "none" "xtls-rprx-vision" "$stream_reality")"
jq -e '
  .outbounds[0].tag == "hop1" and
  .outbounds[0].protocol == "vless" and
  .outbounds[0].settings.address == "198.51.100.10" and
  .outbounds[0].settings.port == 443 and
  .outbounds[0].settings.flow == "xtls-rprx-vision" and
  .outbounds[0].streamSettings.network == "raw" and
  .outbounds[0].streamSettings.realitySettings.publicKey == "PUBKEY123"
' >/dev/null <<<"$vless_json"

stream_ws="$(build_outbound_stream_json "ws" "tls" "vm.example.com" "chrome" "http/1.1" "false" "" "" "" "/ws" "vm.example.com" "" "" "" "" "")"
vmess_json="$(build_vmess_outbound_json "vm1" "vm.example.com" 8443 "22222222-2222-4222-8222-222222222222" "auto" "$stream_ws")"
jq -e '
  .outbounds[0].protocol == "vmess" and
  .outbounds[0].streamSettings.network == "websocket" and
  .outbounds[0].streamSettings.wsSettings.path == "/ws"
' >/dev/null <<<"$vmess_json"

trojan_json="$(build_trojan_outbound_json "tr1" "tr.example.com" 443 "tr-secret" "$stream_ws")"
jq -e '.outbounds[0].protocol == "trojan" and .outbounds[0].settings.password == "tr-secret"' >/dev/null <<<"$trojan_json"

hy2_json="$(build_hysteria2_outbound_json "hy1" "hy.example.com" 8443 "hy-auth" "hy.example.com" "100" "200 mbps" "false" "")"
jq -e '
  .outbounds[0].protocol == "hysteria" and
  .outbounds[0].settings.version == 2 and
  .outbounds[0].streamSettings.hysteriaSettings.auth == "hy-auth" and
  .outbounds[0].streamSettings.finalmask.quicParams.brutalUp == "100 mbps" and
  .outbounds[0].streamSettings.finalmask.quicParams.brutalDown == "200 mbps"
' >/dev/null <<<"$hy2_json"

if build_hysteria2_outbound_json "bad" "hy.example.com" 70000 "auth" >/dev/null 2>&1; then
  echo "build_hysteria2_outbound_json unexpectedly accepted port 70000" >&2
  exit 1
fi

# 3. Reverse share-link parser
vless_uri='vless://11111111-1111-4111-8111-111111111111@[2001:db8::10]:2443?encryption=none&flow=xtls-rprx-vision&type=tcp&security=reality&sni=example.com&fp=chrome&pbk=PUBKEY123&sid=abcd1234#%E6%89%8B%E6%9C%BA%E8%8A%82%E7%82%B9'
parsed_vless="$(parse_share_link_to_outbound_json "$vless_uri" "vless-imp")"
parse_share_link_to_outbound_json "$vless_uri" "probe" >/dev/null
[[ "$SHARE_LINK_IMPORT_REMARK" == "手机节点" ]]
[[ "$SHARE_LINK_IMPORT_INSECURE" == "0" ]]
jq -e '
  .outbounds[0].tag == "vless-imp" and
  .outbounds[0].settings.address == "2001:db8::10" and
  .outbounds[0].settings.port == 2443 and
  .outbounds[0].settings.flow == "xtls-rprx-vision" and
  .outbounds[0].streamSettings.network == "raw" and
  .outbounds[0].streamSettings.realitySettings.publicKey == "PUBKEY123"
' >/dev/null <<<"$parsed_vless"

xhttp_uri='vless://11111111-1111-4111-8111-111111111111@xhttp.example.com:443?type=xhttp&security=reality&sni=xhttp.example.com&pbk=PUBKEY456&path=%2Fxh&mode=packet-up&extra=%7B%22scMaxEachPostBytes%22%3A1000000%7D#xh'
parsed_xhttp="$(parse_share_link_to_outbound_json "$xhttp_uri" "xhttp-imp")"
jq -e '
  .outbounds[0].streamSettings.network == "xhttp" and
  .outbounds[0].streamSettings.xhttpSettings.mode == "packet-up" and
  .outbounds[0].streamSettings.xhttpSettings.extra.scMaxEachPostBytes == 1000000
' >/dev/null <<<"$parsed_xhttp"

vmess_ws_payload="$(printf '{"v":"2","ps":"vm-ws","add":"ws.example.com","port":"8443","id":"22222222-2222-4222-8222-222222222222","aid":"0","scy":"auto","net":"ws","type":"none","host":"ws.example.com","path":"/vws","tls":"tls","sni":"ws.example.com"}' | base64 | tr -d '\n')"
parsed_vmess_ws="$(parse_share_link_to_outbound_json "vmess://${vmess_ws_payload}" "vm-ws")"
jq -e '
  .outbounds[0].protocol == "vmess" and
  .outbounds[0].settings.port == 8443 and
  .outbounds[0].streamSettings.network == "websocket" and
  .outbounds[0].streamSettings.security == "tls" and
  .outbounds[0].streamSettings.wsSettings.path == "/vws"
' >/dev/null <<<"$parsed_vmess_ws"

vmess_grpc_payload="$(printf '{"v":"2","ps":"vm-grpc","add":"grpc.example.com","port":443,"id":"33333333-3333-4333-8333-333333333333","net":"grpc","host":"grpc.example.com","path":"tunService","tls":"tls","sni":"grpc.example.com"}' | base64 | tr -d '\n=' | tr '+/' '-_')"
parsed_vmess_grpc="$(parse_share_link_to_outbound_json "vmess://${vmess_grpc_payload}" "vm-grpc")"
jq -e '
  .outbounds[0].streamSettings.network == "grpc" and
  .outbounds[0].streamSettings.grpcSettings.serviceName == "tunService" and
  .outbounds[0].streamSettings.grpcSettings.authority == "grpc.example.com"
' >/dev/null <<<"$parsed_vmess_grpc"

parsed_trojan="$(parse_share_link_to_outbound_json 'trojan://secret%2Bpass@tr.example.com:443?type=ws&path=%2Ftr#tr-ws' "tr-ws")"
jq -e '
  .outbounds[0].protocol == "trojan" and
  .outbounds[0].settings.password == "secret+pass" and
  .outbounds[0].streamSettings.security == "tls" and
  .outbounds[0].streamSettings.tlsSettings.serverName == "tr.example.com" and
  .outbounds[0].streamSettings.wsSettings.path == "/tr"
' >/dev/null <<<"$parsed_trojan"

ss2022_userinfo="$(printf '%s' '2022-blake3-aes-256-gcm:masterPSK:userPSK' | base64 | tr -d '\n=' | tr '+/' '-_')"
parsed_ss2022="$(parse_share_link_to_outbound_json "ss://${ss2022_userinfo}@ss.example.com:8388#ss2022" "ss2022-imp")"
jq -e '
  .outbounds[0].protocol == "shadowsocks" and
  .outbounds[0].settings.method == "2022-blake3-aes-256-gcm" and
  .outbounds[0].settings.password == "masterPSK:userPSK"
' >/dev/null <<<"$parsed_ss2022"

ss_legacy="$(printf '%s' 'aes-256-gcm:legacyPass@198.51.100.11:8388' | base64 | tr -d '\n')"
parsed_ss_legacy="$(parse_share_link_to_outbound_json "ss://${ss_legacy}#legacy" "ss-legacy")"
jq -e '
  .outbounds[0].settings.address == "198.51.100.11" and
  .outbounds[0].settings.method == "aes-256-gcm" and
  .outbounds[0].settings.password == "legacyPass"
' >/dev/null <<<"$parsed_ss_legacy"

if parse_share_link_to_outbound_json "ss://${ss2022_userinfo}@ss.example.com:8388?plugin=v2ray-plugin#plug" "ss-plug" >/dev/null 2>&1; then
  echo "ss:// unexpectedly accepted SIP003 plugin parameter" >&2
  exit 1
fi

parsed_hy2="$(parse_share_link_to_outbound_json 'hy2://hy-pass@hy.example.com:443?sni=hy.example.com&upmbps=100&downmbps=200&insecure=1#hy-node' "hy-imp")"
jq -e '
  .outbounds[0].protocol == "hysteria" and
  .outbounds[0].streamSettings.hysteriaSettings.auth == "hy-pass" and
  .outbounds[0].streamSettings.tlsSettings.allowInsecure == true and
  .outbounds[0].streamSettings.finalmask.quicParams.brutalUp == "100 mbps"
' >/dev/null <<<"$parsed_hy2"

if parse_share_link_to_outbound_json 'hysteria2://pass@hy.example.com:443?obfs=salamander#bad' "hy-obfs" >/dev/null 2>&1; then
  echo "hysteria2:// unexpectedly accepted obfs=salamander" >&2
  exit 1
fi

parsed_socks="$(parse_share_link_to_outbound_json 'socks5://u1:p1@127.0.0.1:1080#s5' "s5-imp")"
jq -e '.outbounds[0].protocol == "socks" and .outbounds[0].settings.user == "u1"' >/dev/null <<<"$parsed_socks"

parsed_http="$(parse_share_link_to_outbound_json 'http://u2:p2@127.0.0.1:3128#hp' "http-imp")"
jq -e '.outbounds[0].protocol == "http" and .outbounds[0].settings.pass == "p2"' >/dev/null <<<"$parsed_http"

for bad_uri in \
  'ftp://example.com:21' \
  'vless://uuid@example.com:99999?security=none' \
  'vless://uuid@example.com:443?type=tcp&security=reality&sni=example.com'; do
  if parse_share_link_to_outbound_json "$bad_uri" "bad" >/dev/null 2>&1; then
    echo "Parser unexpectedly accepted invalid URI: $bad_uri" >&2
    exit 1
  fi
done

# 4. Interactive import insecure guard & dialerProxy management + cycle detection
insecure_uri='hy2://pw@hy.example.com:443?insecure=1#insecure-hy2'
if import_share_link_outbound <<<"$(printf '%s\nn\n' "$insecure_uri")" >/dev/null 2>&1; then
  echo "import_share_link_outbound unexpectedly proceeded after insecure=1 rejection" >&2
  exit 1
fi
[[ ! -f "$CONF_DIR/20_outbound_insecure-hy2_tail.json" ]]

import_share_link_outbound <<<"$(printf '%s\ny\nhop1\n\n' "$vless_uri")" >/dev/null
import_share_link_outbound <<<"$(printf '%s\ny\nhop2\nhop1\n' "$insecure_uri")" >/dev/null
import_share_link_outbound <<<"$(printf '%s\nhop3\nhop2\n' "socks5://u:p@127.0.0.1:1080#hop3")" >/dev/null

jq -e '.outbounds[0].streamSettings.sockopt.dialerProxy == "hop1"' "$CONF_DIR/20_outbound_hop2_tail.json" >/dev/null
jq -e '.outbounds[0].streamSettings.sockopt.dialerProxy == "hop2"' "$CONF_DIR/20_outbound_hop3_tail.json" >/dev/null

# Also write a legacy vnext outbound to ensure list_outbounds handles all schemas cleanly
cat >"$CONF_DIR/20_outbound_legacy-vnext_tail.json" <<'EOF'
{
  "outbounds": [
    {
      "tag": "legacy-vnext",
      "protocol": "vmess",
      "settings": {
        "vnext": [
          {
            "address": "legacy.example.com",
            "port": 10443,
            "users": [{"id": "44444444-4444-4444-8444-444444444444"}]
          }
        ]
      }
    }
  ]
}
EOF

outbounds_table="$(list_outbounds)"
grep -Fq 'DIALER' <<<"$outbounds_table"
grep -Fq 'hop1' <<<"$outbounds_table"
grep -Fq 'legacy.example.com' <<<"$outbounds_table"
grep -Fq '10443' <<<"$outbounds_table"

# Redaction keeps publicKey visible while redacting secrets
details_redacted="$(show_outbound_details <<<"$(printf 'hop1\nn\n')")"
grep -Fq '"publicKey": "PUBKEY123"' <<<"$details_redacted"
grep -Fq '"id": "<redacted>"' <<<"$details_redacted"
if grep -Fq '11111111-1111-4111-8111-111111111111' <<<"$details_redacted"; then
  echo "show_outbound_details leaked UUID when redaction was expected" >&2
  exit 1
fi

details_hy2="$(show_outbound_details <<<"$(printf 'hop2\nn\n')")"
grep -Fq '"auth": "<redacted>"' <<<"$details_hy2"

# Cycle prevention: self, 2-hop, 3-hop, block, missing tag
for bad_dialer in hop1 hop2 hop3 block missing-tag; do
  if configure_outbound_dialer_proxy hop1 "$bad_dialer" >/dev/null 2>&1; then
    echo "configure_outbound_dialer_proxy unexpectedly allowed invalid/cyclic dialer: hop1 -> $bad_dialer" >&2
    exit 1
  fi
done

# Delete protection while referenced by dialerProxy
if delete_outbound <<< $'hop1\ny\n' >/dev/null 2>&1; then
  echo "delete_outbound unexpectedly deleted hop1 while referenced by hop2" >&2
  exit 1
fi

# Clear dialerProxy and verify cleanup
configure_outbound_dialer_proxy hop2 none >/dev/null
! jq -e '.outbounds[0].streamSettings.sockopt.dialerProxy' "$CONF_DIR/20_outbound_hop2_tail.json" >/dev/null

# Now hop1 can be deleted safely
delete_outbound <<< $'hop1\ny\n' >/dev/null
[[ ! -f "$CONF_DIR/20_outbound_hop1_tail.json" ]]

echo "Chain outbounds and share-link import tests passed."
