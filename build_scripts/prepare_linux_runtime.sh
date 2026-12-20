#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SKIP_COMPILE="false"
ARCH="${ARCH:-x64}"
VARIANT="${LINUX_VARIANT:-}"
OS_BASELINE="${LINUX_OS_BASELINE:-}"
SOURCE_BUNDLE_DIR=""
RUNTIME_BUNDLE_DIR=""
PAYLOAD_MANIFEST=""
BUILD_RUN_ID="${GITHUB_RUN_ID:-local}"
GIT_COMMIT_SHA="${GITHUB_SHA:-$(git -C "$PROJECT_ROOT" rev-parse HEAD 2>/dev/null || echo '0000000000000000000000000000000000000000')}"
GIT_REF="${GITHUB_REF:-$(git -C "$PROJECT_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo 'unknown')}"

usage() {
  cat <<'EOF'
Usage: prepare_linux_runtime.sh [options]
  --skip-compile               Skip Go/Flutter build; freeze existing bundle directory
  --arch <x64|arm64>           Target Linux architecture (default: x64)
  --variant <id>               Variant ID (default: linux-<arch>-glibc-<os-slug>, e.g. linux-x64-glibc-ubuntu2204)
  --os-baseline <label>        Explicit OS/glibc baseline string (default: detected from /etc/os-release + ldd)
  --source-bundle-dir <dir>    Compiled Flutter bundle dir (default: build/linux/<arch>/release/bundle)
  --runtime-bundle-dir <dir>   Immutable runtime output dir (default: build/linux/<arch>/release/runtime-bundle/<variant>)
  --payload-manifest <path>    Pre-package payload manifest JSON path
  --build-run-id <id>          CI build run ID
  --git-commit-sha <sha>       Git commit SHA
  --git-ref <ref>              Git ref
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-compile) SKIP_COMPILE="true"; shift ;;
    --arch) ARCH="$2"; shift 2 ;;
    --variant) VARIANT="$2"; shift 2 ;;
    --os-baseline) OS_BASELINE="$2"; shift 2 ;;
    --source-bundle-dir) SOURCE_BUNDLE_DIR="$2"; shift 2 ;;
    --runtime-bundle-dir) RUNTIME_BUNDLE_DIR="$2"; shift 2 ;;
    --payload-manifest) PAYLOAD_MANIFEST="$2"; shift 2 ;;
    --build-run-id) BUILD_RUN_ID="$2"; shift 2 ;;
    --git-commit-sha) GIT_COMMIT_SHA="$2"; shift 2 ;;
    --git-ref) GIT_REF="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

case "$ARCH" in
  x64|amd64|x86_64) ARCH="x64" ;;
  arm64|aarch64) ARCH="arm64" ;;
  *) echo "Unsupported Linux arch: $ARCH" >&2; exit 1 ;;
esac

# Detect OS + glibc baseline cleanly.
OS_ID="linux"
OS_VERSION_ID="unknown"
OS_PRETTY_NAME="Linux"
if [[ -f /etc/os-release ]]; then
  OS_ID="$(awk -F= '$1=="ID"{gsub(/"/,"",$2); print $2}' /etc/os-release | head -n 1 || echo linux)"
  OS_VERSION_ID="$(awk -F= '$1=="VERSION_ID"{gsub(/"/,"",$2); print $2}' /etc/os-release | head -n 1 || echo unknown)"
  OS_PRETTY_NAME="$(awk -F= '$1=="PRETTY_NAME"{gsub(/"/,"",$2); print $2}' /etc/os-release | head -n 1 || echo Linux)"
fi
GLIBC_VERSION="${LINUX_GLIBC_VERSION:-}"
if [[ -z "$GLIBC_VERSION" ]] && command -v ldd >/dev/null 2>&1; then
  GLIBC_VERSION="$(ldd --version 2>&1 | head -n 1 | grep -Eo '[0-9]+\.[0-9]+(\.[0-9]+)?' | tail -n 1 || true)"
fi
if [[ -z "$GLIBC_VERSION" ]]; then
  GLIBC_VERSION="unknown"
fi

OS_SLUG="$(printf '%s%s' "$OS_ID" "$OS_VERSION_ID" | tr -cd 'A-Za-z0-9' | tr '[:upper:]' '[:lower:]')"
if [[ -z "$OS_SLUG" || "$OS_SLUG" == "linuxunknown" ]]; then
  OS_SLUG="ubuntu2204"
fi
if [[ -z "$OS_BASELINE" ]]; then
  OS_BASELINE="${OS_ID}-${OS_VERSION_ID}/glibc-${GLIBC_VERSION}"
fi
if [[ -z "$VARIANT" ]]; then
  VARIANT="linux-${ARCH}-glibc-${OS_SLUG}"
