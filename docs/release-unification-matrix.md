# XConnect 五平台统一构建与发布治理矩阵

本文档是 `ai-workspace-xstream/xconnect-app` 在 **Windows、macOS、Linux、iOS、Android** 五大平台及所有分发渠道上的权威构建、打包、版本映射、变体登记、防篡改门禁与发布验收规范。

---

## 1. 核心原则与唯一发布事实源（`release-manifest.json`）

1. **同一提交 × 同一版本 × 唯一发布清单**：每次发布运行由单一权威工作流 `.github/workflows/build-and-release.yml` 产出唯一的 `release-manifest.json`（`schemaVersion: 1`），锁定：
   - **代码与版本身份**：`gitCommitSha`（40 位完整 SHA）、`gitRef`、`releaseTag`、`releaseChannel`、`formalRelease`、`appVersion`、`buildNumber`（来自 `pubspec.yaml` 的 `X.Y.Z+BUILD`）。
   - **五平台版本号映射**：`platformVersionMap` 显式锁定 Windows EXE/MSI/MSIX、macOS、iOS、Linux DEB/RPM 与 Android 的派生版本号。
   - **依赖锁与工具链**：`dependencyLocks` 记录 `pubspec.yaml`、`pubspec.lock`、`go_core/go.mod`、`go_core/go.sum`、`ios/Podfile.lock`、`macos/Podfile.lock` 的 SHA-256 及 `libXray` 子模块固定 gitlink SHA；`toolchain` 记录 `FLUTTER_VERSION`、`GO_VERSION` 与 runner 基线。
   - **上游不可变产物与渠道成品溯源**：`upstreamBundles` 记录每个 `platform × arch × variant` 唯一一次编译的 `buildRunId`、签名/打包前文件清单与 `bundleSha256`；`artifacts` 记录每个渠道成品的 `buildRunId`、`upstreamBundleId`、`channel`、`format`、`sha256`、`size`、`allowedDiffs` 与 `verificationStatus`。
2. **正式版本不可变（Fail-Closed）**：
   - 任何正式版本 tag（`v*` / `channel=stable`）一经发布，禁止静默覆盖或替换已发布成品（`scripts/ci/github_release_upload.sh` 阻止 `--clobber`，`scripts/ci/release_manifest.py` 与 `scripts/ci/build_release_matrix.py` 校验远端已发布清单/矩阵）。
   - 不同 Git 提交禁止复用同一正式版本号或 tag；需修复时必须递增 `pubspec.yaml` 中的 `+BUILD`（或版本号）并切新 tag。
3. **同平台 × 同架构/ABI × 同变体只编译一次**：
   - 每个 `platform × arch × variant` 仅编译一次运行时核心与主程序，产出不可变上游运行包（immutable runtime bundle / `.app` / `.xcarchive` / `.aab`）及打包前清单 `payload-manifest-*.json`。
   - 该变体下所有分发格式必须基于该同一不可变上游运行包进行封装，不得在另一条工作流或打包脚本中二次编译。
   - 若渠道存在功能、权限/沙盒、计费（IAP）或包身份差异，必须显式登记为独立变体（`variant`），单独记录原因并独立验收。

---

## 2. 独立编译清理与收敛审计对照表

