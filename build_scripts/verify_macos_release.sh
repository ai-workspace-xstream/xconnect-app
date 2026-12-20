#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

APP_BUNDLE=""
ARCH=""
VARIANT=""
DMG_PATH=""
ZIP_PATH=""
PKG_PATH=""
PAYLOAD_MANIFEST=""
REPORT_JSON=""
REQUIRE_CODESIGN="false"
REQUIRE_NOTARIZED="false"
SKIP_MACHO_CHECKS="false"

usage() {
  cat <<'EOF'
Usage: verify_macos_release.sh --app-bundle <path> --arch <arm64|x64> [options]
  --variant <id>             Variant ID (default: macos-<arch>-direct)
  --dmg <path>               Packaged DMG to verify
  --zip <path>               Packaged ZIP to verify
  --pkg <path>               Packaged PKG to verify
  --payload-manifest <path>  Pre-sign payload manifest JSON to verify unchanged
  --report-json <path>       Write structured verification report JSON
  --require-codesign         Fail if .app or PacketTunnel.appex is unsigned or invalid
  --require-notarized        Fail if stapled notarization ticket / spctl check fails
  --skip-macho-checks        Skip lipo/nm Mach-O binary checks (for non-Mach-O unit fixtures)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-bundle) APP_BUNDLE="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --variant) VARIANT="$2"; shift 2 ;;
    --dmg) DMG_PATH="$2"; shift 2 ;;
    --zip) ZIP_PATH="$2"; shift 2 ;;
    --pkg) PKG_PATH="$2"; shift 2 ;;
    --payload-manifest) PAYLOAD_MANIFEST="$2"; shift 2 ;;
    --report-json) REPORT_JSON="$2"; shift 2 ;;
    --require-codesign) REQUIRE_CODESIGN="true"; shift ;;
    --require-notarized) REQUIRE_NOTARIZED="true"; shift ;;
    --skip-macho-checks) SKIP_MACHO_CHECKS="true"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ -z "$APP_BUNDLE" || ! -d "$APP_BUNDLE" ]]; then
  echo "macOS .app bundle not found: ${APP_BUNDLE:-<empty>}" >&2
  exit 1
fi

if [[ -z "$ARCH" ]]; then
  case "$(uname -m)" in
    arm64) ARCH="arm64" ;;
    x86_64) ARCH="x64" ;;
    *) echo "Unable to infer macOS arch; pass --arch <arm64|x64>" >&2; exit 1 ;;
  esac
fi

case "$ARCH" in
  arm64) LIPO_ARCH="arm64" ;;
  x64|x86_64) ARCH="x64"; LIPO_ARCH="x86_64" ;;
  *) echo "Unsupported macOS arch: $ARCH" >&2; exit 1 ;;
esac

if [[ -z "$VARIANT" ]]; then
  VARIANT="macos-${ARCH}-direct"
fi

PUBSPEC_VERSION="$(sed -n 's/^version:[[:space:]]*//p' "$PROJECT_ROOT/pubspec.yaml" | head -n 1 | tr -d '\r')"
EXPECTED_APP_VERSION="${PUBSPEC_VERSION%%+*}"
EXPECTED_BUILD_NUMBER="${PUBSPEC_VERSION#*+}"

# 1. Verify required bundle structure & Info.plist launch metadata via Python plistlib.
python3 - "$APP_BUNDLE" "$EXPECTED_APP_VERSION" "$EXPECTED_BUILD_NUMBER" "$VARIANT" "$PAYLOAD_MANIFEST" "$ZIP_PATH" <<'PY'
import hashlib
import json
import os
import plistlib
import sys
import zipfile
from pathlib import Path

app_bundle = Path(sys.argv[1]).resolve()
expected_version = sys.argv[2]
expected_build = sys.argv[3]
variant = sys.argv[4]
payload_manifest_arg = sys.argv[5]
zip_path_arg = sys.argv[6]

required_paths = [
    "Contents/Info.plist",
    "Contents/MacOS/xconnect",
    "Contents/Frameworks/FlutterMacOS.framework",
    "Contents/Frameworks/App.framework",
    "Contents/Frameworks/libxray_bridge.dylib",
    "Contents/PlugIns/PacketTunnel.appex/Contents/Info.plist",
    "Contents/PlugIns/PacketTunnel.appex/Contents/MacOS/PacketTunnel",
    "Contents/PlugIns/PacketTunnel.appex/Contents/Frameworks/libxray_bridge.dylib",
]
for rel in required_paths:
    target = app_bundle / rel
    if not target.exists():
        raise SystemExit(f"Missing required macOS bundle path: {rel} (in {app_bundle})")
    if target.is_file() and target.stat().st_size == 0:
        raise SystemExit(f"Empty required macOS bundle file: {rel} (in {app_bundle})")

