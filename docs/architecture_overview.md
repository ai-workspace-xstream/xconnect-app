# Architecture Overview (Cross‑Platform)

This overview reflects the current control path and data plane used by XConnect on each platform. The Apple control plane is shown explicitly because Packet Tunnel startup failures can occur before the provider extension or Go core is reached.

```mermaid
flowchart TD
  UI["Flutter UI (lib/screens/, lib/widgets/)"]
  SVC["Service Layer (lib/services/)"]
  NB["NativeBridge (lib/utils/native_bridge.dart)"]
  FFI["Dart FFI (lib/bindings/bridge_bindings.dart)"]
  RS["Remote Encrypted Servers"]

  UI --> SVC
  SVC --> NB
  SVC --> FFI

  subgraph Apple["Apple System VPN (macOS / iOS)"]
    direction TB
    DARWIN["DarwinHostApiImpl (darwin/MacosHostApi.swift, Pigeon)"]
    MANAGER["NETunnelProviderManager"]
    PROVIDER["PacketTunnelProvider (NEPacketTunnelProvider)"]
    BRIDGE["XrayTunnelBridge (dlopen / dlsym)"]
    ACORE["go_core/bridge_apple.go (embedded xray-core)"]
    AOS["macOS / iOS Network Stack (utun)"]

    DARWIN --> MANAGER --> PROVIDER --> BRIDGE --> ACORE --> AOS
  end

  subgraph Android["Android System VPN"]
    direction TB
    ACT["MainActivity (MethodChannel: plus.svc.xconnect/native)"]
    CTRL["PacketTunnelController"]
    VPNSVC["XConnectPacketTunnelService (VpnService)"]
    JNI["NativePacketTunnelBridge + packet_tunnel_jni.cpp"]
    ANDCORE["go_core/bridge_android.go (libgo_native_bridge.so)"]

    ACT --> CTRL --> VPNSVC --> JNI --> ANDCORE
  end

  subgraph Windows["Windows Desktop"]
    direction TB
    WINBRIDGE["go_core/bridge_windows.go"]
    WINPROC["xconnect-core.exe (go_core/cmd/xconnect-core/)"]
    WINIF["Wintun interface: XConnect (UAC elevation)"]

    WINBRIDGE --> WINPROC --> WINIF
  end

  subgraph Linux["Linux Desktop"]
    direction TB
    LINBRIDGE["go_core/bridge_linux.go"]
    LINHELPER["pkexec privileged helper"]
    LINIF["Kernel TUN interface: xconnect-tun0"]

    LINBRIDGE --> LINHELPER --> LINIF
  end

  NB -->|"Pigeon: dev.flutter.pigeon.xconnect.*"| DARWIN
  NB -->|"MethodChannel: plus.svc.xconnect/native"| ACT
  FFI --> WINBRIDGE
  FFI --> LINBRIDGE

  AOS --> RS
  ANDCORE --> RS
  WINIF --> RS
  LINIF --> RS

  click PROVIDER "packet_tunnel_provider_design.md" "PacketTunnelProvider design (Apple)"
```

## Layer Responsibilities

| Layer | Paths | Role |
|---|---|---|
| Flutter UI & Shell | `lib/main.dart`, `lib/screens/`, `lib/widgets/` | Cross-platform screens, navigation container, and reusable components. Does not call native VPN APIs directly. |
| Service Layer | `lib/services/` | Config generation (`vpn_config_service.dart`), account/session sync (`session/`, `sync/`), StoreKit 2 IAP (`apple_store.dart`), diagnostics/repair (`diagnostics/`, `repair/`), DNS policy (`dns/`), telemetry (`telemetry/`), and SQLite node storage (`sqlite_node_store.dart`). |
| Native Bridge | `lib/utils/native_bridge.dart`, `lib/app/darwin_host_api.g.dart` | Routes Apple calls via Pigeon (`DarwinHostApiImpl`) and Android calls via `MethodChannel('plus.svc.xconnect/native')`. Auxiliary channels handle Apple StoreKit (`plus.svc.xconnect/apple`) and native logging (`plus.svc.xconnect/logger`). |
| Dart FFI | `lib/bindings/bridge_bindings.dart` | Loads platform Go native bridge symbols (`WriteConfigFiles`, `StartXray`, `StopXray`, `GetDesktopRuntimeSnapshot`, `DesktopIntegrationCommand`, etc.) for desktop platforms. |
| Go Core | `go_core/bridge_*.go`, `go_core/internal/embedded/`, `go_core/cmd/xconnect-core/` | Platform-specific tunnel and runtime bridges wrapping embedded `xray-core` (and `libXray` inside the standalone Windows `xconnect-core.exe` process). |

