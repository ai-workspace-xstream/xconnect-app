#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

APP_BUNDLE="${MACOS_APP_BUNDLE:-$PROJECT_ROOT/build/macos/Build/Products/Release/xconnect.app}"
ARCH=""
VARIANT="${MACOS_VARIANT:-}"
FORMATS="${MACOS_PACKAGE_FORMATS:-}"
OUTPUT_DIR="${MACOS_OUTPUT_DIR:-$PROJECT_ROOT/build/macos}"
DMG_NAME="${DMG_NAME:-}"
ZIP_NAME=""
PKG_NAME=""
PAYLOAD_MANIFEST="${MACOS_PAYLOAD_MANIFEST:-}"
BUILD_RUN_ID="${GITHUB_RUN_ID:-local}"
GIT_COMMIT_SHA="${GITHUB_SHA:-$(git -C "$PROJECT_ROOT" rev-parse HEAD 2>/dev/null || echo '0000000000000000000000000000000000000000')}"
GIT_REF="${GITHUB_REF:-$(git -C "$PROJECT_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo 'unknown')}"
PKG_SIGN_IDENTITY="${MACOS_PKG_SIGN_IDENTITY:-}"
CREATE_SYMLINKS="true"
REQUIRE_CODESIGN="false"
REQUIRE_NOTARIZED="false"
SKIP_VERIFY="false"
SKIP_MACHO_CHECKS="false"

usage() {
  cat <<'EOF'
Usage: package_macos_artifacts.sh [options]
  --app-bundle <path>        Path to immutable compiled xconnect.app
  --arch <arm64|x64>         Target architecture
  --variant <id>             Variant ID (macos-<arch>-direct | macos-<arch>-appstore)
  --formats <csv>            Comma-separated formats from: dmg,zip,pkg (default: dmg,zip,pkg for direct; pkg for appstore)
  --output-dir <dir>         Output directory for packaged artifacts (default: build/macos)
  --dmg-name <filename>      DMG output filename
  --zip-name <filename>      ZIP output filename
  --pkg-name <filename>      PKG output filename
  --payload-manifest <path>  Pre-sign payload manifest output path
  --build-run-id <id>        CI run ID (default: GITHUB_RUN_ID or local)
  --git-commit-sha <sha>     Git commit SHA
  --git-ref <ref>            Git ref
  --pkg-sign-identity <id>   Optional installer signing identity for pkgbuild
  --no-symlinks              Do not update convenience build/xconnect.dmg symlinks
  --require-codesign         Enforce signed .app / .pkg during post-package verification
  --require-notarized        Enforce stapled notarization ticket during post-package verification
  --skip-verify              Skip verify_macos_release.sh
  --skip-macho-checks        Pass --skip-macho-checks to verify_macos_release.sh
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-bundle) APP_BUNDLE="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --variant) VARIANT="$2"; shift 2 ;;
    --formats) FORMATS="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --dmg-name) DMG_NAME="$2"; shift 2 ;;
    --zip-name) ZIP_NAME="$2"; shift 2 ;;
    --pkg-name) PKG_NAME="$2"; shift 2 ;;
    --payload-manifest) PAYLOAD_MANIFEST="$2"; shift 2 ;;
    --build-run-id) BUILD_RUN_ID="$2"; shift 2 ;;
    --git-commit-sha) GIT_COMMIT_SHA="$2"; shift 2 ;;
    --git-ref) GIT_REF="$2"; shift 2 ;;
    --pkg-sign-identity) PKG_SIGN_IDENTITY="$2"; shift 2 ;;
    --no-symlinks) CREATE_SYMLINKS="false"; shift ;;
    --require-codesign) REQUIRE_CODESIGN="true"; shift ;;
    --require-notarized) REQUIRE_NOTARIZED="true"; shift ;;
    --skip-verify) SKIP_VERIFY="true"; shift ;;
    --skip-macho-checks) SKIP_MACHO_CHECKS="true"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