app_plist = plistlib.loads((app_bundle / "Contents/Info.plist").read_bytes())
ext_plist = plistlib.loads((app_bundle / "Contents/PlugIns/PacketTunnel.appex/Contents/Info.plist").read_bytes())

def check_plist_field(plist_obj, key, expected, label):
    actual = str(plist_obj.get(key, ""))
    if actual != expected:
        raise SystemExit(f"{label} {key} mismatch: expected '{expected}', got '{actual}'")

check_plist_field(app_plist, "CFBundleShortVersionString", expected_version, "Runner.app")
check_plist_field(app_plist, "CFBundleVersion", expected_build, "Runner.app")
check_plist_field(ext_plist, "CFBundleShortVersionString", expected_version, "PacketTunnel.appex")
check_plist_field(ext_plist, "CFBundleVersion", expected_build, "PacketTunnel.appex")

app_id = str(app_plist.get("CFBundleIdentifier", ""))
ext_id = str(ext_plist.get("CFBundleIdentifier", ""))
expected_app_id = os.environ.get("XCONNECT_MACOS_BUNDLE_ID", "plus.svc.xconnect")
expected_ext_id = os.environ.get("XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID", f"{expected_app_id}.PacketTunnel")
if app_id != expected_app_id:
    raise SystemExit(f"Runner.app CFBundleIdentifier mismatch: expected '{expected_app_id}', got '{app_id}'")
if ext_id != expected_ext_id:
    raise SystemExit(f"PacketTunnel.appex CFBundleIdentifier mismatch: expected '{expected_ext_id}', got '{ext_id}'")

if not app_plist.get("CFBundleExecutable"):
    raise SystemExit("Runner.app CFBundleExecutable is empty")
if not app_plist.get("LSMinimumSystemVersion"):
    raise SystemExit("Runner.app LSMinimumSystemVersion is empty")
if str(app_plist.get("PacketTunnelProviderBundleId", "")) != expected_ext_id:
    raise SystemExit(
        f"Runner.app PacketTunnelProviderBundleId mismatch: expected '{expected_ext_id}', "
        f"got '{app_plist.get('PacketTunnelProviderBundleId', '')}'"
    )

ns_ext = ext_plist.get("NSExtension") or {}
if ns_ext.get("NSExtensionPointIdentifier") != "com.apple.networkextension.packet-tunnel":
    raise SystemExit(
        f"PacketTunnel.appex NSExtensionPointIdentifier invalid: {ns_ext.get('NSExtensionPointIdentifier')}"
    )

if variant.endswith("-appstore"):
    mcp_dir = app_bundle / "Contents/Resources/runtime-tools/xconnect-mcp"
    if mcp_dir.exists():
        raise SystemExit(f"App Store variant {variant} must not bundle runtime-tools/xconnect-mcp: {mcp_dir}")

# Verify pre-sign payload manifest unchanged if provided.
if payload_manifest_arg:
    manifest_path = Path(payload_manifest_arg)
    if not manifest_path.is_file():
        raise SystemExit(f"Payload manifest not found: {manifest_path}")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    excluded_parts = {"_CodeSignature", ".DS_Store"}
    entries = []
    for root, dirs, filenames in os.walk(app_bundle):
        dirs[:] = sorted(d for d in dirs if d != "_CodeSignature")
        for fname in sorted(filenames):
            if fname in {"embedded.provisionprofile", ".DS_Store"}:
                continue
            full = Path(root) / fname
            if full.is_symlink():
                continue
            rel = full.relative_to(app_bundle).as_posix()
            if any(part in excluded_parts for part in Path(rel).parts):
                continue
            h = hashlib.sha256()
            with full.open("rb") as fh:
                for chunk in iter(lambda: fh.read(65536), b""):
                    h.update(chunk)
            entries.append((rel, full.stat().st_size, h.hexdigest()))
    entries.sort(key=lambda item: item[0])
    canonical = "".join(f"{p}:{s}:{d}\n" for p, s, d in entries)
    actual_bundle_sha = hashlib.sha256(canonical.encode("utf-8")).hexdigest()
    expected_bundle_sha = manifest.get("bundleSha256")
    if actual_bundle_sha != expected_bundle_sha:
        raise SystemExit(
            f"Immutable macOS .app pre-sign payload hash changed! "
            f"expected={expected_bundle_sha}, actual={actual_bundle_sha}"
        )