| 维度 / 平台 | 收敛前现状（独立编译 / 污染 / 漂移） | 收敛后单一编译与共享打包流水线 | 关键实现入口 |
| --- | --- | --- | --- |
| **跨工作流发布触发** | `build-and-release.yml` 与 `xconnect-multi-platform-release.yaml` 同时监听 `release/v*`、`v*` tag、`pull_request` 和 `schedule`，同一 tag 触发两套全平台独立编译并竞争 `gh release upload --clobber` 静默覆盖正式发布；后者还缺少 `ref:` 检出和镜像同步。 | `build-and-release.yml` 为唯一权威发布流水线并暴露 `workflow_call`；`xconnect-multi-platform-release.yaml` 移除重复的 `push`/`pull_request`/`schedule` 触发，仅保留 `repository_dispatch (xconnect-release)` 与 `workflow_dispatch` 并直接委托给 `build-and-release.yml`。 | `.github/workflows/build-and-release.yml`、`.github/workflows/xconnect-multi-platform-release.yaml` |
| **Windows (x64)** | 1) `windows-store-msix.yml` + `package_windows_msix.ps1` 在独立工作流中从零重编译 Flutter + Go 核心，且未进入正式发布矩阵。<br>2) `build_matrix_artifacts.sh` 直接在 `build/windows/x64/runner/Release/` 内顺序生成 ZIP/EXE/MSI，导致 `xconnect-windows.zip` 被误打入 `.msi`。 | 1) `prepare_windows_runtime.ps1` 仅编译一次 Go core/bridge + Flutter，校验并冻结不可变运行目录 `build/windows/x64/runtime-bundle/windows-x64-standard` 与 `payload-manifest-*.json`。<br>2) ZIP、Portable EXE、MSI、**Store MSIX** 全部通过 `-RuntimeBundleDir` 共享该同一不可变运行目录打包并进入同一 `build-windows-x64` 产物与 `release-manifest.json`。<br>3) `windows-store-msix.yml` 仅作为 PR / 手动验证工作流，复用同一两段式契约且永不发布。 | `build_scripts/prepare_windows_runtime.ps1`、`build_scripts/package_windows_{bundle,single_file,msi,msix}.ps1`、`scripts/ci/build_matrix_artifacts.sh`、`.github/workflows/windows-store-msix.yml` |
| **macOS (arm64 / x64)** | CI DMG 与 `scripts/release-testflight.sh` 各自独立编译；`release-testflight.sh` 引用不存在的 `build_macos_xray_from_vendor.sh` 且同时跑 `flutter build macos` 与 `xcodebuild archive`；无同源 ZIP/PKG 打包与 `PacketTunnel.appex` 自动核验。 | 1) Direct 变体（`macos-<arch>-direct`）：编译 `xconnect.app` 一次，由 `package_macos_artifacts.sh` 从同一不可变 `.app` 导出 DMG、ZIP 与直装 PKG，并运行 `verify_macos_release.sh`。<br>2) Store 变体（`macos-<arch>-appstore`）：`release-testflight.sh` 使用 `flutter build macos --config-only` + 单次 `xcodebuild archive`，排除 `runtime-tools/xconnect-mcp/`，TestFlight 与 Mac App Store 共享同一上传构建。 | `build_scripts/package_macos_artifacts.sh`、`build_scripts/verify_macos_release.sh`、`scripts/release-testflight.sh`、`Makefile` |
| **Linux (x64)** | 1) `package_linux_bundle.sh` 将 `.tar.gz` / `.zip` 移回 `bundle/`，随后 `package_linux_native_packages.sh` 把它们一并打入 `.deb` / `.rpm`。<br>2) AppImage 遗漏 `data/`（`flutter_assets` 与 `icudtl.dat`）。<br>3) 本地 `package_linux_{deb,rpm}.sh` 与 CI `package_linux_native_packages.sh` 逻辑和 `nfpm` 版本分裂。 | `prepare_linux_runtime.sh` 编译一次 Go bridge + Flutter 并冻结 `build/linux/x64/release/runtime-bundle/<variant>`，同时在 manifest 中显式记录 OS/glibc 基线（`ubuntu-22.04`）；`package_linux_bundle.sh`（补齐 AppImage `data/`）与统一后的 `package_linux_native_packages.sh`（固定 `nfpm v2.43.3`，`package_linux_{deb,rpm}.sh` 委托到此）均从该同一不可变目录打包。 | `build_scripts/prepare_linux_runtime.sh`、`build_scripts/package_linux_{bundle,native_packages,deb,rpm}.sh` |
| **iOS (arm64)** | CI 无签名包与 `release-testflight.sh` 分别编译，且 `build_ios_xray.sh` 在脚本和 Xcode Phase 重复编译两次；不支持从同一 `.xcarchive` 导出多种分发包；缺少主 App 与 `PacketTunnel.appex` 一致性核验。 | `build_ios_xray.sh` 通过 `.libxray.fingerprint` + `XCONNECT_IOS_XRAY_REUSE=1` 消除重复编译；`build_ios_ipa.sh` 支持单次 `.xcarchive` 多格式导出（`--export-only` / `--extra-export-methods`），TestFlight 晋级 App Store 复用同一上传构建；无签名 CI 变体显式分离为 `ios-arm64-sideload-unsigned`；`verify_ios_release.sh` 校验主 App 与 `PacketTunnel.appex` 版本、buildNumber、Bundle ID 与 entitlements。 | `build_scripts/build_ios_xray.sh`、`build_scripts/build_ios_ipa.sh`、`build_scripts/verify_ios_release.sh`、`scripts/release-testflight.sh` |
| **Android (universal)** | `build_android_apk.sh` 跑两次完整 Flutter/Gradle 发布构建（APK + AAB），无 `bundletool` 同源派生，CI 未执行 `verify_android_release.sh`；`setup_platform_deps.sh` 用 `GITHUB_RUN_NUMBER` 覆盖 `flutter.versionCode` 导致 CI 与本地 `pubspec.yaml` 漂移。 | 1) `setup_platform_deps.sh` 修正为严格读取 `pubspec.yaml` `+BUILD`。<br>2) `build_android_xray.sh` 单次编译 3 ABI 原生核心；`build_android_apk.sh` 单次构建 Play AAB，存在 `bundletool` 时从同一 AAB 直接派生通用测试 APK（`bundletool-test`）与直装 APK（`github-direct`，支持独立直装签名），缺失 `bundletool` 时仅在 `auto` 模式共享原生核心并强制 `.so` / `flutter_assets` 字节级一致。<br>3) `verify_android_release.sh` 强制校验 3 ABI、5 个核心 `.so`、`versionCode`/`versionName`、`foregroundServiceType="systemExempted"` 与签名边界。 | `scripts/ci/setup_platform_deps.sh`、`build_scripts/build_android_xray.sh`、`build_scripts/build_android_apk.sh`、`build_scripts/verify_android_release.sh` |

