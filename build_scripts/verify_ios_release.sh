#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=./mobile_provenance_helper.sh
source "$ROOT_DIR/build_scripts/mobile_provenance_helper.sh"

PLATFORM="ios"
IPA_PATH=""
APP_PATH=""
ARCHIVE_PATH=""
VARIANT=""
EXPECTED_VERSION=""
EXPECTED_BUILD=""
EXPECTED_BUNDLE_ID="${XCONNECT_IOS_BUNDLE_ID:-plus.svc.xconnect}"
EXPECTED_EXT_BUNDLE_ID=""
EXPECTED_APP_GROUP="${XCONNECT_APP_GROUP_ID:-group.plus.svc.xconnect}"
EXPECTED_TEAM_ID="${XCONNECT_APPLE_TEAM_ID:-}"
REQUIRE_SIGNED=""
PAYLOAD_MANIFEST=""
REPORT_JSON=""

usage() {
  cat <<'USAGE'
Usage:
  build_scripts/verify_ios_release.sh [options]

Options:
  --platform <ios|macos>               Target Apple platform (default: ios)
  --ipa <path>                         Path to .ipa package to verify
  --app <path>                         Path to .app bundle to verify
  --archive <path>                     Path to .xcarchive bundle to verify
  --variant <variant-id>               Declared release variant (e.g. ios-arm64-appstore, ios-arm64-sideload-unsigned)
  --expected-version <X.Y.Z>           Expected CFBundleShortVersionString (default: pubspec.yaml)
  --expected-build <BUILD>             Expected CFBundleVersion (default: pubspec.yaml)
  --expected-bundle-id <id>            Expected main bundle identifier (default: plus.svc.xconnect)
  --expected-extension-bundle-id <id>  Expected PacketTunnel bundle identifier (default: <bundle-id>.PacketTunnel)
  --expected-app-group <group>         Expected App Group ID (default: group.plus.svc.xconnect)
  --expected-team-id <team>            Expected Apple Team ID when signed (optional)
  --require-signed <true|false>        Require valid code signature & entitlements/provisioning alignment
  --payload-manifest <path>            Optional pre-sign payload manifest JSON to cross-check
  --report-json <path>                 Optional JSON verification report output path
  -h, --help                           Show this help
USAGE
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --platform) PLATFORM="${2:-}"; shift 2 ;;
    --ipa) IPA_PATH="${2:-}"; shift 2 ;;
    --app) APP_PATH="${2:-}"; shift 2 ;;
    --archive) ARCHIVE_PATH="${2:-}"; shift 2 ;;
    --variant) VARIANT="${2:-}"; shift 2 ;;
    --expected-version) EXPECTED_VERSION="${2:-}"; shift 2 ;;
    --expected-build) EXPECTED_BUILD="${2:-}"; shift 2 ;;
    --expected-bundle-id) EXPECTED_BUNDLE_ID="${2:-}"; shift 2 ;;
    --expected-extension-bundle-id) EXPECTED_EXT_BUNDLE_ID="${2:-}"; shift 2 ;;
    --expected-app-group) EXPECTED_APP_GROUP="${2:-}"; shift 2 ;;
    --expected-team-id) EXPECTED_TEAM_ID="${2:-}"; shift 2 ;;
    --require-signed) REQUIRE_SIGNED="${2:-}"; shift 2 ;;
    --payload-manifest) PAYLOAD_MANIFEST="${2:-}"; shift 2 ;;
    --report-json) REPORT_JSON="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

case "$PLATFORM" in
  ios|macos) ;;
  *) fail "Unsupported --platform: $PLATFORM (expected ios or macos)" ;;
esac

xconnect_parse_pubspec_version "$ROOT_DIR"
EXPECTED_VERSION="${EXPECTED_VERSION:-$XCONNECT_PUBSPEC_APP_VERSION}"
EXPECTED_BUILD="${EXPECTED_BUILD:-$XCONNECT_PUBSPEC_BUILD_NUMBER}"
EXPECTED_EXT_BUNDLE_ID="${EXPECTED_EXT_BUNDLE_ID:-${EXPECTED_BUNDLE_ID}.PacketTunnel}"

