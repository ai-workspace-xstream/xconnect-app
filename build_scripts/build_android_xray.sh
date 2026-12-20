#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
GO_CORE_DIR="$ROOT_DIR/go_core"
JNI_LIBS_DIR="$ROOT_DIR/android/app/src/main/jniLibs"
LIBXRAY_DIR="$ROOT_DIR/libXray"
UNAME_S="${UNAME_S:-$(uname -s)}"
UNAME_M="${UNAME_M:-$(uname -m)}"
GO_BIN="${GO_BIN:-go}"
ANDROID_ABIS="${ANDROID_ABIS:-arm64-v8a armeabi-v7a x86_64}"
FINGERPRINT_FILE="$JNI_LIBS_DIR/.libgo_native_bridge.fingerprint"
FORCE_REBUILD="${XCONNECT_ANDROID_XRAY_FORCE_REBUILD:-0}"
REUSE_EXISTING="${XCONNECT_ANDROID_XRAY_REUSE:-0}"

normalize_exec_path() {
  local value="$1"
  if [[ -z "$value" || "$value" == "go" ]]; then
    printf '%s' "$value"
    return 0
  fi

  if command -v cygpath >/dev/null 2>&1 && [[ "$value" =~ ^[A-Za-z]:[\\/].* ]]; then
    cygpath -u "$value"
    return 0
  fi

  printf '%s' "$value"
}

normalize_path() {
  local value="$1"
  value="${value//$'\r'/}"
  value="${value//\\:/:}"
  value="${value//\\=/=}"
  value="${value//\\//}"
  printf '%s' "$value"
}

to_host_path() {
  local value="$1"
  case "$UNAME_S" in
    MINGW*|MSYS*|CYGWIN*|Windows_NT)
      if command -v cygpath >/dev/null 2>&1; then
        cygpath -aw "$value"
        return 0
      fi
      ;;
  esac

  printf '%s' "$value"
}

GO_BIN="$(normalize_exec_path "$GO_BIN")"

if [[ ! -d "$LIBXRAY_DIR" || ! -f "$LIBXRAY_DIR/go.mod" ]]; then
  echo "libXray submodule is missing. Run:" >&2
  echo "  git submodule update --init --recursive libXray" >&2
  exit 1
fi

resolve_android_sdk_root() {
  local local_props="$ROOT_DIR/android/local.properties"
  local candidates=()

  if [[ -n "${ANDROID_SDK_ROOT:-}" ]]; then
    candidates+=("$(normalize_path "${ANDROID_SDK_ROOT}")")
  fi
  if [[ -n "${ANDROID_HOME:-}" ]]; then
    candidates+=("$(normalize_path "${ANDROID_HOME}")")
  fi
  if [[ -n "${LOCALAPPDATA:-}" ]]; then
    candidates+=("$(normalize_path "${LOCALAPPDATA}")/Android/Sdk")
  fi

  if [[ -f "$local_props" ]]; then
    local raw_sdk_dir
    raw_sdk_dir="$(grep '^sdk.dir=' "$local_props" | head -n1 | cut -d'=' -f2- || true)"
    raw_sdk_dir="$(normalize_path "$raw_sdk_dir")"
    if [[ -n "$raw_sdk_dir" ]]; then
      candidates+=("$raw_sdk_dir")
    fi
  fi

  candidates+=(
    "$HOME/Library/Android/sdk"
    "$HOME/Android/Sdk"
    "/opt/homebrew/share/android-commandlinetools"
  )

  local c
  for c in "${candidates[@]}"; do
    if [[ -n "$c" && -d "$c" ]]; then
      echo "$c"
      return 0
    fi
  done
  return 1
}

ANDROID_SDK_ROOT_RESOLVED="$(resolve_android_sdk_root || true)"

ANDROID_NDK_ROOT="${ANDROID_NDK_HOME:-}"
if [[ -z "$ANDROID_NDK_ROOT" && -n "${ANDROID_SDK_ROOT_RESOLVED}" && -d "${ANDROID_SDK_ROOT_RESOLVED}/ndk" ]]; then
  ANDROID_NDK_ROOT="$(ls -1d "${ANDROID_SDK_ROOT_RESOLVED}"/ndk/* 2>/dev/null | sort -V | tail -n1 || true)"
fi

if [[ -z "$ANDROID_NDK_ROOT" || ! -d "$ANDROID_NDK_ROOT" ]]; then
  echo "ANDROID NDK not found." >&2
  echo "Resolved Android SDK root: ${ANDROID_SDK_ROOT_RESOLVED:-<none>}" >&2
  echo "Please install NDK (for example: sdkmanager 'ndk;27.1.12297006')" >&2
  echo "or set ANDROID_NDK_HOME explicitly." >&2
  exit 1
fi

HOST_TAG=""
case "$(uname -s)" in
  Darwin)
    # Most NDK versions use darwin-x86_64 for all Macs. Some newer versions
    # may have a native darwin-arm64, so we check availability.
    HOST_TAG="darwin-x86_64"
    if [[ "$UNAME_M" == "arm64" ]] && [[ -d "$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/darwin-arm64" ]]; then
      HOST_TAG="darwin-arm64"
    fi
    ;;
  Linux)
    if [[ "$UNAME_M" == "aarch64" ]]; then
      HOST_TAG="linux-arm64"
    else
      HOST_TAG="linux-x86_64"
    fi
    ;;
  MINGW*|MSYS*|CYGWIN*|Windows_NT)
    HOST_TAG="windows-x86_64"
    ;;
  *)
    echo "Unsupported host OS: $UNAME_S" >&2
    exit 1
    ;;
