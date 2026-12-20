# 构建与发布触发规则

## 权威发布工作流与触发分离

- **唯一权威发布入口**：`.github/workflows/build-and-release.yml` 在 `main`、`release/v*` 分支和 `v*` tag 推送时运行；针对 `main` 的 PR 在相关源码、脚本、依赖锁或工作流变更时运行构建与溯源验证；也支持 `workflow_dispatch` 与 `workflow_call` 指定 `release_ref` 和 `release_tag`。每周日 `schedule` 定时任务仅用于清理旧日构建 tag。
- **外部派发入口**：`.github/workflows/xconnect-multi-platform-release.yaml` 不再监听 `push`、`pull_request` 或 `schedule`，仅保留 `repository_dispatch (xconnect-release)` 与 `workflow_dispatch`，并直接调用可复用工作流 `build-and-release.yml`，彻底消除同一 tag 重复编译及并发覆盖 GitHub Release 的问题。
- **Windows Store MSIX 验证工作流**：`.github/workflows/windows-store-msix.yml` 仅用于 PR 与手动验证（永不发布或覆盖正式产物），与 `build-and-release.yml` 共用同一两段式不可变运行目录契约（`prepare_windows_runtime.ps1` -> `package_windows_msix.ps1 -RuntimeBundleDir`）。正式发布的 Store MSIX 始终在 `build-and-release.yml` 的 `build-windows-x64` 作业中与 ZIP、Portable EXE、MSI 从同一不可变运行目录打包。
- **PR 治理门禁**：`.github/workflows/pull-request.yml` 的 `release-governance` 作业运行 `check_release_metadata.sh`、`check_windows_msi_script.sh`、`test_build_release_matrix.py`、`test_release_governance.py` 及脚本/Workflow 语法校验。

## 平台矩阵、单次编译与发布门禁

- 正式发布构建 Linux x64、Windows x64、macOS Apple Silicon (`arm64`)、iOS arm64 和 Android universal；当前发布矩阵不包含 macOS x64。完整五平台变体、版本映射与差异白名单见 [五平台统一构建与发布治理矩阵](release-unification-matrix.md)。
- 每个 `platform × arch × variant` 仅编译一次运行时并输出不可变上游包与 `payload-manifest-*.json`，同变体全部格式共享该上游包打包，并由 `verify-release-provenance` 作业生成唯一 `release-manifest.json` 与执行发布前阻断校验（不同提交同版本、混用 run ID、缺核心文件、未登记差异、正式版本静默覆盖均 fail-closed 阻断）。
- 正式 tag（`v*` / `stable`）不可静默覆盖已发布资产；需要修复时必须递增 `pubspec.yaml` 版本/构建号并切新 tag。
- Android 正式构建须读取 `kv/data/prod/services/xconnect/android/play` 的发布签名，`versionCode` 严格取自 `pubspec.yaml` `+BUILD`（PR 验证使用调试签名变体 `android-universal-debug-verify` 且严禁流向 Play）。
- 发布矩阵须同步到 Aliyun OSS (`cn-dl.svc.plus`) 与 Cloudflare R2 (`dl.svc.plus`)，并在同步后执行 `scripts/ci/verify_distribution_consistency.py` 实测下载文件 SHA-256 与大小，确保 GitHub Releases、官网下载矩阵与双镜像完全一致；密钥缺失或一致性校验失败时发布失败。