if [[ -z "$IPA_PATH" && -z "$APP_PATH" && -z "$ARCHIVE_PATH" ]]; then
  if [[ "$PLATFORM" == "ios" ]]; then
    default_ipa="$(find "$ROOT_DIR/build/ios/ipa" -maxdepth 1 -type f -name '*.ipa' 2>/dev/null | head -n1 || true)"
    if [[ -n "$default_ipa" ]]; then
      IPA_PATH="$default_ipa"
    elif [[ -d "$ROOT_DIR/build/ios/archive/Runner.xcarchive" ]]; then
      ARCHIVE_PATH="$ROOT_DIR/build/ios/archive/Runner.xcarchive"
    elif [[ -d "$ROOT_DIR/build/ios/iphoneos/Runner.app" ]]; then
      APP_PATH="$ROOT_DIR/build/ios/iphoneos/Runner.app"
    else
      fail "No iOS artifact found. Pass --ipa, --archive, or --app."
    fi
  else
    if [[ -d "$ROOT_DIR/build/macos/archive/Runner.xcarchive" ]]; then
      ARCHIVE_PATH="$ROOT_DIR/build/macos/archive/Runner.xcarchive"
    else
      fail "No macOS archive found. Pass --archive or --app."
    fi
  fi
fi

if [[ -z "$REQUIRE_SIGNED" ]]; then
  if [[ "$VARIANT" == *unsigned* ]]; then
    REQUIRE_SIGNED="false"
  elif [[ "$VARIANT" == *appstore* ]]; then
    REQUIRE_SIGNED="true"
  else
    REQUIRE_SIGNED="false"
  fi
fi

if [[ "$VARIANT" == *appstore* && "$REQUIRE_SIGNED" != "true" ]]; then
  fail "Variant $VARIANT requires signed verification (--require-signed true)."
fi

python3 - \
  "$ROOT_DIR" "$PLATFORM" "$IPA_PATH" "$APP_PATH" "$ARCHIVE_PATH" "$VARIANT" \
  "$EXPECTED_VERSION" "$EXPECTED_BUILD" "$EXPECTED_BUNDLE_ID" "$EXPECTED_EXT_BUNDLE_ID" \
  "$EXPECTED_APP_GROUP" "$EXPECTED_TEAM_ID" "$REQUIRE_SIGNED" "$PAYLOAD_MANIFEST" "$REPORT_JSON" <<'PY'
import datetime
import json
import pathlib
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

(
    root_dir_s,
    platform,
    ipa_path_s,
    app_path_s,
    archive_path_s,
    variant,
    expected_version,
    expected_build,
    expected_bundle_id,
    expected_ext_bundle_id,
    expected_app_group,
    expected_team_id,
    require_signed_s,
    payload_manifest_s,
    report_json_s,
) = sys.argv[1:]

root_dir = pathlib.Path(root_dir_s)
require_signed = require_signed_s.strip().lower() in {"1", "true", "yes"}
errors: list[str] = []
warnings: list[str] = []
checks: dict[str, object] = {
    "platform": platform,
    "variant": variant,
    "expectedVersion": expected_version,
    "expectedBuild": expected_build,
    "expectedBundleId": expected_bundle_id,
    "expectedExtensionBundleId": expected_ext_bundle_id,
    "expectedAppGroup": expected_app_group,
    "requireSigned": require_signed,
}


def load_plist(path: pathlib.Path) -> dict:
    with path.open("rb") as fh:
        return plistlib.load(fh)


