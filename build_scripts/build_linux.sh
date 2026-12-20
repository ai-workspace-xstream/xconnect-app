#!/usr/bin/env bash
set -euo pipefail

# Base directory
DIR="$(cd "$(dirname "$0")/.." && pwd)"
bash "$DIR/scripts/ci/check_libxray_contract.sh"
cd "$DIR/go_core"

# Check tray dependency
if ! pkg-config --exists ayatana-appindicator3-0.1 2>/dev/null; then
  echo "Missing libayatana-appindicator3-dev (or libappindicator3-dev)" >&2
  echo "Install it via your package manager to enable tray support" >&2
fi

# Target architecture (default amd64)
GOOS=linux
REQUESTED_ARCH="${ARCH:-${GOARCH:-amd64}}"
case "$REQUESTED_ARCH" in
  x64|amd64|x86_64) GOARCH=amd64 ;;
  arm64|aarch64) GOARCH=arm64 ;;
  *)
    echo "Unsupported Linux architecture: $REQUESTED_ARCH" >&2
    exit 1
    ;;
esac

# Output path expected by Flutter CMake install rules
FLUTTER_LIB_DIR="$DIR/linux/lib"
mkdir -p "$FLUTTER_LIB_DIR"

export CGO_ENABLED=1

# Detect the Flutter clang toolchain unless the caller selected one explicitly.
if [ -z "${CC:-}" ] || [ -z "${CXX:-}" ]; then
  FLUTTER_BIN=$(command -v flutter || true)
  if [ -n "$FLUTTER_BIN" ]; then
    FLUTTER_ROOT=$(readlink -f "$FLUTTER_BIN" | xargs dirname | xargs dirname)
    FLUTTER_ROOT=${FLUTTER_ROOT%/bin}
    CANDIDATE_CC="$FLUTTER_ROOT/usr/bin/clang"
    CANDIDATE_CXX="$FLUTTER_ROOT/usr/bin/clang++"
    if [ -x "$CANDIDATE_CC" ] && [ -x "$CANDIDATE_CXX" ]; then
      CC="${CC:-$CANDIDATE_CC}"
      CXX="${CXX:-$CANDIDATE_CXX}"
    fi
  fi
fi

: "${CC:=$(command -v clang || true)}"
: "${CXX:=$(command -v clang++ || true)}"

if [ -z "$CC" ] || [ -z "$CXX" ]; then
  echo "clang/clang++ are required" >&2
  exit 1
fi

export CC
export CXX

echo ">>> Building Go shared library (linux/${GOARCH})"
go mod download
CC="$CC" GOOS="$GOOS" GOARCH="$GOARCH" go build \
  -mod=readonly \
  -buildvcs=false \
  -trimpath \
  -ldflags="-s -w" \
  -buildmode=c-shared \
  -o "$FLUTTER_LIB_DIR/libgo_native_bridge.so"

if [[ ! -s "$FLUTTER_LIB_DIR/libgo_native_bridge.so" ]]; then
  echo "Expected Linux Go bridge missing or empty: $FLUTTER_LIB_DIR/libgo_native_bridge.so" >&2
  exit 1
fi

echo ">>> Build complete: $FLUTTER_LIB_DIR/libgo_native_bridge.so"
