#!/usr/bin/env bash
set -euo pipefail

platform="${1:-}"
arch="${2:-}"
require_signing="${3:-${REQUIRE_ANDROID_SIGNING:-false}}"

branch_name="${BUILD_REF_OVERRIDE:-${GITHUB_REF_NAME:-${BRANCH_NAME:-$(git rev-parse --abbrev-ref HEAD)}}}"
if [[ -z "$branch_name" || "$branch_name" == "HEAD" ]]; then
  branch_name="unknown"
fi
git_commit_sha="${GIT_COMMIT_SHA:-$(git rev-parse HEAD)}"
git_ref="${GIT_REF:-${GITHUB_REF:-$branch_name}}"
build_run_id="${BUILD_RUN_ID:-${GITHUB_RUN_ID:-local}}"
build_id="${BUILD_ID:-${git_commit_sha:0:7}}"
build_id="${build_id:0:7}"
build_date="${BUILD_DATE:-$(date -u '+%Y-%m-%d')}"
account_deletion_enabled="${XCONNECT_ACCOUNT_DELETION_ENABLED:-true}"

export BRANCH="$branch_name" \
  BRANCH_NAME="$branch_name" \
  BUILD_ID="$build_id" \
  BUILD_DATE="$build_date" \
  BUILD_RUN_ID="$build_run_id" \
  GIT_COMMIT_SHA="$git_commit_sha" \
  GITHUB_SHA="$git_commit_sha" \
  GIT_REF="$git_ref" \
  XCONNECT_ACCOUNT_DELETION_ENABLED="$account_deletion_enabled"

flutter pub get