# Verify ZIP archive contents if provided.
if zip_path_arg:
    zip_path = Path(zip_path_arg)
    if not zip_path.is_file() or zip_path.stat().st_size == 0:
        raise SystemExit(f"macOS ZIP artifact missing or empty: {zip_path}")
    app_name = app_bundle.name
    with zipfile.ZipFile(zip_path, "r") as zf:
        names = set(zf.namelist())
        for check_rel in (
            f"{app_name}/Contents/Info.plist",
            f"{app_name}/Contents/MacOS/xconnect",
            f"{app_name}/Contents/Frameworks/libxray_bridge.dylib",
            f"{app_name}/Contents/PlugIns/PacketTunnel.appex/Contents/Info.plist",
            f"{app_name}/Contents/PlugIns/PacketTunnel.appex/Contents/MacOS/PacketTunnel",
        ):
            if check_rel not in names:
                raise SystemExit(f"Missing expected entry in macOS ZIP ({zip_path}): {check_rel}")

print(
    f"macOS metadata check passed: app={app_id} ({expected_version}+{expected_build}), "
    f"ext={ext_id}, variant={variant}"
)
PY

# 2. Mach-O architecture and exported Go bridge symbol checks.
if [[ "$SKIP_MACHO_CHECKS" != "true" && "$(uname -s)" == "Darwin" ]]; then
  for bin in \
    "$APP_BUNDLE/Contents/MacOS/xconnect" \
    "$APP_BUNDLE/Contents/Frameworks/libxray_bridge.dylib" \
    "$APP_BUNDLE/Contents/PlugIns/PacketTunnel.appex/Contents/MacOS/PacketTunnel" \
    "$APP_BUNDLE/Contents/PlugIns/PacketTunnel.appex/Contents/Frameworks/libxray_bridge.dylib"; do
    xcrun lipo "$bin" -verify_arch "$LIPO_ARCH"
  done

  for required_symbol in _StartXrayTunnelWithFd _StopXrayTunnel _FreeXrayTunnel _GetLastXrayTunnelError; do
    if ! nm -gU "$APP_BUNDLE/Contents/Frameworks/libxray_bridge.dylib" | grep -q " T ${required_symbol}$"; then
      echo "macOS bridge dylib missing required symbol: ${required_symbol}" >&2
      exit 1
    fi
  done
fi

# 3. Codesign, entitlements, and notarization status verification.
CODESIGN_STATUS="skipped"
ENTITLEMENTS_STATUS="skipped"
NOTARIZATION_STATUS="skipped"
APP_SIGN_AUTHORITY=""

if [[ "$(uname -s)" == "Darwin" ]] && command -v codesign >/dev/null 2>&1; then
  if codesign_info="$(codesign -dvvv "$APP_BUNDLE" 2>&1)"; then
    APP_SIGN_AUTHORITY="$(printf '%s\n' "$codesign_info" | sed -n 's/^Authority=//p' | head -n 1 || true)"
    if codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE" >/dev/null 2>&1; then
      if [[ -n "$APP_SIGN_AUTHORITY" ]]; then
        CODESIGN_STATUS="signed:${APP_SIGN_AUTHORITY}"
      else
        CODESIGN_STATUS="adhoc-signed"
      fi
    elif [[ "$REQUIRE_CODESIGN" == "true" || -n "$APP_SIGN_AUTHORITY" ]]; then
      CODESIGN_STATUS="invalid"
      echo "codesign --verify --deep --strict failed for $APP_BUNDLE" >&2
      exit 1
    else
      CODESIGN_STATUS="adhoc-unverified"
    fi

    app_entitlements="$(codesign -d --entitlements :- "$APP_BUNDLE" 2>/dev/null || true)"
    ext_entitlements="$(codesign -d --entitlements :- "$APP_BUNDLE/Contents/PlugIns/PacketTunnel.appex" 2>/dev/null || true)"
    if [[ "$CODESIGN_STATUS" == signed:* ]]; then
      for ent_check in "packet-tunnel-provider" "group.plus.svc.xconnect"; do
        if [[ "$app_entitlements" != *"$ent_check"* ]]; then
          echo "Main .app missing required entitlement token: $ent_check" >&2
          exit 1
        fi
        if [[ "$ext_entitlements" != *"$ent_check"* ]]; then
          echo "PacketTunnel.appex missing required entitlement token: $ent_check" >&2
          exit 1
        fi
      done
      if [[ "$VARIANT" == *-appstore && "$app_entitlements" != *"com.apple.security.app-sandbox"* ]]; then
        echo "App Store variant $VARIANT missing com.apple.security.app-sandbox entitlement" >&2
        exit 1
      fi
      ENTITLEMENTS_STATUS="verified"
    else
      ENTITLEMENTS_STATUS="adhoc-unverified"
    fi
  else
    CODESIGN_STATUS="unsigned"
    ENTITLEMENTS_STATUS="unsigned"
    if [[ "$REQUIRE_CODESIGN" == "true" ]]; then
      echo "macOS .app bundle is unsigned but --require-codesign was requested: $APP_BUNDLE" >&2
      exit 1
    fi
  fi

  # Check stapled notarization ticket / Gatekeeper assessment.
  notary_target="$APP_BUNDLE"
  if [[ -n "$DMG_PATH" && -f "$DMG_PATH" ]]; then
    notary_target="$DMG_PATH"
  elif [[ -n "$PKG_PATH" && -f "$PKG_PATH" ]]; then
    notary_target="$PKG_PATH"
  fi
  if command -v xcrun >/dev/null 2>&1 && xcrun stapler validate "$notary_target" >/dev/null 2>&1; then
    NOTARIZATION_STATUS="stapled"
  else
    NOTARIZATION_STATUS="unnotarized"
    if [[ "$REQUIRE_NOTARIZED" == "true" ]]; then
      echo "Notarization staple validation failed for $notary_target (--require-notarized)" >&2
      exit 1
    fi
  fi
