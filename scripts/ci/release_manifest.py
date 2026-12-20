#!/usr/bin/env python3
"""Generate and validate canonical release-manifest.json, bundle manifests, and artifact provenance."""

from __future__ import annotations

import argparse
import fnmatch
import json
from pathlib import Path
import platform as py_platform
import re
import stat
import subprocess
import sys
from typing import Any
import zipfile

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from release_governance_spec import (  # noqa: E402
    ALLOWED_DIFF_PATTERNS,
    CANONICAL_CHANNELS,
    CANONICAL_FORMATS,
    CANONICAL_PLATFORMS,
    SCHEMA_VERSION,
    VARIANT_REGISTRY,
    atomic_write_json,
    compute_bundle_sha256,
    compute_platform_version_map,
    is_forbidden_nested_payload,
    is_formal_release,
    normalize_rel_path,
    parse_meta_kv,
    parse_pubspec_version,
    read_pubspec_version,
    sha256_bytes,
    sha256_file,
    utc_now_iso,
)

DEPENDENCY_LOCK_FILES: tuple[str, ...] = (
    "pubspec.yaml",
    "pubspec.lock",
    "go_core/go.mod",
    "go_core/go.sum",
    "ios/Podfile.lock",
    "macos/Podfile.lock",
)

PACKAGED_ARTIFACT_EXTENSIONS: tuple[str, ...] = (
    ".zip",
    ".exe",
    ".msi",
    ".msix",
    ".dmg",
    ".pkg",
    ".deb",
    ".rpm",
    ".appimage",
    ".tar.gz",
    ".ipa",
    ".aab",
    ".apk",
)