case "$APP_BUNDLE" in
  /*) ;;
  *) APP_BUNDLE="$PROJECT_ROOT/$APP_BUNDLE" ;;
esac

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "macOS .app bundle not found: $APP_BUNDLE" >&2
  exit 1
fi

if [[ -z "$ARCH" ]]; then
  case "$(uname -m)" in
    arm64) ARCH="arm64" ;;
    x86_64) ARCH="x64" ;;
    *) echo "Unable to infer macOS arch; pass --arch <arm64|x64>" >&2; exit 1 ;;
  esac
fi
if [[ "$ARCH" == "x86_64" ]]; then
  ARCH="x64"
fi
if [[ "$ARCH" != "arm64" && "$ARCH" != "x64" ]]; then
  echo "Unsupported macOS arch: $ARCH (expected arm64 or x64)" >&2
  exit 1
fi

if [[ -z "$VARIANT" ]]; then
  VARIANT="macos-${ARCH}-direct"
fi
case "$VARIANT" in
  "macos-${ARCH}-direct"|"macos-${ARCH}-appstore") ;;
  *)
    echo "Unsupported macOS variant for arch ${ARCH}: ${VARIANT}" >&2
    exit 1
    ;;
esac

if [[ -z "$FORMATS" ]]; then
  if [[ "$VARIANT" == *-appstore ]]; then
    FORMATS="pkg"
  else
    FORMATS="dmg,zip,pkg"
  fi
fi

if [[ -z "$PAYLOAD_MANIFEST" ]]; then
  PAYLOAD_MANIFEST="$PROJECT_ROOT/build/macos/payload-manifest-macos-${ARCH}-${VARIANT}.json"
fi

case "$OUTPUT_DIR" in
  /*) ;;
  *) OUTPUT_DIR="$PROJECT_ROOT/$OUTPUT_DIR" ;;
esac
mkdir -p "$OUTPUT_DIR" "$(dirname "$PAYLOAD_MANIFEST")"

PUBSPEC_VERSION="$(sed -n 's/^version:[[:space:]]*//p' "$PROJECT_ROOT/pubspec.yaml" | head -n 1 | tr -d '\r')"
APP_VERSION="${PUBSPEC_VERSION%%+*}"
BUILD_NUMBER="${PUBSPEC_VERSION#*+}"

MACOS_PRODUCT_VER="$(sw_vers -productVersion 2>/dev/null || echo 'unknown')"
XCODE_VER="$(xcodebuild -version 2>/dev/null | head -n 1 || echo 'unknown')"
MIN_SYS_VER="$(python3 -c 'import plistlib,sys; print(plistlib.loads(open(sys.argv[1],"rb").read()).get("LSMinimumSystemVersion","unknown"))' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo 'unknown')"
OS_BASELINE="macos-${MACOS_PRODUCT_VER}/min-${MIN_SYS_VER}"
APPLE_IAP_ENABLED="false"
if [[ "$VARIANT" == *-appstore ]]; then
  APPLE_IAP_ENABLED="true"
fi

# 1. Emit pre-sign payload manifest JSON (excluding signature files so the
#    upstream payload hash stays strictly signing-independent).
MANIFEST_CLI="$PROJECT_ROOT/scripts/ci/release_manifest.py"
if [[ -f "$MANIFEST_CLI" ]]; then
  python3 "$MANIFEST_CLI" emit-bundle \
    --root "$APP_BUNDLE" \
    --output "$PAYLOAD_MANIFEST" \
    --platform macos \
    --arch "$ARCH" \
    --variant "$VARIANT" \
    --build-run-id "$BUILD_RUN_ID" \
    --git-commit-sha "$GIT_COMMIT_SHA" \
    --git-ref "$GIT_REF" \
    --meta "osBaseline=${OS_BASELINE}" \
    --meta "xcodeVersion=${XCODE_VER}" \
    --meta "lsMinimumSystemVersion=${MIN_SYS_VER}" \
    --meta "appleIapEnabled=${APPLE_IAP_ENABLED}" \
    --exclude-glob "Contents/_CodeSignature/**" \
    --exclude-glob "Contents/PlugIns/*/Contents/_CodeSignature/**" \
    --exclude-glob "Contents/PlugIns/*/_CodeSignature/**" \
    --exclude-glob "**/_CodeSignature/**" \
    --exclude-glob "Contents/embedded.provisionprofile" \
    --exclude-glob "Contents/PlugIns/*/Contents/embedded.provisionprofile" \
    --exclude-glob "**/embedded.provisionprofile" \
    --exclude-glob "**/.DS_Store"