---

## 3. 五平台完整分发矩阵

> 版本基线示例：`pubspec.yaml` 声明 `version: X.Y.Z+BUILD`（当前仓库基线为 `1.1.5+29`）。

| 平台 | Arch / ABI | 变体（Variant） | 上游不可变产物（Single Compile） | 覆盖分发渠道与格式 | 版本号 / BuildNumber 映射 | 已登记合法差异（Allowed Diffs） | 验收轨道 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Windows** | `x64` | `windows-x64-standard` | `build/windows/x64/runtime-bundle/windows-x64-standard`（含 `xconnect.exe`、`flutter_windows.dll`、`libgo_native_bridge.dll`、`bin/xconnect-core.exe`、`wintun.dll`、`bin/wintun.dll`、VC CRT、`data/app.so`、`data/icudtl.dat`、`data/flutter_assets/**`） | `github-direct`: `zip` (`xconnect-windows.zip`), `exe` (`xconnect-windows-portable.exe`), `msi` (`xconnect-windows.msi`)<br>`microsoft-store`: `msix` (`xconnect-store-x64-<ver>.msix`)<br>`local-msix`: 本地测试 `msix` | EXE: `X,Y,Z,BUILD` (`1.1.5+29`)<br>MSI `ProductVersion`: `X.Y.BUILD` (`1.1.29`, `X,Y<=255`, `BUILD<=65535`)<br>Store MSIX: `X.Y.BUILD.0` (`1.1.29.0`)<br>Local MSIX: `X.Y.Z.BUILD` (`1.1.5.29`) | `outer-wrapper`（ZIP/WiX MSI/MSIX 外壳）、`portable-launcher`（Go SFX `xconnect_runtime.exe` 重命名）、`store-metadata`（`AppxManifest.xml`, `Images/**`, `resources*.pri`, `AppxBlockMap.xml`, `[Content_Types].xml`, Partner Center Identity/Publisher）、`signature`（Authenticode / `AppxSignature.p7x`；Store 包须未签名由微软重签） | GitHub Release / OSS & R2 镜像 + Microsoft Store Partner Center 提交轨道 |
| **Windows** | `x64` | `windows-x64-store`（预留） | 独立编译的 Store 专属运行目录（仅在未来 Store 版功能/权限/计费与标准版分化时启用） | `microsoft-store`: `msix`（禁止 `github-direct`） | Store MSIX: `X.Y.BUILD.0` | `outer-wrapper`、`store-metadata`、`signature` | 必须独立完成 Microsoft Store 沙盒与功能验收 |
| **macOS** | `arm64` / `x64` | `macos-arm64-direct` / `macos-x64-direct` | `build/macos/Build/Products/Release/xconnect.app`（含 `Contents/MacOS/xconnect`、`libxray_bridge.dylib`、`PlugIns/PacketTunnel.appex`、`runtime-tools/xconnect-mcp/`） | `github-direct`: `dmg` (`xconnect.dmg` / `xconnect-macos-x64.dmg`), `zip` (`xconnect-macos-<arch>.zip`), `pkg` (`xconnect-macos-<arch>.pkg`) | `CFBundleShortVersionString = X.Y.Z` (`1.1.5`)<br>`CFBundleVersion = BUILD` (`29`)<br>主 App 与 `PacketTunnel.appex` 必须严格一致 | `outer-wrapper`（DMG/ZIP/PKG 外壳与 `__MACOSX` 元数据）、`signature`（Developer ID `_CodeSignature`、公证票据） | GitHub Release / OSS & R2 镜像（当前 CI 发布矩阵为 `arm64`） |
| **macOS** | `arm64` / `x64` | `macos-arm64-appstore` / `macos-x64-appstore` | `Runner.xcarchive/Products/Applications/xconnect.app`（`XCONNECT_APPLE_IAP_ENABLED=true`，无 `runtime-tools/xconnect-mcp/`） | `testflight` & `app-store`: 同一已上传 `.pkg` 构建 | 同上（主 App 与 `PacketTunnel.appex` 一致） | `outer-wrapper`、`signature`、`store-metadata`（`embedded.provisionprofile`、MAS 签名/entitlements）、`apple-archive-symbols` | TestFlight 内部/外部测试 -> 同一构建直接晋级 Mac App Store |
| **Linux** | `x64`（`ubuntu-22.04` glibc 基线） | `linux-x64-glibc-ubuntu2204` | `build/linux/x64/release/runtime-bundle/linux-x64-glibc-ubuntu2204`（含 `xconnect`、`lib/libgo_native_bridge.so`、`libflutter_linux_gtk.so`、`libapp.so`、`data/icudtl.dat`、`data/flutter_assets/**`；manifest 记录 OS/glibc 版本） | `github-direct`: `deb` (`xconnect-linux-amd64.deb`), `rpm` (`xconnect-linux-x86_64.rpm`), `appimage` (`xconnect-linux.AppImage`), `tar.gz` (`xconnect-linux-x64.tar.gz`), `zip` (`xconnect-linux.zip`) | DEB/RPM `version = X.Y.Z` (`1.1.5`)、`release = BUILD` (`29`) | `outer-wrapper`、`linux-desktop-integration`（`/usr/bin/xconnect`、`.desktop`、图标、`/usr/libexec/xconnect/xconnect-net-helper`、Polkit policy、`/etc/ld.so.conf.d/xconnect.conf`、`postinstall` `setcap cap_net_admin,cap_net_raw+ep`、AppImage `AppRun` 与 `linuxdeploy` 系统库） | GitHub Release / OSS & R2 镜像（DEB/RPM 系统隧道验收；AppImage/TAR.GZ/ZIP 便携基线验收） |
| **iOS** | `arm64` | `ios-arm64-appstore` | 签名 `Runner.xcarchive`（`Runner.app` + `PlugIns/PacketTunnel.appex` 静态链接 `libxray.a`） | `testflight` & `app-store`: 同一上传构建（禁止晋级重编译）；同 entitlements 下可从同一 `.xcarchive` 导出 `sideload`/ad-hoc IPA | `CFBundleShortVersionString = X.Y.Z` (`1.1.5`)<br>`CFBundleVersion = BUILD` (`29`)<br>主 App 与 `PacketTunnel.appex` 必须一致 | `outer-wrapper`、`signature`（`_CodeSignature/**`）、`store-metadata`（`embedded.mobileprovision`）、`apple-archive-symbols`（`SwiftSupport/`、`Symbols/`、`BCSymbolMaps/`） | TestFlight -> 同一构建晋级 App Store |
| **iOS** | `arm64` | `ios-arm64-sideload-unsigned` | 无签名 CI `build/ios/iphoneos/Runner.app`（`IOS_NO_CODESIGN=1`） | `sideload` / `github-direct`: `ipa` (`xconnect.ipa`), `app.zip` (`xconnect.app.zip`)（严禁用于 TestFlight / App Store） | 同上 | `outer-wrapper`（IPA `Payload/` 与 `.app.zip` 封装） | CI 打包验证 / 侧载重签通道（不可替代 App Store 验收） |
| **Android** | `universal` (`arm64-v8a`, `armeabi-v7a`, `x86_64`) | `android-universal-release` | 单次编译 `app-release.aab`（Vault Play 上传密钥签名，3 ABI `libgo_native_bridge.so` + Flutter AOT） | `google-play`: `aab` (`app-release.aab`)<br>`github-direct`: `apk` (`app-release.apk`)<br>`bundletool-test`: `apk` (`app-release-universal-test.apk`，由同一 AAB 派生；严禁视作 Play 实际下发包) | `versionName = X.Y.Z` (`1.1.5`)<br>`versionCode = BUILD` (`29`，严格来自 `pubspec.yaml`，非 `GITHUB_RUN_NUMBER`) | `signature`、`android-signing-metadata`（`META-INF/*`、APK Signature Scheme v2/v3；Play 商店最终由 Play App Signing 重签）、`android-bundle-container`（AAB `base/` 与 proto-XML vs APK 二进制 AXML / `resources.arsc` 容器转换；`.so` 与 `flutter_assets` 强制字节级一致）、`store-metadata` | Google Play 内部测试 -> 封闭测试 -> 正式发布；直装 APK 独立验证签名与安装 |
| **Android** | `universal` | `android-universal-debug-verify` | PR 调试签名 AAB/APK（不读取 Vault 生产密钥） | `bundletool-test` / `github-direct`（仅 PR 验证；严禁 `google-play` 或正式发布） | 同上 | 同上（调试签名仅限 PR 验证） | 仅 PR CI 校验，不可发布 |

