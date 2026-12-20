#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../build_scripts/mobile_provenance_helper.sh
source "$ROOT_DIR/build_scripts/mobile_provenance_helper.sh"

ENV_FILE="${ENV_FILE:-$ROOT_DIR/.env}"

PLATFORM="all"
DRY_RUN=0
UPLOAD=1
UPLOAD_ONLY=0
EXPORT_ONLY=0
CLEAN_ARTIFACTS=1
DEEP_CLEAN=0
BUILD_NAME=""
BUILD_NUMBER=""
IOS_EXPORT_METHOD="app-store"
IOS_EXTRA_EXPORT_METHODS=""
MACOS_EXPORT_METHOD="app-store"
MACOS_EXTRA_EXPORT_METHODS=""
MACOS_ARCH="${MACOS_ARCH:-arm64}"
IOS_VARIANT="${IOS_VARIANT:-ios-arm64-appstore}"
MACOS_VARIANT=""

IOS_IPA_DIR="$ROOT_DIR/build/ios/ipa"
IOS_ARCHIVE_PATH="$ROOT_DIR/build/ios/archive/Runner.xcarchive"
MACOS_ARCHIVE_PATH="$ROOT_DIR/build/macos/archive/Runner.xcarchive"
MACOS_EXPORT_DIR="$ROOT_DIR/build/macos/export"

usage() {
  cat <<'USAGE'
Usage:
  scripts/release-testflight.sh [options]

Options:
  --platform <ios|macos|all>          Choose release platform(s). Default: all
  --build-name <x.y.z>                Override Flutter build name (default: pubspec.yaml)
  --build-number <n>                  Override Flutter build number (default: pubspec.yaml)
  --ios-archive <path>                Path to iOS Runner.xcarchive
  --macos-archive <path>              Path to macOS Runner.xcarchive
  --ios-export-method <method>        Primary iOS export method (default: app-store)
  --ios-extra-export-methods <csv>    Additional iOS exports from the SAME .xcarchive (e.g. ad-hoc)
  --macos-export-method <method>      Primary macOS export method (default: app-store)
  --macos-extra-export-methods <csv>  Additional macOS exports from the SAME .xcarchive
  --macos-arch <arm64|x64>            macOS variant arch label (default: arm64)
  --ios-variant <id>                  Registered iOS variant ID (default: ios-arm64-appstore)
  --macos-variant <id>                Registered macOS variant ID (default: macos-<arch>-appstore)
  --export-only                       Skip compile/archive; export from existing .xcarchive(s)
  --upload-only                       Skip compile/export; verify & upload existing IPA/PKG (never recompile)
  --no-upload                         Build/export/verify only, skip App Store Connect upload
  --no-clean                          Keep existing build artifacts (implied by --export-only / --upload-only)
  --deep-clean                        Run flutter clean before building
  --dry-run                           Print commands without executing
  -h, --help                          Show this help

Single-Build & TestFlight -> App Store Promotion Policy:
  - TestFlight and App Store for the same version MUST use the EXACT SAME uploaded build.
  - Upload once to App Store Connect, test via TestFlight, and select that same build in
    App Store Connect for App Store submission. NEVER recompile to promote TestFlight -> App Store.
  - Exporting other distribution formats (--ios-extra-export-methods / --macos-extra-export-methods)
    reuses the SAME .xcarchive when entitlements and signing identity match; if permissions or
    signing identity differ, explicitly register a separate variant via --ios-variant / --macos-variant.

Required .env fields:
  XCONNECT_APPLE_TEAM_ID
  XCONNECT_IOS_BUNDLE_ID                  (when --platform ios|all)
  XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID    (when --platform ios|all)
  XCONNECT_MACOS_BUNDLE_ID                (when --platform macos|all)
  XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID  (when --platform macos|all)
  ASC_KEY_ID                              (when uploading)
  ASC_ISSUER_ID                           (when uploading)
  ASC_KEY_PATH                            (when uploading)
USAGE
}

log() {
  printf '%s\n' "$*"
}

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[dry-run] '
    printf '%q ' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

run_bash() {
  local cmd="$1"
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[dry-run] bash -lc %q\n' "$cmd"
    return 0
  fi
  bash -lc "$cmd"
}

