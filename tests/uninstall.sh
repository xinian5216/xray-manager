#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCHER="$ROOT_DIR/xray-manager.sh"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

MOCK_BIN="$TEST_ROOT/bin"
mkdir -p "$MOCK_BIN"

cat >"$MOCK_BIN/ufw" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
RULES_FILE="${MOCK_UFW_RULES:?}"
case "${1:-}" in
  status)
    echo "Status: active"
    echo
    echo "     To                         Action      From"
    echo "     --                         ------      ----"
    i=1
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      printf '[%2d] %s\n' "$i" "$line"
      i=$((i + 1))
    done <"$RULES_FILE"
    ;;
  --force)
    if [[ "${2:-}" == "delete" && "${3:-}" =~ ^[0-9]+$ ]]; then
      target="$3"
      tmp="${RULES_FILE}.tmp"
      awk -v n="$target" 'NR != n { print }' "$RULES_FILE" >"$tmp"
      mv "$tmp" "$RULES_FILE"
    fi
    ;;
esac
EOF
chmod +x "$MOCK_BIN/ufw"

export PATH="$MOCK_BIN:$PATH"

setup_fixture() {
  local case_dir="$1"
  rm -rf "$case_dir"
  mkdir -p \
    "$case_dir/sbin" \
    "$case_dir/lib/releases/1.10.0" \
    "$case_dir/bin" \
    "$case_dir/etc/xray/conf.d" \
    "$case_dir/etc/xray/certs" \
    "$case_dir/share/xray" \
    "$case_dir/log/xray" \
    "$case_dir/state/backups" \
    "$case_dir/logrotate" \
    "$case_dir/periodic" \
    "$case_dir/sysctl" \
    "$case_dir/systemd/xray.service.d" \
    "$case_dir/init.d" \
    "$case_dir/conf.d"

  cp "$LAUNCHER" "$case_dir/lib/releases/1.10.0/xray-manager.sh"
  cp "$ROOT_DIR/lib/xray-manager-core.sh" "$case_dir/lib/releases/1.10.0/xray-manager-core.sh"
  chmod +x "$case_dir/lib/releases/1.10.0/xray-manager.sh" "$case_dir/lib/releases/1.10.0/xray-manager-core.sh"
  ln -s "$case_dir/lib/releases/1.10.0" "$case_dir/lib/current"
  ln -s "$case_dir/lib/current/xray-manager.sh" "$case_dir/sbin/xraym"
  ln -s "$case_dir/lib/current/xray-manager-core.sh" "$case_dir/lib/xray-manager-core.sh"

  printf 'xray-bin\n' >"$case_dir/bin/xray"
  chmod +x "$case_dir/bin/xray"
  printf 'geoip\n' >"$case_dir/share/xray/geoip.dat"
  printf 'geosite\n' >"$case_dir/share/xray/geosite.dat"
  printf '{"log":{"loglevel":"warning"}}\n' >"$case_dir/etc/xray/conf.d/00_base.json"
  printf 'cert\n' >"$case_dir/etc/xray/certs/fullchain.pem"
  printf 'access\n' >"$case_dir/log/xray/access.log"
  printf 'backup\n' >"$case_dir/state/backups/xray-config-test.tar.gz"
  printf 'logrotate\n' >"$case_dir/logrotate/xray-manager"
  printf 'cron\n' >"$case_dir/periodic/xray-manager-logrotate"
  printf '# cron\n' >"$case_dir/cron-quota"
  printf '#!/bin/sh\n' >"$case_dir/periodic/xray-manager-quota"
  printf '[Unit]\n' >"$case_dir/systemd/xray.service"
  printf '[Unit]\n' >"$case_dir/systemd/xray@.service"
  printf '[Unit]\n' >"$case_dir/systemd/xray-manager-quota.service"
  printf '[Timer]\n' >"$case_dir/systemd/xray-manager-quota.timer"
  printf '[Service]\n' >"$case_dir/systemd/xray.service.d/20-xray-manager-offline.conf"
  printf '#!/sbin/openrc-run\n' >"$case_dir/init.d/xray"
  printf 'confdir\n' >"$case_dir/conf.d/xray"
  printf '# Managed by xray-manager\nnet.ipv4.tcp_congestion_control=bbr\n' >"$case_dir/sysctl/99-xray-bbr.conf"

  cat >"$case_dir/ufw-rules" <<'RULES'
22/tcp                     ALLOW IN    Anywhere
443/tcp                    ALLOW IN    Anywhere                   # XrayManager:vless-reality:tcp
8388/udp                   ALLOW IN    Anywhere                   # XrayManager:ss2022:udp
80/tcp                     ALLOW IN    Anywhere                   # user-web
RULES
}