esac

TOOLCHAIN_BIN="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/$HOST_TAG/bin"
if [[ ! -d "$TOOLCHAIN_BIN" ]]; then
  echo "NDK toolchain not found: $TOOLCHAIN_BIN" >&2
  exit 1
fi

all_abi_outputs_present() {
  local abi
  for abi in $ANDROID_ABIS; do
    if [[ ! -s "$JNI_LIBS_DIR/$abi/libgo_native_bridge.so" ]]; then
      return 1
    fi
  done
  return 0
}

compute_fingerprint() {
  local go_ver libxray_sha ndk_ver
  go_ver="$("$GO_BIN" version 2>/dev/null || echo unknown)"
  libxray_sha="$(git -C "$LIBXRAY_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
  ndk_ver="$(basename "$ANDROID_NDK_ROOT")"
  python3 - "$ROOT_DIR" "$ANDROID_ABIS" "$ndk_ver" "$go_ver" "$libxray_sha" <<'PY'
import hashlib
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
meta = "\n".join(sys.argv[2:]) + "\n"
h = hashlib.sha256(meta.encode("utf-8"))

paths = []
go_core = root / "go_core"
for name in ("go.mod", "go.sum"):
    p = go_core / name
    if p.is_file():
        paths.append(p)
for p in sorted(go_core.rglob("*.go")):
    if p.is_file():
        paths.append(p)
bridge_h = root / "bindings" / "bridge.h"
if bridge_h.is_file():
    paths.append(bridge_h)
libxray_mod = root / "libXray" / "go.mod"
if libxray_mod.is_file():
    paths.append(libxray_mod)

for p in paths:
    rel = p.relative_to(root).as_posix()
    fh = hashlib.sha256(p.read_bytes()).hexdigest()
    h.update(f"{rel}:{fh}\n".encode("utf-8"))

print(h.hexdigest())
PY
}

CURRENT_FINGERPRINT="$(compute_fingerprint)"

if [[ "$FORCE_REBUILD" != "1" ]] && all_abi_outputs_present; then
  if [[ "$REUSE_EXISTING" == "1" ]]; then
    echo ">>> Reusing pre-built Android native core (XCONNECT_ANDROID_XRAY_REUSE=1): $JNI_LIBS_DIR"
    exit 0
  fi
  if [[ -f "$FINGERPRINT_FILE" && "$(cat "$FINGERPRINT_FILE")" == "$CURRENT_FINGERPRINT" ]]; then
    echo ">>> Reusing up-to-date Android native core (fingerprint match): $JNI_LIBS_DIR"
    exit 0
  fi
fi

mkdir -p "$JNI_LIBS_DIR"
rm -f "$FINGERPRINT_FILE"

build_one() {
  local abi="$1"
  local goarch="$2"
  local clang="$3"
  local goarm="${4:-}"
  local outdir="$JNI_LIBS_DIR/$abi"
  local cc_path="$TOOLCHAIN_BIN/$clang"

  if [[ "$HOST_TAG" == "windows-x86_64" && -f "${cc_path}.cmd" ]]; then
    cc_path="${cc_path}.cmd"
  fi

  mkdir -p "$outdir"
  echo ">>> Building $abi ..."

  (
    cd "$GO_CORE_DIR"
    export CGO_ENABLED=1
    export GOOS=android
    export GOARCH="$goarch"
    export CC="$(to_host_path "$cc_path")"
    if [[ -n "$goarm" ]]; then
      export GOARM="$goarm"
    else
      unset GOARM || true
    fi
    "$GO_BIN" mod download
    "$GO_BIN" build -trimpath -buildmode=c-shared \
      -ldflags="-checklinkname=0" \
      -o "$outdir/libgo_native_bridge.so" \
      .
  )

  if [[ ! -s "$outdir/libgo_native_bridge.so" ]]; then
    echo "ERROR: built shared library is missing or empty: $outdir/libgo_native_bridge.so" >&2
    exit 1
  fi
}

for abi in $ANDROID_ABIS; do
  case "$abi" in
    arm64-v8a)   build_one "arm64-v8a" "arm64" "aarch64-linux-android21-clang" ;;
    armeabi-v7a) build_one "armeabi-v7a" "arm" "armv7a-linux-androideabi21-clang" "7" ;;
    x86_64)      build_one "x86_64" "amd64" "x86_64-linux-android21-clang" ;;
    *)           echo "ERROR: unsupported Android ABI: $abi" >&2; exit 1 ;;
  esac
done

printf '%s\n' "$CURRENT_FINGERPRINT" > "$FINGERPRINT_FILE"

echo ">>> Android libxray build complete (fingerprint=$CURRENT_FINGERPRINT):"
for abi in $ANDROID_ABIS; do
  so_path="$JNI_LIBS_DIR/$abi/libgo_native_bridge.so"
  so_sha="$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$so_path")"
  echo "    $abi: $so_path ($so_sha)"
done
