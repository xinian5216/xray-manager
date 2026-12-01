## 变更说明
<!-- 简述本 PR 的目的、核心改动与风险点 -->

## 发版与校验检查清单
- [ ] 已确保新增/修改脚本为 LF 换行（无 CRLF）并通过 `bash -n` 与 `shellcheck`
- [ ] 若改动功能、命令或配置逻辑，已补充或运行对应 `tests/*.sh` 与 `tests/smoke-configs.sh`
- [ ] 若调整文件职责、文档或 `lib/xray-manager-core.sh` 函数区间，已运行 `bash scripts/maintainer-map.sh --write-index && bash scripts/maintainer-map.sh --check`
- [ ] 若涉及功能发版：
  - [ ] 已同步更新 `VERSION`、`PROJECT_VERSION`、`CORE_VERSION`、`SCRIPT_VERSION`
  - [ ] 已在 `CHANGELOG.md` 新增 `## v<VERSION>` 章节（`Validate` 会通过 `scripts/extract-release-notes.sh` 校验）
  - [ ] 已更新用户文档并重新生成 `SHA256SUMS`（`bash scripts/refresh-checksums.sh`）
  - [ ] 合并进 `main` 且 `Validate` 绿灯后，确认 `.github/workflows/release.yml` 已自动创建对应 `v<VERSION>` Tag 与 GitHub Release
