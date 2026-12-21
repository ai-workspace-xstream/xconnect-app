#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=./mobile_provenance_helper.sh
source "$ROOT_DIR/build_scripts/mobile_provenance_helper.sh"

EXPORT_METHOD="${IOS_EXPORT_METHOD:-app-store}"
EXTRA_EXPORT_METHODS="${IOS_EXTRA_EXPORT_METHODS:-}"
EXPORT_OPTIONS_PLIST="${IOS_EXPORT_OPTIONS_PLIST:-}"
EXPORT_ONLY="${IOS_EXPORT_ONLY:-0}"
ARCHIVE_PATH="${IOS_ARCHIVE_PATH:-$ROOT_DIR/build/ios/archive/Runner.xcarchive}"
IPA_DIR="${IOS_IPA_DIR:-$ROOT_DIR/build/ios/ipa}"
APP_DIR="$ROOT_DIR/build/ios/iphoneos"
BRANCH="${BRANCH:-$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD)}"
BUILD_ID="${BUILD_ID:-$(git -C "$ROOT_DIR" rev-parse --short=7 HEAD)}"
BUILD_DATE="${BUILD_DATE:-$(date -u '+%Y-%m-%d')}"
ACCOUNT_DELETION_ENABLED="${XCONNECT_ACCOUNT_DELETION_ENABLED:-true}"
APPLE_IAP_ENABLED="${XCONNECT_APPLE_IAP_ENABLED:-}"
UNAME_S="${UNAME_S:-$(uname -s)}"
NO_CODESIGN="${IOS_NO_CODESIGN:-0}"
EMIT_APP_ZIP="${IOS_EMIT_APP_ZIP:-}"
SKIP_VERIFY="${IOS_SKIP_VERIFY:-0}"
TEAM_ID="${XCONNECT_APPLE_TEAM_ID:-}"
BUNDLE_ID="${XCONNECT_IOS_BUNDLE_ID:-plus.svc.xconnect}"
EXT_BUNDLE_ID="${XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID:-${BUNDLE_ID}.PacketTunnel}"
APP_GROUP_ID="${XCONNECT_APP_GROUP_ID:-group.plus.svc.xconnect}"
VARIANT="${IOS_VARIANT:-}"
PAYLOAD_MANIFEST="${IOS_PAYLOAD_MANIFEST:-}"
BUILD_NAME=""
BUILD_NUMBER=""

usage() {
  cat <<'USAGE'
Usage:
  build_scripts/build_ios_ipa.sh [options]

Options:
  --variant <id>                  Explicit variant ID (default: ios-arm64-sideload-unsigned when
                                  IOS_NO_CODESIGN=1, else ios-arm64-appstore)
  --archive-path <path>           Path to .xcarchive (default: build/ios/archive/Runner.xcarchive)
  --export-only                   Skip compilation/archive; export IPA(s) from existing --archive-path
  --export-method <method>        Primary export method (default: app-store)
  --extra-export-methods <csv>    Additional export methods exported from the SAME .xcarchive
                                  (e.g. ad-hoc,development) without recompiling
  --export-options-plist <path>   Custom ExportOptions.plist for xcodebuild -exportArchive
  --team-id <team-id>             Apple Developer Team ID for generated ExportOptions.plist
  --build-name <X.Y.Z>            Override CFBundleShortVersionString (default: pubspec.yaml)
  --build-number <BUILD>          Override CFBundleVersion (default: pubspec.yaml)
  --payload-manifest <path>       Output path for pre-sign payload manifest JSON
  --emit-app-zip                  Also package build/ios/iphoneos/xconnect.app.zip from the same Runner.app
  --no-codesign                   Build unsigned CI sideload variant (IOS_NO_CODESIGN=1)
  --skip-verify                   Skip verify_ios_release.sh post-package check
  -h, --help                      Show this help

Single-Compile & Distribution Rules:
  - TestFlight and App Store MUST share the exact same uploaded build from one signed .xcarchive
    (never recompile to promote TestFlight -> App Store).
  - Additional export methods (--extra-export-methods) are exported from the SAME .xcarchive when
    entitlements/identity match; if permissions or signing identity differ (e.g. unsigned sideload),
    declare a separate --variant.
USAGE
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --variant) VARIANT="${2:-}"; shift 2 ;;
    --archive-path) ARCHIVE_PATH="${2:-}"; shift 2 ;;
    --export-only) EXPORT_ONLY="1"; shift ;;
    --export-method) EXPORT_METHOD="${2:-}"; shift 2 ;;
    --extra-export-methods) EXTRA_EXPORT_METHODS="${2:-}"; shift 2 ;;
    --export-options-plist) EXPORT_OPTIONS_PLIST="${2:-}"; shift 2 ;;
    --team-id) TEAM_ID="${2:-}"; shift 2 ;;
    --build-name) BUILD_NAME="${2:-}"; shift 2 ;;
    --build-number) BUILD_NUMBER="${2:-}"; shift 2 ;;
    --payload-manifest) PAYLOAD_MANIFEST="${2:-}"; shift 2 ;;
    --emit-app-zip) EMIT_APP_ZIP="1"; shift ;;
    --no-codesign) NO_CODESIGN="1"; shift ;;
    --skip-verify) SKIP_VERIFY="1"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