fi

# 4. Verify DMG and PKG containers if provided.
if [[ -n "$DMG_PATH" ]]; then
  if [[ ! -s "$DMG_PATH" ]]; then
    echo "macOS DMG missing or empty: $DMG_PATH" >&2
    exit 1
  fi
  if [[ "$(uname -s)" == "Darwin" ]] && command -v hdiutil >/dev/null 2>&1; then
    hdiutil verify "$DMG_PATH" >/dev/null
  fi
fi

if [[ -n "$PKG_PATH" ]]; then
  if [[ ! -s "$PKG_PATH" ]]; then
    echo "macOS PKG missing or empty: $PKG_PATH" >&2
    exit 1
  fi
  if command -v xar >/dev/null 2>&1; then
    pkg_listing="$(xar -tf "$PKG_PATH")"
    if ! printf '%s\n' "$pkg_listing" | grep -q 'Payload'; then
      echo "macOS PKG missing Payload entry: $PKG_PATH" >&2
      exit 1
    fi
  fi
  if [[ "$(uname -s)" == "Darwin" ]] && command -v pkgutil >/dev/null 2>&1; then
    pkg_sig_out="$(pkgutil --check-signature "$PKG_PATH" 2>&1 || true)"
    if [[ "$REQUIRE_CODESIGN" == "true" && "$pkg_sig_out" == *"Status: unsigned"* ]]; then
      echo "macOS PKG is unsigned but --require-codesign was requested: $PKG_PATH" >&2
      exit 1
    fi
  fi
fi

if [[ -n "$REPORT_JSON" ]]; then
  mkdir -p "$(dirname "$REPORT_JSON")"
  python3 - "$REPORT_JSON" "$APP_BUNDLE" "$ARCH" "$VARIANT" "$EXPECTED_APP_VERSION" "$EXPECTED_BUILD_NUMBER" \
    "$CODESIGN_STATUS" "$ENTITLEMENTS_STATUS" "$NOTARIZATION_STATUS" "$DMG_PATH" "$ZIP_PATH" "$PKG_PATH" <<'PY'
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

report = {
    "platform": "macos",
    "appBundle": sys.argv[2],
    "arch": sys.argv[3],
    "variant": sys.argv[4],
    "appVersion": sys.argv[5],
    "buildNumber": sys.argv[6],
    "codesignStatus": sys.argv[7],
    "entitlementsStatus": sys.argv[8],
    "notarizationStatus": sys.argv[9],
    "artifacts": {
        "dmg": sys.argv[10] or None,
        "zip": sys.argv[11] or None,
        "pkg": sys.argv[12] or None,
    },
    "verifiedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "status": "passed",
}
Path(sys.argv[1]).write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
PY
fi

echo "macOS release verification passed (variant=${VARIANT}, codesign=${CODESIGN_STATUS}, entitlements=${ENTITLEMENTS_STATUS}, notarization=${NOTARIZATION_STATUS})"