require_cmd() {
  local cmd="$1"
  if [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing command: $cmd"
}

require_env() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    fail "Missing required env: $name"
  fi
}

parse_pubspec_version() {
  xconnect_parse_pubspec_version "$ROOT_DIR"
  if [[ -z "$BUILD_NAME" ]]; then
    BUILD_NAME="$XCONNECT_PUBSPEC_APP_VERSION"
  fi
  if [[ -z "$BUILD_NUMBER" ]]; then
    BUILD_NUMBER="$XCONNECT_PUBSPEC_BUILD_NUMBER"
  fi
  [[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || fail "Build number must be an integer, got: $BUILD_NUMBER"
}

load_env_file() {
  if [[ -f "$ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    set -a; source "$ENV_FILE"; set +a
  elif [[ "$DRY_RUN" == "1" && "$UPLOAD" == "0" ]]; then
    XCONNECT_APPLE_TEAM_ID="${XCONNECT_APPLE_TEAM_ID:-DRYRUNTEAM}"
    XCONNECT_IOS_BUNDLE_ID="${XCONNECT_IOS_BUNDLE_ID:-plus.svc.xconnect}"
    XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID="${XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID:-plus.svc.xconnect.PacketTunnel}"
    XCONNECT_MACOS_BUNDLE_ID="${XCONNECT_MACOS_BUNDLE_ID:-plus.svc.xconnect}"
    XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID="${XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID:-plus.svc.xconnect.PacketTunnel}"
    log "[dry-run] Env file not found ($ENV_FILE); using repository defaults for dry-run preview."
  else
    fail "Env file not found: $ENV_FILE"
  fi
}

prepare_api_key_file() {
  local dst_dir dst_file
  dst_dir="$HOME/.appstoreconnect/private_keys"
  dst_file="$dst_dir/AuthKey_${ASC_KEY_ID}.p8"

  if [[ "$DRY_RUN" != "1" ]]; then
    [[ -f "$ASC_KEY_PATH" ]] || fail "ASC_KEY_PATH not found: $ASC_KEY_PATH"
  fi

  run mkdir -p "$dst_dir"
  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] install key -> $dst_file"
    return 0
  fi

  if [[ ! -f "$dst_file" ]] || ! cmp -s "$ASC_KEY_PATH" "$dst_file"; then
    install -m 600 "$ASC_KEY_PATH" "$dst_file"
  fi
}

validate_project_binding() {
  local ios_main ios_packet mac_main mac_packet

  if [[ "$PLATFORM" == "ios" || "$PLATFORM" == "all" ]]; then
    ios_main="$(sed -nE 's/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);/\1/p' "$ROOT_DIR/ios/Runner.xcodeproj/project.pbxproj" | grep -v 'RunnerTests' | grep -v '\.PacketTunnel$' | head -n1 || true)"
    ios_packet="$(sed -nE 's/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);/\1/p' "$ROOT_DIR/ios/Runner.xcodeproj/project.pbxproj" | grep -E '\.PacketTunnel$' | head -n1 || true)"
    [[ "$ios_main" == "$XCONNECT_IOS_BUNDLE_ID" ]] || fail "iOS bundle id mismatch (project=$ios_main env=$XCONNECT_IOS_BUNDLE_ID)"
    [[ "$ios_packet" == "$XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID" ]] || fail "iOS packet tunnel bundle id mismatch (project=$ios_packet env=$XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID)"
  fi

  if [[ "$PLATFORM" == "macos" || "$PLATFORM" == "all" ]]; then
    mac_main="$(sed -nE 's/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1/p' "$ROOT_DIR/macos/Runner/Configs/AppInfo.xcconfig" | head -n1 || true)"
    mac_packet="$(sed -nE 's/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);/\1/p' "$ROOT_DIR/macos/Runner.xcodeproj/project.pbxproj" | grep -E '\.PacketTunnel$' | head -n1 || true)"
    [[ "$mac_main" == "$XCONNECT_MACOS_BUNDLE_ID" ]] || fail "macOS bundle id mismatch (project=$mac_main env=$XCONNECT_MACOS_BUNDLE_ID)"
    [[ "$mac_packet" == "$XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID" ]] || fail "macOS packet tunnel bundle id mismatch (project=$mac_packet env=$XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID)"
  fi
}

validate_variant_boundaries() {
  if [[ "$PLATFORM" == "ios" || "$PLATFORM" == "all" ]]; then
    if [[ "$IOS_EXPORT_METHOD" != "app-store" && "$IOS_EXPORT_METHOD" != "app-store-connect" && "$IOS_VARIANT" == "ios-arm64-appstore" ]]; then
      fail "iOS primary export method '$IOS_EXPORT_METHOD' requires an explicitly registered non-App-Store --ios-variant (cannot use 'ios-arm64-appstore')."
    fi
  fi
  if [[ "$PLATFORM" == "macos" || "$PLATFORM" == "all" ]]; then
    if [[ "$MACOS_EXPORT_METHOD" != "app-store" && "$MACOS_EXPORT_METHOD" != "app-store-connect" && "$MACOS_VARIANT" == *-appstore ]]; then
      fail "macOS primary export method '$MACOS_EXPORT_METHOD' requires an explicitly registered non-App-Store --macos-variant (e.g. macos-${MACOS_ARCH}-direct)."
    fi
  fi
}

clean_artifacts() {
  if [[ "$EXPORT_ONLY" == "1" || "$UPLOAD_ONLY" == "1" ]]; then
    return 0
  fi

  if [[ "$CLEAN_ARTIFACTS" == "1" ]]; then
    if [[ "$PLATFORM" == "ios" || "$PLATFORM" == "all" ]]; then
      run rm -rf "$IOS_IPA_DIR" "$IOS_ARCHIVE_PATH"
    fi
    if [[ "$PLATFORM" == "macos" || "$PLATFORM" == "all" ]]; then
      run rm -rf "$MACOS_ARCHIVE_PATH" "$MACOS_EXPORT_DIR"
    fi
  fi

  if [[ "$DEEP_CLEAN" == "1" ]]; then
    run_bash "cd '$ROOT_DIR' && flutter clean"
  fi
}

build_ios_release() {
  local manifest_path="$ROOT_DIR/build/ios/payload-manifest-${IOS_VARIANT}.json"
  local -a args=(
    "$ROOT_DIR/build_scripts/build_ios_ipa.sh"
    --variant "$IOS_VARIANT"
    --archive-path "$IOS_ARCHIVE_PATH"
    --export-method "$IOS_EXPORT_METHOD"
    --team-id "$XCONNECT_APPLE_TEAM_ID"
    --build-name "$BUILD_NAME"
    --build-number "$BUILD_NUMBER"
    --payload-manifest "$manifest_path"
  )
  if [[ -n "$IOS_EXTRA_EXPORT_METHODS" ]]; then
    args+=(--extra-export-methods "$IOS_EXTRA_EXPORT_METHODS")
  fi
  if [[ "$EXPORT_ONLY" == "1" ]]; then
    args+=(--export-only)
  fi

  if [[ "$UPLOAD_ONLY" == "1" ]]; then
    log "==> iOS: --upload-only enabled; verifying existing IPA without recompilation"
    local ipa_path
    ipa_path="$(find "$IOS_IPA_DIR" -maxdepth 1 -type f -name '*.ipa' 2>/dev/null | head -n1 || true)"
    if [[ "$DRY_RUN" != "1" ]]; then
      [[ -n "$ipa_path" ]] || fail "No existing iOS IPA found in $IOS_IPA_DIR for --upload-only"
      local -a verify_args=(
        "$ROOT_DIR/build_scripts/verify_ios_release.sh"
        --platform ios
        --ipa "$ipa_path"
        --variant "$IOS_VARIANT"
        --expected-version "$BUILD_NAME"
        --expected-build "$BUILD_NUMBER"
        --expected-bundle-id "$XCONNECT_IOS_BUNDLE_ID"
        --expected-extension-bundle-id "$XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID"
        --expected-team-id "$XCONNECT_APPLE_TEAM_ID"
        --require-signed true
      )
      if [[ -f "$manifest_path" ]]; then
        verify_args+=(--payload-manifest "$manifest_path")
      fi
      run "${verify_args[@]}"
    else
      log "[dry-run] verify existing iOS IPA in $IOS_IPA_DIR (variant=$IOS_VARIANT)"
    fi
    return 0
  fi

  if [[ "$EXPORT_ONLY" != "1" ]]; then
    run_bash "cd '$ROOT_DIR' && flutter pub get"
  fi
  run env \
    XCONNECT_IOS_BUNDLE_ID="$XCONNECT_IOS_BUNDLE_ID" \
    XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID="$XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID" \
    XCONNECT_APPLE_TEAM_ID="$XCONNECT_APPLE_TEAM_ID" \
    XCONNECT_APPLE_IAP_ENABLED="${XCONNECT_APPLE_IAP_ENABLED:-true}" \
    "${args[@]}"
}

upload_ios() {
  local ipa_path
  if [[ "$DRY_RUN" == "1" ]]; then
    ipa_path="$IOS_IPA_DIR/xconnect.ipa"
  else
    ipa_path="$(find "$IOS_IPA_DIR" -maxdepth 1 -type f -name '*.ipa' | head -n1 || true)"
    [[ -n "$ipa_path" ]] || fail "No iOS IPA found in $IOS_IPA_DIR"
  fi

  log "==> iOS: uploading single build (${BUILD_NAME}+${BUILD_NUMBER}) to App Store Connect (shared by TestFlight & App Store; do NOT recompile to promote)"
  run xcrun altool --upload-app --type ios --file "$ipa_path" --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID" --verbose
}

export_macos_from_archive() {
  local method="$1"
  local out_dir="$2"
  local export_opts
  export_opts="$(mktemp "${TMPDIR:-/tmp}/xconnect-macos-export-${method}.XXXXXX.plist")"
  cat > "$export_opts" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>${method}</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${XCONNECT_APPLE_TEAM_ID}</string>
  <key>uploadSymbols</key>
  <true/>
</dict>
</plist>
PLIST

  run mkdir -p "$out_dir"
  run xcodebuild \
    -exportArchive \
    -archivePath "$MACOS_ARCHIVE_PATH" \
    -exportPath "$out_dir" \
    -exportOptionsPlist "$export_opts" \
    -allowProvisioningUpdates

  rm -f "$export_opts"
}

build_macos_archive_export() {
  local manifest_path="$ROOT_DIR/build/macos/payload-manifest-${MACOS_VARIANT}.json"
  local branch build_id build_date account_deletion apple_iap
  branch="${BRANCH:-$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD)}"
  build_id="${BUILD_ID:-$(git -C "$ROOT_DIR" rev-parse --short=7 HEAD)}"
  build_date="${BUILD_DATE:-$(date -u '+%Y-%m-%d')}"
  account_deletion="${XCONNECT_ACCOUNT_DELETION_ENABLED:-true}"
  if [[ "$MACOS_VARIANT" == *-appstore ]]; then
    apple_iap="${XCONNECT_APPLE_IAP_ENABLED:-true}"
  else
    apple_iap="${XCONNECT_APPLE_IAP_ENABLED:-false}"
  fi

  if [[ "$UPLOAD_ONLY" == "1" ]]; then
    log "==> macOS: --upload-only enabled; verifying existing archive/PKG without recompilation"
    if [[ "$DRY_RUN" != "1" && -d "$MACOS_ARCHIVE_PATH" ]]; then
      run "$ROOT_DIR/build_scripts/verify_ios_release.sh" \
        --platform macos \
        --archive "$MACOS_ARCHIVE_PATH" \
        --variant "$MACOS_VARIANT" \
        --expected-version "$BUILD_NAME" \
        --expected-build "$BUILD_NUMBER" \
        --expected-bundle-id "$XCONNECT_MACOS_BUNDLE_ID" \
        --expected-extension-bundle-id "$XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID" \
        --expected-team-id "$XCONNECT_APPLE_TEAM_ID" \
        --require-signed true
    fi
    return 0
  fi

  if [[ "$EXPORT_ONLY" == "1" ]]; then
    if [[ "$DRY_RUN" != "1" ]]; then
      [[ -d "$MACOS_ARCHIVE_PATH" ]] || fail "--export-only requested but macOS archive not found: $MACOS_ARCHIVE_PATH"
    fi
    log "==> macOS: reusing existing .xcarchive (no recompilation): $MACOS_ARCHIVE_PATH"
  else
    # Single-compile path:
    # 1. Sync Flutter generated xcconfig & dart-defines via --config-only (no duplicate app build).
    # 2. Run xcodebuild archive ONCE; Xcode invokes build_packet_tunnel_bridge_macos.sh and
    #    macos_flutter_assemble.sh inside the archive pass (no broken build_macos_xray_from_vendor.sh).
    run_bash "cd '$ROOT_DIR' && flutter pub get"
    run env \
      BRANCH="$branch" BUILD_ID="$build_id" BUILD_DATE="$build_date" \
      XCONNECT_ACCOUNT_DELETION_ENABLED="$account_deletion" \
      XCONNECT_APPLE_IAP_ENABLED="$apple_iap" \
      flutter build macos --config-only --release \
      --build-name "$BUILD_NAME" \
      --build-number "$BUILD_NUMBER" \
      --dart-define=BRANCH_NAME="$branch" \
      --dart-define=BUILD_ID="$build_id" \
      --dart-define=BUILD_DATE="$build_date" \
      --dart-define=XCONNECT_ACCOUNT_DELETION_ENABLED="$account_deletion" \
      --dart-define=XCONNECT_APPLE_IAP_ENABLED="$apple_iap"

    run env \
      BRANCH="$branch" BUILD_ID="$build_id" BUILD_DATE="$build_date" \
      XCONNECT_ACCOUNT_DELETION_ENABLED="$account_deletion" \
      XCONNECT_APPLE_IAP_ENABLED="$apple_iap" \
      xcodebuild \
      -workspace "$ROOT_DIR/macos/Runner.xcworkspace" \
      -scheme Runner \
      -configuration Release \
      -archivePath "$MACOS_ARCHIVE_PATH" \
      -destination 'generic/platform=macOS' \
      -allowProvisioningUpdates \
      archive
  fi

  if [[ "$DRY_RUN" != "1" ]]; then
    local archive_app
    archive_app="$(find "$MACOS_ARCHIVE_PATH/Products/Applications" -maxdepth 1 -type d -name '*.app' 2>/dev/null | head -n1 || true)"
    [[ -n "$archive_app" ]] || fail "macOS archive missing Products/Applications/*.app: $MACOS_ARCHIVE_PATH"

    log "==> macOS: emitting pre-sign/archive payload manifest: $manifest_path"
    xconnect_emit_bundle_manifest \
      "$ROOT_DIR" \
      "$archive_app" \
      "$manifest_path" \
      "macos" "$MACOS_ARCH" "$MACOS_VARIANT" "$BUILD_NAME" "$BUILD_NUMBER" \
      --exclude-glob 'Contents/_CodeSignature/**' \
      --exclude-glob 'Contents/PlugIns/*/_CodeSignature/**' \
      --exclude-glob 'Contents/PlugIns/*/Contents/_CodeSignature/**' \
      --exclude-glob 'Contents/embedded.provisionprofile' \
      --exclude-glob 'Contents/PlugIns/*/embedded.provisionprofile' \
      --exclude-glob 'Contents/PlugIns/*/Contents/embedded.provisionprofile' \
      --meta "archivePath=${MACOS_ARCHIVE_PATH}" \
      --meta "primaryExportMethod=${MACOS_EXPORT_METHOD}" \
      --meta "appleIapEnabled=${apple_iap}" \
      --meta "bundleId=${XCONNECT_MACOS_BUNDLE_ID}" \
      --meta "packetTunnelBundleId=${XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID}" \
      --meta "testflightAppStoreSharedBuild=true"

    "$ROOT_DIR/build_scripts/verify_ios_release.sh" \
      --platform macos \
      --archive "$MACOS_ARCHIVE_PATH" \
      --variant "$MACOS_VARIANT" \
      --expected-version "$BUILD_NAME" \
      --expected-build "$BUILD_NUMBER" \
      --expected-bundle-id "$XCONNECT_MACOS_BUNDLE_ID" \
      --expected-extension-bundle-id "$XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID" \
      --expected-team-id "$XCONNECT_APPLE_TEAM_ID" \
      --require-signed true \
      --payload-manifest "$manifest_path"
  else
    log "[dry-run] emit macOS payload manifest -> $manifest_path and verify Runner + PacketTunnel"
  fi

  export_macos_from_archive "$MACOS_EXPORT_METHOD" "$MACOS_EXPORT_DIR"

  if [[ "$DRY_RUN" != "1" ]]; then
    local pkg_path
    pkg_path="$(find "$MACOS_EXPORT_DIR" -maxdepth 1 -type f -name '*.pkg' | head -n1 || true)"
    if [[ -n "$pkg_path" ]]; then
      xconnect_record_artifact_provenance \
        "$ROOT_DIR" "$pkg_path" "$manifest_path" "app-store" "pkg" "${pkg_path}.provenance.json" \
        --allowed-diff "signature" \
        --allowed-diff "apple-archive-symbols" \
        --allowed-diff "outer-wrapper" \
        --allowed-diff "store-metadata" \
        --meta "exportMethod=${MACOS_EXPORT_METHOD}" \
        --meta "archivePath=${MACOS_ARCHIVE_PATH}" \
        --meta "testflightAppStoreSharedBuild=true"
    fi
  fi

  if [[ -n "$MACOS_EXTRA_EXPORT_METHODS" ]]; then
    IFS=',' read -ra mac_extras <<< "$MACOS_EXTRA_EXPORT_METHODS"
    for extra_method in "${mac_extras[@]}"; do
      extra_method="$(printf '%s' "$extra_method" | xargs)"
      [[ -z "$extra_method" || "$extra_method" == "$MACOS_EXPORT_METHOD" ]] && continue
      if [[ "$MACOS_VARIANT" == *-appstore && "$extra_method" != "app-store" && "$extra_method" != "app-store-connect" ]]; then
        fail "macOS extra export method '$extra_method' is incompatible with App Store variant '$MACOS_VARIANT'; register a separate --macos-variant."
      fi
      local extra_dir="$MACOS_EXPORT_DIR/$extra_method"
      export_macos_from_archive "$extra_method" "$extra_dir"
      if [[ "$DRY_RUN" != "1" ]]; then
        local extra_pkg extra_channel
        extra_pkg="$(find "$extra_dir" -maxdepth 1 -type f -name '*.pkg' | head -n1 || true)"
        if [[ "$MACOS_VARIANT" == *-appstore ]]; then
          extra_channel="testflight"
        else
          extra_channel="github-direct"
        fi
        if [[ -n "$extra_pkg" ]]; then
          xconnect_record_artifact_provenance \
            "$ROOT_DIR" "$extra_pkg" "$manifest_path" "$extra_channel" "pkg" "${extra_pkg}.provenance.json" \
            --allowed-diff "signature" \
            --allowed-diff "apple-archive-symbols" \
            --allowed-diff "outer-wrapper" \
            --meta "exportMethod=${extra_method}" \
            --meta "archivePath=${MACOS_ARCHIVE_PATH}" \
            --meta "derivedFromSameArchive=true"
        fi
      fi
    done
  fi
}

upload_macos() {
  local pkg_path
  if [[ "$DRY_RUN" == "1" ]]; then
    pkg_path="$MACOS_EXPORT_DIR/xconnect.pkg"
  else
    pkg_path="$(find "$MACOS_EXPORT_DIR" -maxdepth 1 -type f -name '*.pkg' | head -n1 || true)"
    [[ -n "$pkg_path" ]] || fail "No macOS .pkg found in $MACOS_EXPORT_DIR"
  fi

  log "==> macOS: uploading single build (${BUILD_NAME}+${BUILD_NUMBER}) to App Store Connect (shared by TestFlight & App Store; do NOT recompile to promote)"
  run xcrun altool --upload-app --type macos --file "$pkg_path" --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID" --verbose
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --platform)
      PLATFORM="${2:-}"
      [[ -n "$PLATFORM" ]] || fail "--platform requires a value"
      shift 2
      ;;
    --build-name)
      BUILD_NAME="${2:-}"
      [[ -n "$BUILD_NAME" ]] || fail "--build-name requires a value"
      shift 2
      ;;
    --build-number)
      BUILD_NUMBER="${2:-}"
      [[ -n "$BUILD_NUMBER" ]] || fail "--build-number requires a value"
      shift 2
      ;;
    --ios-archive)
      IOS_ARCHIVE_PATH="${2:-}"
      [[ -n "$IOS_ARCHIVE_PATH" ]] || fail "--ios-archive requires a value"
      shift 2
      ;;
    --macos-archive)
      MACOS_ARCHIVE_PATH="${2:-}"
      [[ -n "$MACOS_ARCHIVE_PATH" ]] || fail "--macos-archive requires a value"
      shift 2
      ;;
    --ios-export-method)
      IOS_EXPORT_METHOD="${2:-}"
      [[ -n "$IOS_EXPORT_METHOD" ]] || fail "--ios-export-method requires a value"
      shift 2
      ;;
    --ios-extra-export-methods)
      IOS_EXTRA_EXPORT_METHODS="${2:-}"
      shift 2
      ;;
    --macos-export-method)
      MACOS_EXPORT_METHOD="${2:-}"
      [[ -n "$MACOS_EXPORT_METHOD" ]] || fail "--macos-export-method requires a value"
      shift 2
      ;;
    --macos-extra-export-methods)
      MACOS_EXTRA_EXPORT_METHODS="${2:-}"
      shift 2
      ;;
    --macos-arch)
      MACOS_ARCH="${2:-}"
      shift 2
      ;;
    --ios-variant)
      IOS_VARIANT="${2:-}"
      shift 2
      ;;
    --macos-variant)
      MACOS_VARIANT="${2:-}"
      shift 2
      ;;
    --export-only)
      EXPORT_ONLY=1
      CLEAN_ARTIFACTS=0
      shift
      ;;
    --upload-only)
      UPLOAD_ONLY=1
      CLEAN_ARTIFACTS=0
      shift
      ;;
    --no-upload)
      UPLOAD=0
      shift
      ;;
    --no-clean)
      CLEAN_ARTIFACTS=0
      shift
      ;;
    --deep-clean)
      DEEP_CLEAN=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "Unknown argument: $1"
      ;;
  esac