---

## 4. 变体登记与边界规则（Variant Registry）

`scripts/ci/release_governance_spec.py` 中的 `VARIANT_REGISTRY` 是全部 11 个合法变体的唯一代码真相源，CI 门禁强制执行以下约束：

| Variant ID | 平台 / 架构 | 拆分理由 | 身份 / 权限 / 计费差异 | 允许渠道 | 禁止渠道 | 独立验收 |
| --- | --- | --- | --- | --- | --- | --- |
| `windows-x64-standard` | `windows` / `x64` | 单次编译共享于 ZIP / Portable EXE / MSI / Store MSIX | Store MSIX 仅在打包壳注入 Partner Center Identity/Publisher；运行时一致 | `github-direct`, `microsoft-store`, `local-msix` | `app-store`, `testflight`, `google-play`, `sideload`, `bundletool-test` | 必须 |
| `windows-x64-store` | `windows` / `x64` | 预留：未来若 Store 版与直装版出现功能/权限/计费分化时启用 | Store 专属权限/计费/身份边界 | `microsoft-store` | `github-direct`, `local-msix`, `app-store`, `testflight`, `google-play`, `sideload`, `bundletool-test` | 必须 |
| `macos-arm64-direct` | `macos` / `arm64` | Apple Silicon 直装分发（DMG/ZIP/PKG） | `XCONNECT_APPLE_IAP_ENABLED=false`，可含 `runtime-tools/xconnect-mcp/`，Developer ID 或 CI 无签名 | `github-direct` | `app-store`, `testflight`, `microsoft-store`, `google-play`, `sideload`, `bundletool-test` | 必须 |
| `macos-x64-direct` | `macos` / `x64` | Intel macOS 直装分发（DMG/ZIP/PKG） | 同上（Intel 架构） | `github-direct` | 同上 | 必须 |
| `macos-arm64-appstore` | `macos` / `arm64` | Apple Silicon TestFlight / Mac App Store 共享构建 | `XCONNECT_APPLE_IAP_ENABLED=true`，移除 `runtime-mcp`，MAS 签名/profile | `app-store`, `testflight` | `github-direct`, `microsoft-store`, `google-play`, `sideload`, `bundletool-test` | 必须 |
| `macos-x64-appstore` | `macos` / `x64` | Intel Mac App Store 共享构建 | 同上（Intel 架构） | `app-store`, `testflight` | 同上 | 必须 |
| `linux-x64-glibc-ubuntu2204` | `linux` / `x64` | `ubuntu-22.04` glibc 基线单次编译共享于 DEB/RPM/AppImage/TAR.GZ/ZIP | DEB/RPM 含 Polkit + `xconnect-net-helper` + `cap_net_admin,cap_net_raw` | `github-direct` | `microsoft-store`, `app-store`, `testflight`, `google-play`, `sideload`, `bundletool-test` | 必须 |
| `ios-arm64-appstore` | `ios` / `arm64` | 签名 `.xcarchive`，TestFlight 与 App Store 共享同一上传构建 | Apple Distribution 签名 + App Store provisioning + PacketTunnel NE | `app-store`, `testflight`, `sideload` | `microsoft-store`, `google-play`, `bundletool-test` | 必须 |
| `ios-arm64-sideload-unsigned` | `ios` / `arm64` | CI 无签名侧载构建（`IOS_NO_CODESIGN=1`） | 无签名，无 App Store provisioning | `sideload`, `github-direct` | `app-store`, `testflight`, `microsoft-store`, `google-play`, `bundletool-test` | 必须 |
| `android-universal-release` | `android` / `universal` | Vault 发布签名，单一 AAB + 同源 `bundletool`/直装 APK | Play App Signing 重签 AAB；直装/测试 APK 不可冒充 Play 下发包 | `google-play`, `github-direct`, `bundletool-test` | `microsoft-store`, `app-store`, `testflight`, `sideload` | 必须 |
| `android-universal-debug-verify` | `android` / `universal` | PR 验证调试签名构建（不访问 Vault 生产密钥） | Debug 证书签名，严禁上架 Google Play | `github-direct`, `bundletool-test` | `google-play`, `microsoft-store`, `app-store`, `testflight`, `sideload` | 仅 PR 验证 |