if [[ "$UNAME_S" != "Darwin" ]]; then
  echo "iOS IPA build is only supported on macOS"
  exit 0
fi

xconnect_parse_pubspec_version "$ROOT_DIR"
BUILD_NAME="${BUILD_NAME:-$XCONNECT_PUBSPEC_APP_VERSION}"
BUILD_NUMBER="${BUILD_NUMBER:-$XCONNECT_PUBSPEC_BUILD_NUMBER}"

if [[ -z "$VARIANT" ]]; then
  if [[ "$NO_CODESIGN" == "1" ]]; then
    VARIANT="ios-arm64-sideload-unsigned"
  else
    VARIANT="ios-arm64-appstore"
  fi
fi

# Prevent variant spoofing between unsigned sideload and signed App Store archives.
if [[ "$NO_CODESIGN" == "1" && "$VARIANT" == "ios-arm64-appstore" ]]; then
  fail "Cannot use variant 'ios-arm64-appstore' with IOS_NO_CODESIGN=1; register an unsigned variant such as 'ios-arm64-sideload-unsigned'."
fi
if [[ "$NO_CODESIGN" != "1" && "$VARIANT" == *unsigned* ]]; then
  fail "Signed iOS archive build cannot use unsigned variant '$VARIANT'."
fi

if [[ -z "$EMIT_APP_ZIP" ]]; then
  if [[ "$NO_CODESIGN" == "1" ]]; then
    EMIT_APP_ZIP="1"
  else
    EMIT_APP_ZIP="0"
  fi
fi

if [[ -z "$PAYLOAD_MANIFEST" ]]; then
  PAYLOAD_MANIFEST="$ROOT_DIR/build/ios/payload-manifest-${VARIANT}.json"
fi

channel_for_export_method() {
  local method="$1"
  case "$method" in
    app-store|app-store-connect) printf 'app-store' ;;
    ad-hoc|development|enterprise|debugging|release-testing) printf 'sideload' ;;
    *) printf 'sideload' ;;
  esac
}

export_from_archive() {
  local archive="$1"
  local method="$2"
  local out_dir="$3"
  local custom_plist="$4"

  [[ -d "$archive" ]] || fail "iOS .xcarchive not found for export: $archive"
  rm -rf "$out_dir"
  mkdir -p "$out_dir"

  local plist_to_use="$custom_plist"
  local tmp_plist=""
  if [[ -z "$plist_to_use" ]]; then
    tmp_plist="$(mktemp "${TMPDIR:-/tmp}/xconnect-ios-export-${method}.XXXXXX.plist")"
    cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>${method}</string>
  <key>signingStyle</key>
  <string>automatic</string>
$(if [[ -n "$TEAM_ID" ]]; then printf '  <key>teamID</key>\n  <string>%s</string>\n' "$TEAM_ID"; fi)
  <key>uploadSymbols</key>
  <true/>
</dict>
</plist>
PLIST
    plist_to_use="$tmp_plist"
  fi

  echo ">>> Exporting iOS IPA from existing archive ($method) -> $out_dir"
  xcodebuild \
    -exportArchive \
    -archivePath "$archive" \
    -exportPath "$out_dir" \
    -exportOptionsPlist "$plist_to_use" \
    -allowProvisioningUpdates

  if [[ -n "$tmp_plist" ]]; then
    rm -f "$tmp_plist"
  fi
}

