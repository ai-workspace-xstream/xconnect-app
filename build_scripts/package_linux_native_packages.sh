#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ARCH="${ARCH:-x64}"
VARIANT="${LINUX_VARIANT:-}"
FORMAT="both"
RUNTIME_BUNDLE_DIR="${LINUX_RUNTIME_BUNDLE_DIR:-}"
PAYLOAD_MANIFEST="${LINUX_PAYLOAD_MANIFEST:-}"
OUTPUT_DIR=""
DEB_FILENAME=""
RPM_FILENAME=""
NFPM_VERSION="${NFPM_VERSION:-2.43.3}"

usage() {
  cat <<'EOF'
Usage: package_linux_native_packages.sh [options]
  --runtime-bundle-dir <dir>   Immutable Linux runtime bundle dir
  --payload-manifest <path>    Pre-package payload manifest JSON path
  --format <both|deb|rpm>      Package format to build (default: both)
  --arch <x64|arm64>           Target architecture (default: x64)
  --variant <id>               Variant ID (default: read from payload manifest)
  --output-dir <dir>           Output dir (default: build/linux/<arch>/release/packages)
  --deb-filename <name>        Custom .deb filename
  --rpm-filename <name>        Custom .rpm filename
  --nfpm-version <ver>         Pinned nfpm version (default: 2.43.3)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --runtime-bundle-dir) RUNTIME_BUNDLE_DIR="$2"; shift 2 ;;
    --payload-manifest) PAYLOAD_MANIFEST="$2"; shift 2 ;;
    --format) FORMAT="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --variant) VARIANT="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --deb-filename) DEB_FILENAME="$2"; shift 2 ;;
    --rpm-filename) RPM_FILENAME="$2"; shift 2 ;;
    --nfpm-version) NFPM_VERSION="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

case "$ARCH" in
  x64|amd64|x86_64) ARCH="x64"; NFPM_ARCH="amd64"; DEB_ARCH="amd64"; RPM_ARCH="x86_64" ;;
  arm64|aarch64) ARCH="arm64"; NFPM_ARCH="arm64"; DEB_ARCH="arm64"; RPM_ARCH="aarch64" ;;
  *) echo "Unsupported Linux arch: $ARCH" >&2; exit 1 ;;
esac

case "$FORMAT" in
  both|deb|rpm) ;;
  *) echo "Unsupported format: $FORMAT (expected both, deb, or rpm)" >&2; exit 1 ;;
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
  OUTPUT_DIR="$PROJECT_ROOT/build/linux/${ARCH}/release/packages"
fi
case "$OUTPUT_DIR" in /*) ;; *) OUTPUT_DIR="$PROJECT_ROOT/$OUTPUT_DIR" ;; esac

if [[ "$OUTPUT_DIR" == "$RUNTIME_BUNDLE_DIR" ]]; then
  echo "Output dir must be outside immutable runtime bundle: $RUNTIME_BUNDLE_DIR" >&2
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

# Locate or install pinned nfpm consistently for both local and CI runs.
NFPM_BIN=""
if command -v nfpm >/dev/null 2>&1; then
  NFPM_BIN="$(command -v nfpm)"
elif [[ -x "$PROJECT_ROOT/.tools/nfpm" ]]; then
  NFPM_BIN="$PROJECT_ROOT/.tools/nfpm"
else
  mkdir -p "$PROJECT_ROOT/.tools"
  echo ">>> Downloading pinned nfpm v${NFPM_VERSION}..."
  curl -fsSL "https://github.com/goreleaser/nfpm/releases/download/v${NFPM_VERSION}/nfpm_${NFPM_VERSION}_$(uname -s)_$(uname -m).tar.gz" \
    | tar -xz -C "$PROJECT_ROOT/.tools" nfpm
  NFPM_BIN="$PROJECT_ROOT/.tools/nfpm"
fi

if [[ ! -x "$NFPM_BIN" ]]; then
  echo "nfpm is required to build .deb/.rpm packages." >&2
  exit 1
fi

PUBSPEC_VERSION="$(sed -n 's/^version:[[:space:]]*//p' "$PROJECT_ROOT/pubspec.yaml" | head -n 1 | tr -d '\r')"
APP_VERSION="${VERSION:-${PUBSPEC_VERSION%%+*}}"
RELEASE_NUMBER="${RELEASE:-1}"
if [[ -z "${RELEASE:-}" && "$PUBSPEC_VERSION" == *"+"* ]]; then
  RELEASE_NUMBER="${PUBSPEC_VERSION#*+}"
