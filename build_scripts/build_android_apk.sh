#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=./mobile_provenance_helper.sh
source "$ROOT_DIR/build_scripts/mobile_provenance_helper.sh"

APK_PATH="$ROOT_DIR/build/app/outputs/flutter-apk/app-release.apk"
AAB_PATH="$ROOT_DIR/build/app/outputs/bundle/release/app-release.aab"
TEST_APK_PATH="$ROOT_DIR/build/app/outputs/bundle/release/app-release-universal-test.apk"
KEY_PROPERTIES="$ROOT_DIR/android/key.properties"
KEYSTORE_PATH="$ROOT_DIR/android/upload-keystore.jks"
REQUIRE_SIGNING="${REQUIRE_ANDROID_SIGNING:-false}"
APK_MODE="${ANDROID_APK_MODE:-auto}" # auto | bundletool | gradle-shared | aab-only
REQUIRE_BUNDLETOOL="${ANDROID_REQUIRE_BUNDLETOOL:-0}"
BUNDLETOOL_JAR="${BUNDLETOOL_JAR:-}"
REUSE_AAB="${ANDROID_REUSE_AAB:-}"
VARIANT="${ANDROID_VARIANT:-}"
EXPECTED_PACKAGE="${ANDROID_APPLICATION_ID:-plus.svc.xconnect}"
BILLING_FLAVOR="${ANDROID_BILLING_FLAVOR:-standard}"
PAYLOAD_MANIFEST="${ANDROID_PAYLOAD_MANIFEST:-}"
SKIP_VERIFY="${ANDROID_SKIP_VERIFY:-0}"
BUILD_NAME=""
BUILD_NUMBER=""

BRANCH="${BRANCH:-$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD)}"
BUILD_ID="${BUILD_ID:-$(git -C "$ROOT_DIR" rev-parse --short=7 HEAD)}"
BUILD_DATE="${BUILD_DATE:-$(date -u '+%Y-%m-%d')}"
ACCOUNT_DELETION_ENABLED="${XCONNECT_ACCOUNT_DELETION_ENABLED:-true}"
UNAME_S="${UNAME_S:-$(uname -s)}"
FLUTTER_BIN="${FLUTTER:-flutter}"

usage() {
  cat <<'USAGE'
Usage:
  build_scripts/build_android_apk.sh [true|false] [options]

Positional (legacy compatible):
  true|false                      Require release signing (same as --require-signing)

Options:
  --require-signing <true|false>  Require release/upload keystore (fail closed if missing)
  --variant <id>                  Explicit variant ID (default: android-universal-release when
                                  signed with release keystore, else android-universal-debug-verify)
  --apk-mode <mode>               How to produce APK alongside Play AAB:
                                    auto          (default) build AAB once; derive universal APK via
                                                  bundletool when available, else reuse shared core +
                                                  Gradle cache with byte-for-byte .so verification
                                    bundletool    require bundletool derivation from the built AAB
                                    gradle-shared build AAB + APK sharing the single native core
                                    aab-only      build Play AAB only (no APK output)
  --bundletool-jar <path>         Path to bundletool-all.jar (overrides BUNDLETOOL_JAR / PATH)
  --reuse-aab <path>              Skip compilation; derive universal/test APK & provenance from existing AAB
  --build-name <X.Y.Z>            Override Android versionName (default: pubspec.yaml)
  --build-number <N>              Override Android versionCode (default: pubspec.yaml +BUILD)
  --expected-package <id>         Expected applicationId (default: plus.svc.xconnect)
  --billing-flavor <name>         Billing/distribution flavor (default: standard; non-standard
                                  requires declaring an explicit separate --variant)
  --payload-manifest <path>       Output path for pre-sign payload manifest JSON
  --skip-verify                   Skip verify_android_release.sh post-package check
  -h, --help                      Show this help

Single-Compile & Signing Boundary Rules:
  - Native core (libgo_native_bridge.so for arm64-v8a, armeabi-v7a, x86_64) is compiled ONCE.
  - Play AAB is compiled ONCE; when bundletool is available, both universal test APK and direct
    APK are derived from the SAME AAB without recompiling Dart/Kotlin/JNI/Go.
  - Play App Signing re-signs the AAB on Google Play; locally derived or direct APKs MUST NEVER
    be treated as the Play Store delivered package.
  - Separate direct signing key supported via ANDROID_DIRECT_KEYSTORE_{BASE64,PASSWORD,ALIAS} +
    ANDROID_DIRECT_KEY_PASSWORD.
USAGE
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

if [[ $# -gt 0 && ( "$1" == "true" || "$1" == "false" ) ]]; then
  REQUIRE_SIGNING="$1"
  shift
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --require-signing) REQUIRE_SIGNING="${2:-}"; shift 2 ;;
    --variant) VARIANT="${2:-}"; shift 2 ;;
    --apk-mode) APK_MODE="${2:-}"; shift 2 ;;
    --bundletool-jar) BUNDLETOOL_JAR="${2:-}"; shift 2 ;;
    --reuse-aab) REUSE_AAB="${2:-}"; shift 2 ;;
    --build-name) BUILD_NAME="${2:-}"; shift 2 ;;
    --build-number) BUILD_NUMBER="${2:-}"; shift 2 ;;
    --expected-package) EXPECTED_PACKAGE="${2:-}"; shift 2 ;;
    --billing-flavor) BILLING_FLAVOR="${2:-}"; shift 2 ;;
    --payload-manifest) PAYLOAD_MANIFEST="${2:-}"; shift 2 ;;
    --skip-verify) SKIP_VERIFY="1"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