---

## 5. CI 自动化校验门禁与跨渠道分发一致性核对

### 5.1 发布前阻断门禁（`verify-release-provenance`）

在 `build-and-release.yml` 中，所有 `release`（GitHub Release 上传）与 `sync-release-matrix`（OSS/R2 镜像同步）作业均严格依赖 `verify-release-provenance`，以下任一条件直接失败阻断（Fail-Closed）：

1. **不同提交复用同一版本号/Tag**（`different_commit_same_version` / `different_commit_same_tag`）。
2. **静默替换已发布正式版本成品**（`silent_artifact_replacement` + `github_release_upload.sh` 阻断 `--clobber`）。
3. **混用不同工作流 Run ID 的产物**（`mixed_workflow_run`）。
4. **同一 `platform × arch × variant` 存在多个编译包**（`duplicate_compile_for_variant`）。
5. **缺失核心运行文件**（Windows `xconnect-core.exe` / `wintun.dll` / `libgo_native_bridge.dll` / VC CRT / `data/app.so`；macOS/iOS `PacketTunnel.appex` / `libxray_bridge.dylib`；Linux `libgo_native_bridge.so` / `data/icudtl.dat`；Android 3 ABI `.so` 与 `AndroidManifest.xml`）。
6. **产物目录污染**（如 ZIP 混入 MSI、TAR.GZ/ZIP 混入 DEB/RPM）。
7. **未登记的文件或哈希差异**（仅允许已登记的 `allowedDiffs` 类别，其余字节级变更直接阻断）。
8. **变体冒充或越界渠道**（如无签名 iOS 宣称 `app-store`、调试签名 Android 宣称 `google-play`、App Store macOS 夹带 `runtime-tools/xconnect-mcp/`、本地 `bundletool` APK 冒充 `google-play` 交付包）。

