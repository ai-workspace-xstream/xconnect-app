#!/usr/bin/env python3
"""Comprehensive regression tests for 5-platform release manifest, provenance gate, and mirror consistency."""

from __future__ import annotations

from functools import partial
import gzip
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
import zipfile

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[1]
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import release_governance_spec as spec  # noqa: E402
import release_manifest as rm  # noqa: E402
import verify_distribution_consistency as vdc  # noqa: E402
import verify_release_provenance as vrp  # noqa: E402


# ---------------------------------------------------------------------------
# Synthetic valid package builders (ZIP, SFX EXE, MSI, MSIX, DEB, RPM, IPA, AAB, APK)
# ---------------------------------------------------------------------------

def _write_dir_files(root: Path, files: dict[str, bytes]) -> None:
    for rel, content in files.items():
        target = root / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)


def _write_zip(path: Path, files: dict[str, bytes], *, prefix_bytes: bytes = b"") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for rel, content in sorted(files.items()):
            zf.writestr(rel, content)
    path.write_bytes(prefix_bytes + buf.getvalue())


def _write_tar_gz(path: Path, files: dict[str, bytes]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(path, "w:gz") as tf:
        for rel, content in sorted(files.items()):
            info = tarfile.TarInfo(name=rel)
            info.size = len(content)
            tf.addfile(info, io.BytesIO(content))


def _build_ar_archive(members: list[tuple[str, bytes]]) -> bytes:
    out = bytearray(b"!<arch>\n")
    for name, payload in members:
        header = (
            f"{name:<16}"
            f"{'0':<12}"
            f"{'0':<6}"
            f"{'0':<6}"
            f"{'100644':<8}"
            f"{len(payload):<10}"
            "`\n"
        ).encode("ascii")
        assert len(header) == 60
        out.extend(header)
        out.extend(payload)
        if len(payload) % 2 == 1:
            out.extend(b"\n")
    return bytes(out)


def _write_deb(
    path: Path,
    *,
    version: str,
    arch: str,
    bundle_files: dict[str, bytes],
    extra_files: dict[str, bytes] | None = None,
) -> None:
    control_text = (
        f"Package: xconnect\n"
        f"Version: {version}\n"
        f"Architecture: {arch}\n"
        f"Maintainer: XConnect Team\n"
        f"Description: XConnect desktop client\n"
    ).encode("utf-8")

    ctrl_buf = io.BytesIO()
    with tarfile.open(fileobj=ctrl_buf, mode="w:gz") as tf:
        info = tarfile.TarInfo(name="./control")
        info.size = len(control_text)
        tf.addfile(info, io.BytesIO(control_text))

    data_buf = io.BytesIO()
    with tarfile.open(fileobj=data_buf, mode="w:gz") as tf:
        for rel, content in sorted(bundle_files.items()):
            info = tarfile.TarInfo(name=f"./opt/xconnect/{rel}")
            info.size = len(content)
            tf.addfile(info, io.BytesIO(content))
        for rel, content in sorted((extra_files or {}).items()):
            info = tarfile.TarInfo(name=f"./{rel}")
            info.size = len(content)
            tf.addfile(info, io.BytesIO(content))

    deb_bytes = _build_ar_archive(
        [
            ("debian-binary", b"2.0\n"),
            ("control.tar.gz", ctrl_buf.getvalue()),
            ("data.tar.gz", data_buf.getvalue()),
        ]
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(deb_bytes)


def _build_rpm_header(string_tags: list[tuple[int, str]]) -> bytes:
    store = bytearray()
    index = bytearray()
    for tag, value in sorted(string_tags, key=lambda item: item[0]):
        offset = len(store)
        store.extend(value.encode("utf-8") + b"\x00")
        index.extend(struct.pack(">IIII", tag, 6, offset, 1))
    header = bytearray(b"\x8e\xad\xe8\x01\x00\x00\x00\x00")
    header.extend(struct.pack(">II", len(string_tags), len(store)))
    header.extend(index)
    header.extend(store)
    return bytes(header)


def _build_cpio_newc(files: dict[str, bytes]) -> bytes:
    out = bytearray()
    ino = 1
    for rel, content in sorted(files.items()):
        name_bytes = rel.encode("utf-8") + b"\x00"
        hdr = (
            f"070701"
            f"{ino:08x}"
            f"{0o100644:08x}"
            f"{0:08x}{0:08x}{1:08x}{0:08x}"
            f"{len(content):08x}"
            f"{0:08x}{0:08x}{0:08x}{0:08x}"
            f"{len(name_bytes):08x}"
            f"{0:08x}"
        ).encode("ascii")
        out.extend(hdr)
        out.extend(name_bytes)
        while len(out) % 4 != 0:
            out.append(0)
        out.extend(content)
        while len(out) % 4 != 0:
            out.append(0)
        ino += 1
    trailer = b"TRAILER!!!\x00"
    hdr = (
        f"070701"
        f"{0:08x}{0:08x}{0:08x}{0:08x}{1:08x}{0:08x}{0:08x}"
        f"{0:08x}{0:08x}{0:08x}{0:08x}{len(trailer):08x}{0:08x}"
    ).encode("ascii")
    out.extend(hdr)
    out.extend(trailer)
    while len(out) % 4 != 0:
        out.append(0)
    return bytes(out)


def _write_rpm(
    path: Path,
    *,
    version: str,
    release: str,
    arch: str,
    bundle_files: dict[str, bytes],
    extra_files: dict[str, bytes] | None = None,
) -> None:
    lead = bytearray(96)
    lead[0:4] = b"\xed\xab\xee\xdb"
    lead[4:6] = b"\x03\x00"
    sig_header = _build_rpm_header([(1000, "sig")])
    sig_pad = (8 - (len(sig_header) % 8)) % 8
    main_header = _build_rpm_header(
        [
            (1000, "xconnect"),
            (1001, version),
            (1002, release),
            (1022, arch),
            (1125, "gzip"),
        ]
    )
    cpio_entries = {f"./opt/xconnect/{rel}": data for rel, data in bundle_files.items()}
    for rel, data in (extra_files or {}).items():
        cpio_entries[f"./{rel}"] = data
    gz_payload = gzip.compress(_build_cpio_newc(cpio_entries))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(bytes(lead) + sig_header + (b"\x00" * sig_pad) + main_header + gz_payload)


def _make_appx_manifest(
    *,
    version: str,
    arch: str = "x64",
    identity_name: str = "XWorkTechnologiesLLC.XConnectVPN",
    publisher: str = "CN=EDD502A5-F6B0-4D7D-928F-27E2789CC99B",
    capabilities: tuple[str, ...] = ("internetClient", "runFullTrust"),
) -> bytes:
    caps_xml = "\n".join(
        f'    <rescap:Capability Name="{c}" />' if c == "runFullTrust" else f'    <Capability Name="{c}" />'
        for c in capabilities
    )
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10" '
        'xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities">\n'
        f'  <Identity Name="{identity_name}" Publisher="{publisher}" Version="{version}" ProcessorArchitecture="{arch}" />\n'
        "  <Properties><PublisherDisplayName>XWork Technologies LLC</PublisherDisplayName></Properties>\n"
        f"  <Capabilities>\n{caps_xml}\n  </Capabilities>\n"
        "</Package>\n"
    ).encode("utf-8")


def _make_apple_plist(bundle_id: str, short_version: str, build_version: str) -> bytes:
    return plistlib.dumps(
        {
            "CFBundleIdentifier": bundle_id,
            "CFBundleShortVersionString": short_version,
            "CFBundleVersion": build_version,
        }
    )


def _make_apple_entitlements() -> bytes:
    return plistlib.dumps(
        {
            "com.apple.security.application-groups": ["group.plus.svc.xconnect"],
            "com.apple.developer.networking.networkextension": ["packet-tunnel-provider"],
        }
    )


def _make_android_manifest_xml(version_name: str, version_code: str, *, include_system_exempted: bool = True) -> bytes:
    fg = 'android:foregroundServiceType="systemExempted"' if include_system_exempted else ""
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<manifest xmlns:android="http://schemas.android.com/apk/res/android" '
        f'package="plus.svc.xconnect" android:versionName="{version_name}" android:versionCode="{version_code}">\n'
        "  <application>\n"
        f'    <service android:name=".XConnectPacketTunnelService" android:permission="android.permission.BIND_VPN_SERVICE" {fg} />\n'
        "  </application>\n"
        "</manifest>\n"
    ).encode("utf-8")


