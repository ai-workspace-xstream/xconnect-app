#!/usr/bin/env bash
# Shared mobile/Apple provenance helper used by iOS, Android, and TestFlight scripts.
# Delegates to scripts/ci/release_manifest.py when available, and falls back to an
# identical schemaVersion=1 inline Python implementation when invoked standalone.

xconnect_parse_pubspec_version() {
  local root_dir="$1"
  local pubspec="$root_dir/pubspec.yaml"
  if [[ ! -f "$pubspec" ]]; then
    echo "ERROR: pubspec.yaml not found: $pubspec" >&2
    return 1
  fi
  local version_line
  version_line="$(sed -nE 's/^version:[[:space:]]*([^[:space:]]+).*/\1/p' "$pubspec" | head -n1 | tr -d '\r')"
  if [[ ! "$version_line" =~ ^([0-9]+\.[0-9]+\.[0-9]+)(\+([0-9]+))?$ ]]; then
    echo "ERROR: invalid version in pubspec.yaml: ${version_line:-<empty>}" >&2
    return 1
  fi
  XCONNECT_PUBSPEC_APP_VERSION="${BASH_REMATCH[1]}"
  XCONNECT_PUBSPEC_BUILD_NUMBER="${BASH_REMATCH[3]:-0}"
}

xconnect_resolve_git_commit_sha() {
  local root_dir="$1"
  if [[ -n "${GITHUB_SHA:-}" ]]; then
    printf '%s' "$GITHUB_SHA"
    return 0
  fi
  git -C "$root_dir" rev-parse HEAD 2>/dev/null || printf 'unknown'
}

xconnect_resolve_git_ref() {
  local root_dir="$1"
  if [[ -n "${BUILD_REF_OVERRIDE:-}" ]]; then
    printf '%s' "$BUILD_REF_OVERRIDE"
    return 0
  fi
  if [[ -n "${GITHUB_REF_NAME:-}" ]]; then
    printf '%s' "$GITHUB_REF_NAME"
    return 0
  fi
  if [[ -n "${BRANCH:-}" ]]; then
    printf '%s' "$BRANCH"
    return 0
  fi
  git -C "$root_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || printf 'unknown'
}

