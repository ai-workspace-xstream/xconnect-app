#!/usr/bin/env python3
"""Canonical release governance specifications, version mappings, and diff policies."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import fnmatch
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import tempfile
from typing import Any

SCHEMA_VERSION = 1

PUBSPEC_VERSION_RE = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:\+(0|[1-9][0-9]*))?$"
)
FORMAL_TAG_RE = re.compile(
    r"^v[0-9]+\.[0-9]+(?:\.[0-9]+(?:-[0-9]+)?|-[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2})?$"
)

CANONICAL_PLATFORMS = ("windows", "macos", "linux", "ios", "android")

CANONICAL_CHANNELS = (
    "github-direct",
    "microsoft-store",
    "local-msix",
    "app-store",
    "testflight",
    "google-play",
    "sideload",
    "bundletool-test",
)

CANONICAL_FORMATS = (
    "zip",
    "exe",
    "msi",
    "msix",
    "dmg",
    "pkg",
    "deb",
    "rpm",
    "appimage",
    "tar.gz",
    "ipa",
    "app.zip",
    "xcarchive",
    "aab",
    "apk",
)


@dataclass(frozen=True)
class VariantSpec:
    id: str
    platform: str
    arch: str
    rationale: str
    identity_differences: str
    permission_differences: str
    billing_differences: str
    expected_channels: tuple[str, ...]
    forbidden_channels: tuple[str, ...]
    required_core_files: tuple[str, ...]
    independent_acceptance_required: bool = True

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "platform": self.platform,
            "arch": self.arch,
            "rationale": self.rationale,
            "identityDifferences": self.identity_differences,
            "permissionDifferences": self.permission_differences,
            "billingDifferences": self.billing_differences,
            "expectedChannels": list(self.expected_channels),
            "forbiddenChannels": list(self.forbidden_channels),
            "requiredCoreFiles": list(self.required_core_files),
            "independentAcceptanceRequired": self.independent_acceptance_required,
        }


WINDOWS_REQUIRED_CORE_FILES: tuple[str, ...] = (
    "xconnect.exe",
    "flutter_windows.dll",
    "libgo_native_bridge.dll",
    "bin/xconnect-core.exe",
    "wintun.dll",
    "bin/wintun.dll",
    "msvcp140.dll",
    "vcruntime140.dll",
    "vcruntime140_1.dll",
    "data/app.so",
    "data/icudtl.dat",
)

MACOS_REQUIRED_CORE_FILES: tuple[str, ...] = (
    "Contents/MacOS/xconnect",
    "Contents/Info.plist",
    "Contents/Frameworks/libxray_bridge.dylib",
    "Contents/PlugIns/PacketTunnel.appex/Contents/Info.plist",
)

LINUX_REQUIRED_CORE_FILES: tuple[str, ...] = (
    "xconnect",
    "lib/libgo_native_bridge.so",
    "lib/libflutter_linux_gtk.so",
    "lib/libapp.so",
    "data/icudtl.dat",
)

IOS_REQUIRED_CORE_FILES: tuple[str, ...] = (
    "Runner",
    "Info.plist",
    "PlugIns/PacketTunnel.appex/Info.plist",
)

ANDROID_REQUIRED_CORE_FILES: tuple[str, ...] = (
    "lib/arm64-v8a/libgo_native_bridge.so",
    "lib/armeabi-v7a/libgo_native_bridge.so",
    "lib/x86_64/libgo_native_bridge.so",
    "lib/arm64-v8a/libapp.so",
    "lib/arm64-v8a/libflutter.so",
    "lib/arm64-v8a/libsqlite3.so",
    "AndroidManifest.xml",
)


VARIANT_REGISTRY: dict[str, VariantSpec] = {
    "windows-x64-standard": VariantSpec(
        id="windows-x64-standard",
        platform="windows",
        arch="x64",
        rationale=(
            "Single compiled Windows x64 Flutter + Go core + Wintun runtime shared by "
            "ZIP, Portable EXE, MSI, local MSIX, and Microsoft Store MSIX."
        ),
        identity_differences=(
            "Store MSIX injects Partner Center Identity/Publisher metadata only at package "
            "wrapper stage without recompiling runtime binaries."
        ),
        permission_differences=(
            "Standard desktop UAC helper elevation; MSIX declares internetClient + runFullTrust."
        ),
        billing_differences="None (shared web/account subscription flow).",
        expected_channels=("github-direct", "microsoft-store", "local-msix"),
        forbidden_channels=("app-store", "testflight", "google-play", "sideload", "bundletool-test"),
        required_core_files=WINDOWS_REQUIRED_CORE_FILES,
    ),
    "windows-x64-store": VariantSpec(
        id="windows-x64-store",
        platform="windows",
        arch="x64",
        rationale=(
            "Reserved separate Windows Store variant if Store-specific billing, capability, "
            "or runtime feature flags ever diverge from windows-x64-standard."
        ),
        identity_differences="Dedicated Microsoft Partner Center identity.",
        permission_differences="Store-restricted capabilities or helper model.",
        billing_differences="Microsoft Store billing if enabled.",
        expected_channels=("microsoft-store", "local-msix"),
        forbidden_channels=("github-direct", "app-store", "testflight", "google-play", "sideload", "bundletool-test"),
        required_core_files=WINDOWS_REQUIRED_CORE_FILES,
    ),
    "macos-arm64-direct": VariantSpec(
        id="macos-arm64-direct",
        platform="macos",
        arch="arm64",
        rationale=(
            "Direct-distribution macOS arm64 bundle shared across DMG, ZIP, and direct PKG "
            "(XCONNECT_APPLE_IAP_ENABLED=false; may include runtime-tools/xconnect-mcp)."
        ),
        identity_differences="Developer ID or unsigned CI direct distribution identity.",
        permission_differences="Hardened runtime + App Sandbox + PacketTunnel NE entitlements.",
        billing_differences="External/account billing (Apple IAP disabled).",
        expected_channels=("github-direct",),
        forbidden_channels=("app-store", "testflight", "microsoft-store", "google-play", "bundletool-test"),
        required_core_files=MACOS_REQUIRED_CORE_FILES,
    ),
    "macos-x64-direct": VariantSpec(
        id="macos-x64-direct",
        platform="macos",
        arch="x64",
        rationale="Direct-distribution macOS Intel x64 bundle shared across DMG, ZIP, and direct PKG.",
        identity_differences="Developer ID or unsigned CI direct distribution identity.",
        permission_differences="Hardened runtime + App Sandbox + PacketTunnel NE entitlements.",
        billing_differences="External/account billing (Apple IAP disabled).",
        expected_channels=("github-direct",),
        forbidden_channels=("app-store", "testflight", "microsoft-store", "google-play", "bundletool-test"),
        required_core_files=MACOS_REQUIRED_CORE_FILES,
    ),
    "macos-arm64-appstore": VariantSpec(
        id="macos-arm64-appstore",
        platform="macos",
        arch="arm64",
        rationale=(
            "Mac App Store & TestFlight arm64 archive variant (XCONNECT_APPLE_IAP_ENABLED=true, "
            "no bundled runtime-tools/xconnect-mcp, App Store provisioning)."
        ),
        identity_differences="Apple Mac App Store distribution certificate & provisioning profile.",
        permission_differences="App Store sandbox + PacketTunnel NE entitlements without direct CLI extras.",
        billing_differences="Apple StoreKit 2 IAP enabled; external checkout links suppressed.",
        expected_channels=("app-store", "testflight"),
        forbidden_channels=("github-direct", "microsoft-store", "google-play", "sideload", "bundletool-test"),
        required_core_files=MACOS_REQUIRED_CORE_FILES,
    ),
    "macos-x64-appstore": VariantSpec(
        id="macos-x64-appstore",
        platform="macos",
        arch="x64",
        rationale="Mac App Store & TestFlight Intel x64 archive variant.",
        identity_differences="Apple Mac App Store distribution certificate & provisioning profile.",
        permission_differences="App Store sandbox + PacketTunnel NE entitlements without direct CLI extras.",
        billing_differences="Apple StoreKit 2 IAP enabled; external checkout links suppressed.",
        expected_channels=("app-store", "testflight"),
        forbidden_channels=("github-direct", "microsoft-store", "google-play", "sideload", "bundletool-test"),
        required_core_files=MACOS_REQUIRED_CORE_FILES,
    ),
    "linux-x64-glibc-ubuntu2204": VariantSpec(
        id="linux-x64-glibc-ubuntu2204",
        platform="linux",
        arch="x64",
        rationale=(
            "Single compiled Linux x64 runtime built on ubuntu-22.04 glibc baseline, "
            "shared across DEB, RPM, AppImage, tar.gz, and ZIP."
        ),
        identity_differences="Package manager metadata only (dpkg/rpm/AppImage desktop entry).",
        permission_differences="DEB/RPM include Polkit policy and xconnect-net-helper with cap_net_admin/cap_net_raw.",
        billing_differences="None.",
        expected_channels=("github-direct",),
        forbidden_channels=("microsoft-store", "app-store", "testflight", "google-play", "sideload", "bundletool-test"),
        required_core_files=LINUX_REQUIRED_CORE_FILES,
    ),
    "ios-arm64-appstore": VariantSpec(
        id="ios-arm64-appstore",
        platform="ios",
        arch="arm64",
        rationale=(
            "Signed iOS arm64 Runner.xcarchive shared between TestFlight and App Store "
            "(promote exact uploaded build; multi-export from same archive when entitlements match)."
        ),
        identity_differences="Apple Distribution signing & App Store Connect provisioning profile.",
        permission_differences="PacketTunnel NE + App Group group.plus.svc.xconnect.",
        billing_differences="Apple App Store guidelines / IAP when enabled.",
        expected_channels=("app-store", "testflight", "sideload"),
        forbidden_channels=("microsoft-store", "google-play", "bundletool-test"),
        required_core_files=IOS_REQUIRED_CORE_FILES,
    ),
    "ios-arm64-sideload-unsigned": VariantSpec(
        id="ios-arm64-sideload-unsigned",
        platform="ios",
        arch="arm64",
        rationale=(
            "Unsigned CI iOS arm64 Runner.app bundle used solely for CI verification and "
            "sideload IPA/app.zip packaging without Apple Distribution credentials."
        ),
        identity_differences="Unsigned (IOS_NO_CODESIGN=1); cannot be submitted to TestFlight or App Store.",
        permission_differences="No embedded App Store provisioning profile.",
        billing_differences="Non-store sideload build.",
        expected_channels=("sideload", "github-direct"),
        forbidden_channels=("app-store", "testflight", "microsoft-store", "google-play", "bundletool-test"),
        required_core_files=IOS_REQUIRED_CORE_FILES,
    ),
    "android-universal-release": VariantSpec(
        id="android-universal-release",
        platform="android",
        arch="universal",
        rationale=(
            "Single release-signed Android compilation (arm64-v8a, armeabi-v7a, x86_64) "
            "producing Play AAB plus direct/bundletool-derived universal APK."
        ),
        identity_differences=(
            "Google Play re-signs AAB with Play App Signing key upon delivery; "
            "bundletool/direct APK uses upload key and must not be treated as Play-delivered APK."
        ),
        permission_differences="BIND_VPN_SERVICE + foregroundServiceType=systemExempted.",
        billing_differences="None (separate variant required if Play Billing diverges).",
        expected_channels=("google-play", "github-direct", "bundletool-test"),
        forbidden_channels=("microsoft-store", "app-store", "testflight", "sideload"),
        required_core_files=ANDROID_REQUIRED_CORE_FILES,
    ),
    "android-universal-debug-verify": VariantSpec(
        id="android-universal-debug-verify",
        platform="android",
        arch="universal",
        rationale="PR debug-signed Android verification build without Vault release keystore.",
        identity_differences="Android Debug signing key; forbidden from Play Store or formal release.",
        permission_differences="BIND_VPN_SERVICE + foregroundServiceType=systemExempted.",
        billing_differences="Verification-only build.",
        expected_channels=("github-direct", "bundletool-test"),
        forbidden_channels=("google-play", "microsoft-store", "app-store", "testflight", "sideload"),
        required_core_files=ANDROID_REQUIRED_CORE_FILES,
    ),
}


ALLOWED_DIFF_PATTERNS: dict[str, tuple[str, ...]] = {
    "signature": (
        "AppxSignature.p7x",
        "*/_CodeSignature/*",
        "_CodeSignature/*",
        "**/_CodeSignature/*",
        "Contents/PlugIns/*/Contents/_CodeSignature/*",
        "PlugIns/*/_CodeSignature/*",
        "*.sig",
        "*.asc",
        "META-INF/*.SF",
        "META-INF/*.RSA",
        "META-INF/*.EC",
        "META-INF/*.DSA",
        "META-INF/MANIFEST.MF",
        "META-INF/CERT.*",
        "stamp-cert-sha256",
    ),
    "store-metadata": (
        "AppxManifest.xml",
        "AppxBlockMap.xml",
        "[Content_Types].xml",
        "resources.pri",
        "resources.*.pri",
        "Images/*",
        "Images/**/*",
        "concrt140.dll",
        "msvcp140_1.dll",
        "msvcp140_2.dll",
        "msvcp140_atomic_wait.dll",
        "msvcp140_codecvt_ids.dll",
        "vccorlib140.dll",
        "vcruntime140_threads.dll",
        "embedded.mobileprovision",
        "*/embedded.mobileprovision",
        "PlugIns/*/embedded.mobileprovision",
        "Contents/embedded.provisionprofile",
        "Contents/PlugIns/*/Contents/embedded.provisionprofile",
        "PkgInfo",
        "Assets.car",
        "META-INF/com/android/*",
        "META-INF/com/android/**/*",
        "BUNDLE-METADATA/*",
        "BUNDLE-METADATA/**/*",
        "BundleConfig.pb",
        "archived-expanded-entitlements.xcent",
    ),
    "outer-wrapper": (
        "license.rtf",
        "Payload",
        "Payload/*",
        ".DS_Store",
        ".background/*",
        "Applications",
        "__MACOSX/*",
        "__MACOSX/**/*",
    ),
    "portable-launcher": (
        "xconnect_runtime.exe",
        "xconnect.exe",
    ),
    "linux-desktop-integration": (
        "usr/bin/xconnect",
        "usr/share/applications/xconnect.desktop",
        "usr/share/icons/*",
        "usr/share/icons/**/*",
        "usr/libexec/xconnect/xconnect-net-helper",
        "usr/share/polkit-1/actions/org.xconnect.policy",
        "etc/ld.so.conf.d/xconnect.conf",
        "AppRun",
        "xconnect.desktop",
        "xconnect.png",
        "usr/lib/*",
        "usr/lib/**/*",
        "usr/share/metainfo/*",
    ),
    "apple-archive-symbols": (
        "SwiftSupport/*",
        "SwiftSupport/**/*",
        "Symbols/*",
        "Symbols/**/*",
        "BCSymbolMaps/*",
        "BCSymbolMaps/**/*",
        "dSYMs/*",
        "dSYMs/**/*",
        "Info.plist",
    ),
    "android-signing-metadata": (
        "META-INF/*.SF",
        "META-INF/*.RSA",
        "META-INF/*.EC",
        "META-INF/*.DSA",
        "META-INF/MANIFEST.MF",
        "META-INF/GOOGPLAY.*",
        "META-INF/BNDLTOOL.*",
        "stamp-cert-sha256",
    ),
    "android-bundle-container": (
        "BundleConfig.pb",
        "BUNDLE-METADATA/*",
        "BUNDLE-METADATA/**/*",
        "base/resources.pb",
        "resources.pb",
        "resources.arsc",
        "base/native.pb",
        "native.pb",
        "base/assets.pb",
        "assets.pb",
        "assets/dexopt/baseline.prof",
        "assets/dexopt/baseline.profm",
        "res/*",
        "res/**/*",
        "META-INF/com/android/build/gradle/app-metadata.properties",
        "META-INF/version-control-info.textproto",
        "META-INF/androidx.*",
        "META-INF/services/*",
        "kotlin/*",
        "kotlin/**/*",
        "DebugProbesKt.bin",
    ),
}

# Outer archive/installer extensions that must NEVER appear inside a runtime payload bundle
FORBIDDEN_NESTED_PAYLOAD_EXTENSIONS: tuple[str, ...] = (
    ".msi",
    ".msix",
    ".msixbundle",
    ".appx",
    ".appxbundle",
    ".deb",
    ".rpm",
    ".dmg",
    ".pkg",
    ".ipa",
    ".apk",
    ".aab",
    ".appimage",
    ".tar.gz",
    ".tgz",
)

FORBIDDEN_NESTED_PAYLOAD_NAMES: tuple[str, ...] = (
    "xconnect-windows.zip",
    "xconnect-linux.zip",
    "xconnect-linux-x64.tar.gz",
    "xconnect.app.zip",
)


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def normalize_rel_path(path_str: str) -> str:
    """Normalize archive or filesystem relative path to clean POSIX form."""
    cleaned = path_str.replace("\\", "/").strip()
    while cleaned.startswith("./"):
        cleaned = cleaned[2:]
    cleaned = cleaned.lstrip("/")
    if not cleaned:
        return ""
    return str(PurePosixPath(cleaned))


def compute_bundle_sha256(files: list[dict[str, Any]]) -> str:
    """Deterministic SHA-256 over sorted `path:size:sha256` lines."""
    if not files:
        return sha256_bytes(b"")
    ordered = sorted(files, key=lambda item: str(item["path"]))
    lines = [f"{item['path']}:{int(item['size'])}:{str(item['sha256']).lower()}" for item in ordered]
    payload = ("\n".join(lines) + "\n").encode("utf-8")
    return sha256_bytes(payload)


def parse_pubspec_version(raw_version: str) -> tuple[str, str]:
    """Parse `X.Y.Z+BUILD` (or `X.Y.Z`) and return `(app_version, build_number)`."""
    match = PUBSPEC_VERSION_RE.match(raw_version.strip())
    if not match:
        raise ValueError(f"Invalid pubspec version '{raw_version}'; expected X.Y.Z+BUILD")
    major, minor, patch, build = match.groups()
    return f"{major}.{minor}.{patch}", build if build is not None else "0"


def read_pubspec_version(repo_root: Path) -> tuple[str, str, str]:
    pubspec_path = repo_root / "pubspec.yaml"
    if not pubspec_path.is_file():
        raise FileNotFoundError(f"pubspec.yaml not found at {pubspec_path}")
    for line in pubspec_path.read_text(encoding="utf-8").splitlines():
        match = re.match(r"^version:\s*(\S+)\s*$", line)
        if match:
            raw = match.group(1)
            app_version, build_number = parse_pubspec_version(raw)
            return app_version, build_number, raw
    raise ValueError(f"version field not found in {pubspec_path}")


def compute_platform_version_map(app_version: str, build_number: str) -> dict[str, dict[str, Any]]:
    """Compute canonical platform version mappings from `X.Y.Z` + `BUILD`."""
    parsed_ver, parsed_build = parse_pubspec_version(f"{app_version}+{build_number}")
    major_s, minor_s, patch_s = parsed_ver.split(".")
    major, minor, patch, build = int(major_s), int(minor_s), int(patch_s), int(parsed_build)

    if major > 255 or minor > 255 or build > 65535:
        raise ValueError(
            f"Version {parsed_ver}+{parsed_build} exceeds Windows MSI limits (major/minor<=255, build<=65535)"
        )
    if major == 0 or patch > 65535:
        raise ValueError(
            f"Version {parsed_ver}+{parsed_build} exceeds Windows MSIX limits (major>0, fields<=65535)"
        )

    msi_version = f"{major}.{minor}.{build}"
    msix_store_version = f"{major}.{minor}.{build}.0"
    msix_local_version = f"{major}.{minor}.{patch}.{build}"

    return {
        "windows": {
            "exeFileVersion": f"{major}.{minor}.{patch}.{build}",
            "exeProductVersion": f"{parsed_ver}+{parsed_build}",
            "msiVersion": msi_version,
            "msixStoreVersion": msix_store_version,
            "msixLocalVersion": msix_local_version,
        },
        "macos": {
            "CFBundleShortVersionString": parsed_ver,
            "CFBundleVersion": parsed_build,
            "packetTunnelShortVersion": parsed_ver,
            "packetTunnelBuildVersion": parsed_build,
        },
        "linux": {
            "debVersion": f"{parsed_ver}-{parsed_build}",
            "rpmVersion": parsed_ver,
            "rpmRelease": parsed_build,
            "appImageVersion": f"{parsed_ver}+{parsed_build}",
        },
        "ios": {
            "CFBundleShortVersionString": parsed_ver,
            "CFBundleVersion": parsed_build,
            "packetTunnelShortVersion": parsed_ver,
            "packetTunnelBuildVersion": parsed_build,
        },
        "android": {
            "versionName": parsed_ver,
            "versionCode": build,
        },
    }


def is_formal_release(release_tag: str, release_channel: str = "") -> bool:
    """Return True when a tag/channel represents a formal immutable release."""
    channel = release_channel.strip().lower()
    tag = release_tag.strip()
    if channel == "stable":
        return True
    if FORMAL_TAG_RE.match(tag):
        return True
    return False


def path_matches_allowed_diffs(rel_path: str, allowed_diffs: list[str] | tuple[str, ...]) -> bool:
    """Return True if rel_path matches any glob in the registered allowed_diffs classes."""
    norm = normalize_rel_path(rel_path)
    if not norm:
        return False
    basename = PurePosixPath(norm).name
    for diff_class in allowed_diffs:
        patterns = ALLOWED_DIFF_PATTERNS.get(diff_class, ())
        for pattern in patterns:
            if norm == pattern or ("/" not in pattern and basename == pattern):
                return True
            if fnmatch.fnmatch(norm, pattern):
                return True
            # Handle ** recursive globs explicitly (fnmatch treats * as matching / too,
            # but "**/foo" needs to match top-level "foo" as well).
            if "**/" in pattern and fnmatch.fnmatch(norm, pattern.replace("**/", "", 1)):
                return True
            if "/" not in pattern and fnmatch.fnmatch(basename, pattern):
                return True
    return False


def is_forbidden_nested_payload(rel_path: str) -> bool:
    norm = normalize_rel_path(rel_path).lower()
    basename = PurePosixPath(norm).name
    if basename in FORBIDDEN_NESTED_PAYLOAD_NAMES:
        return True
    for ext in FORBIDDEN_NESTED_PAYLOAD_EXTENSIONS:
        if norm.endswith(ext):
            return True
    return False


def parse_meta_kv(items: list[str] | None) -> dict[str, Any]:
    """Parse repeatable --meta key=value CLI arguments."""
    result: dict[str, Any] = {}
    for raw in items or []:
        if "=" not in raw:
            raise ValueError(f"Invalid --meta argument '{raw}'; expected key=value")
        key, value = raw.split("=", 1)
        key = key.strip()
        if not key:
            raise ValueError(f"Empty key in --meta '{raw}'")
        lower = value.strip().lower()
        if lower == "true":
            result[key] = True
        elif lower == "false":
            result[key] = False
        elif "," in value and key in {"abis", "entitlements", "capabilities"}:
            result[key] = [part.strip() for part in value.split(",") if part.strip()]
        else:
            result[key] = value
    return result


def atomic_write_json(path: Path, data: dict[str, Any]) -> None:
    """Atomically write pretty-printed UTF-8 JSON to disk."""
    path.parent.mkdir(parents=True, exist_ok=True)
    content = json.dumps(data, indent=2, ensure_ascii=False, sort_keys=False) + "\n"
    fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.", suffix=".tmp")
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        tmp_path.replace(path)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise
