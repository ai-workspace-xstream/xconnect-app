# Windows 构建指南

本文档说明如何在 Windows 平台编译 XConnect 所需的 `libgo_native_bridge.dll` 动态库并构建桌面应用。

## 1. 安装依赖

1. 安装 [Go](https://go.dev/dl/) 1.20+，并确保 `go` 在 `PATH` 中。
2. 安装 [Flutter](https://docs.flutter.dev/get-started/install/windows) SDK。
3. 安装 MinGW-w64，并确保 `x86_64-w64-mingw32-gcc` 在 `PATH` 中。

## 2. 编译 Go 共享库

在项目根目录执行：

```bash
bash build_scripts/build_windows.sh
```

该脚本会将 `go_core` 编译为 `bindings/libgo_native_bridge.dll`，供 Dart FFI 通过 `DynamicLibrary.open` 加载。

APP 集成使用仓库锁定的 `libXray` submodule，不需要额外的 Xray core submodule。

如果你在排查 `go build` 相关问题，也可以进入 `go_core/` 目录单独执行构建命令并检查 `CGO_ENABLED`、`CC` 和 MinGW 工具链是否正确。

Windows System Tunnel 使用名为 `XConnect` 的 Wintun 接口。应用仅在 Xray
运行、该接口已启动且 Windows 默认路由已指向该接口后报告隧道已连接；这可将
引擎启动失败、接口创建失败和路由未生效区分开来。

## 3. 构建 Flutter 桌面应用

推荐直接执行：

```bash
make build-windows-x64
```

`build-windows-x64` 目标会先运行 `build_scripts/build_windows.sh`，再执行 `flutter build windows --release`。同时，Windows 的 CMake 安装步骤会把 `bindings/libgo_native_bridge.dll` 一并复制到 `build/windows/x64/runner/Release/`，避免生成缺少核心 bridge DLL 的安装目录。

如果你只想手动执行 Flutter 构建，也可以运行：

```bash
flutter clean
flutter pub get
flutter build windows
```

前提是你已经先生成了 `bindings/libgo_native_bridge.dll`。如果 DLL 缺失，CMake 会直接报错并停止构建。

## 4. Release Packaging（单次编译 + 不可变共享运行目录）

Windows x64 遵循“同一变体只编译一次”原则（详见 [五平台统一构建与发布治理矩阵](release-unification-matrix.md)）。先编译并冻结不可变运行目录及打包前清单 `payload-manifest-windows-x64-windows-x64-standard.json`：

```powershell
./build_scripts/prepare_windows_runtime.ps1 `
    -RuntimeBundleDir build/windows/x64/runtime-bundle/windows-x64-standard `
    -PayloadManifestPath build/windows/x64/payload-manifest-windows-x64-windows-x64-standard.json
```

该步骤会编译 Go core (`bin/xconnect-core.exe`)、Go bridge (`libgo_native_bridge.dll`) 与 Flutter Windows Release，补齐 Visual Studio Build Tools 的 VC Runtime（`msvcp140.dll`、`vcruntime140.dll`、`vcruntime140_1.dll`）以及官方校验过 SHA-256 的 Wintun 0.14.1（`wintun.dll` 与 `bin/wintun.dll`），拒绝目录中混入 `.zip`/`.msi`/`.msix` 等外部成品，并输出不可变运行目录与文件清单。

随后所有 Windows 渠道均从该同一不可变运行目录打包（打包前后校验目录哈希未被篡改，并生成 `*.provenance.json`）：

```powershell
# 1. ZIP -> build/windows/x64/packages/xconnect-windows.zip
./build_scripts/package_windows_bundle.ps1 `
    -RuntimeBundleDir build/windows/x64/runtime-bundle/windows-x64-standard `
    -PayloadManifestPath build/windows/x64/payload-manifest-windows-x64-windows-x64-standard.json
```

## 5. 单文件 Windows Launcher

基于同一不可变运行目录生成单文件分发包 `build/windows/x64/portable/xconnect-windows-portable.exe`：

```powershell
./build_scripts/package_windows_single_file.ps1 `
    -RuntimeBundleDir build/windows/x64/runtime-bundle/windows-x64-standard `
    -PayloadManifestPath build/windows/x64/payload-manifest-windows-x64-windows-x64-standard.json
```

这个文件是一个 **self-extract launcher**：它会把不可变运行目录中的 Flutter Windows 运行时、`flutter_windows.dll`、`data/`、插件 DLL、`bin/xconnect-core.exe`、`wintun.dll` 与 `libgo_native_bridge.dll` 一起嵌入到单个外层可执行文件中，启动时自动解压到用户缓存目录后再拉起内层运行时（内层主程序重命名为 `xconnect_runtime.exe` 属于已登记的 `portable-launcher` 差异）。

> 说明：基于当前 Flutter Windows 发布形态，真正“无任何运行时文件、直接把 Flutter engine 和资源全部静态并入同一个原生 PE”的方式并不现实。这里提供的是可落地的单文件分发方案。

## 6. 打包 MSI 安装包与 Microsoft Store MSIX（同源共享）

CI 发布的 Windows 安装包包括 MSI 与 Microsoft Store MSIX，二者与 ZIP / Portable EXE 共享同一不可变运行目录：

```powershell
# 2. MSI -> build/windows/x64/packages/xconnect-windows.msi
./build_scripts/package_windows_msi.ps1 `
    -RuntimeBundleDir build/windows/x64/runtime-bundle/windows-x64-standard `
    -PayloadManifestPath build/windows/x64/payload-manifest-windows-x64-windows-x64-standard.json
```

MSI 输出到 `build/windows/x64/packages/xconnect-windows.msi`（不再写入 `runner/Release/`，彻底避免 `xconnect-windows.zip` 被误打入 MSI）。MSI 使用 WiX 标准 `WixUI_InstallDir` 向导，提供欢迎、许可、安装位置、安装进度与完成页面；命令行 `/quiet` 安装仍由 Windows Installer 支持。

在同一个不可变运行目录上生成 Microsoft Store MSIX（传入 `-RuntimeBundleDir` 时跳过 Flutter/Go 二次编译，仅在隔离暂存目录注入 Partner Center 清单与图标并逐文件核对运行时 SHA-256）：

```powershell
# 3. Store MSIX -> build/windows/x64/msix/xconnect-store-x64-*.msix
./build_scripts/package_windows_msix.ps1 -Store `
    -IdentityName '<Package/Identity/Name>' `
    -Publisher '<Package/Identity/Publisher>' `
    -PublisherDisplayName '<Package/Properties/PublisherDisplayName>' `
    -RuntimeBundleDir build/windows/x64/runtime-bundle/windows-x64-standard `
    -PayloadManifestPath build/windows/x64/payload-manifest-windows-x64-windows-x64-standard.json
```

三个字段按 Partner Center 的 Product identity 原样填写。正式发布的 Store MSIX 始终在 `.github/workflows/build-and-release.yml` 的 `build-windows-x64` 作业中随 ZIP/EXE/MSI 同源产出并锁定进 `release-manifest.json`；`.github/workflows/windows-store-msix.yml` 仅用于 PR 与手动校验。本地独立调用 `package_windows_msix.ps1` 且不传 `-RuntimeBundleDir` 时，脚本会委托给 `prepare_windows_runtime.ps1` 以保持同一构建路径。商店包为未签名的 `build/windows/x64/msix/xconnect-store-x64-*.msix`。

商店包版本由 `X.Y.Z+BUILD` 映射为 `X.Y.BUILD.0`，例如 `1.1.5+29` 对应 `1.1.29.0`。上架前应与 Partner Center 上现有包版本比较。无参数调用生成本地测试包（版本 `X.Y.Z.BUILD`），使用打包工具的测试签名，脚本不会安装测试证书。

## 配置保存与启动验收

MSI 的 `ProductVersion` 使用 `X.Y.BUILD`，由 `pubspec.yaml` 的 `X.Y.Z+BUILD`
转换而来；应用自身仍显示完整版本和源码提交。Windows Installer 只比较前三段，
因此不能把 BUILD 放在第四段。BUILD 在每次正式发布时必须递增，即使只修改 Z；
X/Y 最大为 255，BUILD 最大为 65535，超限时打包直接失败。同版本重建允许替换安装，
较低版本仍被拒绝。当前 `1.0.0+2` 对应 MSI `1.0.2`，可升级旧格式 `1.0.0.2`。
Windows CI 运行 `scripts/ci/check_windows_msi_version.ps1` 验证升级顺序与边界。
发布命名规则：`v*` 标签与 `release/v*` 生产分支使用 MSI 发布版本号（例如 `1.0.2`）；`main` Release 显示 `latest` 并使用唯一构建 tag；其他分支使用 `build-<GitHub run id>-<短 commit>`。CI 会验证生产 ref 的版本与 MSI 版本一致。

连接配置、节点列表和服务描述文件统一保存在 `%LOCALAPPDATA%\XConnect`。
未提供 `LOCALAPPDATA` 时使用 `%USERPROFILE%\AppData\Local\XConnect`。
导入连接无需加载原生 DLL，也无需提升整个应用权限；节点列表按完整快照覆盖保存。
升级后首次读取节点列表时，若新位置不存在该文件，会复制旧安装目录中的
`vpn_nodes.json`，原有配置路径继续保留。旧目录保持原状。

发布流水线的 Flutter 测试必须在未提供原生 bridge 的环境中通过，包含导入成功、
保存失败重试及节点快照不重复的验证。流水线测试通过之后才会进入平台构建。

Windows 运行验收需使用实际安装包：普通权限启动并导入连接，确认用户目录中的
配置和节点列表均已写入；再次导入后重启应用，确认节点不重复。随后验证核心
进程启动、授权取消后的重试、停止和再次启动，并单独验证实际网络连接。
代码和单元测试通过不代表安装包或设备连接验收通过。

## Windows 原生网络接口与启动设计

保留现有 Wintun 官方签名驱动、Windows 网络 API 和独立 `xconnect-core.exe`，
UI 普通权限运行，网络核心按需通过 UAC 提升权限。Wintun 提供三层适配器；
适配器地址、DNS 和路由必须由应用配置，不能假设驱动会自动完成。
参见 [Wintun 官方集成说明](https://www.wintun.net/) 和
[Windows 地址配置 API](https://learn.microsoft.com/en-us/windows/win32/api/netioapi/nf-netioapi-createunicastipaddressentry)。

本客户端使用 `198.18.0.1/30` 与 `fdfe:dcba:9876::1/126` 作为接口本地地址，
通过核心的 `gateway` 字段传入；这不是远端节点地址。DNS 跟随当前用户选择的
系统隧道解析器。默认路由仍由现有核心管理，出站 socket 绑定物理接口。
部署前需检查与其他网络接口、虚拟化软件或 VPN 的地址冲突；本次未实现自动选段。

原实现没有写入上述地址和 DNS 字段；当前固定版本核心在字段为空时不会调用
`SetIPAddresses` / `SetDNS`。这是配置缺口；是否为某台设备的唯一故障原因仍需现场日志证明。

核心在 `RunXray` 成功后写入 `startup.json` 就绪状态。UI 的原生调用在工作 isolate
执行，避免等待 UAC 和初始化时阻塞 Flutter。进程存活不再直接等同于启动完成：
最多等待 35 秒就绪，之后继续检查接口与默认路由。状态文件只记录阶段和可取得的
系统错误码，不写入完整配置或原始错误内容。系统错误码为 0 表示未提取到错误码，
不是成功。驱动必须存在于核心旁的 `bin/wintun.dll`。

Windows 通过固定的官方 `libXray` 子模块启动核心。启动系统隧道前，客户端在
物理网络上解析出站节点，只在运行配置中使用固定地址，并保留 TLS 及传输层主机名。
接口和路由就绪后检查公网连通性。探测确认失败时，停止本次连接并允许重试。

应用内断开、窗口关闭和托盘退出都通过核心停止请求释放资源。关闭窗口和托盘退出
会等待停止确认。核心监视其父进程句柄，UI 异常结束也会通过 `libXray.StopXray()`
释放接口、路由和 DNS。重新打开应用时会核对安装路径、进程映像和创建时间再接管
核心记录。停止超时会保留请求，允许继续清理和重试。

PR CI 的 `Windows core lifecycle` 在 Windows runner 上验证就绪确认、超时和错误码，
并构建独立核心。这不等于签名安装包、真实适配器及网络连通性验收。还需验证用户
取消 UAC 后重试、接口地址与 DNS、停止后系统网络恢复、切换物理网络和重新连接。

确认构建来源时，关于页版本标签以 7 位 Git commit ID 开头，后接构建日期。
官方打包入口通过 `BUILD_ID` 注入当前源码提交；未注入有效提交号的构建显示 `dev`，不再显示 `latest`。

官方核心优先复用已有的同名 Wintun 适配器。验收需覆盖旧版本升级以及连续连接和
断开，并核对物理网卡 DNS、默认路由、VPN 进程和系统启动时间。新连接失败、应用内
断开、窗口关闭、托盘退出和 UI 异常结束后，应在同一次开机内恢复公网访问。若旧版
故障曾留下固定 GUID 且已无法打开对应适配器，单独记录该升级场景的结果。
