#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# Xcode does not load the user's shell startup files, so the Go installation
# used by the terminal may not be present in PATH. Probe it and common
# installation locations explicitly.
GO_BIN=""
if command -v go >/dev/null 2>&1; then
  GO_BIN="$(command -v go)"
fi

if [[ -z "${GO_BIN}" && -n "${GOROOT:-}" && -x "${GOROOT}/bin/go" ]]; then
  GO_BIN="${GOROOT}/bin/go"
fi

for candidate in \
  "${HOME:-}/.local/devtools/go/bin/go" \
  "/opt/homebrew/bin/go" \
  "/usr/local/bin/go"; do
  if [[ -z "${GO_BIN}" && -x "${candidate}" ]]; then
    GO_BIN="${candidate}"
  fi
done

if [[ -z "${GO_BIN}" ]]; then
  echo "go command not found. Install Go or expose it through PATH/GOROOT." >&2
  exit 1
fi

echo ">>> Using Go: $GO_BIN"

TARGET_PLATFORM="${PLATFORM_NAME:-iphoneos}"
case "$TARGET_PLATFORM" in
  iphoneos) DEFAULT_ARCHS=arm64 ;;
  iphonesimulator) DEFAULT_ARCHS="$(uname -m)" ;;
  *) echo "Unsupported iOS platform: $TARGET_PLATFORM" >&2; exit 1 ;;
esac
RESOLVED_ARCHS="${ARCHS:-$DEFAULT_ARCHS}"
MIN_VERSION="${IPHONEOS_DEPLOYMENT_TARGET:-16.0}"
OUTPUT_DIR="$DIR/build/ios/$TARGET_PLATFORM"
LIBXRAY_DIR="$DIR/libXray"
OUTPUT_ARCHIVE="$OUTPUT_DIR/libxray.a"
OUTPUT_HEADER="$OUTPUT_DIR/libxray.h"
FINGERPRINT_FILE="$OUTPUT_DIR/.libxray.fingerprint"
FORCE_REBUILD="${XCONNECT_IOS_XRAY_FORCE_REBUILD:-0}"
REUSE_EXISTING="${XCONNECT_IOS_XRAY_REUSE:-0}"

if [[ ! -d "$LIBXRAY_DIR" || ! -f "$LIBXRAY_DIR/go.mod" ]]; then
  echo "libXray submodule is missing. Run:" >&2
  echo "  git submodule update --init --recursive libXray" >&2
  exit 1
fi

mkdir -p "$OUTPUT_DIR"

compute_fingerprint() {
  local go_ver libxray_sha
  go_ver="$("$GO_BIN" version 2>/dev/null || echo unknown)"
  libxray_sha="$(git -C "$LIBXRAY_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
  python3 - "$DIR" "$TARGET_PLATFORM" "$RESOLVED_ARCHS" "$MIN_VERSION" "$go_ver" "$libxray_sha" <<'PY'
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

if [[ "$FORCE_REBUILD" != "1" && -s "$OUTPUT_ARCHIVE" && -s "$OUTPUT_HEADER" ]]; then
  if [[ "$REUSE_EXISTING" == "1" ]]; then
    echo ">>> Reusing pre-built iOS bridge archive (XCONNECT_IOS_XRAY_REUSE=1): $OUTPUT_ARCHIVE"
    exit 0
  fi
  if [[ -f "$FINGERPRINT_FILE" && "$(cat "$FINGERPRINT_FILE")" == "$CURRENT_FINGERPRINT" ]]; then
    echo ">>> Reusing up-to-date iOS bridge archive (fingerprint match): $OUTPUT_ARCHIVE"
    exit 0
  fi
fi

rm -f "$OUTPUT_ARCHIVE" "$OUTPUT_HEADER" "$FINGERPRINT_FILE"

cd "$DIR/go_core"

echo ">>> Building iOS Packet Tunnel bridge archive ($TARGET_PLATFORM / $RESOLVED_ARCHS)..."

export CGO_ENABLED=1
export GOOS=ios
export CC="$(xcrun --sdk "$TARGET_PLATFORM" --find clang)"
SDK_PATH="$(xcrun --sdk "$TARGET_PLATFORM" --show-sdk-path)"

"$GO_BIN" mod download
SLICE_ARCHIVES=()
for slice_arch in $RESOLVED_ARCHS; do
  case "$slice_arch" in
    arm64) export GOARCH=arm64 ;;
    x86_64) export GOARCH=amd64 ;;
    *) echo "Unsupported iOS architecture: $slice_arch" >&2; exit 1 ;;
  esac
  TARGET_TRIPLE="$slice_arch-apple-ios$MIN_VERSION"
  if [[ "$TARGET_PLATFORM" == iphonesimulator ]]; then
    TARGET_TRIPLE="$TARGET_TRIPLE-simulator"
  fi
  export CGO_CFLAGS="-target $TARGET_TRIPLE -isysroot $SDK_PATH"
  export CGO_LDFLAGS="$CGO_CFLAGS"
  SLICE_ARCHIVE="$OUTPUT_DIR/libxray-$slice_arch.a"
  "$GO_BIN" build -trimpath -buildmode=c-archive -o "$SLICE_ARCHIVE" .
  SLICE_ARCHIVES+=("$SLICE_ARCHIVE")
  cp "$OUTPUT_DIR/libxray-$slice_arch.h" "$OUTPUT_HEADER"
done
xcrun lipo -create "${SLICE_ARCHIVES[@]}" -output "$OUTPUT_ARCHIVE"

# Verify required PacketTunnel bridge symbols are exported in the archive so a
# broken Go build constraint fails at compile time rather than at link/runtime.
NM_BIN="$(xcrun --sdk "$TARGET_PLATFORM" --find nm 2>/dev/null || command -v nm || true)"
if [[ -n "$NM_BIN" ]]; then
  ARCHIVE_SYMS="$("$NM_BIN" -gU "$OUTPUT_ARCHIVE" 2>/dev/null || true)"
  for required_symbol in _StartXrayTunnelWithFd _StopXrayTunnel _FreeXrayTunnel _GetLastXrayTunnelError; do
    if ! grep -q " T ${required_symbol}$" <<<"$ARCHIVE_SYMS"; then
      echo "ERROR: $OUTPUT_ARCHIVE does not export required symbol ${required_symbol}" >&2
      exit 1
    fi
  done
fi

printf '%s\n' "$CURRENT_FINGERPRINT" > "$FINGERPRINT_FILE"

echo ">>> Output archive: $OUTPUT_ARCHIVE"
echo ">>> Output header: $OUTPUT_HEADER"
echo ">>> Fingerprint: $CURRENT_FINGERPRINT"
