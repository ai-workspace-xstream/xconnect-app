#!/usr/bin/env python3
"""Verify cross-channel distribution consistency (GitHub Releases, site matrix, dl.svc.plus, cn-dl.svc.plus).

Never treats upload success or metadata alone as consistency: downloads actual published
artifacts and verifies streaming SHA-256 and byte size against canonical release-manifest.json.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import sys
import time
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlparse
from urllib.request import Request, urlopen

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from build_release_matrix import classify_artifact  # noqa: E402
from release_governance_spec import atomic_write_json, utc_now_iso  # noqa: E402
from release_manifest import _commits_compatible  # noqa: E402


class FetchError(Exception):
    def __init__(self, target: str, message: str, *, retryable: bool = False) -> None:
        super().__init__(message)
        self.target = target
        self.retryable = retryable


def _resolve_local_path(target: str) -> Path | None:
    parsed = urlparse(target)
    if parsed.scheme == "file":
        return Path(parsed.path)
    if parsed.scheme in {"", "local"} and not target.startswith(("http://", "https://")):
        return Path(target)
    return None


def _join_target(base: str, *parts: str) -> str:
    local = _resolve_local_path(base)
    if local is not None:
        joined = local
        for part in parts:
            joined = joined / part
        return str(joined)
    stripped = base.rstrip("/")
    encoded_parts = [quote(p.strip("/"), safe="/") for p in parts if p.strip("/")]
    return "/".join([stripped, *encoded_parts])


def fetch_bytes(target: str, *, timeout: float = 30.0, retries: int = 2, headers: dict[str, str] | None = None) -> bytes:
    local = _resolve_local_path(target)
    if local is not None:
        if not local.is_file():
            raise FetchError(target, f"Local file not found: {local}", retryable=False)
        return local.read_bytes()

    last_exc: Exception | None = None
    for attempt in range(retries + 1):
        try:
            req = Request(target, headers=headers or {"User-Agent": "xconnect-release-consistency-verifier/1.0"})
            with urlopen(req, timeout=timeout) as resp:
                return resp.read()
        except HTTPError as exc:
            retryable = 500 <= exc.code < 600 or exc.code == 429
            last_exc = FetchError(target, f"HTTP {exc.code} fetching {target}", retryable=retryable)
            if not retryable or attempt >= retries:
                raise last_exc from exc
        except (URLError, TimeoutError, OSError) as exc:
            last_exc = FetchError(target, f"Network error fetching {target}: {exc}", retryable=True)
            if attempt >= retries:
                raise last_exc from exc
        time.sleep(min(2.0 * (attempt + 1), 5.0))
    raise last_exc or FetchError(target, f"Failed to fetch {target}")


def stream_hash_and_size(
    target: str,
    *,
    timeout: float = 60.0,
    retries: int = 2,
    headers: dict[str, str] | None = None,
) -> tuple[str, int]:
    """Download target stream and compute (sha256_hex, size_bytes) without loading whole file into RAM."""
    local = _resolve_local_path(target)
    if local is not None:
        if not local.is_file():
            raise FetchError(target, f"Local file not found: {local}", retryable=False)
        digest = hashlib.sha256()
        total = 0
        with local.open("rb") as handle:
            for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(chunk)
                total += len(chunk)
        return digest.hexdigest(), total

    last_exc: Exception | None = None
    for attempt in range(retries + 1):
        try:
            req = Request(target, headers=headers or {"User-Agent": "xconnect-release-consistency-verifier/1.0"})
            digest = hashlib.sha256()
            total = 0
            with urlopen(req, timeout=timeout) as resp:
                while True:
                    chunk = resp.read(1024 * 1024)
                    if not chunk:
                        break
                    digest.update(chunk)
                    total += len(chunk)
            return digest.hexdigest(), total
        except HTTPError as exc:
            retryable = 500 <= exc.code < 600 or exc.code == 429
            last_exc = FetchError(target, f"HTTP {exc.code} downloading {target}", retryable=retryable)
            if not retryable or attempt >= retries:
                raise last_exc from exc
        except (URLError, TimeoutError, OSError) as exc:
            last_exc = FetchError(target, f"Network error downloading {target}: {exc}", retryable=True)
            if attempt >= retries:
                raise last_exc from exc
        time.sleep(min(2.0 * (attempt + 1), 5.0))
    raise last_exc or FetchError(target, f"Failed to download {target}")


def parse_sha256sums(text: str) -> dict[str, str]:
    result: dict[str, str] = {}
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        parts = stripped.split(None, 1)
        if len(parts) == 2:
            digest, filename = parts[0].strip().lower(), parts[1].strip().lstrip("*")
            result[filename] = digest
    return result


def _expected_artifacts_from_manifest(
    manifest: dict[str, Any],
    *,
    public_only: bool = False,
) -> dict[str, dict[str, Any]]:
    expected: dict[str, dict[str, Any]] = {}
    for art in manifest.get("artifacts") or []:
        if not isinstance(art, dict) or not art.get("name"):
            continue
        name = str(art["name"])
        if public_only and classify_artifact(name) is None:
            continue
        expected[name] = {
            "name": name,
            "sha256": str(art["sha256"]).lower(),
            "size": int(art["size"]),
            "channel": str(art.get("channel", "")),
            "platform": str(art.get("platform", "")),
        }
    return expected


def _verify_matrix_entry_against_manifest(
    *,
    source_label: str,
    entry: dict[str, Any],
    manifest: dict[str, Any],
    expected_public: dict[str, dict[str, Any]],
) -> list[str]:
    errors: list[str] = []
    exp_tag = str(manifest["releaseTag"])
    exp_ver = str(manifest["appVersion"])
    exp_build = str(manifest["buildNumber"])
    exp_commit = str(manifest["gitCommitSha"])

    if str(entry.get("tag", "")) != exp_tag:
        errors.append(f"{source_label}: matrix tag={entry.get('tag')} != manifest releaseTag={exp_tag}")
    if str(entry.get("version", "")) != exp_ver:
        errors.append(f"{source_label}: matrix version={entry.get('version')} != manifest appVersion={exp_ver}")
    if str(entry.get("buildNumber", "")) != exp_build:
        errors.append(
            f"{source_label}: matrix buildNumber={entry.get('buildNumber')} != manifest buildNumber={exp_build}"
        )
    entry_commit = str(entry.get("commitSha", ""))
    if entry_commit and not _commits_compatible(exp_commit, entry_commit):
        errors.append(f"{source_label}: matrix commitSha={entry_commit} != manifest gitCommitSha={exp_commit}")

    matrix_pkgs: dict[str, dict[str, Any]] = {}
    for plat in entry.get("platforms") or []:
        for pkg in plat.get("packages") or []:
            if isinstance(pkg, dict) and pkg.get("name"):
                matrix_pkgs[str(pkg["name"])] = pkg

    for name, exp in sorted(expected_public.items()):
        pkg = matrix_pkgs.get(name)
        if pkg is None:
            errors.append(f"{source_label}: matrix missing expected public artifact '{name}'")
            continue
        pkg_sha = str(pkg.get("sha256", "")).lower()
        pkg_size = int(pkg.get("size", -1))
        if pkg_sha != exp["sha256"]:
            errors.append(
                f"{source_label}: matrix sha256 mismatch for '{name}' (matrix={pkg_sha}, manifest={exp['sha256']})"
            )
        if pkg_size != exp["size"]:
            errors.append(
                f"{source_label}: matrix size mismatch for '{name}' (matrix={pkg_size}, manifest={exp['size']})"
            )

    for extra_name in sorted(set(matrix_pkgs) - set(expected_public)):
        errors.append(f"{source_label}: matrix lists unexpected artifact '{extra_name}' not in canonical manifest")

    return errors


def verify_mirror(
    *,
    name: str,
    base_url: str,
    manifest: dict[str, Any],
    timeout: float = 30.0,
    retries: int = 2,
    download_verify: bool = True,
    require_remote_manifest: bool = True,
) -> dict[str, Any]:
    tag = str(manifest["releaseTag"])
    channel = str(manifest["releaseChannel"])
    expected_public = _expected_artifacts_from_manifest(manifest, public_only=True)
    errors: list[str] = []
    downloaded_results: list[dict[str, Any]] = []

    # 1. Verify tag matrix.json
    tag_matrix_url = _join_target(base_url, tag, "matrix.json")
    try:
        tag_matrix = json.loads(fetch_bytes(tag_matrix_url, timeout=timeout, retries=retries).decode("utf-8"))
        errors.extend(
            _verify_matrix_entry_against_manifest(
                source_label=f"mirror[{name}]/tag-matrix",
                entry=tag_matrix,
                manifest=manifest,
                expected_public=expected_public,
            )
        )
    except Exception as exc:
        errors.append(f"mirror[{name}]: failed to load {tag_matrix_url}: {exc}")

    # 2. Verify SHA256SUMS.txt
    sums_url = _join_target(base_url, tag, "SHA256SUMS.txt")
    try:
        sums_map = parse_sha256sums(fetch_bytes(sums_url, timeout=timeout, retries=retries).decode("utf-8"))
        for art_name, exp in sorted(expected_public.items()):
            got = sums_map.get(art_name)
            if got is None:
                errors.append(f"mirror[{name}]: SHA256SUMS.txt missing '{art_name}'")
            elif got != exp["sha256"]:
                errors.append(
                    f"mirror[{name}]: SHA256SUMS.txt hash mismatch for '{art_name}' (mirror={got}, manifest={exp['sha256']})"
                )
    except Exception as exc:
        errors.append(f"mirror[{name}]: failed to load {sums_url}: {exc}")

    # 3. Verify remote release-manifest.json on mirror
    remote_manifest_url = _join_target(base_url, tag, "release-manifest.json")
    try:
        remote_manifest = json.loads(fetch_bytes(remote_manifest_url, timeout=timeout, retries=retries).decode("utf-8"))
        if str(remote_manifest.get("releaseTag")) != tag:
            errors.append(f"mirror[{name}]: remote release-manifest.json tag mismatch")
        if not _commits_compatible(str(manifest["gitCommitSha"]), str(remote_manifest.get("gitCommitSha", ""))):
            errors.append(
                f"mirror[{name}]: remote release-manifest.json commit mismatch "
                f"({remote_manifest.get('gitCommitSha')} != {manifest['gitCommitSha']})"
            )
        remote_arts = {str(a["name"]): str(a["sha256"]).lower() for a in remote_manifest.get("artifacts") or []}
        for art_name, exp in sorted(expected_public.items()):
            if remote_arts.get(art_name) != exp["sha256"]:
                errors.append(
                    f"mirror[{name}]: remote release-manifest.json hash mismatch for '{art_name}'"
                )
    except Exception as exc:
        if require_remote_manifest:
            errors.append(f"mirror[{name}]: failed to load {remote_manifest_url}: {exc}")

    # 4. Verify aggregated release-matrix.json channel pointer (for stable / latest)
    if channel in {"stable", "latest"}:
        agg_url = _join_target(base_url, "release-matrix.json")
        try:
            agg = json.loads(fetch_bytes(agg_url, timeout=timeout, retries=retries).decode("utf-8"))
            ch_entry = (agg.get("channels") or {}).get(channel)
            if not isinstance(ch_entry, dict):
                errors.append(f"mirror[{name}]: release-matrix.json missing channels.{channel}")
            else:
                errors.extend(
                    _verify_matrix_entry_against_manifest(
                        source_label=f"mirror[{name}]/release-matrix[{channel}]",
                        entry=ch_entry,
                        manifest=manifest,
                        expected_public=expected_public,
                    )
                )
        except Exception as exc:
            errors.append(f"mirror[{name}]: failed to load {agg_url}: {exc}")

    # 5. Download actual published artifact binaries and verify SHA-256 + size!
    if download_verify:
        for art_name, exp in sorted(expected_public.items()):
            art_url = _join_target(base_url, tag, art_name)
            try:
                actual_sha, actual_size = stream_hash_and_size(art_url, timeout=timeout, retries=retries)
                ok = actual_sha == exp["sha256"] and actual_size == exp["size"]
                if not ok:
                    errors.append(
                        f"mirror[{name}]: downloaded artifact '{art_name}' mismatch "
                        f"(actual={actual_sha}:{actual_size}, expected={exp['sha256']}:{exp['size']})"
                    )
                downloaded_results.append(
                    {
                        "name": art_name,
                        "url": art_url,
                        "actualSha256": actual_sha,
                        "expectedSha256": exp["sha256"],
                        "actualSize": actual_size,
                        "expectedSize": exp["size"],
                        "status": "passed" if ok else "failed",
                    }
                )
            except Exception as exc:
                errors.append(f"mirror[{name}]: failed to download '{art_name}' from {art_url}: {exc}")
                downloaded_results.append(
                    {
                        "name": art_name,
                        "url": art_url,
                        "status": "failed",
                        "error": str(exc),
                    }
                )

    return {
        "target": f"mirror:{name}",
        "baseUrl": base_url,
        "status": "passed" if not errors else "failed",
        "downloads": downloaded_results,
        "errors": errors,
    }


def verify_github_release(
    *,
    base_url: str,
    manifest: dict[str, Any],
    timeout: float = 30.0,
    retries: int = 2,
    download_verify: bool = True,
    require_remote_manifest: bool = True,
    github_token: str = "",
) -> dict[str, Any]:
    headers = {"User-Agent": "xconnect-release-consistency-verifier/1.0"}
    if github_token:
        headers["Authorization"] = f"Bearer {github_token}"

    expected_all = _expected_artifacts_from_manifest(manifest, public_only=False)
    # Only verify artifacts expected to be uploaded to GitHub Release (direct/sideload/public/store-attached)
    expected_github = {
        name: info
        for name, info in expected_all.items()
        if info["channel"] not in {"app-store", "testflight"} or classify_artifact(name) is not None
    }
    errors: list[str] = []
    downloaded_results: list[dict[str, Any]] = []

    if require_remote_manifest:
        rm_url = _join_target(base_url, "release-manifest.json")
        try:
            remote_manifest = json.loads(
                fetch_bytes(rm_url, timeout=timeout, retries=retries, headers=headers).decode("utf-8")
            )
            if str(remote_manifest.get("releaseTag")) != str(manifest["releaseTag"]):
                errors.append("github: remote release-manifest.json tag mismatch")
            if not _commits_compatible(str(manifest["gitCommitSha"]), str(remote_manifest.get("gitCommitSha", ""))):
                errors.append("github: remote release-manifest.json commit mismatch")
        except Exception as exc:
            errors.append(f"github: failed to load {rm_url}: {exc}")

    if download_verify:
        for art_name, exp in sorted(expected_github.items()):
            art_url = _join_target(base_url, art_name)
            try:
                actual_sha, actual_size = stream_hash_and_size(
                    art_url, timeout=timeout, retries=retries, headers=headers
                )
                ok = actual_sha == exp["sha256"] and actual_size == exp["size"]
                if not ok:
                    errors.append(
                        f"github: downloaded artifact '{art_name}' mismatch "
                        f"(actual={actual_sha}:{actual_size}, expected={exp['sha256']}:{exp['size']})"
                    )
                downloaded_results.append(
                    {
                        "name": art_name,
                        "url": art_url,
                        "actualSha256": actual_sha,
                        "expectedSha256": exp["sha256"],
                        "actualSize": actual_size,
                        "expectedSize": exp["size"],
                        "status": "passed" if ok else "failed",
                    }
                )
            except Exception as exc:
                errors.append(f"github: failed to download '{art_name}' from {art_url}: {exc}")
                downloaded_results.append(
                    {
                        "name": art_name,
                        "url": art_url,
                        "status": "failed",
                        "error": str(exc),
                    }
                )

    return {
        "target": "github-release",
        "baseUrl": base_url,
        "status": "passed" if not errors else "failed",
        "downloads": downloaded_results,
        "errors": errors,
    }


def verify_site_matrix(
    *,
    site_matrix_url: str,
    manifest: dict[str, Any],
    timeout: float = 30.0,
    retries: int = 2,
) -> dict[str, Any]:
    channel = str(manifest["releaseChannel"])
    expected_public = _expected_artifacts_from_manifest(manifest, public_only=True)
    errors: list[str] = []
    try:
        doc = json.loads(fetch_bytes(site_matrix_url, timeout=timeout, retries=retries).decode("utf-8"))
        if isinstance(doc.get("channels"), dict):
            ch_entry = doc["channels"].get(channel)
            if not isinstance(ch_entry, dict):
                errors.append(f"site-matrix: missing channels.{channel} in {site_matrix_url}")
            else:
                errors.extend(
                    _verify_matrix_entry_against_manifest(
                        source_label=f"site-matrix[{channel}]",
                        entry=ch_entry,
                        manifest=manifest,
                        expected_public=expected_public,
                    )
                )
        elif isinstance(doc.get("platforms"), list):
            errors.extend(
                _verify_matrix_entry_against_manifest(
                    source_label="site-matrix",
                    entry=doc,
                    manifest=manifest,
                    expected_public=expected_public,
                )
            )
        else:
            errors.append(f"site-matrix: unrecognized schema in {site_matrix_url}")
    except Exception as exc:
        errors.append(f"site-matrix: failed to load {site_matrix_url}: {exc}")

    return {
        "target": "site-matrix",
        "url": site_matrix_url,
        "status": "passed" if not errors else "failed",
        "errors": errors,
    }


def verify_distribution_consistency(
    *,
    manifest_path: Path,
    repo: str,
    tag: str,
    mirrors: list[tuple[str, str]],
    github_release_base: str = "",
    site_matrix_url: str = "",
    timeout: float = 30.0,
    retries: int = 2,
    download_verify: bool = True,
    require_remote_manifest: bool = True,
    github_token: str = "",
) -> dict[str, Any]:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if str(manifest.get("releaseTag", "")) != tag:
        raise ValueError(f"Manifest releaseTag '{manifest.get('releaseTag')}' != requested tag '{tag}'")

    checks: list[dict[str, Any]] = []
    all_errors: list[str] = []

    if github_release_base:
        gh_res = verify_github_release(
            base_url=github_release_base,
            manifest=manifest,
            timeout=timeout,
            retries=retries,
            download_verify=download_verify,
            require_remote_manifest=require_remote_manifest,
            github_token=github_token,
        )
        checks.append(gh_res)
        all_errors.extend(gh_res["errors"])

    if site_matrix_url:
        site_res = verify_site_matrix(
            site_matrix_url=site_matrix_url,
            manifest=manifest,
            timeout=timeout,
            retries=retries,
        )
        checks.append(site_res)
        all_errors.extend(site_res["errors"])

    for mirror_name, mirror_base in mirrors:
        m_res = verify_mirror(
            name=mirror_name,
            base_url=mirror_base,
            manifest=manifest,
            timeout=timeout,
            retries=retries,
            download_verify=download_verify,
            require_remote_manifest=require_remote_manifest,
        )
        checks.append(m_res)
        all_errors.extend(m_res["errors"])

    if not checks:
        all_errors.append("no_targets_configured: specify at least one --mirror, --github-release-base, or --site-matrix-url")

    # Cross-check downloaded hashes across all targets
    hashes_by_artifact: dict[str, dict[str, str]] = {}
    for chk in checks:
        target = chk["target"]
        for dl in chk.get("downloads") or []:
            if dl.get("actualSha256"):
                hashes_by_artifact.setdefault(dl["name"], {})[target] = dl["actualSha256"]

    for art_name, target_hashes in sorted(hashes_by_artifact.items()):
        unique_hashes = set(target_hashes.values())
        if len(unique_hashes) > 1:
            detail = ", ".join(f"{t}={h}" for t, h in sorted(target_hashes.items()))
            all_errors.append(f"cross_channel_hash_divergence: '{art_name}' differs across channels ({detail})")

    return {
        "schemaVersion": 1,
        "kind": "distribution_consistency_report",
        "verifiedAt": utc_now_iso(),
        "repo": repo,
        "releaseTag": tag,
        "gitCommitSha": manifest.get("gitCommitSha"),
        "downloadVerify": download_verify,
        "status": "passed" if not all_errors else "failed",
        "checks": checks,
        "errors": list(dict.fromkeys(all_errors)),
    }


def _parse_mirror_arg(raw: str) -> tuple[str, str]:
    if "=" not in raw:
        raise ValueError(f"Invalid --mirror '{raw}'; expected name=base_url_or_path")
    name, url = raw.split("=", 1)
    name, url = name.strip(), url.strip()
    if not name or not url:
        raise ValueError(f"Invalid --mirror '{raw}'; name and url must be non-empty")
    return name, url


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Verify cross-channel release distribution consistency.")
    parser.add_argument("--manifest", required=True, help="Path to canonical release-manifest.json.")
    parser.add_argument("--repo", default="ai-workspace-xstream/xconnect-app")
    parser.add_argument("--tag", required=True)
    parser.add_argument(
        "--mirror",
        action="append",
        default=[],
        help="Mirror target in name=base_url_or_dir format (e.g. global=https://dl.svc.plus/releases/xconnect).",
    )
    parser.add_argument(
        "--github-release-base",
        default="",
        help="GitHub release asset base URL or local dir (e.g. https://github.com/owner/repo/releases/download/<tag>).",
    )
    parser.add_argument(
        "--site-matrix-url",
        default="",
        help="Official download site release-matrix.json URL or local path.",
    )
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--retries", type=int, default=2)
    parser.add_argument("--no-download-verify", action="store_true", help="Skip downloading artifact binaries (NOT recommended).")
    parser.add_argument("--optional-remote-manifest", action="store_true", help="Do not fail if remote target lacks release-manifest.json.")
    parser.add_argument("--github-token", default="")
    parser.add_argument("--report-json", default="")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        mirrors = [_parse_mirror_arg(item) for item in args.mirror]
        report = verify_distribution_consistency(
            manifest_path=Path(args.manifest),
            repo=args.repo,
            tag=args.tag,
            mirrors=mirrors,
            github_release_base=args.github_release_base,
            site_matrix_url=args.site_matrix_url,
            timeout=args.timeout,
            retries=args.retries,
            download_verify=not args.no_download_verify,
            require_remote_manifest=not args.optional_remote_manifest,
            github_token=args.github_token,
        )
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    if args.report_json:
        atomic_write_json(Path(args.report_json), report)
    print(json.dumps(report, indent=2))
    if report["status"] != "passed":
        for err in report["errors"]:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
