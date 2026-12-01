# AI index (generated)

Do not hand-edit. Regenerate with `bash scripts/maintainer-map.sh --write-index`.
First contact: read [AGENTS.md](../../AGENTS.md), then this file or `--ai`. Never open `lib/xray-manager-core.sh` in full.

## File budget

| file | bytes | lines | first contact |
| --- | ---: | ---: | --- |
| AGENTS.md | 5122 | 57 | always |
| docs/ai/INDEX.md | generated | generated | always |
| docs/ai/core-symbols.tsv | generated | generated | grep function names |
| lib/xray-manager-core.sh | 408597 | 11977 | **never whole** — slices only |
| xray-manager.sh | 32755 | 1003 | launcher/self-update only |
| README.md | 31787 | 584 | user-doc edits only |
| CHANGELOG.md | 29904 | 329 | release notes only |
| tests/smoke-configs.sh | 21137 | 563 | config-generation tests |

Cap: about 500 lines of Core per turn. Prefer `bash scripts/maintainer-map.sh --ai "<task>"`.

## Areas

| area | core slice | lines | tests | when |
| --- | --- | ---: | --- | --- |
| `launcher` | xray-manager.sh:46-1003 | 958 | tests/bootstrap-install.sh,tests/manager-menu-update.sh,tests/version-lock.sh,tests/atomic-release.sh,tests/uninstall.sh | launcher / 启动器 / 自更新 / self-update / 菜单更新 / 版本 / 降级 / downgrade |
| `install-migrate` | lib/xray-manager-core.sh:628-1552 | 925 | tests/bootstrap-install.sh,tests/offline-install.sh,tests/config-migration.sh,tests/smoke-configs.sh | 安装 / 依赖 / dependency / jq / 修复 / 迁移 / migration / systemd |
| `network-ipv6` | lib/xray-manager-core.sh:190-627 | 438 | tests/offline-install.sh | 网络 / ipv4 / ipv6 / only-v6 / NAT64 / DNS64 / 下载代理 / proxy |
| `inbound-transport` | lib/xray-manager-core.sh:1859-5326 | 3468 | tests/inbound-management.sh,tests/wireguard-management.sh,tests/smoke-configs.sh,tests/manager-menu-update.sh,tests/ops-hardening.sh | 入站 / inbound / 详情 / detail / 编号 / index / 诊断 / diagnose |
| `outbound` | lib/xray-manager-core.sh:5327-6976 | 1650 | tests/wireguard-management.sh,tests/smoke-configs.sh,tests/chain-outbounds.sh | 出站 / outbound / freedom / socks / http / shadowsocks / wireguard / warp |
| `routing` | lib/xray-manager-core.sh:6995-7485 | 491 | tests/smoke-configs.sh | 路由 / routing / 分流 / rule / geosite / geoip / CIDR / 默认出口 |
| `port-forward` | lib/xray-manager-core.sh:11814-11874 | 61 | tests/smoke-configs.sh | 端口转发 / forwarding / forward / TCP / UDP / 监听 / 目标端口 |
| `config-safety` | lib/xray-manager-core.sh:1553-1809,lib/xray-manager-core.sh:8525-8858 | 591 | tests/smoke-configs.sh,tests/config-migration.sh,tests/backup-restore.sh,tests/ops-hardening.sh | 配置 / 写入 / 回滚 / backup / restore / test / config / conf.d |
| `xray-geodata` | lib/xray-manager-core.sh:7486-8363 | 878 | tests/xray-version-select.sh,tests/xray-asset-integrity.sh,tests/smoke-configs.sh | Xray-core / core / geodata / geoip / geosite / 更新 / release / digest |
| `firewall-bbr` | lib/xray-manager-core.sh:8364-8524 | 161 | tests/inbound-management.sh,tests/smoke-configs.sh | UFW / 防火墙 / SSH / BBR / sysctl / 端口放行 / 规则清理 |
| `release` | — | 0 | scripts/maintainer-map.sh,.github/workflows/shellcheck.yml,.github/workflows/release.yml,tests/xray-asset-integrity.sh,tests/maintainer-map.sh | 发版 / version / checksum / SHA256 / changelog / release / 打包 / 清单 |
| `stats-quota` | lib/xray-manager-core.sh:9209-10223 | 1015 | tests/stats-quota.sh,tests/smoke-configs.sh | 流量 / traffic / stats / api / 配额 / quota / 到期 / expire |
| `subscription` | lib/xray-manager-core.sh:10224-10852 | 629 | tests/sub-and-cli.sh | 订阅 / subscription / base64 / sing-box / mihomo / clash / export / 导出 |
| `cli` | lib/xray-manager-core.sh:10853-11710 | 858 | tests/sub-and-cli.sh | cli / 命令行 / non-interactive / json / status / inbound / user / stats |
| `ci-tests` | — | 0 | tests/inbound-management.sh,tests/maintainer-map.sh,tests/bootstrap-install.sh,tests/offline-install.sh,tests/config-migration.sh,tests/backup-restore.sh,tests/version-lock.sh,tests/manager-menu-update.sh,tests/atomic-release.sh,tests/xray-version-select.sh,tests/xray-asset-integrity.sh,tests/ops-hardening.sh,tests/chain-outbounds.sh,tests/uninstall.sh,tests/stats-quota.sh,tests/sub-and-cli.sh | CI / Actions / ShellCheck / test / smoke / 测试失败 / workflow |

## How to slice

```bash
bash scripts/maintainer-map.sh --ai "SS2022 用户"
grep -i shadowsocks docs/ai/core-symbols.tsv
sed -n '2565,2628p' lib/xray-manager-core.sh
```

If the cluster is larger than 500 lines (`inbound-transport` is ~3000), do not read the cluster. Grep the TSV or pass a protocol/function keyword to `--ai`.

