#!/usr/bin/env python3
"""Build immutable tag matrix.json, SHA256SUMS.txt, and merged release-matrix.json."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import shutil
import sys
from typing import Any
from urllib.parse import quote

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from release_governance_spec import is_formal_release  # noqa: E402
from release_manifest import _commits_compatible, check_immutability  # noqa: E402


PLATFORM_ORDER: list[tuple[str, str, str, str]] = [
    ("macos", "macOS", "macOS", "arm64"),
    ("windows", "Windows", "Windows", "x64"),
    ("linux", "Linux", "Linux", "x64"),
    ("android", "Android", "Android", "universal"),
    ("ios", "iOS", "iOS", "arm64"),
]


@dataclass(frozen=True)
class PackageClassification:
    platform: str
    fmt: str
    arch: str
    primary: bool
    audience: str
    order: int


EXACT_CLASSIFICATIONS: dict[str, PackageClassification] = {
    "xconnect-macos-x64.dmg": PackageClassification("macos", "dmg", "x64", True, "end_user", 11),
    "xconnect.dmg": PackageClassification("macos", "dmg", "arm64", True, "end_user", 10),
    "xconnect-x86_64.dmg": PackageClassification("macos", "dmg", "x86_64", True, "end_user", 12),
    "xconnect-windows-portable.exe": PackageClassification("windows", "exe", "x64", True, "end_user", 5),
    "xconnect-windows.msi": PackageClassification("windows", "msi", "x64", True, "end_user", 10),
    "xconnect-windows.zip": PackageClassification("windows", "zip", "x64", False, "end_user", 20),
    "xconnect-linux-amd64.deb": PackageClassification("linux", "deb", "amd64", True, "end_user", 10),
    "xconnect-linux-x86_64.rpm": PackageClassification("linux", "rpm", "x86_64", False, "end_user", 30),
    "xconnect-linux-x64.tar.gz": PackageClassification("linux", "tar.gz", "x64", False, "end_user", 35),
    "app-release.apk": PackageClassification("android", "apk", "universal", True, "end_user", 10),
    "xconnect.ipa": PackageClassification("ios", "ipa", "arm64", False, "sideload", 10),
}

SNAPSHOT_DMG_RE = re.compile(r"^xconnect-latest-[0-9a-f]+(?:-x86_64)?\.dmg$", re.IGNORECASE)


def classify_artifact(name: str) -> PackageClassification | None:
    """Return classification for end-user/sideload artifacts, or None to exclude."""
    if name in EXACT_CLASSIFICATIONS:
        return EXACT_CLASSIFICATIONS[name]
    lower = name.lower()
    if lower.endswith(".aab") or lower == "xconnect.app.zip" or SNAPSHOT_DMG_RE.match(name):
        return None
    if lower.endswith(".dmg") and (
        lower.startswith("xconnect-latest-") or lower.startswith("xconnect-release-")
    ):
        return PackageClassification("macos", "dmg", "arm64", True, "end_user", 15)
    if lower.endswith(".dmg"):
        return PackageClassification("macos", "dmg", "universal", True, "end_user", 15)
    if lower.endswith(".msi"):
        return PackageClassification("windows", "msi", "x64", True, "end_user", 15)
    if lower.endswith(".deb"):
        return PackageClassification("linux", "deb", "amd64", True, "end_user", 15)
    if lower.endswith(".rpm"):
        return PackageClassification("linux", "rpm", "x86_64", False, "end_user", 35)
    if lower.endswith(".apk"):
        return PackageClassification("android", "apk", "universal", True, "end_user", 15)
    if lower.endswith(".ipa"):
        return PackageClassification("ios", "ipa", "arm64", False, "sideload", 15)
    return None


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--artifacts-dir", required=True)
    parser.add_argument("--output-dir", required=True)
    parser.add_argument("--repo", default="ai-workspace-xstream/xconnect-app")
    parser.add_argument("--product", default="xconnect")
    parser.add_argument("--tag", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build-number", default="0")
    parser.add_argument("--msi-version", default="")
    parser.add_argument("--channel", required=True)
    parser.add_argument("--commit-sha", default="")
    parser.add_argument("--published-at", default="")
    parser.add_argument("--workflow-run-url", default="")
    parser.add_argument("--existing-matrix", default="")
    parser.add_argument("--release-manifest", default="")
    parser.add_argument("--cn-synced", default="true")
    parser.add_argument("--global-synced", default="true")
    parser.add_argument("--history-limit", type=int, default=10)
    return parser.parse_args()


def to_bool(raw: str) -> bool:
    return raw.strip().lower() in {"1", "true", "yes", "on"}


def collect_artifacts(artifacts_dir: Path) -> list[Path]:
    found: dict[str, Path] = {}
    for file_path in sorted(p for p in artifacts_dir.rglob("*") if p.is_file()):
        found.setdefault(file_path.name, file_path)
    return [found[name] for name in sorted(found)]


def load_existing_matrix(path_str: str, product: str) -> dict[str, Any]:
    if path_str:
        path = Path(path_str)
        if path.is_file():
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
                if (
                    isinstance(data, dict)
                    and data.get("schemaVersion") == 1
                    and data.get("product") == product
                    and isinstance(data.get("channels"), dict)
                ):
                    return data
            except json.JSONDecodeError:
                pass
    return {
        "schemaVersion": 1,
        "product": product,
        "defaultChannel": "latest",
        "channels": {"stable": None, "latest": None},
        "history": [],
    }


def _resolve_release_manifest_path(args: argparse.Namespace, artifacts_dir: Path) -> Path | None:
    explicit = getattr(args, "release_manifest", "").strip()
    if explicit:
        path = Path(explicit)
        if not path.is_file():
            raise ValueError(f"Specified --release-manifest not found: {path}")
        return path
    candidate = artifacts_dir / "release-manifest.json"
    if candidate.is_file():
        return candidate
    return None


def build_release_matrix(args: argparse.Namespace) -> dict[str, Any]:
    artifacts_dir = Path(args.artifacts_dir)
    output_dir = Path(args.output_dir)
    prefix = f"/releases/{args.product}/{args.tag}"
    tag_dir = output_dir / "releases" / args.product / args.tag
    channels_dir = output_dir / "releases" / args.product / "channels"

    existing = load_existing_matrix(args.existing_matrix, args.product)
    manifest_path = _resolve_release_manifest_path(args, artifacts_dir)
    manifest_doc: dict[str, Any] | None = None
    manifest_artifacts_by_name: dict[str, dict[str, Any]] = {}
    if manifest_path is not None:
        manifest_doc = json.loads(manifest_path.read_text(encoding="utf-8"))
        if str(manifest_doc.get("releaseTag", "")) != args.tag:
            raise ValueError(
                f"release-manifest.json releaseTag '{manifest_doc.get('releaseTag')}' != --tag '{args.tag}'"
            )
        if str(manifest_doc.get("appVersion", "")) != args.version or str(manifest_doc.get("buildNumber", "")) != str(args.build_number):
            raise ValueError(
                f"release-manifest.json version {manifest_doc.get('appVersion')}+{manifest_doc.get('buildNumber')} "
                f"!= {args.version}+{args.build_number}"
            )
        if args.commit_sha and not _commits_compatible(str(manifest_doc.get("gitCommitSha", "")), args.commit_sha):
            raise ValueError(
                f"release-manifest.json gitCommitSha '{manifest_doc.get('gitCommitSha')}' != --commit-sha '{args.commit_sha}'"
            )
        for art in manifest_doc.get("artifacts") or []:
            if isinstance(art, dict) and art.get("name"):
                manifest_artifacts_by_name[str(art["name"])] = art

    published_at = args.published_at.strip() or datetime.now(timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ"
    )
    release_url = f"https://github.com/{args.repo}/releases/tag/{quote(args.tag)}"
    download_base = f"https://github.com/{args.repo}/releases/download/{quote(args.tag)}"

    staged_candidates: list[tuple[Path, PackageClassification, str, int]] = []
    for src in collect_artifacts(artifacts_dir):
        classification = classify_artifact(src.name)
        if classification is None:
            continue
        digest = sha256_file(src)
        size = src.stat().st_size
        if manifest_doc is not None:
            m_art = manifest_artifacts_by_name.get(src.name)
            if m_art is None:
                raise ValueError(f"Artifact '{src.name}' is missing from release-manifest.json")
            if str(m_art.get("sha256", "")).lower() != digest or int(m_art.get("size", -1)) != size:
                raise ValueError(
                    f"Artifact '{src.name}' hash/size ({digest}:{size}) differs from release-manifest.json "
                    f"({m_art.get('sha256')}:{m_art.get('size')})"
                )
        staged_candidates.append((src, classification, digest, size))

    # Enforce formal release immutability before writing any output files
    candidate_manifest_view = {
        "releaseTag": args.tag,
        "releaseChannel": args.channel,
        "formalRelease": is_formal_release(args.tag, args.channel),
        "gitCommitSha": (manifest_doc.get("gitCommitSha") if manifest_doc else args.commit_sha) or "",
        "appVersion": args.version,
        "buildNumber": str(args.build_number),
        "artifacts": [
            {"name": src.name, "sha256": digest, "size": size}
            for src, _, digest, size in staged_candidates
        ],
    }
    immutability_errors = check_immutability(candidate_manifest_view, existing_matrix=existing)
    if immutability_errors:
        raise ValueError("; ".join(immutability_errors))

    tag_dir.mkdir(parents=True, exist_ok=True)
    channels_dir.mkdir(parents=True, exist_ok=True)

    platform_packages: dict[str, list[tuple[int, dict[str, Any]]]] = {
        pid: [] for pid, *_ in PLATFORM_ORDER
    }
    checksum_lines: list[str] = []

    for src, classification, digest, size in staged_candidates:
        dest = tag_dir / src.name
        if src.resolve() != dest.resolve():
            shutil.copy2(src, dest)
        checksum_lines.append(f"{digest}  {src.name}")
        pkg = {
            "name": src.name,
            "format": classification.fmt,
            "arch": classification.arch,
            "path": f"{prefix}/{src.name}",
            "size": size,
            "sha256": digest,
            "primary": classification.primary,
            "audience": classification.audience,
            "githubUrl": f"{download_base}/{quote(src.name)}",
        }
        platform_packages[classification.platform].append((classification.order, pkg))

    if manifest_path is not None:
        dest_manifest = tag_dir / "release-manifest.json"
        if manifest_path.resolve() != dest_manifest.resolve():
            shutil.copy2(manifest_path, dest_manifest)

    (tag_dir / "SHA256SUMS.txt").write_text(
        "\n".join(checksum_lines) + ("\n" if checksum_lines else ""),
        encoding="utf-8",
    )

    platforms: list[dict[str, Any]] = []
    for pid, label, label_zh, default_arch in PLATFORM_ORDER:
        entries = [pkg for _, pkg in sorted(platform_packages[pid], key=lambda item: (item[0], item[1]["name"]))]
        platforms.append(
            {
                "id": pid,
                "label": label,
                "labelZh": label_zh,
                "arch": default_arch,
                "supportStatus": "supported" if entries else "unsupported",
                "packages": entries,
            }
        )

    entry: dict[str, Any] = {
        "tag": args.tag,
        "version": args.version,
        "buildNumber": str(args.build_number),
        "msiVersion": args.msi_version or args.version,
        "channel": args.channel,
        "commitSha": args.commit_sha,
        "publishedAt": published_at,
        "releaseUrl": release_url,
        "workflowRunUrl": args.workflow_run_url,
        "mirrors": {
            "cn": {"synced": to_bool(args.cn_synced)},
            "global": {"synced": to_bool(args.global_synced)},
        },
        "platforms": platforms,
    }
    if manifest_path is not None:
        entry["manifestPath"] = f"{prefix}/release-manifest.json"

    (tag_dir / "matrix.json").write_text(
        json.dumps(entry, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )

    channels = {
        "stable": existing.get("channels", {}).get("stable"),
        "latest": existing.get("channels", {}).get("latest"),
    }
    if args.channel == "stable":
        channels["stable"] = entry
        (channels_dir / "stable.json").write_text(
            json.dumps(entry, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
    elif args.channel == "latest":
        channels["latest"] = entry
        (channels_dir / "latest.json").write_text(
            json.dumps(entry, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )

    history_item: dict[str, Any] = {
        "tag": args.tag,
        "version": args.version,
        "buildNumber": str(args.build_number),
        "channel": args.channel,
        "commitSha": args.commit_sha,
        "publishedAt": published_at,
        "matrixPath": f"{prefix}/matrix.json",
    }
    if manifest_path is not None:
        history_item["manifestPath"] = f"{prefix}/release-manifest.json"
    prev_history = [
        item
        for item in (existing.get("history") or [])
        if isinstance(item, dict) and item.get("tag") and item.get("tag") != args.tag
    ]
    merged_history = [history_item, *prev_history][: max(1, args.history_limit)]

    aggregated = {
        "schemaVersion": 1,
        "product": args.product,
        "generatedAt": published_at,
        "defaultChannel": "stable" if channels.get("stable") else "latest",
        "channels": channels,
        "history": merged_history,
    }
    (output_dir / "releases" / args.product / "release-matrix.json").write_text(
        json.dumps(aggregated, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    return aggregated


def main() -> None:
    args = parse_args()
    try:
        build_release_matrix(args)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
