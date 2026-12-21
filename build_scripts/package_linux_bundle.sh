#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ARCH="${ARCH:-x64}"
VARIANT="${LINUX_VARIANT:-}"
RUNTIME_BUNDLE_DIR="${LINUX_RUNTIME_BUNDLE_DIR:-}"
PAYLOAD_MANIFEST="${LINUX_PAYLOAD_MANIFEST:-}"
OUTPUT_DIR=""
APPIMAGE_DIR=""
FORMATS="zip,tar.gz,appimage"

usage() {
  cat <<'EOF'
Usage: package_linux_bundle.sh [options]
  --runtime-bundle-dir <dir>   Immutable Linux runtime bundle dir
  --payload-manifest <path>    Pre-package payload manifest JSON path
  --arch <x64|arm64>           Target architecture (default: x64)
  --variant <id>               Variant ID (default: read from payload manifest or detected)
  --output-dir <dir>           Output dir for zip & tar.gz (default: build/linux/<arch>/release/archives)
  --appimage-dir <dir>         Output dir for AppImage (default: build/linux/<arch>/release/AppImage)
  --formats <csv>              Comma-separated list of: zip,tar.gz,appimage (default: zip,tar.gz,appimage)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --runtime-bundle-dir) RUNTIME_BUNDLE_DIR="$2"; shift 2 ;;
    --payload-manifest) PAYLOAD_MANIFEST="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --variant) VARIANT="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --appimage-dir) APPIMAGE_DIR="$2"; shift 2 ;;
    --formats) FORMATS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

case "$ARCH" in
  x64|amd64|x86_64) ARCH="x64"; APPIMAGE_ARCH="x86_64" ;;
  arm64|aarch64) ARCH="arm64"; APPIMAGE_ARCH="aarch64" ;;
  *) echo "Unsupported Linux arch: $ARCH" >&2; exit 1 ;;
esac

if [[ -z "$RUNTIME_BUNDLE_DIR" ]]; then
  prep_args=(--skip-compile --arch "$ARCH")
  [[ -n "$VARIANT" ]] && prep_args+=(--variant "$VARIANT")
  [[ -n "$PAYLOAD_MANIFEST" ]] && prep_args+=(--payload-manifest "$PAYLOAD_MANIFEST")
  bash "$SCRIPT_DIR/prepare_linux_runtime.sh" "${prep_args[@]}"
  if [[ -z "$PAYLOAD_MANIFEST" ]]; then
    PAYLOAD_MANIFEST="$(find "$PROJECT_ROOT/build/linux/${ARCH}/release" -maxdepth 1 -type f -name "payload-manifest-linux-${ARCH}-*.json" | head -n 1 || true)"
  fi
  if [[ -z "$PAYLOAD_MANIFEST" || ! -f "$PAYLOAD_MANIFEST" ]]; then
    echo "Failed to resolve Linux payload manifest after prepare_linux_runtime.sh" >&2
    exit 1
  fi
  RUNTIME_BUNDLE_DIR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["rootPath"])' "$PAYLOAD_MANIFEST")"
  VARIANT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["variant"])' "$PAYLOAD_MANIFEST")"