done

case "$PLATFORM" in
  ios|macos|all) ;;
  *) fail "Invalid --platform: $PLATFORM (use ios|macos|all)" ;;
esac

if [[ -z "$MACOS_VARIANT" ]]; then
  MACOS_VARIANT="macos-${MACOS_ARCH}-appstore"
fi

require_cmd flutter
require_cmd xcrun
require_cmd xcodebuild

load_env_file
require_env XCONNECT_APPLE_TEAM_ID
if [[ "$PLATFORM" == "ios" || "$PLATFORM" == "all" ]]; then
  require_env XCONNECT_IOS_BUNDLE_ID
  require_env XCONNECT_IOS_PACKET_TUNNEL_BUNDLE_ID
fi
if [[ "$PLATFORM" == "macos" || "$PLATFORM" == "all" ]]; then
  require_env XCONNECT_MACOS_BUNDLE_ID
  require_env XCONNECT_MACOS_PACKET_TUNNEL_BUNDLE_ID
fi
if [[ "$UPLOAD" == "1" ]]; then
  require_env ASC_KEY_ID
  require_env ASC_ISSUER_ID
  require_env ASC_KEY_PATH
fi

parse_pubspec_version
validate_project_binding
validate_variant_boundaries
clean_artifacts

if [[ "$UPLOAD" == "1" ]]; then
  prepare_api_key_file
fi

log "Release config: platform=$PLATFORM build=${BUILD_NAME}+${BUILD_NUMBER} ios_variant=$IOS_VARIANT macos_variant=$MACOS_VARIANT export_only=$EXPORT_ONLY upload_only=$UPLOAD_ONLY upload=$UPLOAD"

if [[ "$PLATFORM" == "ios" || "$PLATFORM" == "all" ]]; then
  log "==> iOS: archive / export / verify"
  build_ios_release
  if [[ "$UPLOAD" == "1" ]]; then
    log "==> iOS: upload to App Store Connect (TestFlight -> App Store shared build)"
    upload_ios
  fi
fi

if [[ "$PLATFORM" == "macos" || "$PLATFORM" == "all" ]]; then
  log "==> macOS: archive / export / verify"
  build_macos_archive_export
  if [[ "$UPLOAD" == "1" ]]; then
    log "==> macOS: upload to App Store Connect (TestFlight -> App Store shared build)"
    upload_macos
  fi
fi

log "Done."