run_uninstall_in() {
  local case_dir="$1"
  shift
  env \
    MOCK_UFW_RULES="$case_dir/ufw-rules" \
    XRAY_MANAGER_INSTALL_PATH="$case_dir/sbin/xraym" \
    XRAY_MANAGER_CORE_PATH="$case_dir/lib/xray-manager-core.sh" \
    XRAY_MANAGER_LIB_DIR="$case_dir/lib" \
    XRAY_MANAGER_RELEASES_DIR="$case_dir/lib/releases" \
    XRAY_MANAGER_CURRENT_LINK="$case_dir/lib/current" \
    XRAY_MANAGER_PREVIOUS_LINK="$case_dir/lib/previous" \
    XRAY_MANAGER_XRAY_BIN="$case_dir/bin/xray" \
    XRAY_MANAGER_XRAY_ROOT="$case_dir/etc/xray" \
    XRAY_MANAGER_ASSET_DIR="$case_dir/share/xray" \
    XRAY_MANAGER_LOG_DIR="$case_dir/log/xray" \
    XRAY_MANAGER_STATE_DIR="$case_dir/state" \
    XRAY_MANAGER_LOGROTATE_FILE="$case_dir/logrotate/xray-manager" \
    XRAY_MANAGER_CRON_LOGROTATE_FILE="$case_dir/periodic/xray-manager-logrotate" \
    XRAY_MANAGER_QUOTA_CRON_FILE="$case_dir/cron-quota" \
    XRAY_MANAGER_QUOTA_ALPINE_CRON_FILE="$case_dir/periodic/xray-manager-quota" \
    XRAY_MANAGER_BBR_SYSCTL_FILE="$case_dir/sysctl/99-xray-bbr.conf" \
    XRAY_MANAGER_SYSTEMD_UNIT_DIR="$case_dir/systemd" \
    XRAY_MANAGER_OPENRC_INIT_FILE="$case_dir/init.d/xray" \
    XRAY_MANAGER_OPENRC_CONF_FILE="$case_dir/conf.d/xray" \
    XRAY_MANAGER_LOCK_DIR="$case_dir/run.lock" \
    XRAY_MANAGER_UNINSTALL_SKIP_INIT=1 \
    bash "$case_dir/sbin/xraym" --uninstall "$@"
}

# 1. Mutual exclusion and invalid flag checks
C1="$TEST_ROOT/case-args"
setup_fixture "$C1"
set +e
run_uninstall_in "$C1" --manager-only --purge --yes >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" -eq 2 ]]

# 2. Dry-run preserves everything across all modes
for flag in "--manager-only" "" "--purge"; do
  # shellcheck disable=SC2086
  run_uninstall_in "$C1" $flag --dry-run >/dev/null
  [[ -e "$C1/sbin/xraym" && -f "$C1/bin/xray" && -f "$C1/state/backups/xray-config-test.tar.gz" ]]
done

# 3. Safety guard refuses critical OS directories
set +e
XRAY_MANAGER_LIB_DIR="/usr/local" \
XRAY_MANAGER_INSTALL_PATH="$C1/sbin/xraym" \
XRAY_MANAGER_CORE_PATH="$C1/lib/xray-manager-core.sh" \
XRAY_MANAGER_LOCK_DIR="$C1/run.lock" \
  bash "$LAUNCHER" --uninstall --manager-only --yes >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]]
[[ -e "$C1/sbin/xraym" ]]