xconnect_emit_bundle_manifest() {
  local root_dir="$1"
  local bundle_root="$2"
  local output_path="$3"
  local platform="$4"
  local arch="$5"
  local variant="$6"
  local app_version="$7"
  local build_number="$8"
  shift 8

  local build_run_id="${GITHUB_RUN_ID:-local}"
  local git_commit_sha git_ref
  git_commit_sha="$(xconnect_resolve_git_commit_sha "$root_dir")"
  git_ref="$(xconnect_resolve_git_ref "$root_dir")"

  mkdir -p "$(dirname "$output_path")"

  local manifest_cli="$root_dir/scripts/ci/release_manifest.py"
  if [[ -f "$manifest_cli" ]]; then
    python3 "$manifest_cli" emit-bundle \
      --root "$bundle_root" \
      --output "$output_path" \
      --platform "$platform" \
      --arch "$arch" \
      --variant "$variant" \
      --build-run-id "$build_run_id" \
      --git-commit-sha "$git_commit_sha" \
      --git-ref "$git_ref" \
      "$@"
    return 0
  fi

  python3 - "$bundle_root" "$output_path" "$platform" "$arch" "$variant" "$app_version" "$build_number" "$build_run_id" "$git_commit_sha" "$git_ref" "$@" <<'PY'
import datetime
import fnmatch
import hashlib
import json
import pathlib
import sys
import zipfile

bundle_root = pathlib.Path(sys.argv[1])
output_path = pathlib.Path(sys.argv[2])
platform = sys.argv[3]
arch = sys.argv[4]
variant = sys.argv[5]
app_version = sys.argv[6]
build_number = sys.argv[7]
build_run_id = sys.argv[8]
git_commit_sha = sys.argv[9]
git_ref = sys.argv[10]
extra_args = sys.argv[11:]

bundle_id = ""
metadata = {}
exclude_globs = []

i = 0
while i < len(extra_args):
    flag = extra_args[i]
    if flag == "--bundle-id" and i + 1 < len(extra_args):
        bundle_id = extra_args[i + 1]
        i += 2
    elif flag == "--meta" and i + 1 < len(extra_args):
        item = extra_args[i + 1]
        if "=" in item:
            k, v = item.split("=", 1)
            metadata[k] = v
        i += 2
    elif flag == "--exclude-glob" and i + 1 < len(extra_args):
        exclude_globs.append(extra_args[i + 1])
        i += 2
    else:
        i += 1


def is_excluded(rel_posix: str) -> bool:
    for pat in exclude_globs:
        if pat.endswith("/**"):
            prefix = pat[:-3]
            if rel_posix == prefix or rel_posix.startswith(prefix + "/"):
                return True
        if fnmatch.fnmatch(rel_posix, pat):
            return True
        # Match nested segment patterns such as '*/_CodeSignature/**'
        if "/**/" in pat or pat.startswith("*/"):
            parts = rel_posix.split("/")
            for idx in range(len(parts)):
                sub = "/".join(parts[idx:])
                if pat.endswith("/**"):
                    p2 = pat[:-3]
                    if fnmatch.fnmatch(sub, p2) or fnmatch.fnmatch(rel_posix, pat):
                        return True
                elif fnmatch.fnmatch(sub, pat):
                    return True
    return False


files = []
if bundle_root.is_dir():
    for path in sorted(bundle_root.rglob("*")):
        if not path.is_file() or path.is_symlink():
            continue
        rel = path.relative_to(bundle_root).as_posix()
        if is_excluded(rel):
            continue
        digest = hashlib.sha256()
        with path.open("rb") as fh:
            for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                digest.update(chunk)
        files.append({"path": rel, "size": path.stat().st_size, "sha256": digest.hexdigest()})
elif bundle_root.is_file() and zipfile.is_zipfile(bundle_root):
    with zipfile.ZipFile(bundle_root, "r") as zf:
        for info in sorted(zf.infolist(), key=lambda item: item.filename):
            if info.is_dir():
                continue
            rel = info.filename.lstrip("/")
            if is_excluded(rel):
                continue
            data = zf.read(info)
            files.append({
                "path": rel,
                "size": len(data),
                "sha256": hashlib.sha256(data).hexdigest(),
            })
else:
    raise SystemExit(f"ERROR: unsupported bundle root: {bundle_root}")

files.sort(key=lambda item: item["path"])
if files:
    canonical = "\n".join(f"{f['path']}:{f['size']}:{f['sha256']}" for f in files) + "\n"
    bundle_sha256 = hashlib.sha256(canonical.encode("utf-8")).hexdigest()
else:
    bundle_sha256 = hashlib.sha256(b"").hexdigest()

short_sha = git_commit_sha[:7] if git_commit_sha and git_commit_sha != "unknown" else "unknown"
if not bundle_id:
    bundle_id = f"{platform}-{arch}-{variant}-{build_run_id}-{short_sha}"

payload = {
    "schemaVersion": 1,
    "kind": "upstream_bundle",
    "bundleId": bundle_id,
    "buildRunId": str(build_run_id),
    "gitCommitSha": git_commit_sha,
    "gitRef": git_ref,
    "appVersion": app_version,
    "buildNumber": str(build_number),
    "platform": platform,
    "arch": arch,
    "variant": variant,
    "generatedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "rootPath": str(bundle_root),
    "bundleSha256": bundle_sha256,
    "fileCount": len(files),
    "totalBytes": sum(f["size"] for f in files),
    "metadata": metadata,
    "files": files,
}
output_path.write_text(json.dumps(payload, indent=2, sort_keys=False) + "\n", encoding="utf-8")
PY
}