else
  case "$RUNTIME_BUNDLE_DIR" in /*) ;; *) RUNTIME_BUNDLE_DIR="$PROJECT_ROOT/$RUNTIME_BUNDLE_DIR" ;; esac
  if [[ ! -d "$RUNTIME_BUNDLE_DIR" ]]; then
    echo "Linux runtime bundle directory not found: $RUNTIME_BUNDLE_DIR" >&2
    exit 1
  fi
  if [[ -z "$PAYLOAD_MANIFEST" ]]; then
    if [[ -n "$VARIANT" ]]; then
      PAYLOAD_MANIFEST="$PROJECT_ROOT/build/linux/${ARCH}/release/payload-manifest-linux-${ARCH}-${VARIANT}.json"
    else
      PAYLOAD_MANIFEST="$(find "$PROJECT_ROOT/build/linux/${ARCH}/release" -maxdepth 1 -type f -name "payload-manifest-linux-${ARCH}-*.json" | head -n 1 || true)"
    fi
  fi
  if [[ -z "$PAYLOAD_MANIFEST" || ! -f "$PAYLOAD_MANIFEST" ]]; then
    echo "Linux payload manifest not found; pass --payload-manifest or run prepare_linux_runtime.sh first." >&2
    exit 1
  fi
  case "$PAYLOAD_MANIFEST" in /*) ;; *) PAYLOAD_MANIFEST="$PROJECT_ROOT/$PAYLOAD_MANIFEST" ;; esac
  if [[ -z "$VARIANT" ]]; then
    VARIANT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["variant"])' "$PAYLOAD_MANIFEST")"
  fi
fi

if [[ -z "$OUTPUT_DIR" ]]; then
  OUTPUT_DIR="$PROJECT_ROOT/build/linux/${ARCH}/release/archives"
fi
if [[ -z "$APPIMAGE_DIR" ]]; then
  APPIMAGE_DIR="$PROJECT_ROOT/build/linux/${ARCH}/release/AppImage"
fi
case "$OUTPUT_DIR" in /*) ;; *) OUTPUT_DIR="$PROJECT_ROOT/$OUTPUT_DIR" ;; esac
case "$APPIMAGE_DIR" in /*) ;; *) APPIMAGE_DIR="$PROJECT_ROOT/$APPIMAGE_DIR" ;; esac

if [[ "$OUTPUT_DIR" == "$RUNTIME_BUNDLE_DIR" || "$APPIMAGE_DIR" == "$RUNTIME_BUNDLE_DIR" ]]; then
  echo "Output directories must be outside immutable runtime bundle: $RUNTIME_BUNDLE_DIR" >&2
  exit 1
fi

verify_runtime_bundle_unchanged() {
  python3 - "$RUNTIME_BUNDLE_DIR" "$PAYLOAD_MANIFEST" <<'PY'
import hashlib
import json
import os
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
manifest = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))

forbidden_suffixes = (".zip", ".tar.gz", ".tgz", ".deb", ".rpm", ".appimage")
files = []
for dirpath, dirnames, filenames in os.walk(root):
    dirnames.sort()
    for fname in sorted(filenames):
        lower = fname.lower()
        if any(lower.endswith(sfx) for sfx in forbidden_suffixes):
            raise SystemExit(f"Runtime bundle polluted with package file: {Path(dirpath) / fname}")
        full = Path(dirpath) / fname
        if full.is_symlink():
            continue
        rel = full.relative_to(root).as_posix()
        h = hashlib.sha256()
        with full.open("rb") as fh:
            for chunk in iter(lambda: fh.read(65536), b""):
                h.update(chunk)
        files.append((rel, full.stat().st_size, h.hexdigest()))

files.sort(key=lambda item: item[0])
canonical = "".join(f"{p}:{s}:{d}\n" for p, s, d in files)
actual = hashlib.sha256(canonical.encode("utf-8")).hexdigest()
expected = manifest.get("bundleSha256")
if actual != expected:
    raise SystemExit(
        f"Immutable Linux runtime bundle mutated! expected bundleSha256={expected}, actual={actual}"
    )
PY
}

verify_runtime_bundle_unchanged

PUBSPEC_VERSION="$(sed -n 's/^version:[[:space:]]*//p' "$PROJECT_ROOT/pubspec.yaml" | head -n 1 | tr -d '\r')"
APP_VERSION="${PUBSPEC_VERSION%%+*}"
BUILD_NUMBER="${PUBSPEC_VERSION#*+}"
MANIFEST_CLI="$PROJECT_ROOT/scripts/ci/release_manifest.py"
VERIFY_CLI="$PROJECT_ROOT/scripts/ci/verify_release_provenance.py"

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
      --channel github-direct
      --format "$format"
      --output "${artifact_path}.provenance.json"
    )
    local d
    for d in "${allowed_diffs[@]}"; do
      rec_args+=(--allowed-diff "$d")
    done
    python3 "${rec_args[@]}"
  fi

  if [[ -f "$VERIFY_CLI" ]]; then
    local ver_args=(
      "$VERIFY_CLI" verify-artifact
      --artifact "$artifact_path"
      --bundle-manifest "$PAYLOAD_MANIFEST"
      --platform linux
      --arch "$ARCH"
      --variant "$VARIANT"
      --channel github-direct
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

mkdir -p "$OUTPUT_DIR" "$APPIMAGE_DIR"
OUTPUT_ZIP="$OUTPUT_DIR/xconnect-linux.zip"
OUTPUT_TAR="$OUTPUT_DIR/xconnect-linux-${ARCH}.tar.gz"
APPIMAGE_OUTPUT="$APPIMAGE_DIR/xconnect-linux.AppImage"

IFS=',' read -r -a FORMAT_LIST <<< "$FORMATS"
for fmt in "${FORMAT_LIST[@]}"; do
  fmt="$(printf '%s' "$fmt" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  [[ -z "$fmt" ]] && continue
  case "$fmt" in
    tar.gz|tgz)
      echo ">>> Packaging Linux tar.gz from immutable runtime bundle..."
      rm -f "$OUTPUT_TAR"
      tar -czf "$OUTPUT_TAR" -C "$RUNTIME_BUNDLE_DIR" .
      python3 - "$OUTPUT_TAR" <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1], "r:gz") as tf:
    names = {m.name.lstrip("./") for m in tf.getmembers() if m.isfile()}