def _make_windows_core_files() -> dict[str, bytes]:
    return {
        "xconnect.exe": b"MZ-xconnect-exe-binary",
        "flutter_windows.dll": b"MZ-flutter-windows-dll",
        "libgo_native_bridge.dll": b"MZ-libgo-native-bridge-dll",
        "bin/xconnect-core.exe": b"MZ-xconnect-core-exe",
        "wintun.dll": b"MZ-wintun-dll-0.14.1",
        "bin/wintun.dll": b"MZ-wintun-dll-0.14.1",
        "msvcp140.dll": b"MZ-msvcp140",
        "vcruntime140.dll": b"MZ-vcruntime140",
        "vcruntime140_1.dll": b"MZ-vcruntime140-1",
        "data/app.so": b"flutter-aot-windows-app-so",
        "data/icudtl.dat": b"icu-data-table",
        "data/flutter_assets/AssetManifest.json": b"{}",
    }


def _make_linux_core_files() -> dict[str, bytes]:
    return {
        "xconnect": b"\x7fELF-xconnect-linux-bin",
        "lib/libgo_native_bridge.so": b"\x7fELF-libgo-native-bridge",
        "lib/libflutter_linux_gtk.so": b"\x7fELF-flutter-linux-gtk",
        "lib/libapp.so": b"\x7fELF-flutter-app-so",
        "data/icudtl.dat": b"icu-data-table-linux",
        "data/flutter_assets/AssetManifest.json": b"{}",
    }


def _make_macos_core_files(app_ver: str, build_num: str) -> dict[str, bytes]:
    return {
        "Contents/MacOS/xconnect": b"macho-macos-xconnect",
        "Contents/Info.plist": _make_apple_plist("plus.svc.xconnect", app_ver, build_num),
        "Contents/Frameworks/libxray_bridge.dylib": b"macho-libxray-bridge",
        "Contents/PlugIns/PacketTunnel.appex/Contents/Info.plist": _make_apple_plist(
            "plus.svc.xconnect.PacketTunnel", app_ver, build_num
        ),
        "Contents/PlugIns/PacketTunnel.appex/Contents/MacOS/PacketTunnel": b"macho-packet-tunnel",
    }


def _make_ios_core_files(app_ver: str, build_num: str) -> dict[str, bytes]:
    return {
        "Runner": b"macho-ios-runner",
        "Info.plist": _make_apple_plist("plus.svc.xconnect", app_ver, build_num),
        "PlugIns/PacketTunnel.appex/Info.plist": _make_apple_plist(
            "plus.svc.xconnect.PacketTunnel", app_ver, build_num
        ),
        "PlugIns/PacketTunnel.appex/PacketTunnel": b"macho-ios-packet-tunnel",
    }


def _make_android_core_files(app_ver: str, build_num: str) -> dict[str, bytes]:
    return {
        "lib/arm64-v8a/libgo_native_bridge.so": b"\x7fELF-arm64-bridge",
        "lib/armeabi-v7a/libgo_native_bridge.so": b"\x7fELF-armv7-bridge",
        "lib/x86_64/libgo_native_bridge.so": b"\x7fELF-x86_64-bridge",
        "lib/arm64-v8a/libapp.so": b"\x7fELF-arm64-app",
        "lib/arm64-v8a/libflutter.so": b"\x7fELF-arm64-flutter",
        "lib/arm64-v8a/libsqlite3.so": b"\x7fELF-arm64-sqlite3",
        "assets/flutter_assets/AssetManifest.json": b"{}",
        "AndroidManifest.xml": _make_android_manifest_xml(app_ver, build_num),
    }


class _QuietHandler(SimpleHTTPRequestHandler):
    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        return