xconnect_record_artifact_provenance() {
  local root_dir="$1"
  local artifact_path="$2"
  local bundle_manifest="$3"
  local channel="$4"
  local fmt="$5"
  local output_path="$6"
  shift 6

  mkdir -p "$(dirname "$output_path")"

  local manifest_cli="$root_dir/scripts/ci/release_manifest.py"
  if [[ -f "$manifest_cli" ]]; then
    python3 "$manifest_cli" record-artifact \
      --artifact "$artifact_path" \
      --bundle-manifest "$bundle_manifest" \
      --channel "$channel" \
      --format "$fmt" \
      --output "$output_path" \
      "$@"
  else
    python3 - "$artifact_path" "$bundle_manifest" "$channel" "$fmt" "$output_path" "$@" <<'PY'
import datetime
import hashlib
import json
import pathlib
import sys

artifact_path = pathlib.Path(sys.argv[1])
bundle_manifest_path = pathlib.Path(sys.argv[2])
channel = sys.argv[3]
fmt = sys.argv[4]
output_path = pathlib.Path(sys.argv[5])
extra_args = sys.argv[6:]

allowed_diffs = []
metadata = {}
i = 0
while i < len(extra_args):
    flag = extra_args[i]
    if flag == "--allowed-diff" and i + 1 < len(extra_args):
        allowed_diffs.append(extra_args[i + 1])
        i += 2
    elif flag == "--meta" and i + 1 < len(extra_args):
        item = extra_args[i + 1]
        if "=" in item:
            k, v = item.split("=", 1)
            metadata[k] = v
        i += 2
    else:
        i += 1

bundle = json.loads(bundle_manifest_path.read_text(encoding="utf-8"))
digest = hashlib.sha256()
with artifact_path.open("rb") as fh:
    for chunk in iter(lambda: fh.read(1024 * 1024), b""):
        digest.update(chunk)

record = {
    "schemaVersion": 1,
    "kind": "artifact_provenance",
    "fileName": artifact_path.name,
    "artifactPath": str(artifact_path),
    "sha256": digest.hexdigest(),
    "size": artifact_path.stat().st_size,
    "buildRunId": bundle["buildRunId"],
    "gitCommitSha": bundle["gitCommitSha"],
    "gitRef": bundle.get("gitRef", ""),
    "appVersion": bundle["appVersion"],
    "buildNumber": bundle["buildNumber"],
    "platform": bundle["platform"],
    "arch": bundle["arch"],
    "variant": bundle["variant"],
    "channel": channel,
    "format": fmt,
    "upstreamBundleId": bundle["bundleId"],
    "upstreamBundleSha256": bundle["bundleSha256"],
    "bundleManifestPath": str(bundle_manifest_path),
    "allowedDiffs": allowed_diffs,
    "metadata": metadata,
    "generatedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
output_path.write_text(json.dumps(record, indent=2, sort_keys=False) + "\n", encoding="utf-8")
PY
  fi

  local verifier_cli="$root_dir/scripts/ci/verify_release_provenance.py"
  if [[ "${XCONNECT_SKIP_PROVENANCE_VERIFY:-0}" != "1" && -f "$verifier_cli" ]]; then
    local -a diff_args=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --allowed-diff)
          diff_args+=(--allowed-diff "${2:-}")
          shift 2
          ;;
        --meta)
          shift 2
          ;;
        *)
          shift
          ;;
      esac
    done
    local b_platform b_arch b_variant b_ver b_build
    b_platform="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["platform"])' "$bundle_manifest")"
    b_arch="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["arch"])' "$bundle_manifest")"
    b_variant="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["variant"])' "$bundle_manifest")"
    b_ver="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["appVersion"])' "$bundle_manifest")"
    b_build="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["buildNumber"])' "$bundle_manifest")"
    python3 "$verifier_cli" verify-artifact \
      --artifact "$artifact_path" \
      --bundle-manifest "$bundle_manifest" \
      --platform "$b_platform" \
      --arch "$b_arch" \
      --variant "$b_variant" \
      --channel "$channel" \
      --format "$fmt" \
      --app-version "$b_ver" \
      --build-number "$b_build" \
      ${diff_args[@]+"${diff_args[@]}"}
  fi
}