case "$platform" in
  linux)
    linux_cc="${CC:-$(command -v clang)}"
    linux_cxx="${CXX:-$(command -v clang++)}"
    linux_variant="${LINUX_VARIANT:-linux-${arch}-glibc-ubuntu2204}"
    linux_runtime_dir="build/linux/${arch}/release/runtime-bundle/${linux_variant}"
    linux_payload_manifest="build/linux/${arch}/release/payload-manifest-linux-${arch}-${linux_variant}.json"

    CC="$linux_cc" CXX="$linux_cxx" bash ./build_scripts/prepare_linux_runtime.sh \
      --arch "$arch" \
      --variant "$linux_variant" \
      --runtime-bundle-dir "$linux_runtime_dir" \
      --payload-manifest "$linux_payload_manifest" \
      --build-run-id "$build_run_id" \
      --git-commit-sha "$git_commit_sha" \
      --git-ref "$git_ref"

    flutter test --reporter expanded

    bash ./build_scripts/package_linux_bundle.sh \
      --arch "$arch" \
      --runtime-bundle-dir "$linux_runtime_dir" \
      --payload-manifest "$linux_payload_manifest" \
      --formats zip,tar.gz,appimage

    if ! command -v nfpm >/dev/null 2>&1; then
      go install github.com/goreleaser/nfpm/v2/cmd/nfpm@v2.43.3
      export PATH="$(go env GOPATH)/bin:$PATH"
    fi

    bash ./build_scripts/package_linux_native_packages.sh \
      --arch "$arch" \
      --runtime-bundle-dir "$linux_runtime_dir" \
      --payload-manifest "$linux_payload_manifest" \
      --format both
    ;;
  windows)
    win_variant="${WINDOWS_VARIANT:-windows-${arch}-standard}"
    win_runtime_dir="build/windows/${arch}/runtime-bundle/${win_variant}"
    win_payload_manifest="build/windows/${arch}/payload-manifest-windows-${arch}-${win_variant}.json"
    store_identity="${WINDOWS_STORE_IDENTITY_NAME:-XWorkTechnologiesLLC.XConnectVPN}"
    store_publisher="${WINDOWS_STORE_PUBLISHER:-CN=EDD502A5-F6B0-4D7D-928F-27E2789CC99B}"
    store_display_name="${WINDOWS_STORE_PUBLISHER_DISPLAY_NAME:-XWork Technologies LLC}"

    # Single compile + freeze immutable runtime bundle (Flutter + Go core + bridge + Wintun + VC CRT).
    pwsh -File ./build_scripts/prepare_windows_runtime.ps1 \
      -RuntimeBundleDir "$win_runtime_dir" \
      -PayloadManifestPath "$win_payload_manifest" \
      -Arch "$arch" \
      -Variant "$win_variant" \
      -BuildRunId "$build_run_id" \
      -GitCommitSha "$git_commit_sha" \
      -GitRef "$git_ref"

    # Package all Windows channels (ZIP, Portable EXE, MSI, and Microsoft Store MSIX)
    # from the exact same immutable runtime bundle without recompiling.
    pwsh -File ./build_scripts/package_windows_bundle.ps1 \
      -RuntimeBundleDir "$win_runtime_dir" \
      -PayloadManifestPath "$win_payload_manifest"

    pwsh -File ./build_scripts/package_windows_single_file.ps1 \
      -RuntimeBundleDir "$win_runtime_dir" \
      -PayloadManifestPath "$win_payload_manifest"

    pwsh -File ./build_scripts/package_windows_msi.ps1 \
      -RuntimeBundleDir "$win_runtime_dir" \
      -PayloadManifestPath "$win_payload_manifest"

    pwsh -File ./build_scripts/package_windows_msix.ps1 \
      -Store \
      -IdentityName "$store_identity" \
      -Publisher "$store_publisher" \
      -PublisherDisplayName "$store_display_name" \
      -RuntimeBundleDir "$win_runtime_dir" \
      -PayloadManifestPath "$win_payload_manifest"
    ;;
  macos)
    macos_variant="${MACOS_VARIANT:-macos-${arch}-direct}"
    macos_formats="${MACOS_PACKAGE_FORMATS:-dmg,zip,pkg}"
    macos_payload_manifest="build/macos/payload-manifest-macos-${arch}-${macos_variant}.json"

    XCONNECT_SKIP_MACOS_BUILD_LOCK=1 \
      XCONNECT_MACOS_NO_CODESIGN=1 \
      MACOS_VARIANT="$macos_variant" \
      MACOS_PACKAGE_FORMATS="$macos_formats" \
      MACOS_PAYLOAD_MANIFEST="$macos_payload_manifest" \
      make "build-macos-${arch}"

    # Remove convenience DMG symlinks so actions/upload-artifact does not dereference
    # unprovenanced duplicate DMG copies; normalize canonical DMG filename for matrix/README.
    find build/macos -maxdepth 1 -type l -name '*.dmg' -delete
    canonical_dmg="build/macos/xconnect.dmg"
    if [[ "$arch" == "x64" ]]; then
      canonical_dmg="build/macos/xconnect-macos-x64.dmg"
    fi
    built_dmg="$(find build/macos -maxdepth 1 -type f -name '*.dmg' | sort | head -n 1 || true)"
    if [[ -n "$built_dmg" && "$built_dmg" != "$canonical_dmg" ]]; then
      rm -f "${built_dmg}.provenance.json"
      mv "$built_dmg" "$canonical_dmg"
      if [[ -f scripts/ci/release_manifest.py ]]; then
        python3 scripts/ci/release_manifest.py record-artifact \
          --artifact "$canonical_dmg" \
          --bundle-manifest "$macos_payload_manifest" \
          --channel github-direct \
          --format dmg \
          --output "${canonical_dmg}.provenance.json" \
          --allowed-diff outer-wrapper \
          --allowed-diff signature
      fi
      if [[ -f scripts/ci/verify_release_provenance.py ]]; then
        python3 scripts/ci/verify_release_provenance.py verify-artifact \
          --artifact "$canonical_dmg" \
          --bundle-manifest "$macos_payload_manifest" \
          --platform macos \
          --arch "$arch" \
          --variant "$macos_variant" \
          --channel github-direct \
          --format dmg \
          --allowed-diff outer-wrapper \
          --allowed-diff signature
      fi
    fi
    ;;
  android)
    ./build_scripts/build_android_apk.sh \
      --require-signing "$require_signing" \
      --apk-mode "${ANDROID_APK_MODE:-auto}"
    ;;
  ios)
    IOS_NO_CODESIGN=1 ./build_scripts/build_ios_ipa.sh \
      --variant "${IOS_VARIANT:-ios-arm64-sideload-unsigned}" \
      --emit-app-zip
    ;;
  *)
    echo "Unsupported platform: $platform" >&2
    exit 1
    ;;
esac