case "$APK_MODE" in
  auto|bundletool|gradle-shared|aab-only) ;;
  *) fail "Invalid --apk-mode: $APK_MODE (expected auto|bundletool|gradle-shared|aab-only)" ;;
esac

normalize_exec_path() {
  local value="$1"
  if [[ -z "$value" || "$value" == "flutter" ]]; then
    printf '%s' "$value"
    return 0
  fi

  if command -v cygpath >/dev/null 2>&1 && [[ "$value" =~ ^[A-Za-z]:[\\/].* ]]; then
    cygpath -u "$value"
    return 0
  fi

  printf '%s' "$value"
}

FLUTTER_BIN="$(normalize_exec_path "$FLUTTER_BIN")"

case "$UNAME_S" in
  Darwin|Linux|MINGW*|MSYS*|CYGWIN*|Windows_NT)
    ;;
  *)
    echo "Android APK build is only supported on macOS, Linux, or Windows"
    exit 0
    ;;
esac

if [[ -n "$FLUTTER_BIN" ]] && [[ "$FLUTTER_BIN" != "flutter" ]] && [[ ! -e "$FLUTTER_BIN" ]]; then
  echo "Flutter executable not found: $FLUTTER_BIN"
  exit 0
fi

xconnect_parse_pubspec_version "$ROOT_DIR"
BUILD_NAME="${BUILD_NAME:-$XCONNECT_PUBSPEC_APP_VERSION}"
BUILD_NUMBER="${BUILD_NUMBER:-$XCONNECT_PUBSPEC_BUILD_NUMBER}"
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || fail "Android versionCode must be an integer, got: $BUILD_NUMBER"

cd "$ROOT_DIR"
export XCONNECT_SKIP_PROVENANCE_VERIFY="$SKIP_VERIFY"

cleanup_signing_files() {
  if [[ "${GENERATED_KEY_PROPERTIES:-false}" == "true" ]]; then
    if [[ -n "${ORIGINAL_KEY_PROPERTIES_BACKUP:-}" ]]; then
      cp "$ORIGINAL_KEY_PROPERTIES_BACKUP" "$KEY_PROPERTIES"
      rm -f "$ORIGINAL_KEY_PROPERTIES_BACKUP"
    else
      rm -f "$KEY_PROPERTIES"
    fi
  fi
  if [[ "${GENERATED_KEYSTORE:-false}" == "true" ]]; then
    if [[ -n "${ORIGINAL_KEYSTORE_BACKUP:-}" ]]; then
      cp "$ORIGINAL_KEYSTORE_BACKUP" "$KEYSTORE_PATH"
      rm -f "$ORIGINAL_KEYSTORE_BACKUP"
    else
      rm -f "$KEYSTORE_PATH"
    fi
  fi
  if [[ -n "${DIRECT_KEYSTORE_TMP:-}" && -f "${DIRECT_KEYSTORE_TMP:-}" ]]; then
    rm -f "$DIRECT_KEYSTORE_TMP"
  fi
  if [[ -n "${APKS_TMP_DIR:-}" && -d "${APKS_TMP_DIR:-}" ]]; then
    rm -rf "$APKS_TMP_DIR"
  fi
}
trap cleanup_signing_files EXIT