# 4. --manager-only --yes removes only Manager files
C2="$TEST_ROOT/case-manager-only"
setup_fixture "$C2"
run_uninstall_in "$C2" --manager-only --yes >/dev/null
[[ ! -e "$C2/sbin/xraym" && ! -e "$C2/lib" ]]
[[ -f "$C2/bin/xray" && -f "$C2/share/xray/geoip.dat" && -f "$C2/systemd/xray.service" ]]
[[ -f "$C2/etc/xray/conf.d/00_base.json" && -f "$C2/state/backups/xray-config-test.tar.gz" ]]
[[ -f "$C2/logrotate/xray-manager" && -f "$C2/sysctl/99-xray-bbr.conf" ]]
[[ -f "$C2/systemd/xray-manager-quota.timer" && -f "$C2/cron-quota" && -f "$C2/periodic/xray-manager-quota" ]]
[[ "$(wc -l <"$C2/ufw-rules" | tr -d '[:space:]')" == "4" ]]

# 5. Standard --yes removes Manager + Xray + service + assets + logrotate + quota schedules, preserves configs/backups/BBR/UFW
C3="$TEST_ROOT/case-standard"
setup_fixture "$C3"
run_uninstall_in "$C3" --yes >/dev/null
[[ ! -e "$C3/sbin/xraym" && ! -e "$C3/lib" ]]
[[ ! -e "$C3/bin/xray" && ! -e "$C3/share/xray" && ! -e "$C3/systemd/xray.service" && ! -e "$C3/init.d/xray" ]]
[[ ! -e "$C3/systemd/xray-manager-quota.service" && ! -e "$C3/systemd/xray-manager-quota.timer" ]]
[[ ! -e "$C3/logrotate/xray-manager" && ! -e "$C3/periodic/xray-manager-logrotate" ]]
[[ ! -e "$C3/cron-quota" && ! -e "$C3/periodic/xray-manager-quota" ]]
[[ -f "$C3/etc/xray/conf.d/00_base.json" && -f "$C3/log/xray/access.log" && -f "$C3/state/backups/xray-config-test.tar.gz" ]]
[[ -f "$C3/sysctl/99-xray-bbr.conf" ]]
[[ "$(wc -l <"$C3/ufw-rules" | tr -d '[:space:]')" == "4" ]]

# 6. Interactive purge rejects wrong confirmation word
C4="$TEST_ROOT/case-purge-abort"
setup_fixture "$C4"
if run_uninstall_in "$C4" --purge <<<"wrong" >/dev/null 2>&1; then
  echo "--purge unexpectedly succeeded with wrong confirmation string" >&2
  exit 1
fi
[[ -e "$C4/sbin/xraym" && -f "$C4/state/backups/xray-config-test.tar.gz" ]]

# 7. --purge --yes cleans all managed files and ONLY XrayManager UFW rules
C5="$TEST_ROOT/case-purge"
setup_fixture "$C5"
run_uninstall_in "$C5" --purge --yes >/dev/null
[[ ! -e "$C5/sbin/xraym" && ! -e "$C5/lib" && ! -e "$C5/bin/xray" && ! -e "$C5/share/xray" ]]
[[ ! -e "$C5/etc/xray" && ! -e "$C5/log/xray" && ! -e "$C5/state" && ! -e "$C5/sysctl/99-xray-bbr.conf" ]]
grep -Fq '22/tcp' "$C5/ufw-rules"
grep -Fq 'user-web' "$C5/ufw-rules"
! grep -Fq 'XrayManager:' "$C5/ufw-rules"

# 8. Unmanaged BBR sysctl file survives --purge
C6="$TEST_ROOT/case-unmanaged-bbr"
setup_fixture "$C6"
printf '# Custom BBR config\nnet.ipv4.tcp_congestion_control=bbr\n' >"$C6/sysctl/99-xray-bbr.conf"
run_uninstall_in "$C6" --purge --yes >/dev/null
[[ -f "$C6/sysctl/99-xray-bbr.conf" ]]

# 9. Interactive menu mode selection (option 1 = manager-only)
C7="$TEST_ROOT/case-interactive"
setup_fixture "$C7"
run_uninstall_in "$C7" <<< $'1\ny\n' >/dev/null
[[ ! -e "$C7/sbin/xraym" && -f "$C7/bin/xray" && -f "$C7/etc/xray/conf.d/00_base.json" ]]

echo "Uninstall workflow tests passed."
