#!/usr/bin/env bash
set -euo pipefail

# Converged DEB packager: delegates to package_linux_native_packages.sh so local
# and CI .deb packages share the exact same immutable runtime bundle, wrapper
# scripts, polkit integration, and pinned nfpm version.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PUBSPEC_VERSION="$(sed -n 's/^version:[[:space:]]*//p' "$PROJECT_ROOT/pubspec.yaml" | head -n 1 | tr -d '\r')"
VERSION="${VERSION:-${PUBSPEC_VERSION%%+*}}"
RELEASE="${RELEASE:-$([ "$PUBSPEC_VERSION" != "${PUBSPEC_VERSION#*+}" ] && printf '%s' "${PUBSPEC_VERSION#*+}" || printf '1')}"
ARCH="${ARCH:-amd64}"
DIST_DIR="${DIST_DIR:-$PROJECT_ROOT/dist/linux}"

exec bash "$SCRIPT_DIR/package_linux_native_packages.sh" \
  --format deb \
  --arch "$ARCH" \
  --output-dir "$DIST_DIR" \
  --deb-filename "xconnect_${VERSION}-${RELEASE}_${ARCH}.deb" \
  "$@"
