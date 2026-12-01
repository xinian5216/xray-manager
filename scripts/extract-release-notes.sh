#!/usr/bin/env bash
# Extract release notes for a specific MAJOR.MINOR.PATCH version from CHANGELOG.md.
set -Eeuo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
Usage: bash scripts/extract-release-notes.sh <version> [changelog_file]
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

raw_ver="${1:-}"
changelog="${2:-CHANGELOG.md}"
ver="${raw_ver#v}"

[[ "$ver" =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$ ]] || {
  printf '[x] 无效版本号格式：%s\n' "${raw_ver:-<empty>}" >&2
  exit 2
}

[[ -f "$changelog" && -r "$changelog" ]] || {
  printf '[x] 找不到可读的变更日志：%s\n' "$changelog" >&2
  exit 1
}

set +e
notes="$(
  awk -v ver="$ver" '
    BEGIN {
      prefix = "## v" ver
      plen = length(prefix)
      in_sec = 0
      found = 0
      started = 0
      blank_run = 0
      out = ""
    }
    {
      sub(/\r$/, "", $0)
      if (in_sec == 0) {
        if (substr($0, 1, plen) == prefix) {
          next_ch = substr($0, plen + 1, 1)
          if (next_ch == "" || next_ch ~ /[^0-9.]/) {
            in_sec = 1
            found = 1
          }
        }
        next
      }
      if (substr($0, 1, 3) == "## ") {
        in_sec = 2
        next
      }
      if (in_sec != 1) {
        next
      }
      if ($0 ~ /^[[:space:]]*$/) {
        if (started) blank_run++
        next
      }
      if (started) {
        while (blank_run > 0) {
          out = out "\n"
          blank_run--
        }
        out = out "\n" $0
      } else {
        started = 1
        out = $0
      }
    }
    END {
      if (!found) exit 2
      if (!started || out == "") exit 3
      printf "%s\n", out
    }
  ' "$changelog"
)"
rc=$?
set -e

case "$rc" in
  0)
    printf '%s\n' "$notes"
    ;;
  2)
    printf '[x] %s 中未找到 "## v%s" 章节。\n' "$changelog" "$ver" >&2
    exit 1
    ;;
  3)
    printf '[x] %s 中的 "## v%s" 章节内容为空。\n' "$changelog" "$ver" >&2
    exit 1
    ;;
  *)
    printf '[x] 解析 %s 失败（退出码 %d）。\n' "$changelog" "$rc" >&2
    exit "$rc"
    ;;
esac