## Platform Runtime Notes

- **macOS / iOS (Apple)**:
  - Must use `NEPacketTunnelProvider` as the sole system-level networking entry point.
  - Control path: `Flutter UI -> NativeBridge -> DarwinHostApiImpl -> NETunnelProviderManager -> PacketTunnelProvider -> XrayTunnelEngine -> XrayTunnelBridge -> go_core/bridge_apple.go`.
  - `XrayTunnelBridge` dynamically loads the Go core symbols (`StartXrayTunnelWithFd`, `StartXrayTunnelWithFdTuned`, `XrayTunnelMemoryStats`, `StopXrayTunnel`, `FreeXrayTunnel`, `FreeCString`, `GetLastXrayTunnelError`).
  - Startup failures can occur in manager loading, profile preparation, permission/authorization, or provider startup before Go core is reached.
  - For the full macOS implementation record, process-level runtime shape, and file/function ownership, see [docs/macos-packet-tunnel-implementation.md](macos-packet-tunnel-implementation.md).
- **Android**:
  - Uses `XConnectPacketTunnelService` (`VpnService`, foreground service) managed by `PacketTunnelController`.
  - Passes the TUN file descriptor through `NativePacketTunnelBridge` (`packet_tunnel_jni.cpp`) into `libgo_native_bridge.so` (`go_core/bridge_android.go`, `StartXrayTunnelWithFd` / `StopXrayTunnel` / `FreeXrayTunnel`).
  - `MainActivity` also handles native Google Sign-In (Credential Manager) and OAuth browser sign-in flows on `plus.svc.xconnect/native`.
- **Windows**:
  - Runs the Flutter UI unprivileged; `go_core/bridge_windows.go` spawns the standalone `xconnect-core.exe` (`go_core/cmd/xconnect-core/`) via `ShellExecuteExW` (UAC elevation) with parent PID/creation-time checks and startup-status file handoff.
  - Manages the `XConnect` Wintun interface, routes, and cleanup inside `xconnect-core.exe`. `DesktopIntegrationCommand` is exported as a compatibility stub on Windows.
- **Linux**:
  - `go_core/bridge_linux.go` embeds `xray-core` and delegates privileged network operations to `pkexec` helpers, managing the `xconnect-tun0` kernel TUN interface and reporting status via `GetDesktopRuntimeSnapshot`.
  - Also owns GTK system tray lifecycle (`RegisterLinuxWindow`, `InitTray`, `InitializeLinuxTrayOnMainThread`) on Flutter's existing GTK event loop.

## Current Testing Status

- **Go Core & Bridge**: Unit tests exist in `go_core/tunnel_governor_test.go`, `go_core/windows_core_process_test.go`, `go_core/cmd/xconnect-core/main_test.go`, and `go_core/internal/`.
- **Flutter / Dart**: Automated tests under `test/` cover sync/offline caching, session recovery, StoreKit (`test/apple_store_test.dart`, `test/macos_iap_trial_ui_test.dart`), OAuth, DNS/routing policy, diagnostics, repair, and native bridge message/model contracts.
- **iOS Packet Tunnel**: `ios/RunnerTests/RunnerTests.swift` contains a `testPacketTunnelStartStopSmoke` XCTest exercising `DarwinHostApiImpl` profile save, start, `connected` / `utun` status, and stop; full authorization and real-device behavior still require manual verification.
- **macOS Packet Tunnel**: `macos/RunnerTests/RunnerTests.swift` is still a placeholder; validation relies primarily on manual checks in [docs/macos-menubar-regression-checklist.md](macos-menubar-regression-checklist.md).

## Open Follow-Ups

- Add macOS automated regression coverage in `macos/RunnerTests/` mirroring the iOS `DarwinHostApiImpl` Packet Tunnel smoke test.
- Keep expanding startup-phase diagnostics so UI and logs cleanly distinguish manager, authorization, provider, and engine failures across all platforms.
- Preserve each platform's native system VPN boundary (`NEPacketTunnelProvider`, `VpnService`, Wintun `xconnect-core.exe`, and `pkexec` + `xconnect-tun0`).