def parse_provisioning_profile(profile_path: pathlib.Path) -> dict | None:
    if not profile_path.is_file():
        return None
    if shutil.which("security"):
        proc = subprocess.run(
            ["security", "cms", "-D", "-i", str(profile_path)],
            capture_output=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout:
            try:
                return plistlib.loads(proc.stdout)
            except Exception:
                pass
    raw = profile_path.read_bytes()
    start = raw.find(b"<?xml")
    end = raw.find(b"</plist>")
    if start != -1 and end != -1:
        try:
            return plistlib.loads(raw[start : end + len(b"</plist>")])
        except Exception:
            return None
    return None


def read_codesign_entitlements(target_path: pathlib.Path) -> dict | None:
    if not shutil.which("codesign"):
        return None
    proc = subprocess.run(
        ["codesign", "-d", "--entitlements", ":-", str(target_path)],
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    raw = proc.stdout
    start = raw.find(b"<?xml")
    if start == -1:
        start = raw.find(b"<plist")
    if start == -1:
        return None
    try:
        return plistlib.loads(raw[start:])
    except Exception:
        return None


def verify_entitlements_dict(label: str, ent: dict) -> None:
    ne = ent.get("com.apple.developer.networking.networkextension")
    if not isinstance(ne, list) or "packet-tunnel-provider" not in ne:
        errors.append(
            f"{label}: missing entitlement com.apple.developer.networking.networkextension=[packet-tunnel-provider] (got {ne!r})"
        )
    groups = ent.get("com.apple.security.application-groups")
    if not isinstance(groups, list) or expected_app_group not in groups:
        errors.append(
            f"{label}: missing entitlement com.apple.security.application-groups containing {expected_app_group!r} (got {groups!r})"
        )


def verify_provisioning_dict(label: str, profile: dict, expected_bid: str) -> str | None:
    team_ids = profile.get("TeamIdentifier") or []
    team_id = team_ids[0] if isinstance(team_ids, list) and team_ids else ""
    if expected_team_id and team_id and team_id != expected_team_id:
        errors.append(f"{label}: provisioning TeamIdentifier={team_id!r} != expected {expected_team_id!r}")

    exp = profile.get("ExpirationDate")
    if isinstance(exp, datetime.datetime):
        now = datetime.datetime.now(datetime.timezone.utc)
        exp_utc = exp if exp.tzinfo else exp.replace(tzinfo=datetime.timezone.utc)
        if exp_utc <= now:
            errors.append(f"{label}: provisioning profile expired on {exp_utc.isoformat()}")

    ent = profile.get("Entitlements") or {}
    app_ident_key = "com.apple.application-identifier" if platform == "macos" else "application-identifier"
    app_ident = ent.get(app_ident_key) or ent.get("application-identifier") or ""
    if app_ident:
        if not (app_ident.endswith("." + expected_bid) or app_ident.endswith(".*")):
            errors.append(f"{label}: provisioning {app_ident_key}={app_ident!r} does not match bundle ID {expected_bid!r}")
    verify_entitlements_dict(f"{label} provisioning", ent)
    return team_id or None


with tempfile.TemporaryDirectory(prefix="xconnect-verify-apple-") as tmpdir:
    tmp_path = pathlib.Path(tmpdir)
    resolved_app: pathlib.Path | None = None
    archive_info: dict | None = None

    if archive_path_s:
        archive_path = pathlib.Path(archive_path_s)
        if not archive_path.is_dir():
            errors.append(f"Archive directory not found: {archive_path}")
        else:
            archive_plist = archive_path / "Info.plist"
            if archive_plist.is_file():
                archive_info = load_plist(archive_plist)
                app_props = archive_info.get("ApplicationProperties") or {}
                arch_short = str(app_props.get("CFBundleShortVersionString", ""))
                arch_ver = str(app_props.get("CFBundleVersion", ""))
                arch_bid = str(app_props.get("CFBundleIdentifier", ""))
                if arch_short and arch_short != expected_version:
                    errors.append(f"Archive Info.plist CFBundleShortVersionString={arch_short!r} != {expected_version!r}")
                if arch_ver and arch_ver != expected_build:
                    errors.append(f"Archive Info.plist CFBundleVersion={arch_ver!r} != {expected_build!r}")
                if arch_bid and arch_bid != expected_bundle_id:
                    errors.append(f"Archive Info.plist CFBundleIdentifier={arch_bid!r} != {expected_bundle_id!r}")
            apps_dir = archive_path / "Products" / "Applications"
            candidates = sorted(apps_dir.glob("*.app")) if apps_dir.is_dir() else []
            if not candidates:
                errors.append(f"No .app found inside archive: {apps_dir}")
            else:
                resolved_app = candidates[0]
    elif ipa_path_s:
        ipa_path = pathlib.Path(ipa_path_s)
        if not ipa_path.is_file() or not zipfile.is_zipfile(ipa_path):
            errors.append(f"IPA file missing or invalid zip: {ipa_path}")
        else:
            with zipfile.ZipFile(ipa_path, "r") as zf:
                zf.extractall(tmp_path)
            payload_dir = tmp_path / "Payload"
            candidates = sorted(payload_dir.glob("*.app")) if payload_dir.is_dir() else []
            if not candidates:
                errors.append(f"No Payload/*.app found inside IPA: {ipa_path}")
            else:
                resolved_app = candidates[0]
    elif app_path_s:
        resolved_app = pathlib.Path(app_path_s)
        if not resolved_app.is_dir():
            errors.append(f".app bundle not found: {resolved_app}")
            resolved_app = None

    if resolved_app is not None:
        checks["appBundle"] = resolved_app.name
        if platform == "macos":
            app_plist_path = resolved_app / "Contents" / "Info.plist"
            app_frameworks = resolved_app / "Contents" / "Frameworks"
            app_plugins = resolved_app / "Contents" / "PlugIns"
            app_codesign_dir = resolved_app / "Contents" / "_CodeSignature"
            app_profile_path = resolved_app / "Contents" / "embedded.provisionprofile"
            app_exec_dir = resolved_app / "Contents" / "MacOS"
            ext_app = app_plugins / "PacketTunnel.appex"
            ext_plist_path = ext_app / "Contents" / "Info.plist"
            ext_codesign_dir = ext_app / "Contents" / "_CodeSignature"
            ext_profile_path = ext_app / "Contents" / "embedded.provisionprofile"
            ext_exec_dir = ext_app / "Contents" / "MacOS"
            flutter_fw = app_frameworks / "FlutterMacOS.framework"
            src_app_ent = root_dir / "macos" / "Runner" / "Release.entitlements"
            src_ext_ent = root_dir / "macos" / "PacketTunnel" / "PacketTunnel.entitlements"
        else:
            app_plist_path = resolved_app / "Info.plist"
            app_frameworks = resolved_app / "Frameworks"
            app_plugins = resolved_app / "PlugIns"
            app_codesign_dir = resolved_app / "_CodeSignature"
            app_profile_path = resolved_app / "embedded.mobileprovision"
            app_exec_dir = resolved_app
            ext_app = app_plugins / "PacketTunnel.appex"
            ext_plist_path = ext_app / "Info.plist"
            ext_codesign_dir = ext_app / "_CodeSignature"
            ext_profile_path = ext_app / "embedded.mobileprovision"
            ext_exec_dir = ext_app
            flutter_fw = app_frameworks / "Flutter.framework"
            src_app_ent = root_dir / "ios" / "Runner" / "Runner.entitlements"
            src_ext_ent = root_dir / "ios" / "PacketTunnel" / "PacketTunnel.entitlements"

        if not app_plist_path.is_file():
            errors.append(f"Main app Info.plist missing: {app_plist_path}")
            app_plist = {}
        else:
            app_plist = load_plist(app_plist_path)

        app_exec_name = str(app_plist.get("CFBundleExecutable", ""))
        if not app_exec_name or not (app_exec_dir / app_exec_name).is_file():
            errors.append(f"Main app executable missing: {app_exec_dir / (app_exec_name or '<unset>')}")

        if not flutter_fw.is_dir():
            errors.append(f"Missing Flutter framework: {flutter_fw}")
        if not (app_frameworks / "App.framework").is_dir():
            errors.append(f"Missing App.framework: {app_frameworks / 'App.framework'}")

        app_bid = str(app_plist.get("CFBundleIdentifier", ""))
        app_ver = str(app_plist.get("CFBundleShortVersionString", ""))
        app_build = str(app_plist.get("CFBundleVersion", ""))
        declared_ext_bid = str(app_plist.get("PacketTunnelProviderBundleId", ""))

        checks["mainApp"] = {
            "bundleId": app_bid,
            "version": app_ver,
            "buildNumber": app_build,
            "declaredPacketTunnelBundleId": declared_ext_bid,
        }

        if app_bid != expected_bundle_id:
            errors.append(f"Main app CFBundleIdentifier={app_bid!r} != expected {expected_bundle_id!r}")
        if app_ver != expected_version:
            errors.append(f"Main app CFBundleShortVersionString={app_ver!r} != expected {expected_version!r}")
        if app_build != expected_build:
            errors.append(f"Main app CFBundleVersion={app_build!r} != expected {expected_build!r}")
        if declared_ext_bid and declared_ext_bid != expected_ext_bundle_id:
            errors.append(
                f"Main app PacketTunnelProviderBundleId={declared_ext_bid!r} != expected {expected_ext_bundle_id!r}"
            )

        if not ext_app.is_dir():
            errors.append(f"PacketTunnel VPN extension missing: {ext_app}")
            ext_plist = {}
        elif not ext_plist_path.is_file():
            errors.append(f"PacketTunnel.appex Info.plist missing: {ext_plist_path}")
            ext_plist = {}
        else:
            ext_plist = load_plist(ext_plist_path)

        ext_exec_name = str(ext_plist.get("CFBundleExecutable", ""))
        if ext_app.is_dir() and (not ext_exec_name or not (ext_exec_dir / ext_exec_name).is_file()):
            errors.append(f"PacketTunnel executable missing: {ext_exec_dir / (ext_exec_name or '<unset>')}")

        ext_bid = str(ext_plist.get("CFBundleIdentifier", ""))
        ext_ver = str(ext_plist.get("CFBundleShortVersionString", ""))
        ext_build = str(ext_plist.get("CFBundleVersion", ""))
        ext_point = str(((ext_plist.get("NSExtension") or {}).get("NSExtensionPointIdentifier", "")))

        checks["packetTunnel"] = {
            "bundleId": ext_bid,
            "version": ext_ver,
            "buildNumber": ext_build,
            "extensionPoint": ext_point,
        }

        if ext_plist:
            if ext_bid != expected_ext_bundle_id:
                errors.append(
                    f"PacketTunnel CFBundleIdentifier={ext_bid!r} != expected {expected_ext_bundle_id!r}"
                )
            if app_bid and not ext_bid.startswith(app_bid + "."):
                errors.append(
                    f"PacketTunnel bundle ID {ext_bid!r} must have main app bundle ID {app_bid!r} as prefix"
                )
            if ext_ver != expected_version:
                errors.append(
                    f"PacketTunnel CFBundleShortVersionString={ext_ver!r} != expected {expected_version!r}"
                )
            if ext_build != expected_build:
                errors.append(
                    f"PacketTunnel CFBundleVersion={ext_build!r} != expected {expected_build!r}"
                )
            if ext_ver != app_ver or ext_build != app_build:
                errors.append(
                    f"Version/build drift between main app ({app_ver}+{app_build}) and PacketTunnel ({ext_ver}+{ext_build})"
                )
            if ext_point != "com.apple.networkextension.packet-tunnel":
                errors.append(
                    f"PacketTunnel NSExtensionPointIdentifier={ext_point!r} != 'com.apple.networkextension.packet-tunnel'"
                )

        if platform == "macos":
            ext_bridge = ext_app / "Contents" / "Frameworks" / "libxray_bridge.dylib"
            if not ext_bridge.is_file():
                errors.append(f"macOS PacketTunnel missing libxray_bridge.dylib: {ext_bridge}")

        has_signature = app_codesign_dir.is_dir() and ext_codesign_dir.is_dir()
        checks["signed"] = has_signature

        if require_signed and not has_signature:
            errors.append(
                f"Signed bundle required for variant {variant or '<default>'}, but _CodeSignature is missing in main app or PacketTunnel.appex"
            )

        if has_signature:
            if shutil.which("codesign"):
                cs_verify = subprocess.run(
                    ["codesign", "--verify", "--deep", "--strict", str(resolved_app)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if cs_verify.returncode != 0:
                    errors.append(f"codesign --verify failed: {cs_verify.stderr.strip() or cs_verify.stdout.strip()}")

                app_ent = read_codesign_entitlements(resolved_app)
                ext_ent = read_codesign_entitlements(ext_app) if ext_app.is_dir() else None
                if app_ent is not None:
                    verify_entitlements_dict("Runner.app", app_ent)
                elif require_signed:
                    errors.append("Unable to read embedded codesign entitlements from main app")
                if ext_ent is not None:
                    verify_entitlements_dict("PacketTunnel.appex", ext_ent)
                elif require_signed:
                    errors.append("Unable to read embedded codesign entitlements from PacketTunnel.appex")
            else:
                warnings.append("codesign tool unavailable on this host; skipped live signature & entitlement dump")

            app_prof = parse_provisioning_profile(app_profile_path)
            ext_prof = parse_provisioning_profile(ext_profile_path)
            if app_prof is not None:
                app_team = verify_provisioning_dict("Runner.app", app_prof, expected_bundle_id)
            else:
                app_team = None
                if require_signed and platform == "ios":
                    errors.append(f"Missing or unreadable main app provisioning profile: {app_profile_path}")
            if ext_prof is not None:
                ext_team = verify_provisioning_dict("PacketTunnel.appex", ext_prof, expected_ext_bundle_id)
            else:
                ext_team = None
                if require_signed and platform == "ios":
                    errors.append(f"Missing or unreadable PacketTunnel provisioning profile: {ext_profile_path}")
            if app_team and ext_team and app_team != ext_team:
                errors.append(f"Provisioning TeamIdentifier mismatch: main app={app_team!r} vs PacketTunnel={ext_team!r}")
        else:
            # Unsigned sideload / CI build: still verify source entitlements alignment in repo.
            if src_app_ent.is_file():
                verify_entitlements_dict("source Runner.entitlements", load_plist(src_app_ent))
            if src_ext_ent.is_file():
                verify_entitlements_dict("source PacketTunnel.entitlements", load_plist(src_ext_ent))

    if payload_manifest_s:
        manifest_path = pathlib.Path(payload_manifest_s)
        if not manifest_path.is_file():
            errors.append(f"Payload manifest not found: {manifest_path}")
        else:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            if manifest.get("schemaVersion") != 1 or manifest.get("kind") != "upstream_bundle":
                errors.append("Payload manifest has invalid schemaVersion or kind")
            if manifest.get("platform") != platform:
                errors.append(f"Payload manifest platform={manifest.get('platform')!r} != {platform!r}")
            if variant and manifest.get("variant") != variant:
                errors.append(f"Payload manifest variant={manifest.get('variant')!r} != {variant!r}")
            if manifest.get("appVersion") != expected_version:
                errors.append(f"Payload manifest appVersion={manifest.get('appVersion')!r} != {expected_version!r}")
            if str(manifest.get("buildNumber")) != str(expected_build):
                errors.append(f"Payload manifest buildNumber={manifest.get('buildNumber')!r} != {expected_build!r}")
            manifest_paths = {item["path"] for item in manifest.get("files", [])}
            req_plist = "Contents/Info.plist" if platform == "macos" else "Info.plist"
            req_ext_plist = (
                "Contents/PlugIns/PacketTunnel.appex/Contents/Info.plist"
                if platform == "macos"
                else "PlugIns/PacketTunnel.appex/Info.plist"
            )
            for req in (req_plist, req_ext_plist):
                if req not in manifest_paths:
                    errors.append(f"Payload manifest missing required entry: {req}")
            checks["payloadManifest"] = {
                "bundleId": manifest.get("bundleId"),
                "bundleSha256": manifest.get("bundleSha256"),
                "fileCount": manifest.get("fileCount"),
            }

checks["status"] = "passed" if not errors else "failed"
checks["warnings"] = warnings
checks["errors"] = errors

if report_json_s:
    out = pathlib.Path(report_json_s)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(checks, indent=2) + "\n", encoding="utf-8")

for w in warnings:
    print(f"WARNING: {w}", file=sys.stderr)

if errors:
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)
    raise SystemExit(1)

print(
    f">>> {platform.upper()} post-package verification PASSED: "
    f"bundle={expected_bundle_id} ext={expected_ext_bundle_id} "
    f"version={expected_version}+{expected_build} variant={variant or '<unspecified>'} signed={checks.get('signed')}"
)
PY