class ReleaseGovernanceTests(unittest.TestCase):
    def setUp(self) -> None:
        self.app_version, self.build_number, self.pubspec_raw = spec.read_pubspec_version(REPO_ROOT)
        self.vmap = spec.compute_platform_version_map(self.app_version, self.build_number)
        self.commit_sha = "1111111111111111111111111111111111111111"
        self.other_commit_sha = "2222222222222222222222222222222222222222"
        self.release_tag = f"v{self.app_version}-{self.build_number}"
        self.run_id = "7001"

    def _build_full_5_platform_release(self, root: Path, *, commit_sha: str | None = None, run_id: str | None = None) -> tuple[Path, Path]:
        commit = commit_sha or self.commit_sha
        rid = run_id or self.run_id
        staging = root / "staging"
        artifacts_dir = root / "release-artifacts"
        artifacts_dir.mkdir(parents=True, exist_ok=True)

        # 1. Windows single bundle -> ZIP, Portable EXE, MSI, Store MSIX, Local MSIX
        win_bundle_dir = staging / "win-runtime"
        win_files = _make_windows_core_files()
        _write_dir_files(win_bundle_dir, win_files)
        win_bm = artifacts_dir / "payload-manifest-windows-x64-windows-x64-standard.json"
        rm.emit_bundle_manifest(
            root=win_bundle_dir,
            output=win_bm,
            platform="windows",
            arch="x64",
            variant="windows-x64-standard",
            build_run_id=rid,
            git_commit_sha=commit,
            repo_root=REPO_ROOT,
        )

        win_zip = artifacts_dir / "xconnect-windows.zip"
        _write_zip(win_zip, win_files)
        rm.record_artifact_provenance(
            artifact=win_zip,
            bundle_manifest_path=win_bm,
            channel="github-direct",
            fmt="zip",
            output=artifacts_dir / "xconnect-windows.zip.provenance.json",
            allowed_diffs=["outer-wrapper"],
        )

        win_exe = artifacts_dir / "xconnect-windows-portable.exe"
        portable_files = dict(win_files)
        portable_files["xconnect_runtime.exe"] = portable_files.pop("xconnect.exe")
        _write_zip(win_exe, portable_files, prefix_bytes=b"MZ\x90\x00portable-launcher-stub")
        rm.record_artifact_provenance(
            artifact=win_exe,
            bundle_manifest_path=win_bm,
            channel="github-direct",
            fmt="exe",
            output=artifacts_dir / "xconnect-windows-portable.exe.provenance.json",
            allowed_diffs=["outer-wrapper", "portable-launcher"],
        )

        win_msi = artifacts_dir / "xconnect-windows.msi"
        win_msi.write_bytes(
            b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"
            + f"ProductVersion={self.vmap['windows']['msiVersion']};UpgradeCode=D0F4C9A0-ED57-4F14-BB65-30B5CFC8CB0A".encode("ascii")
        )
        rm.record_artifact_provenance(
            artifact=win_msi,
            bundle_manifest_path=win_bm,
            channel="github-direct",
            fmt="msi",
            output=artifacts_dir / "xconnect-windows.msi.provenance.json",
            allowed_diffs=["outer-wrapper"],
        )

        win_store_msix = artifacts_dir / f"xconnect-store-x64-{self.vmap['windows']['msixStoreVersion']}.msix"
        msix_files = dict(win_files)
        msix_files["AppxManifest.xml"] = _make_appx_manifest(version=self.vmap["windows"]["msixStoreVersion"])
        msix_files["AppxBlockMap.xml"] = b"<BlockMap/>"
        msix_files["[Content_Types].xml"] = b"<Types/>"
        msix_files["resources.pri"] = b"mrm_pri2"
        msix_files["Images/logo.png"] = b"\x89PNG"
        _write_zip(win_store_msix, msix_files)
        rm.record_artifact_provenance(
            artifact=win_store_msix,
            bundle_manifest_path=win_bm,
            channel="microsoft-store",
            fmt="msix",
            output=artifacts_dir / f"{win_store_msix.name}.provenance.json",
            allowed_diffs=["store-metadata"],
        )

        # 2. Linux single bundle -> tar.gz, zip, deb, rpm
        lin_bundle_dir = staging / "linux-runtime"
        lin_files = _make_linux_core_files()
        _write_dir_files(lin_bundle_dir, lin_files)
        lin_bm = artifacts_dir / "payload-manifest-linux-x64-linux-x64-glibc-ubuntu2204.json"
        rm.emit_bundle_manifest(
            root=lin_bundle_dir,
            output=lin_bm,
            platform="linux",
            arch="x64",
            variant="linux-x64-glibc-ubuntu2204",
            build_run_id=rid,
            git_commit_sha=commit,
            repo_root=REPO_ROOT,
            metadata={"osBaseline": "ubuntu-22.04", "glibcVersion": "2.35"},
        )

        lin_tar = artifacts_dir / "xconnect-linux-x64.tar.gz"
        _write_tar_gz(lin_tar, lin_files)
        rm.record_artifact_provenance(
            artifact=lin_tar,
            bundle_manifest_path=lin_bm,
            channel="github-direct",
            fmt="tar.gz",
            output=artifacts_dir / "xconnect-linux-x64.tar.gz.provenance.json",
            allowed_diffs=["outer-wrapper"],
        )

        desktop_extras = {
            "usr/bin/xconnect": b"#!/usr/bin/env bash\nexec /opt/xconnect/xconnect \"$@\"\n",
            "usr/share/applications/xconnect.desktop": b"[Desktop Entry]\nName=XConnect\n",
            "usr/libexec/xconnect/xconnect-net-helper": b"#!/usr/bin/env bash\n",
            "usr/share/polkit-1/actions/org.xconnect.policy": b"<policyconfig/>",
            "etc/ld.so.conf.d/xconnect.conf": b"/opt/xconnect/lib\n",
        }
        lin_deb = artifacts_dir / "xconnect-linux-amd64.deb"
        _write_deb(
            lin_deb,
            version=self.vmap["linux"]["debVersion"],
            arch="amd64",
            bundle_files=lin_files,
            extra_files=desktop_extras,
        )
        rm.record_artifact_provenance(
            artifact=lin_deb,
            bundle_manifest_path=lin_bm,
            channel="github-direct",
            fmt="deb",
            output=artifacts_dir / "xconnect-linux-amd64.deb.provenance.json",
            allowed_diffs=["outer-wrapper", "linux-desktop-integration"],
        )

        lin_rpm = artifacts_dir / "xconnect-linux-x86_64.rpm"
        _write_rpm(
            lin_rpm,
            version=self.vmap["linux"]["rpmVersion"],
            release=self.vmap["linux"]["rpmRelease"],
            arch="x86_64",
            bundle_files=lin_files,
            extra_files=desktop_extras,
        )
        rm.record_artifact_provenance(
            artifact=lin_rpm,
            bundle_manifest_path=lin_bm,
            channel="github-direct",
            fmt="rpm",
            output=artifacts_dir / "xconnect-linux-x86_64.rpm.provenance.json",
            allowed_diffs=["outer-wrapper", "linux-desktop-integration"],
        )

        # 3. macOS direct bundle -> zip
        mac_bundle_dir = staging / "xconnect.app"
        mac_files = _make_macos_core_files(self.app_version, self.build_number)
        _write_dir_files(mac_bundle_dir, mac_files)
        mac_bm = artifacts_dir / "payload-manifest-macos-arm64-macos-arm64-direct.json"
        rm.emit_bundle_manifest(
            root=mac_bundle_dir,
            output=mac_bm,
            platform="macos",
            arch="arm64",
            variant="macos-arm64-direct",
            build_run_id=rid,
            git_commit_sha=commit,
            repo_root=REPO_ROOT,
        )
        mac_zip = artifacts_dir / "xconnect-macos-arm64.zip"
        mac_zip_files = {f"xconnect.app/{k}": v for k, v in mac_files.items()}
        mac_zip_files["xconnect.app/Contents/_CodeSignature/CodeResources"] = b"<plist/>"
        _write_zip(mac_zip, mac_zip_files)
        rm.record_artifact_provenance(
            artifact=mac_zip,
            bundle_manifest_path=mac_bm,
            channel="github-direct",
            fmt="zip",
            output=artifacts_dir / "xconnect-macos-arm64.zip.provenance.json",
            allowed_diffs=["outer-wrapper", "signature"],
        )

        # 4. iOS signed appstore bundle -> IPA (TestFlight/App Store shared build)
        ios_bundle_dir = staging / "Runner.app"
        ios_files = _make_ios_core_files(self.app_version, self.build_number)
        _write_dir_files(ios_bundle_dir, ios_files)
        ios_bm = artifacts_dir / "payload-manifest-ios-arm64-ios-arm64-appstore.json"
        rm.emit_bundle_manifest(
            root=ios_bundle_dir,
            output=ios_bm,
            platform="ios",
            arch="arm64",
            variant="ios-arm64-appstore",
            build_run_id=rid,
            git_commit_sha=commit,
            repo_root=REPO_ROOT,
        )
        ios_ipa = artifacts_dir / "xconnect.ipa"
        ipa_files = {f"Payload/Runner.app/{k}": v for k, v in ios_files.items()}
        ipa_files["Payload/Runner.app/_CodeSignature/CodeResources"] = b"<plist/>"
        ipa_files["Payload/Runner.app/embedded.mobileprovision"] = b"provision"
        ipa_files["Payload/Runner.app/archived-expanded-entitlements.xcent"] = _make_apple_entitlements()
        _write_zip(ios_ipa, ipa_files)
        rm.record_artifact_provenance(
            artifact=ios_ipa,
            bundle_manifest_path=ios_bm,
            channel="app-store",
            fmt="ipa",
            output=artifacts_dir / "xconnect.ipa.provenance.json",
            allowed_diffs=["outer-wrapper", "signature", "store-metadata"],
        )

        # 5. Android single release bundle -> Play AAB + bundletool universal APK
        and_bundle_dir = staging / "android-runtime"
        and_files = _make_android_core_files(self.app_version, self.build_number)
        _write_dir_files(and_bundle_dir, and_files)
        and_bm = artifacts_dir / "payload-manifest-android-universal-android-universal-release.json"
        rm.emit_bundle_manifest(
            root=and_bundle_dir,
            output=and_bm,
            platform="android",
            arch="universal",
            variant="android-universal-release",
            build_run_id=rid,
            git_commit_sha=commit,
            repo_root=REPO_ROOT,
        )
        and_aab = artifacts_dir / "app-release.aab"
        aab_files = {}
        for rel, content in and_files.items():
            if rel == "AndroidManifest.xml":
                aab_files["base/manifest/AndroidManifest.xml"] = content
            else:
                aab_files[f"base/{rel}"] = content
        aab_files["BundleConfig.pb"] = b"bundle-config"
        aab_files["META-INF/MANIFEST.MF"] = b"Manifest-Version: 1.0\n"
        aab_files["META-INF/UPLOAD.RSA"] = b"XConnect-Release-Upload-Key"
        _write_zip(and_aab, aab_files)
        rm.record_artifact_provenance(
            artifact=and_aab,
            bundle_manifest_path=and_bm,
            channel="google-play",
            fmt="aab",
            output=artifacts_dir / "app-release.aab.provenance.json",
            allowed_diffs=["android-signing-metadata", "android-bundle-container"],
        )

        and_apk = artifacts_dir / "app-release.apk"
        apk_files = dict(and_files)
        # Simulate binary AXML encoding difference (UTF-16LE tokens) vs AAB proto manifest
        axml_tokens = (
            "plus.svc.xconnect\x00XConnectPacketTunnelService\x00"
            "android.permission.BIND_VPN_SERVICE\x00systemExempted\x00"
        ).encode("utf-16le")
        apk_files["AndroidManifest.xml"] = b"\x03\x00\x08\x00" + axml_tokens
        apk_files["resources.arsc"] = b"arsc-table"
        apk_files["META-INF/MANIFEST.MF"] = b"Manifest-Version: 1.0\n"
        apk_files["META-INF/CERT.RSA"] = b"XConnect-Release-Upload-Key"
        _write_zip(and_apk, apk_files)
        rm.record_artifact_provenance(
            artifact=and_apk,
            bundle_manifest_path=and_bm,
            channel="github-direct",
            fmt="apk",
            output=artifacts_dir / "app-release.apk.provenance.json",
            allowed_diffs=["android-signing-metadata", "android-bundle-container"],
        )

        manifest_path = artifacts_dir / "release-manifest.json"
        rm.generate_release_manifest(
            repo_root=REPO_ROOT,
            artifacts_dir=artifacts_dir,
            output=manifest_path,
            release_tag=self.release_tag,
            release_channel="stable",
            git_commit_sha=commit,
            git_ref=f"refs/tags/{self.release_tag}",
            build_run_id=rid,
        )
        return artifacts_dir, manifest_path

    def test_01_full_5_platform_release_passes_generation_and_provenance_gate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            artifacts_dir, manifest_path = self._build_full_5_platform_release(Path(tmp))
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

            self.assertEqual(manifest["schemaVersion"], 1)
            self.assertEqual(manifest["gitCommitSha"], self.commit_sha)
            self.assertEqual(manifest["appVersion"], self.app_version)
            self.assertEqual(manifest["buildNumber"], self.build_number)
            self.assertTrue(manifest["formalRelease"])
            self.assertEqual(set(manifest["platformVersionMap"].keys()), {"windows", "macos", "linux", "ios", "android"})
            self.assertTrue(manifest["dependencyLocks"]["submodules"]["libXray"]["commitSha"])
            self.assertEqual(manifest["dependencyLocks"]["files"]["go_core/go.mod"]["status"], "present")
            self.assertEqual(len(manifest["upstreamBundles"]), 5)
            self.assertEqual(len(manifest["artifacts"]), 11)

            report = vrp.verify_release(
                manifest_path=manifest_path,
                artifacts_dir=artifacts_dir,
                update_manifest_status=True,
            )
            self.assertEqual(report["status"], "passed", msg=f"Unexpected errors: {report['errors']}")
            updated = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertTrue(all(a["verificationStatus"] == "passed" for a in updated["artifacts"]))

    def test_02_different_commit_sharing_same_formal_version_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            _, prev_manifest = self._build_full_5_platform_release(tmp_path / "run1", commit_sha=self.commit_sha, run_id="7001")
            cand_dir, cand_manifest = self._build_full_5_platform_release(
                tmp_path / "run2", commit_sha=self.other_commit_sha, run_id="7002"
            )

            report = vrp.verify_release(
                manifest_path=cand_manifest,
                artifacts_dir=cand_dir,
                existing_manifest_path=prev_manifest,
            )
            self.assertEqual(report["status"], "failed")
            self.assertTrue(any("different_commit_same_version" in e for e in report["errors"]))

            # Also verify CLI exits non-zero
            proc = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_DIR / "release_manifest.py"),
                    "validate",
                    "--manifest",
                    str(cand_manifest),
                    "--existing-manifest",
                    str(prev_manifest),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("different_commit_same_version", proc.stderr)

    def test_03_mixing_artifacts_from_different_run_ids_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            artifacts_dir, manifest_path = self._build_full_5_platform_release(Path(tmp))
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["artifacts"][0]["buildRunId"] = "99999"
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            report = vrp.verify_release(manifest_path=manifest_path, artifacts_dir=artifacts_dir)
            self.assertEqual(report["status"], "failed")
            self.assertTrue(any("mixed_workflow_run" in e for e in report["errors"]))

    def test_04_missing_core_payload_files_fail_closed_across_platforms(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)

            # A. Windows missing bin/xconnect-core.exe, wintun.dll, libgo_native_bridge.dll, vcruntime140.dll
            win_base = _make_windows_core_files()
            win_dir = tmp_path / "win-ok"
            _write_dir_files(win_dir, win_base)
            win_bm_path = tmp_path / "win-bm.json"
            win_bm = rm.emit_bundle_manifest(
                root=win_dir,
                output=win_bm_path,
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                build_run_id="1",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )

            for critical in ("bin/xconnect-core.exe", "wintun.dll", "bin/wintun.dll", "libgo_native_bridge.dll", "vcruntime140.dll"):
                broken = dict(win_base)
                del broken[critical]
                broken_zip = tmp_path / f"broken-{critical.replace('/', '_')}.zip"
                _write_zip(broken_zip, broken)
                errs = vrp.verify_single_artifact(
                    artifact=broken_zip,
                    bundle=win_bm,
                    platform="windows",
                    arch="x64",
                    variant="windows-x64-standard",
                    channel="github-direct",
                    fmt="zip",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["outer-wrapper"],
                )
                self.assertTrue(any("missing_core_file" in e and critical in e for e in errs), msg=f"{critical}: {errs}")

            # B. iOS missing PacketTunnel extension
            ios_base = _make_ios_core_files(self.app_version, self.build_number)
            ios_dir = tmp_path / "ios-ok"
            _write_dir_files(ios_dir, ios_base)
            ios_bm = rm.emit_bundle_manifest(
                root=ios_dir,
                output=tmp_path / "ios-bm.json",
                platform="ios",
                arch="arm64",
                variant="ios-arm64-sideload-unsigned",
                build_run_id="1",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            broken_ios = {f"Payload/Runner.app/{k}": v for k, v in ios_base.items() if "PacketTunnel" not in k}
            broken_ipa = tmp_path / "broken.ipa"
            _write_zip(broken_ipa, broken_ios)
            ios_errs = vrp.verify_single_artifact(
                artifact=broken_ipa,
                bundle=ios_bm,
                platform="ios",
                arch="arm64",
                variant="ios-arm64-sideload-unsigned",
                channel="sideload",
                fmt="ipa",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["outer-wrapper"],
            )
            self.assertTrue(any("PacketTunnel" in e for e in ios_errs), msg=str(ios_errs))

            # C. Android missing libgo_native_bridge.so or systemExempted
            and_base = _make_android_core_files(self.app_version, self.build_number)
            and_dir = tmp_path / "and-ok"
            _write_dir_files(and_dir, and_base)
            and_bm = rm.emit_bundle_manifest(
                root=and_dir,
                output=tmp_path / "and-bm.json",
                platform="android",
                arch="universal",
                variant="android-universal-release",
                build_run_id="1",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            broken_and = dict(and_base)
            del broken_and["lib/arm64-v8a/libgo_native_bridge.so"]
            broken_and["AndroidManifest.xml"] = _make_android_manifest_xml(
                self.app_version, self.build_number, include_system_exempted=False
            )
            broken_and["META-INF/CERT.RSA"] = b"ReleaseKey"
            broken_apk = tmp_path / "broken.apk"
            _write_zip(broken_apk, broken_and)
            and_errs = vrp.verify_single_artifact(
                artifact=broken_apk,
                bundle=and_bm,
                platform="android",
                arch="universal",
                variant="android-universal-release",
                channel="github-direct",
                fmt="apk",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["android-signing-metadata", "android-bundle-container"],
            )
            self.assertTrue(any("lib/arm64-v8a/libgo_native_bridge.so" in e for e in and_errs), msg=str(and_errs))
            self.assertTrue(any("systemExempted" in e for e in and_errs), msg=str(and_errs))

            # D. Forbidden nested archive pollution inside Linux DEB (/opt/xconnect/xconnect-linux.zip)
            lin_base = _make_linux_core_files()
            lin_dir = tmp_path / "lin-ok"
            _write_dir_files(lin_dir, lin_base)
            lin_bm = rm.emit_bundle_manifest(
                root=lin_dir,
                output=tmp_path / "lin-bm.json",
                platform="linux",
                arch="x64",
                variant="linux-x64-glibc-ubuntu2204",
                build_run_id="1",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            polluted = dict(lin_base)
            polluted["xconnect-linux.zip"] = b"PK\x03\x04polluted"
            polluted_deb = tmp_path / "polluted.deb"
            _write_deb(
                polluted_deb,
                version=self.vmap["linux"]["debVersion"],
                arch="amd64",
                bundle_files=polluted,
            )
            lin_errs = vrp.verify_single_artifact(
                artifact=polluted_deb,
                bundle=lin_bm,
                platform="linux",
                arch="x64",
                variant="linux-x64-glibc-ubuntu2204",
                channel="github-direct",
                fmt="deb",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["outer-wrapper", "linux-desktop-integration"],
            )
            self.assertTrue(any("forbidden_nested_payload" in e for e in lin_errs), msg=str(lin_errs))

    def test_05_unregistered_payload_diffs_fail_while_registered_allowed_diffs_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            win_base = _make_windows_core_files()
            win_dir = tmp_path / "win-base"
            _write_dir_files(win_dir, win_base)
            win_bm = rm.emit_bundle_manifest(
                root=win_dir,
                output=tmp_path / "win-bm.json",
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                build_run_id="1",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )

            # 1. Local MSIX with registered signature + store-metadata PASSES
            local_msix = tmp_path / "local.msix"
            msix_ok = dict(win_base)
            msix_ok["AppxManifest.xml"] = _make_appx_manifest(version=self.vmap["windows"]["msixLocalVersion"])
            msix_ok["AppxSignature.p7x"] = b"local-self-signed-sig"
            msix_ok["Images/logo.png"] = b"\x89PNG"
            _write_zip(local_msix, msix_ok)
            ok_errs = vrp.verify_single_artifact(
                artifact=local_msix,
                bundle=win_bm,
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                channel="local-msix",
                fmt="msix",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["store-metadata", "signature"],
            )
            self.assertEqual(ok_errs, [])

            # 2. Mutated core binary in MSIX FAILS CLOSED
            mutated_msix = tmp_path / "mutated.msix"
            msix_bad_hash = dict(msix_ok)
            msix_bad_hash["data/app.so"] = b"recompiled-different-app-so"
            _write_zip(mutated_msix, msix_bad_hash)
            hash_errs = vrp.verify_single_artifact(
                artifact=mutated_msix,
                bundle=win_bm,
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                channel="local-msix",
                fmt="msix",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["store-metadata", "signature"],
            )
            self.assertTrue(any("core_file_hash_mismatch" in e and "data/app.so" in e for e in hash_errs), msg=str(hash_errs))

            # 3. Unregistered extra file in MSIX FAILS CLOSED
            extra_msix = tmp_path / "extra.msix"
            msix_extra = dict(msix_ok)
            msix_extra["unregistered_injected.dll"] = b"surprise"
            _write_zip(extra_msix, msix_extra)
            extra_errs = vrp.verify_single_artifact(
                artifact=extra_msix,
                bundle=win_bm,
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                channel="local-msix",
                fmt="msix",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["store-metadata", "signature"],
            )
            self.assertTrue(any("unregistered_extra_file" in e and "unregistered_injected.dll" in e for e in extra_errs))

            # 4. Store MSIX with AppxSignature.p7x FAILS CLOSED
            signed_store_msix = tmp_path / "store-signed.msix"
            msix_store_signed = dict(win_base)
            msix_store_signed["AppxManifest.xml"] = _make_appx_manifest(version=self.vmap["windows"]["msixStoreVersion"])
            msix_store_signed["AppxSignature.p7x"] = b"should-not-be-signed"
            _write_zip(signed_store_msix, msix_store_signed)
            store_errs = vrp.verify_single_artifact(
                artifact=signed_store_msix,
                bundle=win_bm,
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                channel="microsoft-store",
                fmt="msix",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["store-metadata", "signature"],
            )
            self.assertTrue(any("store_msix_must_be_unsigned" in e for e in store_errs))

            # 5. compare-bundles: allowed diff passes, unregistered diff fails
            win_dir2 = tmp_path / "win-sig"
            win_with_sig = dict(win_base)
            win_with_sig["AppxSignature.p7x"] = b"sig"
            _write_dir_files(win_dir2, win_with_sig)
            win_bm2 = rm.emit_bundle_manifest(
                root=win_dir2,
                output=tmp_path / "win-bm2.json",
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                build_run_id="1",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            self.assertEqual(vrp.compare_bundle_manifests(win_bm, win_bm2, allowed_diffs=["signature"]), [])
            cmp_errs = vrp.compare_bundle_manifests(win_bm, win_bm2, allowed_diffs=[])
            self.assertTrue(any("unregistered_added_file" in e for e in cmp_errs))

    def test_06_silent_replacement_of_published_formal_release_blocked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            _, prev_manifest_path = self._build_full_5_platform_release(tmp_path / "orig", commit_sha=self.commit_sha, run_id="7001")
            cand_dir, cand_manifest_path = self._build_full_5_platform_release(tmp_path / "rebuild", commit_sha=self.commit_sha, run_id="7002")

            # Tamper one artifact hash in candidate rebuild (simulating non-deterministic / silent replacement)
            cand_manifest = json.loads(cand_manifest_path.read_text(encoding="utf-8"))
            cand_manifest["artifacts"][0]["sha256"] = "0" * 64
            cand_manifest_path.write_text(json.dumps(cand_manifest), encoding="utf-8")

            prev_manifest = json.loads(prev_manifest_path.read_text(encoding="utf-8"))
            immut_errs = rm.check_immutability(cand_manifest, existing_manifest=prev_manifest)
            self.assertTrue(any("silent_artifact_replacement" in e for e in immut_errs), msg=str(immut_errs))

            # Also verify github_release_upload.sh blocks clobbering an existing formal release tag!
            mock_bin = tmp_path / "mock-bin"
            mock_bin.mkdir()
            gh_log = tmp_path / "gh.log"
            mock_gh = mock_bin / "gh"
            mock_gh.write_text(
                "#!/usr/bin/env bash\n"
                f'echo "$@" >> "{gh_log}"\n'
                'if [[ "$1" == "release" && "$2" == "view" ]]; then exit 0; fi\n'
                "exit 0\n",
                encoding="utf-8",
            )
            mock_gh.chmod(mock_gh.stat().st_mode | stat.S_IXUSR)

            upload_dir = tmp_path / "upload"
            upload_dir.mkdir()
            (upload_dir / "xconnect-windows.zip").write_bytes(b"payload")

            env_formal = dict(os.environ)
            env_formal.update(
                {
                    "GH_BIN": str(mock_gh),
                    "GITHUB_REPOSITORY": "ai-workspace-xstream/xconnect-app",
                    "RELEASE_TAG": self.release_tag,
                    "RELEASE_CHANNEL": "stable",
                }
            )
            proc_formal = subprocess.run(
                ["bash", str(SCRIPT_DIR / "github_release_upload.sh"), str(upload_dir)],
                env=env_formal,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(proc_formal.returncode, 0)
            self.assertIn("immutability_guard", proc_formal.stderr)
            self.assertNotIn("--clobber", gh_log.read_text(encoding="utf-8"))

            # Non-formal latest tag IS allowed to update
            env_latest = dict(env_formal)
            env_latest.update({"RELEASE_TAG": "latest-7001-1111111", "RELEASE_CHANNEL": "latest"})
            proc_latest = subprocess.run(
                ["bash", str(SCRIPT_DIR / "github_release_upload.sh"), str(upload_dir)],
                env=env_latest,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc_latest.returncode, 0, msg=proc_latest.stderr)
            self.assertIn("--clobber", gh_log.read_text(encoding="utf-8"))

    def test_07_variant_spoofing_and_duplicate_compile_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            artifacts_dir, manifest_path = self._build_full_5_platform_release(tmp_path)
            base_manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

            # A. Spoofing: ios-arm64-sideload-unsigned claiming app-store
            m_spoof = json.loads(json.dumps(base_manifest))
            for b in m_spoof["upstreamBundles"]:
                if b["platform"] == "ios":
                    b["variant"] = "ios-arm64-sideload-unsigned"
            for a in m_spoof["artifacts"]:
                if a["platform"] == "ios":
                    a["variant"] = "ios-arm64-sideload-unsigned"
                    a["channel"] = "app-store"
            errs_spoof = rm.validate_release_manifest(m_spoof)
            self.assertTrue(any("variant_channel_spoofing" in e for e in errs_spoof), msg=str(errs_spoof))

            # B. Spoofing: APK claiming google-play channel
            m_apk_play = json.loads(json.dumps(base_manifest))
            for a in m_apk_play["artifacts"]:
                if a["name"] == "app-release.apk":
                    a["channel"] = "google-play"
            errs_apk = rm.validate_release_manifest(m_apk_play)
            self.assertTrue(any("variant_spoofing" in e for e in errs_apk), msg=str(errs_apk))

            # C. Duplicate independent compile for the SAME variant (Windows MSIX uses different bundleId than ZIP)
            m_dup = json.loads(json.dumps(base_manifest))
            win_bundle = next(b for b in m_dup["upstreamBundles"] if b["platform"] == "windows")
            win_bundle_2 = json.loads(json.dumps(win_bundle))
            win_bundle_2["bundleId"] = win_bundle["bundleId"] + "-independent-recompile"
            m_dup["upstreamBundles"].append(win_bundle_2)
            for a in m_dup["artifacts"]:
                if a["format"] == "msix":
                    a["upstreamBundleId"] = win_bundle_2["bundleId"]
            errs_dup = rm.validate_release_manifest(m_dup)
            self.assertTrue(any("duplicate_compile_for_variant" in e for e in errs_dup), msg=str(errs_dup))

    def test_08_distribution_mirror_consistency_and_download_hash_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            artifacts_dir, manifest_path = self._build_full_5_platform_release(tmp_path / "build")

            # Stage identical global mirror, cn mirror, and GitHub release over real local HTTP server
            http_root = tmp_path / "http"
            global_root = http_root / "global"
            cn_root = http_root / "cn"
            gh_root = http_root / "github" / self.release_tag
            gh_root.mkdir(parents=True, exist_ok=True)

            # Build release matrix staging using build_release_matrix.py with --release-manifest
            subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_DIR / "build_release_matrix.py"),
                    "--artifacts-dir",
                    str(artifacts_dir),
                    "--output-dir",
                    str(global_root),
                    "--repo",
                    "ai-workspace-xstream/xconnect-app",
                    "--tag",
                    self.release_tag,
                    "--version",
                    self.app_version,
                    "--build-number",
                    self.build_number,
                    "--msi-version",
                    self.vmap["windows"]["msiVersion"],
                    "--channel",
                    "stable",
                    "--commit-sha",
                    self.commit_sha,
                    "--release-manifest",
                    str(manifest_path),
                ],
                check=True,
            )
            shutil.copytree(global_root, cn_root)

            # Populate GitHub Release directory with manifest + all artifacts
            shutil.copy2(manifest_path, gh_root / "release-manifest.json")
            for p in artifacts_dir.iterdir():
                if p.is_file() and not p.name.endswith(".json"):
                    shutil.copy2(p, gh_root / p.name)

            handler = partial(_QuietHandler, directory=str(http_root))
            server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                base = f"http://127.0.0.1:{port}"
                # 1. All 3 endpoints match -> PASS
                ok_report = vdc.verify_distribution_consistency(
                    manifest_path=manifest_path,
                    repo="ai-workspace-xstream/xconnect-app",
                    tag=self.release_tag,
                    mirrors=[
                        ("global", f"{base}/global/releases/xconnect"),
                        ("cn", f"{base}/cn/releases/xconnect"),
                    ],
                    github_release_base=f"{base}/github/{self.release_tag}",
                    site_matrix_url=f"{base}/global/releases/xconnect/release-matrix.json",
                    timeout=10.0,
                    retries=0,
                )
                self.assertEqual(ok_report["status"], "passed", msg=f"Errors: {ok_report['errors']}")

                # 2. Tamper ACTUAL downloadable binary on CN mirror while keeping CN matrix.json untouched!
                cn_win_zip = cn_root / "releases" / "xconnect" / self.release_tag / "xconnect-windows.zip"
                cn_win_zip.write_bytes(cn_win_zip.read_bytes() + b"CORRUPTED_MIRROR_BYTE")

                bad_report = vdc.verify_distribution_consistency(
                    manifest_path=manifest_path,
                    repo="ai-workspace-xstream/xconnect-app",
                    tag=self.release_tag,
                    mirrors=[
                        ("global", f"{base}/global/releases/xconnect"),
                        ("cn", f"{base}/cn/releases/xconnect"),
                    ],
                    github_release_base=f"{base}/github/{self.release_tag}",
                    site_matrix_url=f"{base}/global/releases/xconnect/release-matrix.json",
                    timeout=10.0,
                    retries=0,
                )
                self.assertEqual(bad_report["status"], "failed")
                self.assertTrue(any("mirror[cn]: downloaded artifact 'xconnect-windows.zip' mismatch" in e for e in bad_report["errors"]))
                self.assertTrue(any("cross_channel_hash_divergence" in e for e in bad_report["errors"]))
            finally:
                server.shutdown()
                server.server_close()

    def test_09_mobile_aab_root_emit_bundle_and_ios_exclude_globs_and_macos_appstore_hygiene(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)

            # 1. Android: emit-bundle directly from app-release.aab with exclude globs, then verify both AAB & bundletool APK
            and_files = _make_android_core_files(self.app_version, self.build_number)
            aab_path = tmp_path / "app-release.aab"
            aab_entries = {
                ("base/manifest/AndroidManifest.xml" if k == "AndroidManifest.xml" else f"base/{k}"): v
                for k, v in and_files.items()
            }
            aab_entries["BundleConfig.pb"] = b"bundle-config"
            aab_entries["BUNDLE-METADATA/com.android.tools.build.libraries/dependencies.pb"] = b"deps"
            aab_entries["META-INF/MANIFEST.MF"] = b"Manifest-Version: 1.0\n"
            aab_entries["META-INF/UPLOAD.RSA"] = b"ReleaseKey"
            _write_zip(aab_path, aab_entries)

            aab_bm = rm.emit_bundle_manifest(
                root=aab_path,
                output=tmp_path / "android-aab-bm.json",
                platform="android",
                arch="universal",
                variant="android-universal-release",
                build_run_id="8001",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
                exclude_globs=["META-INF/**", "BUNDLE-METADATA/**", "BundleConfig.pb"],
            )

            apk_path = tmp_path / "app-universal-test.apk"
            apk_entries = dict(and_files)
            apk_entries["META-INF/CERT.RSA"] = b"ReleaseKey"
            apk_entries["resources.arsc"] = b"arsc"
            _write_zip(apk_path, apk_entries)

            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=aab_path,
                    bundle=aab_bm,
                    platform="android",
                    arch="universal",
                    variant="android-universal-release",
                    channel="google-play",
                    fmt="aab",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["android-signing-metadata", "android-bundle-container"],
                ),
                [],
            )
            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=apk_path,
                    bundle=aab_bm,
                    platform="android",
                    arch="universal",
                    variant="android-universal-release",
                    channel="bundletool-test",
                    fmt="apk",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["android-signing-metadata", "android-bundle-container"],
                ),
                [],
            )

            # 2. iOS: emit-bundle excluding _CodeSignature/** and embedded.mobileprovision, then verify IPA
            ios_dir = tmp_path / "Runner.app"
            ios_files = _make_ios_core_files(self.app_version, self.build_number)
            ios_with_sig = dict(ios_files)
            ios_with_sig["_CodeSignature/CodeResources"] = b"sig"
            ios_with_sig["PlugIns/PacketTunnel.appex/_CodeSignature/CodeResources"] = b"ext-sig"
            ios_with_sig["embedded.mobileprovision"] = b"prov"
            _write_dir_files(ios_dir, ios_with_sig)

            ios_bm = rm.emit_bundle_manifest(
                root=ios_dir,
                output=tmp_path / "ios-bm.json",
                platform="ios",
                arch="arm64",
                variant="ios-arm64-appstore",
                build_run_id="8001",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
                exclude_globs=["_CodeSignature/**", "*/_CodeSignature/**", "embedded.mobileprovision"],
            )
            self.assertTrue(all("_CodeSignature" not in f["path"] for f in ios_bm["files"]))

            ipa_path = tmp_path / "xconnect.ipa"
            _write_zip(ipa_path, {f"Payload/Runner.app/{k}": v for k, v in ios_with_sig.items()})
            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=ipa_path,
                    bundle=ios_bm,
                    platform="ios",
                    arch="arm64",
                    variant="ios-arm64-appstore",
                    channel="testflight",
                    fmt="ipa",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["outer-wrapper", "signature", "store-metadata"],
                ),
                [],
            )

            # 3. macOS App Store variant rejects bundled runtime-tools/xconnect-mcp
            mac_dir = tmp_path / "xconnect.app"
            mac_files = _make_macos_core_files(self.app_version, self.build_number)
            mac_files["Contents/Resources/runtime-tools/xconnect-mcp/xconnect-mcp"] = b"forbidden-in-mas"
            _write_dir_files(mac_dir, mac_files)
            mac_bm = rm.emit_bundle_manifest(
                root=mac_dir,
                output=tmp_path / "mac-mas-bm.json",
                platform="macos",
                arch="arm64",
                variant="macos-arm64-appstore",
                build_run_id="8001",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            mac_errs = vrp.verify_single_artifact(
                artifact=mac_dir,
                bundle=mac_bm,
                platform="macos",
                arch="arm64",
                variant="macos-arm64-appstore",
                channel="app-store",
                fmt="app.zip",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["signature"],
            )
            self.assertTrue(any("appstore_hygiene_violation" in e for e in mac_errs), msg=str(mac_errs))

            # 4. Guard setup_platform_deps.sh does not use GITHUB_RUN_NUMBER for Android versionCode
            setup_text = (SCRIPT_DIR / "setup_platform_deps.sh").read_text(encoding="utf-8")
            self.assertNotIn("version_code=\"${GITHUB_RUN_NUMBER", setup_text)
            self.assertIn("BASH_REMATCH[3]", setup_text)

    def test_10_verifier_integration_edge_cases(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)

            # 1 & 2. Android binary AXML (FOREGROUND_SERVICE_SYSTEM_EXEMPTED, no literal 'systemExempted'),
            # AAB base/resources.pb + base/root/* + base/res/* -> bundletool APK with v2/v3 APK Sig Block 42 (no v1 RSA)
            and_files = _make_android_core_files(self.app_version, self.build_number)
            aab_path = tmp_path / "real-style.aab"
            aab_entries = {
                ("base/manifest/AndroidManifest.xml" if k == "AndroidManifest.xml" else f"base/{k}"): v
                for k, v in and_files.items()
            }
            # Compiled proto-XML manifest with FOREGROUND_SERVICE_SYSTEM_EXEMPTED (no 'systemExempted' string)
            aab_entries["base/manifest/AndroidManifest.xml"] = (
                b"\x0a\x10plus.svc.xconnect\x00XConnectPacketTunnelService\x00"
                b"android.permission.BIND_VPN_SERVICE\x00"
                b"android.permission.FOREGROUND_SERVICE_SYSTEM_EXEMPTED\x00"
            )
            aab_entries["base/resources.pb"] = b"proto-resources"
            aab_entries["base/native.pb"] = b"proto-native"
            aab_entries["base/assets.pb"] = b"proto-assets"
            aab_entries["base/root/DebugProbesKt.bin"] = b"kt-probes"
            aab_entries["base/res/xml/network_security_config.xml"] = b"proto-res-xml"
            aab_entries["BundleConfig.pb"] = b"bundle-config"
            aab_entries["META-INF/UPLOAD.RSA"] = b"ReleaseKey"
            _write_zip(aab_path, aab_entries)

            aab_bm = rm.emit_bundle_manifest(
                root=aab_path,
                output=tmp_path / "real-aab-bm.json",
                platform="android",
                arch="universal",
                variant="android-universal-release",
                build_run_id="9001",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
                exclude_globs=["META-INF/**", "BUNDLE-METADATA/**", "BundleConfig.pb"],
            )

            # bundletool-derived APK: v2/v3 signature only (APK Sig Block 42 embedded before CD), re-encoded res/, resources.arsc
            apk_path = tmp_path / "bundletool-v2-only.apk"
            apk_entries = dict(and_files)
            apk_entries["AndroidManifest.xml"] = (
                b"\x03\x00\x08\x00"
                + (
                    "plus.svc.xconnect\x00XConnectPacketTunnelService\x00"
                    "android.permission.BIND_VPN_SERVICE\x00"
                    "android.permission.FOREGROUND_SERVICE_SYSTEM_EXEMPTED\x00"
                ).encode("utf-16le")
            )
            apk_entries["resources.arsc"] = b"arsc-compiled"
            apk_entries["res/xml/network_security_config.xml"] = b"axml-res-xml"
            apk_entries["DebugProbesKt.bin"] = b"kt-probes"
            apk_buf = io.BytesIO()
            with zipfile.ZipFile(apk_buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
                for k, v in sorted(apk_entries.items()):
                    zf.writestr(k, v)
            # Inject APK Sig Block 42 marker into ZIP comment (or pre-CD) to simulate v2/v3 signed APK without v1 META-INF/*.RSA
            apk_bytes = apk_buf.getvalue()
            # Append valid ZIP comment containing APK Sig Block 42 marker so zipfile still parses cleanly
            eocd_idx = apk_bytes.rfind(b"PK\x05\x06")
            sig_marker = b"APK Sig Block 42"
            apk_bytes_v2 = apk_bytes[: eocd_idx + 20] + struct.pack("<H", len(sig_marker)) + sig_marker
            apk_path.write_bytes(apk_bytes_v2)

            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=apk_path,
                    bundle=aab_bm,
                    platform="android",
                    arch="universal",
                    variant="android-universal-release",
                    channel="bundletool-test",
                    fmt="apk",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["android-signing-metadata", "android-bundle-container"],
                ),
                [],
            )

            # 3. Windows Portable EXE with Go //go:embed payload.zip followed by >200KB PE/Go symtab trailing bytes
            win_base = _make_windows_core_files()
            win_dir = tmp_path / "win-go-embed"
            _write_dir_files(win_dir, win_base)
            win_bm = rm.emit_bundle_manifest(
                root=win_dir,
                output=tmp_path / "win-go-bm.json",
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                build_run_id="9001",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            portable_files = dict(win_base)
            portable_files["xconnect_runtime.exe"] = portable_files.pop("xconnect.exe")
            zip_buf = io.BytesIO()
            with zipfile.ZipFile(zip_buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
                for k, v in sorted(portable_files.items()):
                    zf.writestr(k, v)
            go_embed_exe = tmp_path / "xconnect-windows-portable.exe"
            pe_prefix = b"MZ\x90\x00" + (b"\x00" * 4096) + b".rdata-go-embed:"
            pe_trailing_symtab = b"GO_SYMTAB_TRAILING" + (b"\xaa" * 250_000)
            go_embed_exe.write_bytes(pe_prefix + zip_buf.getvalue() + pe_trailing_symtab)

            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=go_embed_exe,
                    bundle=win_bm,
                    platform="windows",
                    arch="x64",
                    variant="windows-x64-standard",
                    channel="github-direct",
                    fmt="exe",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["outer-wrapper", "portable-launcher"],
                ),
                [],
            )

            # 4. Linux AppImage remapping keeps extra linuxdeploy usr/lib/*.so under usr/lib/* while checking core libs
            lin_base = _make_linux_core_files()
            lin_dir = tmp_path / "lin-appimage"
            _write_dir_files(lin_dir, lin_base)
            lin_bm = rm.emit_bundle_manifest(
                root=lin_dir,
                output=tmp_path / "lin-ai-bm.json",
                platform="linux",
                arch="x64",
                variant="linux-x64-glibc-ubuntu2204",
                build_run_id="9001",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            upstream_lin_map = vrp._bundle_file_map(lin_bm, platform="linux")
            appdir_extracted = {
                "usr/bin/xconnect": upstream_lin_map["xconnect"],
                "usr/lib/libgo_native_bridge.so": upstream_lin_map["lib/libgo_native_bridge.so"],
                "usr/lib/libflutter_linux_gtk.so": upstream_lin_map["lib/libflutter_linux_gtk.so"],
                "usr/lib/libapp.so": upstream_lin_map["lib/libapp.so"],
                "usr/bin/data/icudtl.dat": upstream_lin_map["data/icudtl.dat"],
                "usr/bin/data/flutter_assets/AssetManifest.json": upstream_lin_map["data/flutter_assets/AssetManifest.json"],
                "usr/lib/libgtk-3.so.0": (1024, "a" * 64),  # extra linuxdeploy runtime lib
                "AppRun": (64, "b" * 64),
                "xconnect.desktop": (64, "c" * 64),
            }
            mapped_ai = vrp._remap_appimage_files(appdir_extracted, upstream_lin_map)
            self.assertEqual(
                vrp._compare_packaged_files_against_bundle(
                    packaged_files=mapped_ai,
                    upstream_files=upstream_lin_map,
                    platform="linux",
                    variant="linux-x64-glibc-ubuntu2204",
                    allowed_diffs=["outer-wrapper", "linux-desktop-integration"],
                ),
                [],
            )

            # 5a. macOS ditto ZIP with __MACOSX/* and nested PacketTunnel embedded.provisionprofile PASSES
            mac_base = _make_macos_core_files(self.app_version, self.build_number)
            mac_dir = tmp_path / "mac-ditto.app"
            _write_dir_files(mac_dir, mac_base)
            mac_bm = rm.emit_bundle_manifest(
                root=mac_dir,
                output=tmp_path / "mac-ditto-bm.json",
                platform="macos",
                arch="arm64",
                variant="macos-arm64-direct",
                build_run_id="9001",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            ditto_zip = tmp_path / "xconnect-macos-arm64.zip"
            ditto_entries = {f"xconnect.app/{k}": v for k, v in mac_base.items()}
            ditto_entries["__MACOSX/xconnect.app/._Contents"] = b"appledouble"
            ditto_entries["xconnect.app/Contents/PlugIns/PacketTunnel.appex/Contents/embedded.provisionprofile"] = b"prov"
            ditto_entries["xconnect.app/Contents/PlugIns/PacketTunnel.appex/Contents/_CodeSignature/CodeResources"] = b"sig"
            _write_zip(ditto_zip, ditto_entries)
            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=ditto_zip,
                    bundle=mac_bm,
                    platform="macos",
                    arch="arm64",
                    variant="macos-arm64-direct",
                    channel="github-direct",
                    fmt="zip",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["outer-wrapper", "signature", "store-metadata"],
                ),
                [],
            )

            # 5b. Windows Store MSIX with refreshed valid PE (MZ...) VC CRT DLLs PASSES, corrupted/non-PE FAILS
            msix_refreshed = tmp_path / "store-vclibs-refreshed.msix"
            msix_entries = dict(win_base)
            msix_entries["msvcp140.dll"] = b"MZ-refreshed-vs-msvcp140-v14.42"
            msix_entries["vcruntime140.dll"] = b"MZ-refreshed-vs-vcruntime140-v14.42"
            msix_entries["vcruntime140_1.dll"] = b"MZ-refreshed-vs-vcruntime140_1-v14.42"
            msix_entries["AppxManifest.xml"] = _make_appx_manifest(version=self.vmap["windows"]["msixStoreVersion"])
            _write_zip(msix_refreshed, msix_entries)
            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=msix_refreshed,
                    bundle=win_bm,
                    platform="windows",
                    arch="x64",
                    variant="windows-x64-standard",
                    channel="microsoft-store",
                    fmt="msix",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["store-metadata"],
                ),
                [],
            )

            msix_corrupt_crt = tmp_path / "store-vclibs-corrupt.msix"
            msix_bad_entries = dict(msix_entries)
            msix_bad_entries["vcruntime140.dll"] = b"NOT-A-PE-BINARY"
            _write_zip(msix_corrupt_crt, msix_bad_entries)
            crt_errs = vrp.verify_single_artifact(
                artifact=msix_corrupt_crt,
                bundle=win_bm,
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                channel="microsoft-store",
                fmt="msix",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["store-metadata"],
            )
            self.assertTrue(any("invalid_msix_vclibs_dll" in e for e in crt_errs), msg=str(crt_errs))

    def test_11_live_ci_edge_cases_msix_companion_dlls_android_dexopt_and_zip_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)

            # 1. Windows MSIX with 7 companion VC++ redist DLLs injected by msix:create PASSES (valid MZ PE),
            #    and fails closed on corrupt non-PE companion DLL or unregistered extra DLL
            win_base = _make_windows_core_files()
            win_dir = tmp_path / "win-msix-vc"
            _write_dir_files(win_dir, win_base)
            win_bm = rm.emit_bundle_manifest(
                root=win_dir,
                output=tmp_path / "win-vc-bm.json",
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                build_run_id="9101",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            companion_dlls = (
                "concrt140.dll",
                "msvcp140_1.dll",
                "msvcp140_2.dll",
                "msvcp140_atomic_wait.dll",
                "msvcp140_codecvt_ids.dll",
                "vccorlib140.dll",
                "vcruntime140_threads.dll",
            )
            msix_ok_entries = dict(win_base)
            msix_ok_entries["AppxManifest.xml"] = _make_appx_manifest(version=self.vmap["windows"]["msixStoreVersion"])
            for dll in companion_dlls:
                msix_ok_entries[dll] = f"MZ-companion-{dll}".encode("ascii")
            msix_ok_path = tmp_path / "store-with-companion-vc.msix"
            _write_zip(msix_ok_path, msix_ok_entries)
            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=msix_ok_path,
                    bundle=win_bm,
                    platform="windows",
                    arch="x64",
                    variant="windows-x64-standard",
                    channel="microsoft-store",
                    fmt="msix",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["store-metadata"],
                ),
                [],
            )

            msix_bad_companion = dict(msix_ok_entries)
            msix_bad_companion["concrt140.dll"] = b"CORRUPT-NOT-PE"
            msix_bad_path = tmp_path / "store-bad-companion-vc.msix"
            _write_zip(msix_bad_path, msix_bad_companion)
            bad_vc_errs = vrp.verify_single_artifact(
                artifact=msix_bad_path,
                bundle=win_bm,
                platform="windows",
                arch="x64",
                variant="windows-x64-standard",
                channel="microsoft-store",
                fmt="msix",
                app_version=self.app_version,
                build_number=self.build_number,
                allowed_diffs=["store-metadata"],
            )
            self.assertTrue(any("invalid_msix_vclibs_dll" in e and "concrt140.dll" in e for e in bad_vc_errs), msg=str(bad_vc_errs))

            # 2. Android APK containing AGP ART baseline profiles (assets/dexopt/baseline.prof{,m}) PASSES
            and_base = _make_android_core_files(self.app_version, self.build_number)
            and_dir = tmp_path / "and-dexopt"
            _write_dir_files(and_dir, and_base)
            and_bm = rm.emit_bundle_manifest(
                root=and_dir,
                output=tmp_path / "and-dexopt-bm.json",
                platform="android",
                arch="universal",
                variant="android-universal-release",
                build_run_id="9101",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            apk_entries = dict(and_base)
            apk_entries["assets/dexopt/baseline.prof"] = b"PRO\x00015\x00"
            apk_entries["assets/dexopt/baseline.profm"] = b"PRM\x00002\x00"
            apk_entries["META-INF/CERT.RSA"] = b"ReleaseKey"
            apk_path = tmp_path / "app-with-dexopt.apk"
            _write_zip(apk_path, apk_entries)
            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=apk_path,
                    bundle=and_bm,
                    platform="android",
                    arch="universal",
                    variant="android-universal-release",
                    channel="github-direct",
                    fmt="apk",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["android-signing-metadata", "android-bundle-container"],
                ),
                [],
            )

            # 3. macOS ditto ZIP containing Unix symlink entries (.framework/Versions/Current, Resources, etc.)
            #    skips symlinks consistently with directory hashing and PASSES
            mac_base = _make_macos_core_files(self.app_version, self.build_number)
            mac_dir = tmp_path / "mac-symlink.app"
            _write_dir_files(mac_dir, mac_base)
            mac_bm = rm.emit_bundle_manifest(
                root=mac_dir,
                output=tmp_path / "mac-sym-bm.json",
                platform="macos",
                arch="arm64",
                variant="macos-arm64-direct",
                build_run_id="9101",
                git_commit_sha=self.commit_sha,
                repo_root=REPO_ROOT,
            )
            symlink_zip = tmp_path / "xconnect-macos-arm64.zip"
            with zipfile.ZipFile(symlink_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
                for rel, data in sorted(mac_base.items()):
                    zf.writestr(f"xconnect.app/{rel}", data)
                for sym_name, sym_target in (
                    ("xconnect.app/Contents/Frameworks/FlutterMacOS.framework/Versions/Current", "A"),
                    ("xconnect.app/Contents/Frameworks/FlutterMacOS.framework/Resources", "Versions/Current/Resources"),
                    ("xconnect.app/Contents/Frameworks/FlutterMacOS.framework/FlutterMacOS", "Versions/Current/FlutterMacOS"),
                ):
                    zi = zipfile.ZipInfo(sym_name)
                    zi.create_system = 3  # Unix
                    zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                    zf.writestr(zi, sym_target.encode("utf-8"))

            self.assertEqual(
                vrp.verify_single_artifact(
                    artifact=symlink_zip,
                    bundle=mac_bm,
                    platform="macos",
                    arch="arm64",
                    variant="macos-arm64-direct",
                    channel="github-direct",
                    fmt="zip",
                    app_version=self.app_version,
                    build_number=self.build_number,
                    allowed_diffs=["outer-wrapper", "signature"],
                ),
                [],
            )
            # Also verify hash_bundle_root skips symlinks inside ZIP archives
            zip_hashed = rm.hash_bundle_root(symlink_zip)
            self.assertTrue(all("Versions/Current" not in item["path"] for item in zip_hashed))

            # 4. Confirm iOS embedded framework _CodeSignature/CodeResources matches 'signature' diff class
            self.assertTrue(
                spec.path_matches_allowed_diffs(
                    "Frameworks/Flutter.framework/_CodeSignature/CodeResources",
                    ["outer-wrapper", "signature"],
                )
            )


if __name__ == "__main__":
    unittest.main()