GENERATED_KEY_PROPERTIES=false
GENERATED_KEYSTORE=false
ORIGINAL_KEY_PROPERTIES_BACKUP=""
ORIGINAL_KEYSTORE_BACKUP=""
DIRECT_KEYSTORE_TMP=""
APKS_TMP_DIR=""

ACTIVE_KEYSTORE_FILE=""
ACTIVE_KEYSTORE_PASS=""
ACTIVE_KEY_ALIAS=""
ACTIVE_KEY_PASS=""
SIGNING_MODE="debug-verify"

if [[ -n "${ANDROID_KEYSTORE_BASE64:-}" && -n "${ANDROID_KEYSTORE_PASSWORD:-}" && -n "${ANDROID_KEY_ALIAS:-}" && -n "${ANDROID_KEY_PASSWORD:-}" ]]; then
  umask 077
  generated_keystore_tmp="$(mktemp "${TMPDIR:-/tmp}/xconnect-upload-keystore.XXXXXX")"
  if ! printf '%s' "$ANDROID_KEYSTORE_BASE64" | base64 --decode > "$generated_keystore_tmp" 2>/dev/null \
     && ! printf '%s' "$ANDROID_KEYSTORE_BASE64" | base64 -D > "$generated_keystore_tmp" 2>/dev/null; then
    rm -f "$generated_keystore_tmp"
    fail "ANDROID_KEYSTORE_BASE64 could not be decoded."
  fi
  if [[ ! -s "$generated_keystore_tmp" ]]; then
    rm -f "$generated_keystore_tmp"
    fail "ANDROID_KEYSTORE_BASE64 is not a valid non-empty keystore."
  fi
  if [[ -e "$KEY_PROPERTIES" ]]; then
    ORIGINAL_KEY_PROPERTIES_BACKUP="$(mktemp "${TMPDIR:-/tmp}/xconnect-key-properties.XXXXXX")"
    cp "$KEY_PROPERTIES" "$ORIGINAL_KEY_PROPERTIES_BACKUP"
  fi
  if [[ -e "$KEYSTORE_PATH" ]]; then
    ORIGINAL_KEYSTORE_BACKUP="$(mktemp "${TMPDIR:-/tmp}/xconnect-upload-keystore.XXXXXX")"
    cp "$KEYSTORE_PATH" "$ORIGINAL_KEYSTORE_BACKUP"
  fi
  mv "$generated_keystore_tmp" "$KEYSTORE_PATH"
  generated_properties_tmp="$(mktemp "${TMPDIR:-/tmp}/xconnect-key-properties.XXXXXX")"
  cat > "$generated_properties_tmp" <<EOF
storePassword=$ANDROID_KEYSTORE_PASSWORD
keyPassword=$ANDROID_KEY_PASSWORD
keyAlias=$ANDROID_KEY_ALIAS
storeFile=$KEYSTORE_PATH
EOF
  mv "$generated_properties_tmp" "$KEY_PROPERTIES"
  GENERATED_KEYSTORE=true
  GENERATED_KEY_PROPERTIES=true
  ACTIVE_KEYSTORE_FILE="$KEYSTORE_PATH"
  ACTIVE_KEYSTORE_PASS="$ANDROID_KEYSTORE_PASSWORD"
  ACTIVE_KEY_ALIAS="$ANDROID_KEY_ALIAS"
  ACTIVE_KEY_PASS="$ANDROID_KEY_PASSWORD"
  SIGNING_MODE="release"