### 5.2 发布后跨渠道分发一致性核对（`verify_distribution_consistency.py`）

`sync-release-matrix` 在同步 Aliyun OSS（`cn-dl.svc.plus`）与 Cloudflare R2（`dl.svc.plus`）后，自动执行 `scripts/ci/verify_distribution_consistency.py`：

- 绝不以“上传命令返回 0”视为分发一致。
- 同时拉取 **GitHub Releases**、**官方下载站矩阵（`release-matrix.json`）**、**Global R2（`dl.svc.plus`）** 与 **CN OSS（`cn-dl.svc.plus`）** 的 `release-manifest.json` / `matrix.json` / `SHA256SUMS.txt`。
- **实际下载**各渠道二进制成品并流式计算字节大小与 SHA-256，与权威 `release-manifest.json` 逐一比对，生成 `distribution-consistency-report.json` 供审计归档。

### 5.3 PR 回归测试门禁

`.github/workflows/pull-request.yml` 的 `release-governance` 作业在每次 PR 自动执行：
- `bash ./scripts/ci/check_release_metadata.sh`
- `bash ./scripts/ci/check_windows_msi_script.sh`
- `python3 -B -m unittest -v scripts/ci/test_build_release_matrix.py scripts/ci/test_release_governance.py`
- 全部 CI / 构建脚本 `bash -n` 与 `.github/workflows/*.y*ml` YAML 语法校验。