fi

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/xconnect-linux-native-XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT
NFPM_CONFIG="$STAGE_DIR/nfpm.yaml"

mkdir -p "$OUTPUT_DIR"
mkdir -p "$STAGE_DIR/pkgroot/opt/xconnect"
mkdir -p "$STAGE_DIR/pkgroot/usr/bin"
mkdir -p "$STAGE_DIR/pkgroot/usr/share/applications"
mkdir -p "$STAGE_DIR/pkgroot/usr/share/icons/hicolor/256x256/apps"
mkdir -p "$STAGE_DIR/pkgroot/usr/libexec/xconnect"
mkdir -p "$STAGE_DIR/pkgroot/usr/share/polkit-1/actions"
mkdir -p "$STAGE_DIR/pkgroot/etc/ld.so.conf.d"

echo ">>> Staging immutable Linux runtime bundle for native packages (${FORMAT})..."
cp -a "$RUNTIME_BUNDLE_DIR/." "$STAGE_DIR/pkgroot/opt/xconnect/"

cat > "$STAGE_DIR/pkgroot/usr/bin/xconnect" <<'EOF'
#!/usr/bin/env bash
export LD_LIBRARY_PATH="/opt/xconnect/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec /opt/xconnect/xconnect "$@"
EOF
chmod 0755 "$STAGE_DIR/pkgroot/usr/bin/xconnect"

cat > "$STAGE_DIR/pkgroot/usr/share/applications/xconnect.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=XConnect
Comment=Secure Tunnel desktop client
Exec=/usr/bin/xconnect
Icon=xconnect
Terminal=false
Categories=Network;Utility;
StartupWMClass=xconnect
StartupNotify=true
EOF

cp "$PROJECT_ROOT/assets/logo.png" \
  "$STAGE_DIR/pkgroot/usr/share/icons/hicolor/256x256/apps/xconnect.png"
cp "$PROJECT_ROOT/scripts/linux/xconnect-net-helper" \
  "$STAGE_DIR/pkgroot/usr/libexec/xconnect/xconnect-net-helper"
cp "$PROJECT_ROOT/packaging/linux/org.xconnect.policy" \
  "$STAGE_DIR/pkgroot/usr/share/polkit-1/actions/org.xconnect.policy"
chmod 0755 "$STAGE_DIR/pkgroot/usr/libexec/xconnect/xconnect-net-helper"
chmod 0755 "$PROJECT_ROOT/packaging/nfpm/postinstall.sh"
printf '%s\n' '/opt/xconnect/lib' > "$STAGE_DIR/pkgroot/etc/ld.so.conf.d/xconnect.conf"

cat > "$NFPM_CONFIG" <<EOF
name: xconnect
arch: ${NFPM_ARCH}
platform: linux
version: ${APP_VERSION}
release: ${RELEASE_NUMBER}
section: net
priority: optional
maintainer: XConnect Team <support@svc.plus>
description: |
  XConnect desktop client for managing Secure Tunnel connections.
vendor: XConnect Team
homepage: https://svc.plus
license: Apache-2.0
overrides:
  deb:
    depends:
      - "libgtk-3-0t64 | libgtk-3-0"
      - "pkexec | policykit-1"
      - iproute2
      - libcap2-bin
      - libx11-6
      - libstdc++6
    recommends:
      - libnotify-bin
  rpm:
    depends:
      - "(gtk3 or libgtk-3-0)"
      - polkit
      - "(iproute or iproute2)"
      - "(libcap or libcap-progs)"
      - "(libX11 or libX11-6)"
      - "(libstdc++ or libstdc++6)"
    recommends:
      - "(libnotify or libnotify-tools)"