cd "$ROOT_DIR"
export XCONNECT_SKIP_PROVENANCE_VERIFY="$SKIP_VERIFY"

DART_DEFINE_ARGS=(
  --dart-define=BRANCH_NAME="$BRANCH"
  --dart-define=BUILD_ID="$BUILD_ID"
  --dart-define=BUILD_DATE="$BUILD_DATE"
  --dart-define=XCONNECT_ACCOUNT_DELETION_ENABLED="$ACCOUNT_DELETION_ENABLED"
)
if [[ -n "$APPLE_IAP_ENABLED" ]]; then
  DART_DEFINE_ARGS+=(--dart-define=XCONNECT_APPLE_IAP_ENABLED="$APPLE_IAP_ENABLED")
fi

if [[ "$NO_CODESIGN" == "1" ]]; then
  if [[ "$EXPORT_ONLY" == "1" ]]; then
    [[ -d "$APP_DIR/Runner.app" ]] || fail "--export-only requested in unsigned mode, but $APP_DIR/Runner.app does not exist."
    echo ">>> Reusing existing unsigned Runner.app (--export-only): $APP_DIR/Runner.app"
  else
    echo ">>> Building iOS native bridge (.a) once..."
    ./build_scripts/build_ios_xray.sh

    echo ">>> Building unsigned iOS app bundle for variant $VARIANT ..."
    XCONNECT_IOS_XRAY_REUSE=1 flutter build ios --release --no-codesign \
      --build-name "$BUILD_NAME" \
      --build-number "$BUILD_NUMBER" \
      "${DART_DEFINE_ARGS[@]}"
  fi

  [[ -d "$APP_DIR/Runner.app" ]] || fail "Unsigned iOS build completed but Runner.app was not found in: $APP_DIR"

  echo ">>> Emitting pre-sign iOS payload manifest: $PAYLOAD_MANIFEST"
  xconnect_emit_bundle_manifest \
    "$ROOT_DIR" \
    "$APP_DIR/Runner.app" \
    "$PAYLOAD_MANIFEST" \
    "ios" "arm64" "$VARIANT" "$BUILD_NAME" "$BUILD_NUMBER" \
    --exclude-glob '_CodeSignature/**' \
    --exclude-glob '*/_CodeSignature/**' \
    --exclude-glob 'embedded.mobileprovision' \
    --exclude-glob '*/embedded.mobileprovision' \
    --meta "bundleId=${BUNDLE_ID}" \
    --meta "packetTunnelBundleId=${EXT_BUNDLE_ID}" \
    --meta "appGroupId=${APP_GROUP_ID}" \
    --meta "signingMode=unsigned-sideload" \
    --meta "distributionPolicy=sideload-only-not-for-app-store"

  rm -rf "$IPA_DIR"
  mkdir -p "$IPA_DIR/Payload"

  echo ">>> Packaging unsigned IPA payload from immutable Runner.app ..."
  cp -R "$APP_DIR/Runner.app" "$IPA_DIR/Payload/"
  (
    cd "$IPA_DIR"
    zip -qry xconnect.ipa Payload
  )
  rm -rf "$IPA_DIR/Payload"

  IPA_PATH="$IPA_DIR/xconnect.ipa"
  xconnect_record_artifact_provenance \
    "$ROOT_DIR" "$IPA_PATH" "$PAYLOAD_MANIFEST" "sideload" "ipa" "${IPA_PATH}.provenance.json" \
    --allowed-diff "outer-wrapper" \
    --allowed-diff "signature" \
    --meta "signingMode=unsigned-sideload" \
    --meta "appStoreSubmittable=false"

  if [[ "$EMIT_APP_ZIP" == "1" ]]; then
    APP_ZIP_PATH="$APP_DIR/xconnect.app.zip"
    (
      cd "$APP_DIR"
      rm -f xconnect.app.zip
      zip -qry xconnect.app.zip Runner.app
    )
    xconnect_record_artifact_provenance \
      "$ROOT_DIR" "$APP_ZIP_PATH" "$PAYLOAD_MANIFEST" "sideload" "app.zip" "${APP_ZIP_PATH}.provenance.json" \
      --allowed-diff "outer-wrapper" \
      --allowed-diff "signature" \
      --meta "signingMode=unsigned-sideload" \
      --meta "appStoreSubmittable=false"
  fi

  if [[ "$SKIP_VERIFY" != "1" ]]; then
    "$ROOT_DIR/build_scripts/verify_ios_release.sh" \
      --platform ios \
      --ipa "$IPA_PATH" \
      --variant "$VARIANT" \
      --expected-version "$BUILD_NAME" \
      --expected-build "$BUILD_NUMBER" \
      --expected-bundle-id "$BUNDLE_ID" \
      --expected-extension-bundle-id "$EXT_BUNDLE_ID" \
      --expected-app-group "$APP_GROUP_ID" \
      --require-signed false \
      --payload-manifest "$PAYLOAD_MANIFEST"
  fi
