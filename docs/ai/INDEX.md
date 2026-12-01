# AI index (generated)

Do not hand-edit. Regenerate with `bash scripts/maintainer-map.sh --write-index`.
First contact: read [AGENTS.md](../../AGENTS.md), then this file or `--ai`. Never open `lib/xray-manager-core.sh` in full.

## File budget

| file | bytes | lines | first contact |
| --- | ---: | ---: | --- |
| AGENTS.md | 4921 | 57 | always |
| docs/ai/INDEX.md | generated | generated | always |
| docs/ai/core-symbols.tsv | generated | generated | grep function names |
| lib/xray-manager-core.sh | 322015 | 9448 | **never whole** — slices only |
| xray-manager.sh | 31625 | 987 | launcher/self-update only |
| README.md | 30241 | 561 | user-doc edits only |
| CHANGELOG.md | 27813 | 318 | release notes only |
| tests/smoke-configs.sh | 18999 | 511 | config-generation tests |

Cap: about 500 lines of Core per turn. Prefer `bash scripts/maintainer-map.sh --ai "<task>"`.

## Areas

| area | core slice | lines | tests | when |
| --- | --- | ---: | --- | --- |
| `launcher` | xray-manager.sh:44-987 | 944 | tests/bootstrap-install.sh,tests/manager-menu-update.sh,tests/version-lock.sh,tests/atomic-release.sh,tests/uninstall.sh | launcher / 启动器 / 自更新 / self-update / 菜单更新 / 版本 / 降级 / downgrade |
| `install-migrate` | lib/xray-manager-core.sh:628-1552 | 925 | tests/bootstrap-install.sh,tests/offline-install.sh,tests/config-migration.sh,tests/smoke-configs.sh | 安装 / 依赖 / dependency / jq / 修复 / 迁移 / migration / systemd |
| `network-ipv6` | lib/xray-manager-core.sh:190-627 | 438 | tests/offline-install.sh | 网络 / ipv4 / ipv6 / only-v6 / NAT64 / DNS64 / 下载代理 / proxy |
| `inbound-transport` | lib/xray-manager-core.sh:1859-5322 | 3464 | tests/inbound-management.sh,tests/wireguard-management.sh,tests/smoke-configs.sh,tests/manager-menu-update.sh,tests/ops-hardening.sh | 入站 / inbound / 详情 / detail / 编号 / index / 诊断 / diagnose |
| `outbound` | lib/xray-manager-core.sh:5323-6972 | 1650 | tests/wireguard-management.sh,tests/smoke-configs.sh,tests/chain-outbounds.sh | 出站 / outbound / freedom / socks / http / shadowsocks / wireguard / warp |
| `routing` | lib/xray-manager-core.sh:6991-7481 | 491 | tests/smoke-configs.sh | 路由 / routing / 分流 / rule / geosite / geoip / CIDR / 默认出口 |
| `port-forward` | lib/xray-manager-core.sh:9304-9364 | 61 | tests/smoke-configs.sh | 端口转发 / forwarding / forward / TCP / UDP / 监听 / 目标端口 |
| `config-safety` | lib/xray-manager-core.sh:1553-1809,lib/xray-manager-core.sh:8521-8854 | 591 | tests/smoke-configs.sh,tests/config-migration.sh,tests/backup-restore.sh,tests/ops-hardening.sh | 配置 / 写入 / 回滚 / backup / restore / test / config / conf.d |
| `xray-geodata` | lib/xray-manager-core.sh:7482-8359 | 878 | tests/xray-version-select.sh,tests/xray-asset-integrity.sh,tests/smoke-configs.sh | Xray-core / core / geodata / geoip / geosite / 更新 / release / digest |
| `firewall-bbr` | lib/xray-manager-core.sh:8360-8520 | 161 | tests/inbound-management.sh,tests/smoke-configs.sh | UFW / 防火墙 / SSH / BBR / sysctl / 端口放行 / 规则清理 |
| `release` | — | 0 | scripts/maintainer-map.sh,.github/workflows/shellcheck.yml,.github/workflows/release.yml,tests/xray-asset-integrity.sh,tests/maintainer-map.sh | 发版 / version / checksum / SHA256 / changelog / release / 打包 / 清单 |
| `ci-tests` | — | 0 | tests/inbound-management.sh,tests/maintainer-map.sh,tests/bootstrap-install.sh,tests/offline-install.sh,tests/config-migration.sh,tests/backup-restore.sh,tests/version-lock.sh,tests/manager-menu-update.sh,tests/atomic-release.sh,tests/xray-version-select.sh,tests/xray-asset-integrity.sh,tests/ops-hardening.sh,tests/chain-outbounds.sh,tests/uninstall.sh | CI / Actions / ShellCheck / test / smoke / 测试失败 / workflow |

## How to slice

```bash
bash scripts/maintainer-map.sh --ai "SS2022 用户"
grep -i shadowsocks docs/ai/core-symbols.tsv
sed -n '2565,2628p' lib/xray-manager-core.sh
```

If the cluster is larger than 500 lines (`inbound-transport` is ~3000), do not read the cluster. Grep the TSV or pass a protocol/function keyword to `--ai`.