fi

if [[ -z "$SOURCE_BUNDLE_DIR" ]]; then
  SOURCE_BUNDLE_DIR="$PROJECT_ROOT/build/linux/${ARCH}/release/bundle"
fi
if [[ -z "$RUNTIME_BUNDLE_DIR" ]]; then
  RUNTIME_BUNDLE_DIR="$PROJECT_ROOT/build/linux/${ARCH}/release/runtime-bundle/${VARIANT}"
fi
if [[ -z "$PAYLOAD_MANIFEST" ]]; then
  PAYLOAD_MANIFEST="$PROJECT_ROOT/build/linux/${ARCH}/release/payload-manifest-linux-${ARCH}-${VARIANT}.json"
fi

case "$SOURCE_BUNDLE_DIR" in /*) ;; *) SOURCE_BUNDLE_DIR="$PROJECT_ROOT/$SOURCE_BUNDLE_DIR" ;; esac
case "$RUNTIME_BUNDLE_DIR" in /*) ;; *) RUNTIME_BUNDLE_DIR="$PROJECT_ROOT/$RUNTIME_BUNDLE_DIR" ;; esac
case "$PAYLOAD_MANIFEST" in /*) ;; *) PAYLOAD_MANIFEST="$PROJECT_ROOT/$PAYLOAD_MANIFEST" ;; esac

if [[ "$SOURCE_BUNDLE_DIR" == "$RUNTIME_BUNDLE_DIR" ]]; then
  echo "Runtime bundle dir must be separate from source bundle dir: $RUNTIME_BUNDLE_DIR" >&2
  exit 1
fi

if [[ "$SKIP_COMPILE" != "true" ]]; then
  branch_name="${BRANCH:-${BRANCH_NAME:-$(git -C "$PROJECT_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)}}"
  build_id="${BUILD_ID:-$(git -C "$PROJECT_ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo 0000000)}"
  build_date="${BUILD_DATE:-$(date -u '+%Y-%m-%d')}"
  account_deletion_enabled="${XCONNECT_ACCOUNT_DELETION_ENABLED:-true}"

  linux_cc="${CC:-$(command -v clang || true)}"
  linux_cxx="${CXX:-$(command -v clang++ || true)}"
  echo ">>> Compiling Linux Go bridge + Flutter release once (${ARCH}, ${VARIANT}) ..."
  (
    cd "$PROJECT_ROOT"
    ARCH="$ARCH" CC="$linux_cc" CXX="$linux_cxx" bash ./build_scripts/build_linux.sh
    CC="$linux_cc" CXX="$linux_cxx" flutter build linux --release \
      --target-platform="linux-${ARCH}" \
      --dart-define=BRANCH_NAME="$branch_name" \
      --dart-define=BUILD_ID="$build_id" \
      --dart-define=BUILD_DATE="$build_date" \
      --dart-define=XCONNECT_ACCOUNT_DELETION_ENABLED="$account_deletion_enabled"
  )
fi

if [[ ! -d "$SOURCE_BUNDLE_DIR" ]]; then
  echo "Linux source bundle directory not found: $SOURCE_BUNDLE_DIR" >&2
  exit 1
fi

rm -rf "$RUNTIME_BUNDLE_DIR"
mkdir -p "$RUNTIME_BUNDLE_DIR"

# Copy clean runtime files into the immutable runtime bundle, explicitly
# excluding any foreign archives or package files.
python3 - "$SOURCE_BUNDLE_DIR" "$RUNTIME_BUNDLE_DIR" "$PROJECT_ROOT" "$ARCH" <<'PY'
import os
import shutil
import sys
from pathlib import Path

src = Path(sys.argv[1]).resolve()
dst = Path(sys.argv[2]).resolve()
project_root = Path(sys.argv[3]).resolve()
arch = sys.argv[4]

forbidden_suffixes = (".zip", ".tar.gz", ".tgz", ".deb", ".rpm", ".appimage")

for root, dirs, files in os.walk(src):
    rel_dir = Path(root).relative_to(src)
    target_dir = dst / rel_dir
    target_dir.mkdir(parents=True, exist_ok=True)
    for fname in files:
        lower = fname.lower()
        if any(lower.endswith(sfx) for sfx in forbidden_suffixes):
            continue
        src_file = Path(root) / fname
        dst_file = target_dir / fname
        if src_file.is_symlink():
            if dst_file.exists() or dst_file.is_symlink():
                dst_file.unlink()
            os.symlink(os.readlink(src_file), dst_file)
        else:
            shutil.copy2(src_file, dst_file)

# Normalize legacy xconnect-<arch> binary name if present.
bin_path = dst / "xconnect"
alt_bin = dst / f"xconnect-{arch}"
if not bin_path.is_file() and alt_bin.is_file():
    shutil.copy2(alt_bin, bin_path)

# Ensure libgo_native_bridge.so is present in lib/ (from source bundle or linux/lib).
lib_dir = dst / "lib"
lib_dir.mkdir(parents=True, exist_ok=True)
bridge_dst = lib_dir / "libgo_native_bridge.so"
if not bridge_dst.is_file():
    fallback_bridge = project_root / "linux" / "lib" / "libgo_native_bridge.so"
    if fallback_bridge.is_file():
        shutil.copy2(fallback_bridge, bridge_dst)

required_files = [
    "xconnect",
    "lib/libgo_native_bridge.so",
    "lib/libflutter_linux_gtk.so",
    "lib/libapp.so",
    "data/icudtl.dat",
]
for rel in required_files:
    path = dst / rel
    if not path.is_file() or path.stat().st_size == 0:
        raise SystemExit(f"Missing or empty required Linux runtime file: {rel} (in {dst})")

assets_dir = dst / "data" / "flutter_assets"
if not assets_dir.is_dir() or not any(p.is_file() for p in assets_dir.rglob("*")):
    raise SystemExit(f"Missing or empty Linux Flutter assets directory: data/flutter_assets (in {dst})")
PY

mkdir -p "$(dirname "$PAYLOAD_MANIFEST")"
PUBSPEC_VERSION="$(sed -n 's/^version:[[:space:]]*//p' "$PROJECT_ROOT/pubspec.yaml" | head -n 1 | tr -d '\r')"
APP_VERSION="${PUBSPEC_VERSION%%+*}"
BUILD_NUMBER="${PUBSPEC_VERSION#*+}"
KERNEL_ARCH="$(uname -m 2>/dev/null || echo unknown)"