---

## 6. 候选版本发布验收记录模板与本次执行记录

> 纪律声明：**凡未在真实目标设备、真实商店测试轨或真实线上镜像完成端到端执行的项目，必须如实标注为 `未验证`，严禁以静态检查或单元测试通过替代真实运行验收。**

### 6.1 本次治理改造验证记录（基线 `origin/main` `074023f` / 版本 `1.1.5+29`）

#### A. 自动化治理与脚本回归验证（本地可执行项）

| 检查项 | 执行命令 / 范围 | 结果 | 备注 |
| --- | --- | --- | --- |
| 发布治理与失败场景单测 | `python3 -B -m unittest -v scripts/ci/test_build_release_matrix.py scripts/ci/test_release_governance.py` | 待集成验收（由 `@manifest-eng` 与 `@verifier` 执行） | 覆盖同版本不同 commit、混用 run ID、核心文件缺失、嵌套压缩包污染、未登记差异、正式版本静默覆盖、变体冒充与镜像下载哈希不一致 |
| 发布命名与版本映射检查 | `bash ./scripts/ci/check_release_metadata.sh` | 待集成验收 | 校验 `pubspec.yaml` -> MSI / MSIX / Android `versionCode` 与 tag 规则 |
| Windows 打包脚本守卫 | `bash ./scripts/ci/check_windows_msi_script.sh` | 待集成验收 | 校验不可变运行目录参数、禁止重编译与防污染 |
| Shell / Workflow YAML 语法校验 | `bash -n scripts/ci/build_matrix_artifacts.sh` 与 PyYAML 全量解析 `.github/workflows/*.y*ml` | 已执行（见 PR 验证记录） | 仅代表语法与结构校验通过，不代表 GitHub runner 实跑通过 |
| Windows PowerShell 版本边界测试 | `./scripts/ci/check_windows_msi_version.ps1` | **未验证**（本地 macOS 宿主未安装 `pwsh`，需在 Windows CI runner 执行） | — |

#### B. 五平台候选版本实机与商店轨道验收记录表（通用模板 & 当前状态）