contents:
  - src: ${STAGE_DIR}/pkgroot/opt/xconnect/
    dst: /opt/xconnect
  - src: ${STAGE_DIR}/pkgroot/usr/bin/xconnect
    dst: /usr/bin/xconnect
    file_info:
      mode: 0755
  - src: ${STAGE_DIR}/pkgroot/usr/share/applications/xconnect.desktop
    dst: /usr/share/applications/xconnect.desktop
  - src: ${STAGE_DIR}/pkgroot/usr/share/icons/hicolor/256x256/apps/xconnect.png
    dst: /usr/share/icons/hicolor/256x256/apps/xconnect.png
  - src: ${STAGE_DIR}/pkgroot/usr/libexec/xconnect/xconnect-net-helper
    dst: /usr/libexec/xconnect/xconnect-net-helper
    file_info:
      mode: 0755
  - src: ${STAGE_DIR}/pkgroot/usr/share/polkit-1/actions/org.xconnect.policy
    dst: /usr/share/polkit-1/actions/org.xconnect.policy
  - src: ${STAGE_DIR}/pkgroot/etc/ld.so.conf.d/xconnect.conf
    dst: /etc/ld.so.conf.d/xconnect.conf
scripts:
  postinstall: ${PROJECT_ROOT}/packaging/nfpm/postinstall.sh
  postremove: ${PROJECT_ROOT}/packaging/nfpm/postremove.sh
EOF

MANIFEST_CLI="$PROJECT_ROOT/scripts/ci/release_manifest.py"
VERIFY_CLI="$PROJECT_ROOT/scripts/ci/verify_release_provenance.py"

record_and_verify_provenance() {
  local artifact_path="$1"
  local pkg_format="$2"
  if [[ -f "$MANIFEST_CLI" ]]; then
    python3 "$MANIFEST_CLI" record-artifact \
      --artifact "$artifact_path" \
      --bundle-manifest "$PAYLOAD_MANIFEST" \
      --channel github-direct \
      --format "$pkg_format" \
      --output "${artifact_path}.provenance.json" \
      --allowed-diff outer-wrapper \
      --allowed-diff linux-desktop-integration \
      --meta "packageVersion=${APP_VERSION}-${RELEASE_NUMBER}"
  fi
  if [[ -f "$VERIFY_CLI" ]]; then
    python3 "$VERIFY_CLI" verify-artifact \
      --artifact "$artifact_path" \
      --bundle-manifest "$PAYLOAD_MANIFEST" \
      --platform linux \
      --arch "$ARCH" \
      --variant "$VARIANT" \
      --channel github-direct \
      --format "$pkg_format" \
      --app-version "$APP_VERSION" \
      --build-number "$RELEASE_NUMBER" \
      --allowed-diff outer-wrapper \
      --allowed-diff linux-desktop-integration
  fi
}

DEB_TARGET="$OUTPUT_DIR/${DEB_FILENAME:-xconnect-linux-${DEB_ARCH}.deb}"
RPM_TARGET="$OUTPUT_DIR/${RPM_FILENAME:-xconnect-linux-${RPM_ARCH}.rpm}"

if [[ "$FORMAT" == "both" || "$FORMAT" == "deb" ]]; then
  echo ">>> Building .deb package ..."
  rm -f "$DEB_TARGET"
  "$NFPM_BIN" package \
    --packager deb \
    --config "$NFPM_CONFIG" \
    --target "$DEB_TARGET"
  if [[ ! -s "$DEB_TARGET" ]]; then
    echo "Failed to create .deb package: $DEB_TARGET" >&2
    exit 1
  fi
  record_and_verify_provenance "$DEB_TARGET" deb
  echo "    $DEB_TARGET"
fi

if [[ "$FORMAT" == "both" || "$FORMAT" == "rpm" ]]; then
  echo ">>> Building .rpm package ..."
  rm -f "$RPM_TARGET"
  "$NFPM_BIN" package \
    --packager rpm \
    --config "$NFPM_CONFIG" \
    --target "$RPM_TARGET"
  if [[ ! -s "$RPM_TARGET" ]]; then
    echo "Failed to create .rpm package: $RPM_TARGET" >&2
    exit 1
  fi
  record_and_verify_provenance "$RPM_TARGET" rpm
  echo "    $RPM_TARGET"
fi

verify_runtime_bundle_unchanged
echo ">>> Linux native packages verified against immutable runtime bundle."