for req in ("xconnect", "lib/libgo_native_bridge.so", "lib/libflutter_linux_gtk.so", "lib/libapp.so", "data/icudtl.dat"):
    if req not in names:
        raise SystemExit(f"Missing required payload in Linux tar.gz: {req}")
for name in names:
    if name.lower().endswith((".zip", ".tar.gz", ".deb", ".rpm", ".appimage")):
        raise SystemExit(f"Unexpected nested package in Linux tar.gz: {name}")
PY
      record_and_verify_provenance "$OUTPUT_TAR" tar.gz outer-wrapper
      echo ">>> Packaged and verified: $OUTPUT_TAR"
      ;;

    zip)
      echo ">>> Packaging Linux zip from immutable runtime bundle..."
      rm -f "$OUTPUT_ZIP"
      (
        cd "$RUNTIME_BUNDLE_DIR"
        zip -qry "$OUTPUT_ZIP" .
      )
      python3 - "$OUTPUT_ZIP" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "r") as zf:
    names = {n.lstrip("./") for n in zf.namelist()}
for req in ("xconnect", "lib/libgo_native_bridge.so", "lib/libflutter_linux_gtk.so", "lib/libapp.so", "data/icudtl.dat"):
    if req not in names:
        raise SystemExit(f"Missing required payload in Linux zip: {req}")
for name in names:
    if name.lower().endswith((".zip", ".tar.gz", ".deb", ".rpm", ".appimage")):
        raise SystemExit(f"Unexpected nested package in Linux zip: {name}")
PY
      record_and_verify_provenance "$OUTPUT_ZIP" zip outer-wrapper
      echo ">>> Packaged and verified: $OUTPUT_ZIP"
      ;;

    appimage)
      APPDIR="$PROJECT_ROOT/build/linux/AppDir"
      APPIMAGE_TMP_DIR="$PROJECT_ROOT/build/linux/appimage-tmp"
      rm -rf "$APPDIR" "$APPIMAGE_TMP_DIR"
      mkdir -p "$APPDIR/usr/bin" "$APPDIR/usr/lib" "$APPIMAGE_TMP_DIR"

      echo ">>> Preparing AppDir structure (including Flutter data/ assets)..."
      cp -p "$RUNTIME_BUNDLE_DIR/xconnect" "$APPDIR/usr/bin/xconnect"
      cp -a "$RUNTIME_BUNDLE_DIR/lib/." "$APPDIR/usr/lib/"
      # Flutter Linux resolves data/ relative to the executable directory (/usr/bin/data).
      cp -a "$RUNTIME_BUNDLE_DIR/data" "$APPDIR/usr/bin/data"

      for req in \
        "$APPDIR/usr/bin/xconnect" \
        "$APPDIR/usr/lib/libgo_native_bridge.so" \
        "$APPDIR/usr/lib/libflutter_linux_gtk.so" \
        "$APPDIR/usr/lib/libapp.so" \
        "$APPDIR/usr/bin/data/icudtl.dat"; do
        if [[ ! -s "$req" ]]; then
          echo "Required AppDir payload missing or empty: $req" >&2
          exit 1
        fi
      done
      if [[ ! -d "$APPDIR/usr/bin/data/flutter_assets" ]]; then
        echo "Required AppDir Flutter assets directory missing: $APPDIR/usr/bin/data/flutter_assets" >&2
        exit 1
      fi

      echo ">>> Generating icon..."
      mkdir -p "$APPDIR/usr/share/icons/hicolor/256x256/apps/"
      convert "$PROJECT_ROOT/assets/logo.png" -resize 256x256 "$APPDIR/xconnect.png"
      convert "$PROJECT_ROOT/assets/logo.png" -resize 256x256 "$APPDIR/usr/share/icons/hicolor/256x256/apps/xconnect.png"

      cat << 'EOF' > "$APPDIR/xconnect.desktop"