else
  if [[ "$EXPORT_ONLY" == "1" ]]; then
    [[ -d "$ARCHIVE_PATH" ]] || fail "--export-only requested but archive not found: $ARCHIVE_PATH"
    echo ">>> Reusing existing signed iOS .xcarchive (no recompilation): $ARCHIVE_PATH"
    export_from_archive "$ARCHIVE_PATH" "$EXPORT_METHOD" "$IPA_DIR" "$EXPORT_OPTIONS_PLIST"
  else
    echo ">>> Building iOS native bridge (.a) once..."
    ./build_scripts/build_ios_xray.sh

    rm -rf "$IPA_DIR"
    mkdir -p "$IPA_DIR"

    echo ">>> Building signed iOS archive + IPA once (variant=$VARIANT export_method=$EXPORT_METHOD) ..."
    # Note: TestFlight and App Store for this version share this exact uploaded build;
    # never recompile to promote TestFlight -> App Store.
    XCONNECT_IOS_XRAY_REUSE=1 flutter build ipa --release \
      --export-method "$EXPORT_METHOD" \
      --build-name "$BUILD_NAME" \
      --build-number "$BUILD_NUMBER" \
      "${DART_DEFINE_ARGS[@]}"

    if [[ ! -d "$ARCHIVE_PATH" && -d "$ROOT_DIR/build/ios/archive/Runner.xcarchive" ]]; then
      ARCHIVE_PATH="$ROOT_DIR/build/ios/archive/Runner.xcarchive"
    fi
  fi

  ARCHIVE_APP="$(find "$ARCHIVE_PATH/Products/Applications" -maxdepth 1 -type d -name '*.app' 2>/dev/null | head -n1 || true)"
  [[ -n "$ARCHIVE_APP" ]] || fail "Signed iOS archive missing Products/Applications/*.app: $ARCHIVE_PATH"

  echo ">>> Emitting pre-sign/archive iOS payload manifest: $PAYLOAD_MANIFEST"
  xconnect_emit_bundle_manifest \
    "$ROOT_DIR" \
    "$ARCHIVE_APP" \
    "$PAYLOAD_MANIFEST" \
    "ios" "arm64" "$VARIANT" "$BUILD_NAME" "$BUILD_NUMBER" \
    --exclude-glob '_CodeSignature/**' \
    --exclude-glob '*/_CodeSignature/**' \
    --exclude-glob 'embedded.mobileprovision' \
    --exclude-glob '*/embedded.mobileprovision' \
    --meta "archivePath=${ARCHIVE_PATH}" \
    --meta "primaryExportMethod=${EXPORT_METHOD}" \
    --meta "bundleId=${BUNDLE_ID}" \
    --meta "packetTunnelBundleId=${EXT_BUNDLE_ID}" \
    --meta "appGroupId=${APP_GROUP_ID}" \
    --meta "testflightAppStoreSharedBuild=true" \
    --meta "promotionRule=select-same-uploaded-build-in-app-store-connect"

  IPA_PATH="$(find "$IPA_DIR" -maxdepth 1 -type f -name '*.ipa' | head -n1 || true)"
  [[ -n "$IPA_PATH" ]] || fail "iOS IPA build completed but no .ipa found in: $IPA_DIR"

  PRIMARY_CHANNEL="$(channel_for_export_method "$EXPORT_METHOD")"
  xconnect_record_artifact_provenance \
    "$ROOT_DIR" "$IPA_PATH" "$PAYLOAD_MANIFEST" "$PRIMARY_CHANNEL" "ipa" "${IPA_PATH}.provenance.json" \
    --allowed-diff "signature" \
    --allowed-diff "apple-archive-symbols" \
    --allowed-diff "outer-wrapper" \
    --allowed-diff "store-metadata" \
    --meta "exportMethod=${EXPORT_METHOD}" \
    --meta "archivePath=${ARCHIVE_PATH}" \
    --meta "testflightAppStoreSharedBuild=true"

  if [[ "$SKIP_VERIFY" != "1" ]]; then
    "$ROOT_DIR/build_scripts/verify_ios_release.sh" \
      --platform ios \
      --archive "$ARCHIVE_PATH" \
      --variant "$VARIANT" \
      --expected-version "$BUILD_NAME" \
      --expected-build "$BUILD_NUMBER" \
      --expected-bundle-id "$BUNDLE_ID" \
      --expected-extension-bundle-id "$EXT_BUNDLE_ID" \
      --expected-app-group "$APP_GROUP_ID" \
      ${TEAM_ID:+--expected-team-id "$TEAM_ID"} \
      --require-signed true \
      --payload-manifest "$PAYLOAD_MANIFEST"

    "$ROOT_DIR/build_scripts/verify_ios_release.sh" \
      --platform ios \
      --ipa "$IPA_PATH" \
      --variant "$VARIANT" \
      --expected-version "$BUILD_NAME" \
      --expected-build "$BUILD_NUMBER" \
      --expected-bundle-id "$BUNDLE_ID" \
      --expected-extension-bundle-id "$EXT_BUNDLE_ID" \
      --expected-app-group "$APP_GROUP_ID" \
      ${TEAM_ID:+--expected-team-id "$TEAM_ID"} \
      --require-signed true \
      --payload-manifest "$PAYLOAD_MANIFEST"
  fi

  # Optional multi-export from the EXACT SAME .xcarchive when entitlements/identity match.
  if [[ -n "$EXTRA_EXPORT_METHODS" ]]; then
    IFS=',' read -ra extra_methods <<< "$EXTRA_EXPORT_METHODS"
    for extra_method in "${extra_methods[@]}"; do
      extra_method="$(printf '%s' "$extra_method" | xargs)"
      [[ -z "$extra_method" || "$extra_method" == "$EXPORT_METHOD" ]] && continue
      extra_out_dir="$IPA_DIR/$extra_method"
      export_from_archive "$ARCHIVE_PATH" "$extra_method" "$extra_out_dir" ""
      extra_ipa="$(find "$extra_out_dir" -maxdepth 1 -type f -name '*.ipa' | head -n1 || true)"
      [[ -n "$extra_ipa" ]] || fail "Extra export ($extra_method) produced no .ipa in $extra_out_dir"
      extra_channel="$(channel_for_export_method "$extra_method")"
      xconnect_record_artifact_provenance \
        "$ROOT_DIR" "$extra_ipa" "$PAYLOAD_MANIFEST" "$extra_channel" "ipa" "${extra_ipa}.provenance.json" \
        --allowed-diff "signature" \
        --allowed-diff "apple-archive-symbols" \
        --allowed-diff "outer-wrapper" \
        --allowed-diff "store-metadata" \
        --meta "exportMethod=${extra_method}" \
        --meta "archivePath=${ARCHIVE_PATH}" \
        --meta "derivedFromSameArchive=true"
      if [[ "$SKIP_VERIFY" != "1" ]]; then
        "$ROOT_DIR/build_scripts/verify_ios_release.sh" \
          --platform ios \
          --ipa "$extra_ipa" \
          --variant "$VARIANT" \
          --expected-version "$BUILD_NAME" \
          --expected-build "$BUILD_NUMBER" \
          --expected-bundle-id "$BUNDLE_ID" \
          --expected-extension-bundle-id "$EXT_BUNDLE_ID" \
          --expected-app-group "$APP_GROUP_ID" \
          ${TEAM_ID:+--expected-team-id "$TEAM_ID"} \
          --require-signed true \
          --payload-manifest "$PAYLOAD_MANIFEST"
      fi
    done
  fi
fi

echo ">>> IPA ready:"
echo "    $IPA_PATH"
echo ">>> Payload manifest:"
echo "    $PAYLOAD_MANIFEST"