| 平台 | Variant | 渠道 / 测试轨 | 安装 / 升级 | 启动 | 系统 VPN 连接与授权（含拒绝重试） | 断开与系统网络恢复（路由/DNS） | 断后重连 | 商店测试轨（内测->晋级） | 实机 / 轨道结论 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **Windows x64** | `windows-x64-standard` | GitHub Direct (`ZIP` / `Portable EXE` / `MSI`) | `未验证` | `未验证` | `未验证`（Wintun + UAC 普通权限启动与拒绝重试） | `未验证`（默认路由、物理网卡 DNS、托盘退出与异常退出清理） | `未验证` | N/A | `未验证` |
| **Windows x64** | `windows-x64-standard` | Microsoft Store (`MSIX`) | `未验证` | `未验证` | `未验证` | `未验证` | `未验证` | `未验证`（Partner Center 提审/航班轨道） | `未验证` |
| **macOS arm64** | `macos-arm64-direct` | GitHub Direct (`DMG` / `ZIP` / `PKG`) | `未验证` | `未验证` | `未验证`（`NEPacketTunnelProvider` 授权与系统设置连接） | `未验证` | `未验证` | N/A | `未验证` |
| **macOS arm64** | `macos-arm64-appstore` | TestFlight -> Mac App Store (`PKG`) | `未验证` | `未验证` | `未验证`（含签名与沙盒权限核验） | `未验证` | `未验证` | `未验证`（TestFlight 同一构建晋级 MAS） | `未验证` |
| **Linux x64** | `linux-x64-glibc-ubuntu2204` | GitHub Direct (`DEB` / `RPM` / `AppImage` / `TAR.GZ` / `ZIP`) | `未验证` | `未验证`（X11 IceWM/KDE + Wayland GNOME） | `未验证`（Polkit + `cap_net_admin,cap_net_raw` + `xconnect-tun0`） | `未验证`（路由与 DNS 恢复） | `未验证` | N/A（PPA/OpenBuild 预留） | `未验证` |
| **iOS arm64** | `ios-arm64-appstore` | TestFlight -> App Store (`.xcarchive` 共享构建) | `未验证` | `未验证` | `未验证`（`PacketTunnel.appex` + IPv6/NAT64） | `未验证`（切后台/系统设置断开恢复） | `未验证` | `未验证`（TestFlight 同一构建晋级 App Store） | `未验证` |
| **iOS arm64** | `ios-arm64-sideload-unsigned` | CI 无签名侧载 (`IPA` / `app.zip`) | `未验证` | `未验证` | `未验证` | `未验证` | `未验证` | N/A（严禁上架） | `未验证` |
| **Android universal** | `android-universal-release` | Google Play (`AAB` 内部 -> 封闭 -> 正式) | `未验证` | `未验证` | `未验证`（`VpnService` + `systemExempted` 通知与拒绝重试） | `未验证`（应用内与系统设置断开清理） | `未验证` | `未验证`（Google Play 内部测试轨，Play App Signing 实际下发包） | `未验证` |
| **Android universal** | `android-universal-release` | GitHub Direct (`APK`) / `bundletool-test` | `未验证` | `未验证` | `未验证` | `未验证` | `未验证` | N/A（不可替代 Play 下发包验收） | `未验证` |

#### C. 跨渠道镜像与下载文件哈希一致性记录

| 渠道源 | 目标地址 | 清单 / 矩阵一致性 | 实际下载文件 SHA-256 & Size 校验 | 状态 |
| --- | --- | --- | --- | --- |
| GitHub Releases | `https://github.com/ai-workspace-xstream/xconnect-app/releases/tag/<tag>` | `未验证`（本次 PR 严禁触发真实发布） | `未验证` | `未验证` |
| 官网下载矩阵 / Global R2 | `https://dl.svc.plus/releases/xconnect/` | `未验证` | `未验证` | `未验证` |
| CN Aliyun OSS 镜像 | `https://cn-dl.svc.plus/releases/xconnect/` | `未验证` | `未验证` | `未验证` |