else
  python3 - "$APP_BUNDLE" "$PAYLOAD_MANIFEST" "$ARCH" "$VARIANT" "$BUILD_RUN_ID" "$GIT_COMMIT_SHA" "$GIT_REF" \
    "$APP_VERSION" "$BUILD_NUMBER" "$OS_BASELINE" "$XCODE_VER" "$MIN_SYS_VER" "$APPLE_IAP_ENABLED" <<'PY'
import hashlib
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

root = Path(sys.argv[1]).resolve()
output = Path(sys.argv[2]).resolve()
arch, variant, run_id, commit_sha, git_ref, app_ver, build_num = sys.argv[3:10]
os_baseline, xcode_ver, min_sys_ver, apple_iap = sys.argv[10:14]

files = []
total_bytes = 0
for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = sorted(d for d in dirnames if d != "_CodeSignature")
    for fname in sorted(filenames):
        if fname in {"embedded.provisionprofile", ".DS_Store"}:
            continue
        full = Path(dirpath) / fname
        if full.is_symlink():
            continue
        rel = full.relative_to(root).as_posix()
        h = hashlib.sha256()
        with full.open("rb") as fh:
            for chunk in iter(lambda: fh.read(65536), b""):
                h.update(chunk)
        size = full.stat().st_size
        total_bytes += size
        files.append({"path": rel, "size": size, "sha256": h.hexdigest()})

files.sort(key=lambda item: item["path"])
canonical = "".join(f"{f['path']}:{f['size']}:{f['sha256']}\n" for f in files)
bundle_sha = hashlib.sha256(canonical.encode("utf-8")).hexdigest()
bundle_id = f"macos-{arch}-{variant}-{commit_sha[:12]}-{run_id}"

manifest = {
    "schemaVersion": 1,
    "kind": "upstream_bundle",
    "bundleId": bundle_id,
    "buildRunId": run_id,
    "gitCommitSha": commit_sha,
    "gitRef": git_ref,
    "appVersion": app_ver,
    "buildNumber": build_num,
    "platform": "macos",
    "arch": arch,
    "variant": variant,
    "rootPath": str(root),
    "generatedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "osBaseline": os_baseline,
    "bundleSha256": bundle_sha,
    "fileCount": len(files),
    "totalBytes": total_bytes,
    "metadata": {
        "osBaseline": os_baseline,
        "xcodeVersion": xcode_ver,
        "lsMinimumSystemVersion": min_sys_ver,
        "appleIapEnabled": apple_iap,
    },
    "files": files,
}
output.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
PY
fi
echo "Emitted macOS pre-sign payload manifest: $PAYLOAD_MANIFEST"

CHANNEL="github-direct"
if [[ "$VARIANT" == *-appstore ]]; then
  CHANNEL="app-store"
fi

DEFAULT_TAG_SUFFIX="${ARCH}"
if [[ "$ARCH" == "x64" ]]; then
  DEFAULT_TAG_SUFFIX="x86_64"
fi

if [[ -z "$DMG_NAME" ]]; then
  if [[ "$ARCH" == "x64" ]]; then
    DMG_NAME="xconnect-macos-x86_64.dmg"
  else
    DMG_NAME="xconnect-macos-arm64.dmg"
  fi
