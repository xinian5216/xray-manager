# Repository instructions

Single instruction file for humans and AIs. **First contact is a router, not a dump.**

`lib/xray-manager-core.sh` is large (thousands of lines); reading it whole is a context failure. See `docs/ai/INDEX.md` for exact generated file sizes. `README.md` and `CHANGELOG.md` are user-facing, not a code map.

## First contact (mandatory)

1. You already have this file. Do **not** open:
   - `lib/xray-manager-core.sh` without a line range
   - `README.md` unless the task is user-facing docs
   - `CHANGELOG.md` unless the task is a release note
   - `tests/smoke-configs.sh` in full unless you are editing it
2. Route the task:
   ```bash
   bash scripts/maintainer-map.sh --ai "<task or error text>"
   ```
   If you cannot run commands, open `docs/ai/INDEX.md` and grep `docs/ai/core-symbols.tsv`.
3. Read **only** the returned `file:start-end` slices. Cap about 500 lines of Core per turn. Area `inbound-transport` is ~3500 lines — always narrow by protocol or function first.
4. After editing, run the tests listed by `--ai`, then `bash scripts/maintainer-map.sh --check`. If functions or MAP rows moved, regenerate with `bash scripts/maintainer-map.sh --write-index`.

## Source boundaries

- `xray-manager.sh`: installed launcher, version display, GitHub-only self-update, `--rollback`, and safe `--uninstall`.
- `lib/xray-manager-core.sh`: interactive runtime and Xray configuration/service management.
- `install.sh`, `offline-install.sh`: GitHub bootstrap and fully offline bootstrap paths.
- `scripts/verify-xray-asset.sh`: upstream Xray Release asset/digest verification used by the GitHub install path.
- `scripts/extract-release-notes.sh`, `.github/workflows/release.yml`: release-note extraction and automated `v<VERSION>` GitHub Release creation on `main`.
- `tests/`: executable regression coverage. Core tests source the Core and override paths/service functions.
- `docs/ai/`: generated first-contact index. Do not hand-edit; regenerate with `--write-index`.

Keep Core as a single distributable file unless the same change also updates all installers, updater paths, offline packaging, checksums, and tests to install modules atomically.

## Non-negotiable invariants

- Test complete Xray configuration before replacing live files; back up before replacement and roll back if restart fails.
- Preserve `20_outbound_<tag>_tail.json`, the managed `30_routing.json`, routing-conflict refusal, and final-default-rule ordering.
- Preserve double confirmation, backup, and pre-switch validation for existing configuration migration.
- Never default to changing the host default route or publicly exposing unauthenticated SOCKS/HTTP/Stats/Subscription listeners (`05_stats_api.json` binds strictly to `127.0.0.1`; subscription export outputs to stdout or mode `600` local files only).
- Do not treat DNS64 as NAT64 and do not automatically enable WARP on IPv6-only hosts.
- Never persist or print the GitHub PAT, Cloudflare DNS-01 Token (`CF_Token`), or other API credentials; keep them out of the repository, configs, logs, URLs, backups, and any third-party mirror.
- Public installs and self-updates must work anonymously; never make a token a prerequisite, and only send a GitHub PAT to `api.github.com`.
- `XRAY_VERSION` is only the CI Xray Core test baseline; it must not restrict the version a GitHub user selects.
- WireGuard client private keys stay in root-only `${STATE_DIR}/wireguard/<tag>/` and mode `600` backups; `${STATE_DIR}/user-limits.json` stays root-only mode `600`; never print the server private key or invent a client private key for a public-key-only peer.
- Auto-pruning backups must never delete `pre-migration-*` or `xray-core-*` snapshots; chain outbounds (`dialerProxy`) must reject self-loops, multi-hop cycles, and `block`.
- `--uninstall` must keep critical OS path guards and never delete SSH rules, user-managed UFW rules, unmanaged BBR sysctl files, `/root/.acme.sh`, or OS packages.

## Required validation

- Always preserve LF line endings (`git config core.autocrlf false`); CRLF breaks `SHA256SUMS` and Linux CI.
- Bash changes: `bash -n` and `shellcheck` for the changed scripts.
- Core configuration changes: add/update `tests/smoke-configs.sh` and run it with the pinned Xray binary/assets.
- Bootstrap/migration/update/uninstall/outbound changes: run the matching standalone tests under `tests/`.
- Responsibility/path/function-cluster/doc-size changes: `bash scripts/maintainer-map.sh --write-index && bash scripts/maintainer-map.sh --check` and `bash tests/maintainer-map.sh`.
- Functional releases: bump `VERSION`, `PROJECT_VERSION`, `CORE_VERSION`, and `SCRIPT_VERSION`; add a matching `## v<VERSION>` section to `CHANGELOG.md` (checked by `scripts/extract-release-notes.sh`); update user docs; run `scripts/refresh-checksums.sh`; and verify after merging to `main` (and passing `Validate`) that `.github/workflows/release.yml` published Tag + GitHub Release `v<VERSION>`. Always distinguish PR open, merged, and released in status reports.

Do not add load-time side effects to `lib/xray-manager-core.sh`; tests source it directly.