MANIFEST_CLI="$PROJECT_ROOT/scripts/ci/release_manifest.py"
if [[ -f "$MANIFEST_CLI" ]]; then
  python3 "$MANIFEST_CLI" emit-bundle \
    --root "$RUNTIME_BUNDLE_DIR" \
    --output "$PAYLOAD_MANIFEST" \
    --platform linux \
    --arch "$ARCH" \
    --variant "$VARIANT" \
    --build-run-id "$BUILD_RUN_ID" \
    --git-commit-sha "$GIT_COMMIT_SHA" \
    --git-ref "$GIT_REF" \
    --meta "osBaseline=${OS_BASELINE}" \
    --meta "osId=${OS_ID}" \
    --meta "osVersionId=${OS_VERSION_ID}" \
    --meta "osPrettyName=${OS_PRETTY_NAME}" \
    --meta "glibcVersion=${GLIBC_VERSION}" \
    --meta "kernelArch=${KERNEL_ARCH}"
else
  python3 - "$RUNTIME_BUNDLE_DIR" "$PAYLOAD_MANIFEST" "$ARCH" "$VARIANT" "$BUILD_RUN_ID" "$GIT_COMMIT_SHA" "$GIT_REF" \
    "$APP_VERSION" "$BUILD_NUMBER" "$OS_BASELINE" "$OS_ID" "$OS_VERSION_ID" "$OS_PRETTY_NAME" "$GLIBC_VERSION" "$KERNEL_ARCH" <<'PY'
import hashlib
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

root = Path(sys.argv[1]).resolve()
output = Path(sys.argv[2]).resolve()
(
    arch,
    variant,
    run_id,
    commit_sha,
    git_ref,
    app_ver,
    build_num,
    os_baseline,
    os_id,
    os_version_id,
    os_pretty_name,
    glibc_version,
    kernel_arch,
) = sys.argv[3:16]

files = []
total_bytes = 0
for dirpath, dirnames, filenames in os.walk(root):
    dirnames.sort()
    for fname in sorted(filenames):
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
bundle_id = f"linux-{arch}-{variant}-{commit_sha[:12]}-{run_id}"

manifest = {
    "schemaVersion": 1,
    "kind": "upstream_bundle",
    "bundleId": bundle_id,
    "buildRunId": run_id,
    "gitCommitSha": commit_sha,
    "gitRef": git_ref,
    "appVersion": app_ver,
    "buildNumber": build_num,
    "platform": "linux",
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
        "osId": os_id,
        "osVersionId": os_version_id,
        "osPrettyName": os_pretty_name,
        "glibcVersion": glibc_version,
        "kernelArch": kernel_arch,
    },
    "files": files,
}
output.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
PY
fi

echo "Linux immutable runtime bundle ready: $RUNTIME_BUNDLE_DIR"
echo "Linux pre-package payload manifest:   $PAYLOAD_MANIFEST"
echo "Linux OS/glibc baseline:              $OS_BASELINE (variant=$VARIANT)"