fi
if [[ -z "$ZIP_NAME" ]]; then
  ZIP_NAME="xconnect-macos-${DEFAULT_TAG_SUFFIX}.zip"
fi
if [[ -z "$PKG_NAME" ]]; then
  if [[ "$VARIANT" == *-appstore ]]; then
    PKG_NAME="xconnect-macos-${DEFAULT_TAG_SUFFIX}-appstore.pkg"
  else
    PKG_NAME="xconnect-macos-${DEFAULT_TAG_SUFFIX}.pkg"
  fi
fi

BUILT_DMG=""
BUILT_ZIP=""
BUILT_PKG=""

record_and_verify_provenance() {
  local artifact_path="$1"
  local format="$2"
  shift 2
  local allowed_diffs=("$@")

  if [[ -f "$MANIFEST_CLI" ]]; then
    local rec_args=(
      "$MANIFEST_CLI" record-artifact
      --artifact "$artifact_path"
      --bundle-manifest "$PAYLOAD_MANIFEST"
      --channel "$CHANNEL"
      --format "$format"
      --output "${artifact_path}.provenance.json"
    )
    local d
    for d in "${allowed_diffs[@]}"; do
      rec_args+=(--allowed-diff "$d")
    done
    python3 "${rec_args[@]}"
  fi

  local verify_cli="$PROJECT_ROOT/scripts/ci/verify_release_provenance.py"
  if [[ -f "$verify_cli" ]]; then
    local ver_args=(
      "$verify_cli" verify-artifact
      --artifact "$artifact_path"
      --bundle-manifest "$PAYLOAD_MANIFEST"
      --platform macos
      --arch "$ARCH"
      --variant "$VARIANT"
      --channel "$CHANNEL"
      --format "$format"
      --app-version "$APP_VERSION"
      --build-number "$BUILD_NUMBER"
    )
    local d
    for d in "${allowed_diffs[@]}"; do
      ver_args+=(--allowed-diff "$d")
    done
    python3 "${ver_args[@]}"
  fi
}