class GovernanceError(Exception):
    """Raised when release manifest generation or validation fails closed."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def _run_git(repo_root: Path, *args: str) -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo_root), *args],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return ""
    return proc.stdout.strip()


def resolve_git_commit_sha(repo_root: Path, explicit_sha: str = "") -> str:
    candidate = explicit_sha.strip()
    if candidate:
        return candidate
    sha = _run_git(repo_root, "rev-parse", "HEAD")
    if sha:
        return sha
    raise GovernanceError("missing_git_commit_sha", "Could not resolve git commit SHA; pass --git-commit-sha.")


def resolve_git_ref(repo_root: Path, explicit_ref: str = "") -> str:
    candidate = explicit_ref.strip()
    if candidate:
        return candidate
    ref = _run_git(repo_root, "symbolic-ref", "-q", "HEAD") or _run_git(repo_root, "rev-parse", "--abbrev-ref", "HEAD")
    return ref or "HEAD"


def resolve_libxray_submodule_sha(repo_root: Path) -> dict[str, Any]:
    """Read libXray submodule commit SHA from gitlink and cross-check working tree if checked out."""
    tree_line = _run_git(repo_root, "ls-tree", "HEAD", "libXray")
    gitlink_sha = ""
    if tree_line:
        parts = tree_line.split()
        if len(parts) >= 3 and parts[1] == "commit":
            gitlink_sha = parts[2]

    checked_out_sha = ""
    submodule_dir = repo_root / "libXray"
    if (submodule_dir / ".git").exists():
        checked_out_sha = _run_git(submodule_dir, "rev-parse", "HEAD")

    if gitlink_sha and checked_out_sha and gitlink_sha != checked_out_sha:
        raise GovernanceError(
            "submodule_sha_mismatch",
            f"libXray submodule HEAD ({checked_out_sha}) differs from gitlink ({gitlink_sha})",
        )

    sha = gitlink_sha or checked_out_sha
    return {
        "path": "libXray",
        "commitSha": sha,
        "gitlinkSha": gitlink_sha,
        "checkedOutSha": checked_out_sha,
        "status": "locked" if sha else "missing",
    }


def collect_dependency_locks(repo_root: Path, require_pubspec_lock: bool = False) -> dict[str, Any]:
    files_locks: dict[str, Any] = {}
    for rel in DEPENDENCY_LOCK_FILES:
        path = repo_root / rel
        if path.is_file():
            files_locks[rel] = {
                "status": "present",
                "sha256": sha256_file(path),
                "size": path.stat().st_size,
            }
        else:
            if rel == "pubspec.lock" and require_pubspec_lock:
                raise GovernanceError(
                    "missing_pubspec_lock",
                    "pubspec.lock is required (--require-pubspec-lock) but not found; run flutter pub get first.",
                )
            if rel != "pubspec.lock":
                raise GovernanceError(
                    "missing_dependency_lock",
                    f"Required dependency lock file missing: {rel}",
                )
            files_locks[rel] = {
                "status": "absent",
                "sha256": "",
                "size": 0,
            }

    libxray = resolve_libxray_submodule_sha(repo_root)
    if libxray["status"] != "locked":
        raise GovernanceError(
            "missing_submodule_lock",
            "Could not determine libXray submodule commit SHA from git tree or checkout.",
        )

    return {
        "files": files_locks,
        "submodules": {
            "libXray": libxray,
        },
    }


def _matches_any_glob(rel_path: str, globs: list[str]) -> bool:
    for pat in globs:
        if fnmatch.fnmatch(rel_path, pat) or fnmatch.fnmatch(Path(rel_path).name, pat):
            return True
    return False


def hash_bundle_root(root: Path, exclude_globs: list[str] | None = None) -> list[dict[str, Any]]:
    """Return sorted [{path, size, sha256}] entries for a directory or zip/aab/apk/ipa archive."""
    excludes = list(exclude_globs or [])
    entries: list[dict[str, Any]] = []

    if root.is_dir():
        for file_path in sorted(p for p in root.rglob("*") if p.is_file() and not p.is_symlink()):
            rel = normalize_rel_path(str(file_path.relative_to(root)))
            if not rel or _matches_any_glob(rel, excludes):
                continue
            entries.append(
                {
                    "path": rel,
                    "size": file_path.stat().st_size,
                    "sha256": sha256_file(file_path),
                }
            )
    elif root.is_file() and zipfile.is_zipfile(root):
        with zipfile.ZipFile(root, "r") as zf:
            for info in sorted(zf.infolist(), key=lambda i: i.filename):
                if info.is_dir() or stat.S_ISLNK(info.external_attr >> 16):
                    continue
                rel = normalize_rel_path(info.filename)
                if not rel or _matches_any_glob(rel, excludes):
                    continue
                data = zf.read(info)
                entries.append(
                    {
                        "path": rel,
                        "size": len(data),
                        "sha256": sha256_bytes(data),
                    }
                )
    else:
        raise GovernanceError(
            "invalid_bundle_root",
            f"Bundle root must be an existing directory or zip-based archive: {root}",
        )

    entries.sort(key=lambda item: item["path"])
    return entries


def validate_variant(variant_id: str, platform: str, arch: str) -> None:
    if platform not in CANONICAL_PLATFORMS:
        raise GovernanceError("invalid_platform", f"Unsupported platform '{platform}'")
    spec = VARIANT_REGISTRY.get(variant_id)
    if spec is None:
        raise GovernanceError(
            "unregistered_variant",
            f"Variant '{variant_id}' is not registered in VARIANT_REGISTRY",
        )
    if spec.platform != platform or spec.arch != arch:
        raise GovernanceError(
            "variant_platform_arch_mismatch",
            (
                f"Variant '{variant_id}' expects platform={spec.platform}, arch={spec.arch}; "
                f"got platform={platform}, arch={arch}"
            ),
        )


def validate_channel_for_variant(variant_id: str, channel: str) -> None:
    if channel not in CANONICAL_CHANNELS:
        raise GovernanceError("invalid_channel", f"Unsupported channel '{channel}'")
    spec = VARIANT_REGISTRY.get(variant_id)
    if spec is None:
        raise GovernanceError("unregistered_variant", f"Variant '{variant_id}' is not registered")
    if channel in spec.forbidden_channels or channel not in spec.expected_channels:
        raise GovernanceError(
            "variant_channel_spoofing",
            (
                f"Channel '{channel}' is forbidden for variant '{variant_id}' "
                f"(allowed: {', '.join(spec.expected_channels)})"
            ),
        )


def validate_bundle_files(platform: str, variant_id: str, files: list[dict[str, Any]]) -> list[str]:
    """Check required core files and forbidden nested archives inside an upstream bundle."""
    errors: list[str] = []
    paths = {normalize_rel_path(str(f["path"])) for f in files}
    spec = VARIANT_REGISTRY.get(variant_id)
    if spec is None:
        return [f"unregistered_variant: {variant_id}"]

    for rel in sorted(paths):
        if is_forbidden_nested_payload(rel):
            errors.append(f"forbidden_nested_payload: runtime bundle contains packaged archive '{rel}'")

    # Normalize Android AAB base/ prefix and Apple .app wrapper prefix when checking core files.
    normalized_paths = set(paths)
    if platform == "android":
        for p in paths:
            if p.startswith("base/manifest/"):
                normalized_paths.add(p[len("base/manifest/") :])
            elif p.startswith("base/root/"):
                normalized_paths.add(p[len("base/root/") :])
            elif p.startswith("base/dex/"):
                normalized_paths.add(p[len("base/dex/") :])
            elif p.startswith("base/"):
                normalized_paths.add(p[len("base/") :])
    elif platform == "ios":
        for p in paths:
            for prefix in ("Payload/Runner.app/", "Products/Applications/Runner.app/", "Runner.app/"):
                if p.startswith(prefix):
                    normalized_paths.add(p[len(prefix) :])
    elif platform == "macos":
        for p in paths:
            for prefix in ("Products/Applications/xconnect.app/", "xconnect.app/", "XConnect.app/"):
                if p.startswith(prefix):
                    normalized_paths.add(p[len(prefix) :])

    for required in spec.required_core_files:
        if required not in normalized_paths:
            errors.append(f"missing_core_file: '{required}' missing in upstream bundle for variant '{variant_id}'")

    return errors


def emit_bundle_manifest(
    *,
    root: Path,
    output: Path,
    platform: str,
    arch: str,
    variant: str,
    build_run_id: str,
    git_commit_sha: str,
    git_ref: str = "",
    app_version: str = "",
    build_number: str = "",
    repo_root: Path | None = None,
    bundle_id: str = "",
    metadata: dict[str, Any] | None = None,
    exclude_globs: list[str] | None = None,
    skip_core_file_check: bool = False,
) -> dict[str, Any]:
    validate_variant(variant, platform, arch)

    resolved_repo_root = repo_root or Path.cwd()
    if not app_version or not build_number:
        pub_ver, pub_build, _ = read_pubspec_version(resolved_repo_root)
        app_version = app_version or pub_ver
        build_number = build_number or pub_build
    else:
        app_version, build_number = parse_pubspec_version(f"{app_version}+{build_number}")

    resolved_sha = resolve_git_commit_sha(resolved_repo_root, git_commit_sha)
    resolved_ref = resolve_git_ref(resolved_repo_root, git_ref)

    files = hash_bundle_root(root, exclude_globs=exclude_globs)
    if not files:
        raise GovernanceError("empty_bundle", f"No files found in bundle root: {root}")

    if not skip_core_file_check:
        bundle_errors = validate_bundle_files(platform, variant, files)
        if bundle_errors:
            raise GovernanceError("invalid_bundle_contents", "; ".join(bundle_errors))

    bundle_sha = compute_bundle_sha256(files)
    short_sha = resolved_sha[:7]
    resolved_bundle_id = bundle_id.strip() or f"{variant}-{build_run_id}-{short_sha}"

    meta = dict(metadata or {})
    meta.setdefault("runnerOs", py_platform.system())

    try:
        root_display = normalize_rel_path(str(root.resolve().relative_to(resolved_repo_root.resolve())))
    except ValueError:
        root_display = str(root)

    manifest = {
        "schemaVersion": SCHEMA_VERSION,
        "kind": "upstream_bundle",
        "bundleId": resolved_bundle_id,
        "buildRunId": str(build_run_id),
        "gitCommitSha": resolved_sha,
        "gitRef": resolved_ref,
        "appVersion": app_version,
        "buildNumber": str(build_number),
        "platform": platform,
        "arch": arch,
        "variant": variant,
        "rootPath": root_display,
        "generatedAt": utc_now_iso(),
        "bundleSha256": bundle_sha,
        "fileCount": len(files),
        "totalBytes": sum(int(f["size"]) for f in files),
        "metadata": meta,
        "files": files,
    }
    atomic_write_json(output, manifest)
    return manifest


def record_artifact_provenance(
    *,
    artifact: Path,
    bundle_manifest_path: Path,
    channel: str,
    fmt: str,
    output: Path,
    allowed_diffs: list[str] | None = None,
    metadata: dict[str, Any] | None = None,
    verification_status: str = "pending",
) -> dict[str, Any]:
    if not artifact.is_file():
        raise GovernanceError("missing_artifact", f"Artifact file not found: {artifact}")
    if fmt not in CANONICAL_FORMATS:
        raise GovernanceError("invalid_format", f"Unsupported artifact format '{fmt}'")

    bundle = load_and_verify_bundle_manifest(bundle_manifest_path)
    validate_channel_for_variant(bundle["variant"], channel)

    diffs = list(dict.fromkeys(allowed_diffs or []))
    for diff_class in diffs:
        if diff_class not in ALLOWED_DIFF_PATTERNS:
            raise GovernanceError(
                "unregistered_allowed_diff",
                f"Allowed diff class '{diff_class}' is not registered in ALLOWED_DIFF_PATTERNS",
            )

    record = {
        "schemaVersion": SCHEMA_VERSION,
        "kind": "artifact_provenance",
        "name": artifact.name,
        "buildRunId": str(bundle["buildRunId"]),
        "gitCommitSha": str(bundle["gitCommitSha"]),
        "appVersion": str(bundle["appVersion"]),
        "buildNumber": str(bundle["buildNumber"]),
        "platform": str(bundle["platform"]),
        "arch": str(bundle["arch"]),
        "variant": str(bundle["variant"]),
        "channel": channel,
        "format": fmt,
        "upstreamBundleId": str(bundle["bundleId"]),
        "upstreamBundleSha256": str(bundle["bundleSha256"]),
        "sha256": sha256_file(artifact),
        "size": artifact.stat().st_size,
        "allowedDiffs": diffs,
        "verificationStatus": verification_status,
        "generatedAt": utc_now_iso(),
        "metadata": dict(metadata or {}),
    }
    atomic_write_json(output, record)
    return record


def load_and_verify_bundle_manifest(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:
        raise GovernanceError("invalid_bundle_json", f"Failed to parse bundle manifest {path}: {exc}") from exc

    if not isinstance(data, dict):
        raise GovernanceError("invalid_bundle_json", f"Bundle manifest must be a JSON object: {path}")

    required_keys = (
        "schemaVersion",
        "bundleId",
        "buildRunId",
        "gitCommitSha",
        "appVersion",
        "buildNumber",
        "platform",
        "arch",
        "variant",
        "bundleSha256",
        "files",
    )
    missing = [k for k in required_keys if k not in data]
    if missing:
        raise GovernanceError(
            "invalid_bundle_schema",
            f"Bundle manifest {path} missing required keys: {', '.join(missing)}",
        )

    validate_variant(str(data["variant"]), str(data["platform"]), str(data["arch"]))
    files = data["files"]
    if not isinstance(files, list) or not files:
        raise GovernanceError("empty_bundle", f"Bundle manifest {path} has empty files list")

    recomputed = compute_bundle_sha256(files)
    if recomputed != str(data["bundleSha256"]).lower():
        raise GovernanceError(
            "bundle_hash_mismatch",
            f"Bundle manifest {path} bundleSha256={data['bundleSha256']} does not match files digest {recomputed}",
        )

    # Normalize optional rootPath / runtimeRoot and top-level osBaseline into metadata
    normalized = dict(data)
    if "rootPath" not in normalized and "runtimeRoot" in normalized:
        normalized["rootPath"] = normalized["runtimeRoot"]
    meta = dict(normalized.get("metadata") or {})
    if "osBaseline" in normalized and "osBaseline" not in meta:
        meta["osBaseline"] = normalized["osBaseline"]
    normalized["metadata"] = meta
    normalized.setdefault("fileCount", len(files))
    normalized.setdefault("totalBytes", sum(int(f["size"]) for f in files))
    return normalized


def discover_bundle_manifests(artifacts_dir: Path, explicit_paths: list[Path] | None = None) -> list[dict[str, Any]]:
    candidate_paths: list[Path] = []
    if explicit_paths:
        candidate_paths.extend(explicit_paths)
    if artifacts_dir.is_dir():
        for path in sorted(artifacts_dir.rglob("*.json")):
            name = path.name.lower()
            if name.startswith("payload-manifest") or name.startswith("upstream-bundle-manifest"):
                if path not in candidate_paths:
                    candidate_paths.append(path)

    bundles_by_id: dict[str, dict[str, Any]] = {}
    for path in candidate_paths:
        bundle = load_and_verify_bundle_manifest(path)
        bid = str(bundle["bundleId"])
        if bid in bundles_by_id:
            existing = bundles_by_id[bid]
            if existing["bundleSha256"] != bundle["bundleSha256"]:
                raise GovernanceError(
                    "duplicate_bundle_id_conflict",
                    f"Duplicate bundleId '{bid}' with conflicting bundleSha256",
                )
            continue
        bundles_by_id[bid] = bundle

    return [bundles_by_id[k] for k in sorted(bundles_by_id)]


def discover_provenance_records(artifacts_dir: Path, explicit_paths: list[Path] | None = None) -> list[dict[str, Any]]:
    candidate_paths: list[Path] = []
    if explicit_paths:
        candidate_paths.extend(explicit_paths)
    if artifacts_dir.is_dir():
        for path in sorted(artifacts_dir.rglob("*.provenance.json")):
            if path not in candidate_paths:
                candidate_paths.append(path)

    records: list[dict[str, Any]] = []
    seen_keys: set[tuple[str, str]] = set()
    for path in candidate_paths:
        try:
            rec = json.loads(path.read_text(encoding="utf-8"))
        except Exception as exc:
            raise GovernanceError("invalid_provenance_json", f"Failed to parse {path}: {exc}") from exc
        if not isinstance(rec, dict) or rec.get("kind") != "artifact_provenance":
            raise GovernanceError("invalid_provenance_schema", f"Not an artifact_provenance JSON: {path}")
        key = (str(rec.get("name", "")), str(rec.get("channel", "")))
        if key in seen_keys:
            raise GovernanceError(
                "duplicate_artifact_record",
                f"Duplicate artifact provenance record for {key[0]} (channel={key[1]})",
            )
        seen_keys.add(key)
        records.append(rec)

    records.sort(key=lambda r: (str(r.get("platform", "")), str(r.get("name", "")), str(r.get("channel", ""))))
    return records


def _is_packaged_artifact_file(path: Path) -> bool:
    lower = path.name.lower()
    return any(lower.endswith(ext) for ext in PACKAGED_ARTIFACT_EXTENSIONS)


def _commits_compatible(left: str, right: str) -> bool:
    l_norm = left.strip().lower()
    r_norm = right.strip().lower()
    if not l_norm or not r_norm:
        return False
    if l_norm == r_norm:
        return True
    # Allow matching 7+ char prefix against full 40-char SHA (e.g. legacy matrix.json short SHA)
    shorter, longer = (l_norm, r_norm) if len(l_norm) <= len(r_norm) else (r_norm, l_norm)
    return len(shorter) >= 7 and longer.startswith(shorter)


def check_immutability(
    manifest: dict[str, Any],
    *,
    existing_manifest: dict[str, Any] | None = None,
    existing_matrix: dict[str, Any] | None = None,
) -> list[str]:
    """Enforce formal release immutability and commit/version uniqueness. Returns list of error strings."""
    errors: list[str] = []
    formal = bool(manifest.get("formalRelease"))
    tag = str(manifest.get("releaseTag", ""))
    commit_sha = str(manifest.get("gitCommitSha", ""))
    app_version = str(manifest.get("appVersion", ""))
    build_number = str(manifest.get("buildNumber", ""))
    pubspec_ver = f"{app_version}+{build_number}"

    new_artifacts_by_name = {
        str(art["name"]): str(art["sha256"]).lower()
        for art in manifest.get("artifacts", [])
        if isinstance(art, dict) and art.get("name")
    }

    if existing_manifest:
        prev_tag = str(existing_manifest.get("releaseTag", ""))
        prev_commit = str(existing_manifest.get("gitCommitSha", ""))
        prev_formal = bool(existing_manifest.get("formalRelease")) or is_formal_release(
            prev_tag, str(existing_manifest.get("releaseChannel", ""))
        )
        prev_ver = f"{existing_manifest.get('appVersion', '')}+{existing_manifest.get('buildNumber', '')}"

        same_tag = prev_tag == tag and bool(tag)
        same_version = prev_ver == pubspec_ver and bool(app_version)

        if formal and prev_formal and same_version and prev_commit and not _commits_compatible(commit_sha, prev_commit):
            errors.append(
                f"different_commit_same_version: version {pubspec_ver} already published for commit "
                f"{prev_commit}, cannot bind to {commit_sha}"
            )

        if (formal or prev_formal) and same_tag:
            if prev_commit and not _commits_compatible(commit_sha, prev_commit):
                errors.append(
                    f"different_commit_same_tag: formal tag '{tag}' already published for commit "
                    f"{prev_commit}, cannot replace with {commit_sha}"
                )
            prev_artifacts = {
                str(art["name"]): str(art["sha256"]).lower()
                for art in existing_manifest.get("artifacts", [])
                if isinstance(art, dict) and art.get("name")
            }
            for name, prev_sha in sorted(prev_artifacts.items()):
                new_sha = new_artifacts_by_name.get(name)
                if new_sha is None:
                    errors.append(
                        f"silent_artifact_replacement: formal tag '{tag}' previously published '{name}' "
                        f"(sha256={prev_sha}) which is missing from candidate manifest"
                    )
                elif new_sha != prev_sha:
                    errors.append(
                        f"silent_artifact_replacement: formal tag '{tag}' artifact '{name}' sha256 changed "
                        f"from {prev_sha} to {new_sha}"
                    )

    if existing_matrix:
        candidates: list[dict[str, Any]] = []
        channels = existing_matrix.get("channels")
        if isinstance(channels, dict):
            for ch_entry in channels.values():
                if isinstance(ch_entry, dict):
                    candidates.append(ch_entry)
        elif isinstance(existing_matrix.get("platforms"), list):
            # Single tag matrix.json
            candidates.append(existing_matrix)

        for prev_entry in candidates:
            prev_tag = str(prev_entry.get("tag", ""))
            prev_channel = str(prev_entry.get("channel", ""))
            prev_formal = is_formal_release(prev_tag, prev_channel)
            prev_commit = str(prev_entry.get("commitSha", ""))
            prev_ver = f"{prev_entry.get('version', '')}+{prev_entry.get('buildNumber', '')}"

            if formal and prev_formal and prev_ver == pubspec_ver and prev_commit and not _commits_compatible(commit_sha, prev_commit):
                errors.append(
                    f"different_commit_same_version: existing matrix already records formal version "
                    f"{pubspec_ver} at commit {prev_commit}, conflicting with {commit_sha}"
                )

            if (formal or prev_formal) and prev_tag == tag and tag:
                if prev_commit and not _commits_compatible(commit_sha, prev_commit):
                    errors.append(
                        f"different_commit_same_tag: existing matrix records formal tag '{tag}' "
                        f"at commit {prev_commit}, conflicting with {commit_sha}"
                    )
                for plat in prev_entry.get("platforms", []):
                    for pkg in plat.get("packages", []):
                        name = str(pkg.get("name", ""))
                        prev_sha = str(pkg.get("sha256", "")).lower()
                        if name in new_artifacts_by_name and prev_sha and new_artifacts_by_name[name] != prev_sha:
                            errors.append(
                                f"silent_artifact_replacement: existing matrix for formal tag '{tag}' "
                                f"has '{name}' sha256={prev_sha}, cannot replace with {new_artifacts_by_name[name]}"
                            )

        # Also check history items for formal tag/version collisions
        for hist in existing_matrix.get("history") or []:
            if not isinstance(hist, dict):
                continue
            h_tag = str(hist.get("tag", ""))
            h_channel = str(hist.get("channel", ""))
            h_commit = str(hist.get("commitSha", ""))
            h_ver = f"{hist.get('version', '')}+{hist.get('buildNumber', '')}"
            if formal and is_formal_release(h_tag, h_channel) and h_ver == pubspec_ver and h_commit:
                if not _commits_compatible(commit_sha, h_commit):
                    errors.append(
                        f"different_commit_same_version: release history records formal version "
                        f"{pubspec_ver} (tag {h_tag}) at commit {h_commit}, conflicting with {commit_sha}"
                    )

    return list(dict.fromkeys(errors))


def validate_release_manifest(
    manifest: dict[str, Any],
    *,
    existing_manifest: dict[str, Any] | None = None,
    existing_matrix: dict[str, Any] | None = None,
) -> list[str]:
    """Validate structural, provenance, single-run, variant, and immutability invariants."""
    errors: list[str] = []

    required_top = (
        "schemaVersion",
        "gitCommitSha",
        "gitRef",
        "releaseTag",
        "releaseChannel",
        "formalRelease",
        "buildRunId",
        "appVersion",
        "buildNumber",
        "platformVersionMap",
        "dependencyLocks",
        "toolchain",
        "variants",
        "upstreamBundles",
        "artifacts",
    )
    for key in required_top:
        if key not in manifest:
            errors.append(f"missing_field: top-level key '{key}' is required")
    if errors:
        return errors

    if manifest["schemaVersion"] != SCHEMA_VERSION:
        errors.append(f"unsupported_schema_version: expected {SCHEMA_VERSION}, got {manifest['schemaVersion']}")

    commit_sha = str(manifest["gitCommitSha"])
    run_id = str(manifest["buildRunId"])
    app_version = str(manifest["appVersion"])
    build_number = str(manifest["buildNumber"])

    try:
        expected_vmap = compute_platform_version_map(app_version, build_number)
        if manifest["platformVersionMap"] != expected_vmap:
            errors.append("platform_version_map_mismatch: platformVersionMap does not match pubspec version")
    except ValueError as exc:
        errors.append(f"invalid_version: {exc}")

    # Validate upstream bundles
    bundles = manifest.get("upstreamBundles") or []
    bundles_by_id: dict[str, dict[str, Any]] = {}
    for bundle in bundles:
        bid = str(bundle.get("bundleId", ""))
        if not bid:
            errors.append("invalid_bundle: missing bundleId")
            continue
        if bid in bundles_by_id:
            errors.append(f"duplicate_bundle_id: '{bid}'")
            continue
        bundles_by_id[bid] = bundle

        b_commit = str(bundle.get("gitCommitSha", ""))
        b_run = str(bundle.get("buildRunId", ""))
        b_ver = str(bundle.get("appVersion", ""))
        b_build = str(bundle.get("buildNumber", ""))
        b_platform = str(bundle.get("platform", ""))
        b_arch = str(bundle.get("arch", ""))
        b_variant = str(bundle.get("variant", ""))

        if not _commits_compatible(commit_sha, b_commit):
            errors.append(
                f"bundle_commit_mismatch: bundle '{bid}' commit {b_commit} != release commit {commit_sha}"
            )
        if b_run != run_id:
            errors.append(
                f"mixed_workflow_run: bundle '{bid}' buildRunId={b_run} != release buildRunId={run_id}"
            )
        if b_ver != app_version or b_build != build_number:
            errors.append(
                f"bundle_version_mismatch: bundle '{bid}' version {b_ver}+{b_build} != {app_version}+{build_number}"
            )
        try:
            validate_variant(b_variant, b_platform, b_arch)
        except GovernanceError as exc:
            errors.append(f"{exc.code}: {exc.message}")

        files = bundle.get("files") or []
        if compute_bundle_sha256(files) != str(bundle.get("bundleSha256", "")).lower():
            errors.append(f"bundle_hash_mismatch: bundle '{bid}' bundleSha256 does not match its files")

        errors.extend(validate_bundle_files(b_platform, b_variant, files))

    # Validate artifacts and cross-channel shared upstream bundle invariant
    artifacts = manifest.get("artifacts") or []
    variant_bundles_seen: dict[str, set[str]] = {}
    for art in artifacts:
        name = str(art.get("name", "<unnamed>"))
        a_commit = str(art.get("gitCommitSha", ""))
        a_run = str(art.get("buildRunId", ""))
        a_platform = str(art.get("platform", ""))
        a_arch = str(art.get("arch", ""))
        a_variant = str(art.get("variant", ""))
        a_channel = str(art.get("channel", ""))
        a_fmt = str(art.get("format", ""))
        a_bid = str(art.get("upstreamBundleId", ""))

        if not _commits_compatible(commit_sha, a_commit):
            errors.append(
                f"artifact_commit_mismatch: artifact '{name}' commit {a_commit} != release commit {commit_sha}"
            )
        if a_run != run_id:
            errors.append(
                f"mixed_workflow_run: artifact '{name}' buildRunId={a_run} != release buildRunId={run_id}"
            )
        try:
            validate_variant(a_variant, a_platform, a_arch)
            validate_channel_for_variant(a_variant, a_channel)
        except GovernanceError as exc:
            errors.append(f"{exc.code}: artifact '{name}': {exc.message}")

        if a_fmt not in CANONICAL_FORMATS:
            errors.append(f"invalid_format: artifact '{name}' has unsupported format '{a_fmt}'")

        for diff_class in art.get("allowedDiffs") or []:
            if diff_class not in ALLOWED_DIFF_PATTERNS:
                errors.append(
                    f"unregistered_allowed_diff: artifact '{name}' uses unregistered diff class '{diff_class}'"
                )

        # Formal releases must never ship debug/unsigned-verification variants on store channels
        if bool(manifest.get("formalRelease")) and a_variant == "android-universal-debug-verify":
            errors.append(
                f"variant_spoofing: formal release cannot include debug verification variant '{a_variant}'"
            )

        # Prevent bundletool-test APK from masquerading as google-play
        if a_fmt == "apk" and a_channel == "google-play":
            errors.append(
                f"variant_spoofing: APK artifact '{name}' cannot claim channel='google-play' "
                "(Google Play delivers re-signed APKs from AAB)"
            )

        bundle = bundles_by_id.get(a_bid)
        if bundle is None:
            errors.append(f"missing_upstream_bundle: artifact '{name}' references unknown upstreamBundleId '{a_bid}'")
        else:
            if (
                bundle["platform"] != a_platform
                or bundle["arch"] != a_arch
                or bundle["variant"] != a_variant
            ):
                errors.append(
                    f"variant_mismatch: artifact '{name}' ({a_platform}/{a_arch}/{a_variant}) "
                    f"does not match upstream bundle '{a_bid}' "
                    f"({bundle['platform']}/{bundle['arch']}/{bundle['variant']})"
                )
            if art.get("upstreamBundleSha256") and art["upstreamBundleSha256"] != bundle["bundleSha256"]:
                errors.append(
                    f"upstream_bundle_hash_mismatch: artifact '{name}' upstreamBundleSha256 != bundle '{a_bid}'"
                )
            variant_bundles_seen.setdefault(a_variant, set()).add(a_bid)

    # Single-compile invariant: all channels for the SAME variant in ONE release must share ONE upstream bundle!
    for variant_id, bundle_ids in sorted(variant_bundles_seen.items()):
        if len(bundle_ids) > 1:
            errors.append(
                f"duplicate_compile_for_variant: variant '{variant_id}' references multiple upstream bundles "
                f"({', '.join(sorted(bundle_ids))}); single-compile requires one shared bundle per variant"
            )

    errors.extend(
        check_immutability(
            manifest,
            existing_manifest=existing_manifest,
            existing_matrix=existing_matrix,
        )
    )
    return list(dict.fromkeys(errors))


def generate_release_manifest(
    *,
    repo_root: Path,
    artifacts_dir: Path,
    output: Path,
    release_tag: str,
    release_channel: str,
    git_commit_sha: str,
    git_ref: str,
    build_run_id: str,
    flutter_version: str = "",
    go_version: str = "",
    existing_manifest_path: Path | None = None,
    existing_matrix_path: Path | None = None,
    explicit_bundle_manifests: list[Path] | None = None,
    explicit_provenance_records: list[Path] | None = None,
    require_pubspec_lock: bool = False,
    allow_unprovenanced_artifacts: bool = False,
) -> dict[str, Any]:
    app_version, build_number, pubspec_raw = read_pubspec_version(repo_root)
    platform_version_map = compute_platform_version_map(app_version, build_number)
    resolved_sha = resolve_git_commit_sha(repo_root, git_commit_sha)
    resolved_ref = resolve_git_ref(repo_root, git_ref)
    formal = is_formal_release(release_tag, release_channel)
    dep_locks = collect_dependency_locks(repo_root, require_pubspec_lock=require_pubspec_lock)

    bundles = discover_bundle_manifests(artifacts_dir, explicit_paths=explicit_bundle_manifests)
    provenance_records = discover_provenance_records(artifacts_dir, explicit_paths=explicit_provenance_records)

    # Locate actual packaged files in artifacts_dir to cross-check SHA-256 and detect unprovenanced files.
    files_by_name: dict[str, Path] = {}
    if artifacts_dir.is_dir():
        for file_path in sorted(p for p in artifacts_dir.rglob("*") if p.is_file()):
            if _is_packaged_artifact_file(file_path):
                files_by_name.setdefault(file_path.name, file_path)

    recorded_names = {str(rec["name"]) for rec in provenance_records}
    if not allow_unprovenanced_artifacts:
        unrecorded = sorted(set(files_by_name) - recorded_names)
        if unrecorded:
            raise GovernanceError(
                "unprovenanced_artifacts",
                f"Packaged artifacts missing .provenance.json records: {', '.join(unrecorded)}",
            )

    # Cross-check actual artifact file SHA-256 and size on disk if present.
    for rec in provenance_records:
        disk_path = files_by_name.get(str(rec["name"]))
        if disk_path is not None:
            actual_sha = sha256_file(disk_path)
            actual_size = disk_path.stat().st_size
            if actual_sha != str(rec["sha256"]).lower() or actual_size != int(rec["size"]):
                raise GovernanceError(
                    "artifact_disk_hash_mismatch",
                    (
                        f"Artifact '{rec['name']}' on disk (sha256={actual_sha}, size={actual_size}) "
                        f"differs from provenance record (sha256={rec['sha256']}, size={rec['size']})"
                    ),
                )

    runners = sorted(
        {
            str((b.get("metadata") or {}).get("runnerOs", "")).strip()
            for b in bundles
            if str((b.get("metadata") or {}).get("runnerOs", "")).strip()
        }
    )

    active_variants = sorted({str(b["variant"]) for b in bundles} | {str(a["variant"]) for a in provenance_records})

    manifest: dict[str, Any] = {
        "schemaVersion": SCHEMA_VERSION,
        "kind": "release_manifest",
        "generatedAt": utc_now_iso(),
        "gitCommitSha": resolved_sha,
        "gitShortSha": resolved_sha[:7],
        "gitRef": resolved_ref,
        "releaseTag": release_tag,
        "releaseChannel": release_channel,
        "formalRelease": formal,
        "buildRunId": str(build_run_id),
        "appVersion": app_version,
        "buildNumber": str(build_number),
        "pubspecVersion": pubspec_raw,
        "platformVersionMap": platform_version_map,
        "dependencyLocks": dep_locks,
        "toolchain": {
            "flutterVersion": flutter_version or _detect_workflow_env(repo_root, "FLUTTER_VERSION"),
            "goVersion": go_version or _detect_go_mod_version(repo_root),
            "pythonVersion": py_platform.python_version(),
            "hostOs": f"{py_platform.system()}-{py_platform.machine()}",
            "runners": runners,
        },
        "variants": {
            "active": active_variants,
            "registry": {vid: spec.to_dict() for vid, spec in VARIANT_REGISTRY.items()},
        },
        "upstreamBundles": bundles,
        "artifacts": provenance_records,
    }

    existing_manifest = None
    if existing_manifest_path and existing_manifest_path.is_file():
        existing_manifest = json.loads(existing_manifest_path.read_text(encoding="utf-8"))

    existing_matrix = None
    if existing_matrix_path and existing_matrix_path.is_file():
        existing_matrix = json.loads(existing_matrix_path.read_text(encoding="utf-8"))

    errors = validate_release_manifest(
        manifest,
        existing_manifest=existing_manifest,
        existing_matrix=existing_matrix,
    )
    if errors:
        raise GovernanceError("release_manifest_validation_failed", "\n".join(errors))

    atomic_write_json(output, manifest)
    return manifest


def _detect_go_mod_version(repo_root: Path) -> str:
    go_mod = repo_root / "go_core" / "go.mod"
    if not go_mod.is_file():
        return ""
    for line in go_mod.read_text(encoding="utf-8").splitlines():
        match = re.match(r"^go\s+(\S+)", line.strip())
        if match:
            return match.group(1)
    return ""


def _detect_workflow_env(repo_root: Path, var_name: str) -> str:
    wf = repo_root / ".github" / "workflows" / "build-and-release.yml"
    if not wf.is_file():
        return ""
    pattern = re.compile(rf"^\s*{re.escape(var_name)}:\s*['\"]?([^'\"\s#]+)['\"]?")
    for line in wf.read_text(encoding="utf-8").splitlines():
        match = pattern.match(line)
        if match:
            return match.group(1)
    return ""


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="XConnect release manifest & provenance CLI.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_emit = sub.add_parser("emit-bundle", help="Emit pre-sign upstream bundle payload manifest JSON.")
    p_emit.add_argument("--root", required=True, help="Bundle directory or archive file to hash.")
    p_emit.add_argument("--output", required=True, help="Output payload-manifest JSON path.")
    p_emit.add_argument("--platform", required=True, choices=CANONICAL_PLATFORMS)
    p_emit.add_argument("--arch", required=True)
    p_emit.add_argument("--variant", required=True)
    p_emit.add_argument("--build-run-id", required=True)
    p_emit.add_argument("--git-commit-sha", default="")
    p_emit.add_argument("--git-ref", default="")
    p_emit.add_argument("--app-version", default="")
    p_emit.add_argument("--build-number", default="")
    p_emit.add_argument("--repo-root", default=".")
    p_emit.add_argument("--bundle-id", default="")
    p_emit.add_argument("--meta", action="append", default=[], help="Repeatable key=value metadata.")
    p_emit.add_argument("--exclude-glob", action="append", default=[], help="Glob pattern to exclude.")
    p_emit.add_argument("--skip-core-file-check", action="store_true")

    p_rec = sub.add_parser("record-artifact", help="Record packaged artifact provenance sidecar JSON.")
    p_rec.add_argument("--artifact", required=True, help="Path to packaged artifact file.")
    p_rec.add_argument("--bundle-manifest", required=True, help="Path to upstream bundle payload manifest JSON.")
    p_rec.add_argument("--channel", required=True, choices=CANONICAL_CHANNELS)
    p_rec.add_argument("--format", dest="fmt", required=True, choices=CANONICAL_FORMATS)
    p_rec.add_argument("--output", required=True, help="Output .provenance.json path.")
    p_rec.add_argument("--allowed-diff", action="append", default=[], help="Registered allowed diff class.")
    p_rec.add_argument("--meta", action="append", default=[], help="Repeatable key=value metadata.")
    p_rec.add_argument("--verification-status", default="pending")

    p_gen = sub.add_parser("generate", help="Generate canonical release-manifest.json.")
    p_gen.add_argument("--repo-root", default=".")
    p_gen.add_argument("--artifacts-dir", required=True)
    p_gen.add_argument("--output", required=True)
    p_gen.add_argument("--release-tag", required=True)
    p_gen.add_argument("--release-channel", required=True)
    p_gen.add_argument("--git-commit-sha", default="")
    p_gen.add_argument("--git-ref", default="")
    p_gen.add_argument("--build-run-id", required=True)
    p_gen.add_argument("--flutter-version", default="")
    p_gen.add_argument("--go-version", default="")
    p_gen.add_argument("--existing-manifest", default="")
    p_gen.add_argument("--existing-matrix", default="")
    p_gen.add_argument("--bundle-manifest", action="append", default=[])
    p_gen.add_argument("--provenance-record", action="append", default=[])
    p_gen.add_argument("--require-pubspec-lock", action="store_true")
    p_gen.add_argument("--allow-unprovenanced-artifacts", action="store_true")

    p_val = sub.add_parser("validate", help="Validate an existing release-manifest.json.")
    p_val.add_argument("--manifest", required=True)
    p_val.add_argument("--existing-manifest", default="")
    p_val.add_argument("--existing-matrix", default="")

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if args.command == "emit-bundle":
            result = emit_bundle_manifest(
                root=Path(args.root),
                output=Path(args.output),
                platform=args.platform,
                arch=args.arch,
                variant=args.variant,
                build_run_id=args.build_run_id,
                git_commit_sha=args.git_commit_sha,
                git_ref=args.git_ref,
                app_version=args.app_version,
                build_number=args.build_number,
                repo_root=Path(args.repo_root),
                bundle_id=args.bundle_id,
                metadata=parse_meta_kv(args.meta),
                exclude_globs=args.exclude_glob,
                skip_core_file_check=args.skip_core_file_check,
            )
            print(
                json.dumps(
                    {
                        "status": "ok",
                        "command": "emit-bundle",
                        "bundleId": result["bundleId"],
                        "bundleSha256": result["bundleSha256"],
                        "fileCount": result["fileCount"],
                        "output": str(args.output),
                    }
                )
            )
            return 0

        if args.command == "record-artifact":
            result = record_artifact_provenance(
                artifact=Path(args.artifact),
                bundle_manifest_path=Path(args.bundle_manifest),
                channel=args.channel,
                fmt=args.fmt,
                output=Path(args.output),
                allowed_diffs=args.allowed_diff,
                metadata=parse_meta_kv(args.meta),
                verification_status=args.verification_status,
            )
            print(
                json.dumps(
                    {
                        "status": "ok",
                        "command": "record-artifact",
                        "name": result["name"],
                        "sha256": result["sha256"],
                        "upstreamBundleId": result["upstreamBundleId"],
                        "output": str(args.output),
                    }
                )
            )
            return 0

        if args.command == "generate":
            result = generate_release_manifest(
                repo_root=Path(args.repo_root),
                artifacts_dir=Path(args.artifacts_dir),
                output=Path(args.output),
                release_tag=args.release_tag,
                release_channel=args.release_channel,
                git_commit_sha=args.git_commit_sha,
                git_ref=args.git_ref,
                build_run_id=args.build_run_id,
                flutter_version=args.flutter_version,
                go_version=args.go_version,
                existing_manifest_path=Path(args.existing_manifest) if args.existing_manifest else None,
                existing_matrix_path=Path(args.existing_matrix) if args.existing_matrix else None,
                explicit_bundle_manifests=[Path(p) for p in args.bundle_manifest],
                explicit_provenance_records=[Path(p) for p in args.provenance_record],
                require_pubspec_lock=args.require_pubspec_lock,
                allow_unprovenanced_artifacts=args.allow_unprovenanced_artifacts,
            )
            print(
                json.dumps(
                    {
                        "status": "ok",
                        "command": "generate",
                        "releaseTag": result["releaseTag"],
                        "gitCommitSha": result["gitCommitSha"],
                        "upstreamBundles": len(result["upstreamBundles"]),
                        "artifacts": len(result["artifacts"]),
                        "output": str(args.output),
                    }
                )
            )
            return 0

        if args.command == "validate":
            manifest = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
            existing_manifest = (
                json.loads(Path(args.existing_manifest).read_text(encoding="utf-8"))
                if args.existing_manifest and Path(args.existing_manifest).is_file()
                else None
            )
            existing_matrix = (
                json.loads(Path(args.existing_matrix).read_text(encoding="utf-8"))
                if args.existing_matrix and Path(args.existing_matrix).is_file()
                else None
            )
            errors = validate_release_manifest(
                manifest,
                existing_manifest=existing_manifest,
                existing_matrix=existing_matrix,
            )
            if errors:
                for err in errors:
                    print(f"ERROR: {err}", file=sys.stderr)
                return 1
            print(json.dumps({"status": "ok", "command": "validate", "manifest": str(args.manifest)}))
            return 0
    except (GovernanceError, ValueError, FileNotFoundError) as exc:
        code = getattr(exc, "code", "error")
        print(f"ERROR [{code}]: {exc}", file=sys.stderr)
        return 1

    return 1


if __name__ == "__main__":
    sys.exit(main())