elif [[ -f "$KEY_PROPERTIES" ]]; then
  required_properties=(storePassword keyPassword keyAlias storeFile)
  for property_name in "${required_properties[@]}"; do
    if ! grep -Eq "^${property_name}=.+$" "$KEY_PROPERTIES"; then
      fail "android/key.properties is missing ${property_name}."
    fi
  done
  local_store_file="$(sed -n 's/^storeFile=//p' "$KEY_PROPERTIES" | head -n 1 | tr -d '\r')"
  if [[ "$local_store_file" != /* ]]; then
    local_store_file="$ROOT_DIR/android/$local_store_file"
  fi
  [[ -f "$local_store_file" ]] || fail "Android keystore referenced by android/key.properties was not found: $local_store_file"
  ACTIVE_KEYSTORE_FILE="$local_store_file"
  ACTIVE_KEYSTORE_PASS="$(sed -n 's/^storePassword=//p' "$KEY_PROPERTIES" | head -n 1 | tr -d '\r')"
  ACTIVE_KEY_ALIAS="$(sed -n 's/^keyAlias=//p' "$KEY_PROPERTIES" | head -n 1 | tr -d '\r')"
  ACTIVE_KEY_PASS="$(sed -n 's/^keyPassword=//p' "$KEY_PROPERTIES" | head -n 1 | tr -d '\r')"
  SIGNING_MODE="release"
  echo ">>> Using local Android upload keystore from android/key.properties."
elif [[ "$REQUIRE_SIGNING" == "true" ]]; then
  echo "Android release signing is required, but the keystore contract is incomplete." >&2
  echo "Set ANDROID_KEYSTORE_BASE64, ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS, and ANDROID_KEY_PASSWORD." >&2
  exit 1
else
  echo ">>> Android signing secrets unavailable; using debug signing for verification builds."
fi

# Optional separate direct-install signing keystore (distinct from Play upload key).
DIRECT_KEYSTORE_FILE=""
DIRECT_KEYSTORE_PASS=""
DIRECT_KEY_ALIAS=""
DIRECT_KEY_PASS=""
DIRECT_SIGNING_ROLE="shared-upload-key"
if [[ -n "${ANDROID_DIRECT_KEYSTORE_BASE64:-}" && -n "${ANDROID_DIRECT_KEYSTORE_PASSWORD:-}" && -n "${ANDROID_DIRECT_KEY_ALIAS:-}" && -n "${ANDROID_DIRECT_KEY_PASSWORD:-}" ]]; then
  umask 077
  DIRECT_KEYSTORE_TMP="$(mktemp "${TMPDIR:-/tmp}/xconnect-direct-keystore.XXXXXX")"
  if ! printf '%s' "$ANDROID_DIRECT_KEYSTORE_BASE64" | base64 --decode > "$DIRECT_KEYSTORE_TMP" 2>/dev/null \
     && ! printf '%s' "$ANDROID_DIRECT_KEYSTORE_BASE64" | base64 -D > "$DIRECT_KEYSTORE_TMP" 2>/dev/null; then
    fail "ANDROID_DIRECT_KEYSTORE_BASE64 could not be decoded."
  fi
  [[ -s "$DIRECT_KEYSTORE_TMP" ]] || fail "ANDROID_DIRECT_KEYSTORE_BASE64 is empty."
  DIRECT_KEYSTORE_FILE="$DIRECT_KEYSTORE_TMP"
  DIRECT_KEYSTORE_PASS="$ANDROID_DIRECT_KEYSTORE_PASSWORD"
  DIRECT_KEY_ALIAS="$ANDROID_DIRECT_KEY_ALIAS"
  DIRECT_KEY_PASS="$ANDROID_DIRECT_KEY_PASSWORD"
  DIRECT_SIGNING_ROLE="direct-release-key"
elif [[ "$SIGNING_MODE" == "debug-verify" ]]; then
  DIRECT_SIGNING_ROLE="debug-verify-key"
fi

# Variant registration & fail-closed boundary enforcement.
if [[ "$EXPECTED_PACKAGE" != "plus.svc.xconnect" || "$BILLING_FLAVOR" != "standard" ]]; then
  if [[ -z "$VARIANT" || "$VARIANT" == "android-universal-release" || "$VARIANT" == "android-universal-debug-verify" ]]; then
    fail "Different packageId ($EXPECTED_PACKAGE) or billing flavor ($BILLING_FLAVOR) requires declaring an explicit separate --variant."
  fi
fi

if [[ -z "$VARIANT" ]]; then
  if [[ "$SIGNING_MODE" == "release" ]]; then
    VARIANT="android-universal-release"
  else
    VARIANT="android-universal-debug-verify"
  fi
fi

if [[ "$SIGNING_MODE" == "debug-verify" && "$VARIANT" == "android-universal-release" ]]; then
  fail "Cannot emit variant 'android-universal-release' with debug signing; provide release keystore or use 'android-universal-debug-verify'."
fi
if [[ "$SIGNING_MODE" == "release" && "$VARIANT" == "android-universal-debug-verify" ]]; then
  fail "Release-signed Android build must not use debug variant 'android-universal-debug-verify'."
fi

if [[ -z "$PAYLOAD_MANIFEST" ]]; then
  PAYLOAD_MANIFEST="$ROOT_DIR/build/android/payload-manifest-${VARIANT}.json"
fi

resolve_bundletool_cmd() {
  if [[ -n "$BUNDLETOOL_JAR" ]]; then
    [[ -f "$BUNDLETOOL_JAR" ]] || fail "BUNDLETOOL_JAR not found: $BUNDLETOOL_JAR"
    printf 'java-jar:%s' "$BUNDLETOOL_JAR"
    return 0
  fi
  if command -v bundletool >/dev/null 2>&1; then
    printf 'bin:%s' "$(command -v bundletool)"
    return 0
  fi
  return 1
}

run_bundletool() {
  local spec="$1"
  shift
  case "$spec" in
    java-jar:*) java -jar "${spec#java-jar:}" "$@" ;;
    bin:*) "${spec#bin:}" "$@" ;;
    *) fail "Unsupported bundletool command spec: $spec" ;;
  esac
}

derive_universal_apk_from_aab() {
  local bt_spec="$1"
  local aab_in="$2"
  local apk_out="$3"
  local ks_file="$4"
  local ks_pass="$5"
  local key_alias="$6"
  local key_pass="$7"

  APKS_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/xconnect-bundletool.XXXXXX")"
  local apks_archive="$APKS_TMP_DIR/universal.apks"

  local -a bt_args=(
    build-apks
    --bundle="$aab_in"
    --output="$apks_archive"
    --mode=universal
    --overwrite
  )
  if [[ -n "$ks_file" ]]; then
    bt_args+=(
      --ks="$ks_file"
      --ks-pass="pass:$ks_pass"
      --ks-key-alias="$key_alias"
      --key-pass="pass:$key_pass"
    )
  fi

  run_bundletool "$bt_spec" "${bt_args[@]}"

  mkdir -p "$(dirname "$apk_out")"
  python3 - "$apks_archive" "$apk_out" <<'PY'
import pathlib
import sys
import zipfile

apks_path = pathlib.Path(sys.argv[1])
out_path = pathlib.Path(sys.argv[2])
with zipfile.ZipFile(apks_path, "r") as zf:
    if "universal.apk" not in zf.namelist():
        raise SystemExit(f"ERROR: universal.apk missing from bundletool output: {apks_path}")
    out_path.write_bytes(zf.read("universal.apk"))
PY
  rm -rf "$APKS_TMP_DIR"
  APKS_TMP_DIR=""
}

DART_DEFINE_ARGS=(
  --dart-define=BRANCH_NAME="$BRANCH"
  --dart-define=BUILD_ID="$BUILD_ID"
  --dart-define=BUILD_DATE="$BUILD_DATE"
  --dart-define=XCONNECT_ACCOUNT_DELETION_ENABLED="$ACCOUNT_DELETION_ENABLED"
)

if [[ -n "$REUSE_AAB" ]]; then
  [[ -f "$REUSE_AAB" ]] || fail "--reuse-aab file not found: $REUSE_AAB"
  AAB_PATH="$REUSE_AAB"
  echo ">>> Reusing existing Android App Bundle (no recompilation): $AAB_PATH"
else
  echo ">>> Building Android native bridge (.so) once..."
  ./build_scripts/build_android_xray.sh

  echo ">>> Building canonical Android App Bundle once (variant=$VARIANT version=${BUILD_NAME}+${BUILD_NUMBER}) ..."
  "$FLUTTER_BIN" build appbundle --release \
    --build-name "$BUILD_NAME" \
    --build-number "$BUILD_NUMBER" \
    "${DART_DEFINE_ARGS[@]}"
fi

[[ -f "$AAB_PATH" ]] || fail "App Bundle build completed but output not found: $AAB_PATH"

echo ">>> Emitting pre-sign Android payload manifest from canonical AAB: $PAYLOAD_MANIFEST"
xconnect_emit_bundle_manifest \
  "$ROOT_DIR" \
  "$AAB_PATH" \
  "$PAYLOAD_MANIFEST" \
  "android" "universal" "$VARIANT" "$BUILD_NAME" "$BUILD_NUMBER" \
  --exclude-glob 'META-INF/**' \
  --exclude-glob 'BUNDLE-METADATA/**' \
  --exclude-glob 'BundleConfig.pb' \
  --meta "packageId=${EXPECTED_PACKAGE}" \
  --meta "billingFlavor=${BILLING_FLAVOR}" \
  --meta "signingMode=${SIGNING_MODE}" \
  --meta "abis=arm64-v8a,armeabi-v7a,x86_64" \
  --meta "playAppSigningResigned=true"

AAB_CHANNEL="bundletool-test"
if [[ "$SIGNING_MODE" == "release" ]]; then
  AAB_CHANNEL="google-play"
fi

xconnect_record_artifact_provenance \
  "$ROOT_DIR" "$AAB_PATH" "$PAYLOAD_MANIFEST" "$AAB_CHANNEL" "aab" "${AAB_PATH}.provenance.json" \
  --allowed-diff "signature" \
  --allowed-diff "android-signing-metadata" \
  --allowed-diff "android-bundle-container" \
  --allowed-diff "store-metadata" \
  --meta "signingRole=$( [[ "$SIGNING_MODE" == "release" ]] && echo play-upload-key || echo debug-verify-key )" \
  --meta "playAppSigningResigned=$( [[ "$SIGNING_MODE" == "release" ]] && echo true || echo false )" \
  --meta "playStoreUploadCandidate=$( [[ "$SIGNING_MODE" == "release" ]] && echo true || echo false )"

DERIVED_FROM_AAB="false"
GENERATED_TEST_APK=""

if [[ "$APK_MODE" != "aab-only" ]]; then
  BUNDLETOOL_SPEC="$(resolve_bundletool_cmd || true)"

  if [[ "$APK_MODE" == "bundletool" || ( "$APK_MODE" == "auto" && -n "$BUNDLETOOL_SPEC" ) ]]; then
    if [[ -z "$BUNDLETOOL_SPEC" ]]; then
      fail "bundletool is required (APK_MODE=$APK_MODE) but neither BUNDLETOOL_JAR nor 'bundletool' in PATH was found."
    fi

    echo ">>> Deriving universal test APK from canonical AAB via bundletool (single compile) ..."
    derive_universal_apk_from_aab \
      "$BUNDLETOOL_SPEC" "$AAB_PATH" "$TEST_APK_PATH" \
      "$ACTIVE_KEYSTORE_FILE" "$ACTIVE_KEYSTORE_PASS" "$ACTIVE_KEY_ALIAS" "$ACTIVE_KEY_PASS"
    GENERATED_TEST_APK="$TEST_APK_PATH"

    xconnect_record_artifact_provenance \
      "$ROOT_DIR" "$TEST_APK_PATH" "$PAYLOAD_MANIFEST" "bundletool-test" "apk" "${TEST_APK_PATH}.provenance.json" \
      --allowed-diff "signature" \
      --allowed-diff "android-signing-metadata" \
      --allowed-diff "android-bundle-container" \
      --allowed-diff "outer-wrapper" \
      --meta "derivedFromAab=true" \
      --meta "playStoreDeliveredPackage=false" \
      --meta "notForPlayStoreDistribution=true" \
      --meta "signingRole=$( [[ "$SIGNING_MODE" == "release" ]] && echo play-upload-key-local-test || echo debug-verify-key )"

    mkdir -p "$(dirname "$APK_PATH")"
    if [[ -n "$DIRECT_KEYSTORE_FILE" ]]; then
      echo ">>> Deriving direct-install APK from canonical AAB with separate direct signing key ..."
      derive_universal_apk_from_aab \
        "$BUNDLETOOL_SPEC" "$AAB_PATH" "$APK_PATH" \
        "$DIRECT_KEYSTORE_FILE" "$DIRECT_KEYSTORE_PASS" "$DIRECT_KEY_ALIAS" "$DIRECT_KEY_PASS"
    else
      cp -f "$TEST_APK_PATH" "$APK_PATH"
    fi
    DERIVED_FROM_AAB="true"
  else
    if [[ "$REQUIRE_BUNDLETOOL" == "1" ]]; then
      fail "ANDROID_REQUIRE_BUNDLETOOL=1 was set, but bundletool is unavailable."
    fi
    if [[ -n "$REUSE_AAB" ]]; then
      fail "--reuse-aab requires bundletool to derive APK without recompiling."
    fi
    echo ">>> WARNING: bundletool not found; building direct APK reusing shared native core (.so) & Gradle cache."
    XCONNECT_ANDROID_XRAY_REUSE=1 "$FLUTTER_BIN" build apk --release \
      --build-name "$BUILD_NAME" \
      --build-number "$BUILD_NUMBER" \
      "${DART_DEFINE_ARGS[@]}"
  fi

  [[ -f "$APK_PATH" ]] || fail "APK build completed but output not found: $APK_PATH"

  xconnect_record_artifact_provenance \
    "$ROOT_DIR" "$APK_PATH" "$PAYLOAD_MANIFEST" "github-direct" "apk" "${APK_PATH}.provenance.json" \
    --allowed-diff "signature" \
    --allowed-diff "android-signing-metadata" \
    --allowed-diff "android-bundle-container" \
    --allowed-diff "outer-wrapper" \
    --meta "derivedFromAab=${DERIVED_FROM_AAB}" \
    --meta "signingRole=${DIRECT_SIGNING_ROLE}" \
    --meta "playStoreDeliveredPackage=false" \
    --meta "playAppSigningNote=Play Store re-signs AAB with Play App Signing key; this direct APK is NOT the Play-delivered package"
fi

if [[ "$SKIP_VERIFY" != "1" ]]; then
  verify_args=(
    "$ROOT_DIR/build_scripts/verify_android_release.sh"
    --aab "$AAB_PATH"
    --variant "$VARIANT"
    --expected-package "$EXPECTED_PACKAGE"
    --expected-version "$BUILD_NAME"
    --expected-version-code "$BUILD_NUMBER"
    --payload-manifest "$PAYLOAD_MANIFEST"
  )
  if [[ "$APK_MODE" != "aab-only" ]]; then
    verify_args+=(--apk "$APK_PATH")
  fi
  if [[ -n "$GENERATED_TEST_APK" ]]; then
    verify_args+=(--test-apk "$GENERATED_TEST_APK")
  fi
  if [[ "$SIGNING_MODE" == "debug-verify" ]]; then
    verify_args+=(--allow-debug-signing)
  fi
  "${verify_args[@]}"
fi

echo ">>> Android artifacts ready (variant=$VARIANT derivedFromAab=$DERIVED_FROM_AAB):"
echo "    AAB: $AAB_PATH"
if [[ "$APK_MODE" != "aab-only" ]]; then
  echo "    APK: $APK_PATH"
fi
if [[ -n "$GENERATED_TEST_APK" ]]; then
  echo "    Test APK (bundletool, NOT Play-delivered): $GENERATED_TEST_APK"
fi
echo "    Payload manifest: $PAYLOAD_MANIFEST"