IFS=',' read -r -a FORMAT_LIST <<< "$FORMATS"
for fmt in "${FORMAT_LIST[@]}"; do
  fmt="$(printf '%s' "$fmt" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  [[ -z "$fmt" ]] && continue
  case "$fmt" in
    dmg)
      if ! command -v create-dmg >/dev/null 2>&1; then
        echo "create-dmg not found. Install with: brew install create-dmg" >&2
        exit 1
      fi
      if [[ -d "/Volumes/XConnect Installer" ]]; then
        hdiutil detach "/Volumes/XConnect Installer" -force 2>/dev/null || true
      fi
      for m in /Volumes/dmg.*; do
        if [[ -d "$m" ]]; then
          hdiutil detach "$m" -force 2>/dev/null || true
        fi
      done

      BUILT_DMG="${OUTPUT_DIR}/${DMG_NAME}"
      rm -f "$BUILT_DMG" "${OUTPUT_DIR}"/rw.*."${DMG_NAME}" || true
      create-dmg \
        --filesystem HFS+ \
        --no-internet-enable \
        --skip-jenkins \
        --hdiutil-quiet \
        --hdiutil-retries 10 \
        --volname "XConnect Installer" \
        --window-pos 200 120 \
        --window-size 800 400 \
        --icon-size 100 \
        --app-drop-link 600 185 \
        "$BUILT_DMG" \
        "$APP_BUNDLE" \
        2> >(sed -E "/^hdiutil: WARNING: .* is deprecated\\. Please use 'diskutil /d" >&2)

      if [[ ! -s "$BUILT_DMG" ]]; then
        echo "DMG packaging completed but output file not found: $BUILT_DMG" >&2
        exit 1
      fi

      if [[ "$CREATE_SYMLINKS" == "true" ]]; then
        symlink_name="xconnect.dmg"
        if [[ "$ARCH" == "x64" ]]; then
          symlink_name="xconnect-x86_64.dmg"
        fi
        ln -sf "${DMG_NAME}" "${OUTPUT_DIR}/${symlink_name}"
        if [[ "$OUTPUT_DIR" == "$PROJECT_ROOT/build/macos" ]]; then
          ln -sf "macos/${DMG_NAME}" "$PROJECT_ROOT/build/${symlink_name}"
        fi
      fi
      record_and_verify_provenance "$BUILT_DMG" dmg outer-wrapper signature
      echo "Packaged macOS DMG: $BUILT_DMG"
      ;;

    zip)
      BUILT_ZIP="${OUTPUT_DIR}/${ZIP_NAME}"
      rm -f "$BUILT_ZIP"
      if command -v ditto >/dev/null 2>&1; then
        ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$BUILT_ZIP"
      else
        (
          cd "$(dirname "$APP_BUNDLE")"
          zip -qry "$BUILT_ZIP" "$(basename "$APP_BUNDLE")"
        )
      fi
      if [[ ! -s "$BUILT_ZIP" ]]; then
        echo "ZIP packaging failed: $BUILT_ZIP" >&2
        exit 1
      fi
      record_and_verify_provenance "$BUILT_ZIP" zip outer-wrapper signature
      echo "Packaged macOS ZIP: $BUILT_ZIP"
      ;;

    pkg)
      if ! command -v pkgbuild >/dev/null 2>&1; then
        echo "pkgbuild not found (macOS Xcode command line tools required)." >&2
        exit 1
      fi
      BUILT_PKG="${OUTPUT_DIR}/${PKG_NAME}"
      rm -f "$BUILT_PKG"
      pkg_args=(
        --component "$APP_BUNDLE"
        --install-location /Applications
      )
      if [[ -n "$PKG_SIGN_IDENTITY" ]]; then
        pkg_args+=(--sign "$PKG_SIGN_IDENTITY")
      fi
      pkgbuild "${pkg_args[@]}" "$BUILT_PKG"
      if [[ ! -s "$BUILT_PKG" ]]; then
        echo "PKG packaging failed: $BUILT_PKG" >&2
        exit 1
      fi
      if [[ "$VARIANT" == *-appstore ]]; then
        record_and_verify_provenance "$BUILT_PKG" pkg outer-wrapper signature store-metadata
      else
        record_and_verify_provenance "$BUILT_PKG" pkg outer-wrapper signature
      fi
      echo "Packaged macOS PKG: $BUILT_PKG"
      ;;

    *)
      echo "Unsupported macOS package format: $fmt (expected dmg, zip, or pkg)" >&2
      exit 1
      ;;
  esac
done

if [[ "$SKIP_VERIFY" != "true" ]]; then
  verify_args=(
    --app-bundle "$APP_BUNDLE"
    --arch "$ARCH"
    --variant "$VARIANT"
    --payload-manifest "$PAYLOAD_MANIFEST"
    --report-json "${OUTPUT_DIR}/verify-macos-${ARCH}-${VARIANT}.json"
  )
  [[ -n "$BUILT_DMG" ]] && verify_args+=(--dmg "$BUILT_DMG")
  [[ -n "$BUILT_ZIP" ]] && verify_args+=(--zip "$BUILT_ZIP")
  [[ -n "$BUILT_PKG" ]] && verify_args+=(--pkg "$BUILT_PKG")
  [[ "$REQUIRE_CODESIGN" == "true" ]] && verify_args+=(--require-codesign)
  [[ "$REQUIRE_NOTARIZED" == "true" ]] && verify_args+=(--require-notarized)
  [[ "$SKIP_MACHO_CHECKS" == "true" ]] && verify_args+=(--skip-macho-checks)
  bash "$SCRIPT_DIR/verify_macos_release.sh" "${verify_args[@]}"
fi

echo "macOS shared packaging complete from immutable app bundle: $APP_BUNDLE"