[Desktop Entry]
Type=Application
Name=XConnect
Comment=XConnect secure network desktop client
Exec=xconnect
Icon=xconnect
Categories=Network;Utility;
StartupWMClass=xconnect
StartupNotify=true
EOF

      cat << 'EOF' > "$APPDIR/AppRun"
#!/bin/bash
HERE="$(dirname "$(readlink -f "$0")")"
export LD_LIBRARY_PATH="$HERE/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$HERE/usr/bin/xconnect" "$@"
EOF
      chmod +x "$APPDIR/AppRun"

      echo ">>> Ensuring linuxdeploy and appimagetool..."
      export PATH="$HOME/.local/bin:$PATH"
      mkdir -p "$HOME/.local/bin"

      if [ ! -f "$HOME/.local/bin/linuxdeploy-${APPIMAGE_ARCH}.AppImage" ]; then
        wget -O "$HOME/.local/bin/linuxdeploy-${APPIMAGE_ARCH}.AppImage" \
          "https://github.com/linuxdeploy/linuxdeploy/releases/download/continuous/linuxdeploy-${APPIMAGE_ARCH}.AppImage"
        chmod +x "$HOME/.local/bin/linuxdeploy-${APPIMAGE_ARCH}.AppImage"
      fi

      if [ ! -f "$HOME/.local/bin/appimagetool-${APPIMAGE_ARCH}.AppImage" ]; then
        wget -O "$HOME/.local/bin/appimagetool-${APPIMAGE_ARCH}.AppImage" \
          "https://github.com/AppImage/AppImageKit/releases/download/continuous/appimagetool-${APPIMAGE_ARCH}.AppImage"
        chmod +x "$HOME/.local/bin/appimagetool-${APPIMAGE_ARCH}.AppImage"
      fi

      echo ">>> Building AppImage..."
      export APPIMAGE_EXTRACT_AND_RUN=1
      (
        cd "$APPIMAGE_TMP_DIR"
        "$HOME/.local/bin/linuxdeploy-${APPIMAGE_ARCH}.AppImage" --appdir "$APPDIR" --output appimage
      )

      GENERATED_APPIMAGE="$(find "$APPIMAGE_TMP_DIR" -maxdepth 1 -type f -name '*.AppImage' | head -n 1 || true)"
      if [[ -z "$GENERATED_APPIMAGE" ]]; then
        echo "AppImage build completed but no .AppImage output was found." >&2
        exit 1
      fi

      rm -f "$APPIMAGE_OUTPUT"
      mv "$GENERATED_APPIMAGE" "$APPIMAGE_OUTPUT"
      rm -rf "$APPIMAGE_TMP_DIR"
      record_and_verify_provenance "$APPIMAGE_OUTPUT" appimage outer-wrapper linux-desktop-integration
      echo ">>> AppImage build complete: $APPIMAGE_OUTPUT"
      ;;

    *)
      echo "Unsupported Linux bundle format: $fmt (expected zip, tar.gz, or appimage)" >&2
      exit 1
      ;;
  esac
done

verify_runtime_bundle_unchanged
echo ">>> Linux archive/AppImage packaging verified against immutable runtime bundle."
