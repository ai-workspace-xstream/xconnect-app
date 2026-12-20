#!/usr/bin/env python3
"""Pre-sign & post-package CI provenance and payload verification gate."""

from __future__ import annotations

import argparse
import io
import json
import lzma
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
from typing import Any
import xml.etree.ElementTree as ET
import zipfile
import zlib

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from release_governance_spec import (  # noqa: E402
    ALLOWED_DIFF_PATTERNS,
    CANONICAL_CHANNELS,
    CANONICAL_FORMATS,
    CANONICAL_PLATFORMS,
    VARIANT_REGISTRY,
    atomic_write_json,
    compute_platform_version_map,
    is_forbidden_nested_payload,
    normalize_rel_path,
    path_matches_allowed_diffs,
    sha256_bytes,
    sha256_file,
    utc_now_iso,
)
from release_manifest import (  # noqa: E402
    GovernanceError,
    load_and_verify_bundle_manifest,
    validate_channel_for_variant,
    validate_release_manifest,
    validate_variant,
)

EXPECTED_IOS_BUNDLE_ID = "plus.svc.xconnect"
EXPECTED_IOS_EXTENSION_ID = "plus.svc.xconnect.PacketTunnel"
EXPECTED_MACOS_BUNDLE_ID = "plus.svc.xconnect"
EXPECTED_MACOS_EXTENSION_ID = "plus.svc.xconnect.PacketTunnel"
EXPECTED_ANDROID_PACKAGE = "plus.svc.xconnect"
EXPECTED_APP_GROUP = "group.plus.svc.xconnect"
EXPECTED_NE_ENTITLEMENT = "packet-tunnel-provider"
EXPECTED_MSI_UPGRADE_CODE = "D0F4C9A0-ED57-4F14-BB65-30B5CFC8CB0A"


def _normalize_android_path(rel_path: str) -> str:
    norm = normalize_rel_path(rel_path)
    if norm == "base/manifest/AndroidManifest.xml":
        return "AndroidManifest.xml"
    if norm.startswith("base/dex/"):
        return norm[len("base/dex/") :]
    if norm.startswith("base/root/"):
        return norm[len("base/root/") :]
    if norm.startswith("base/"):
        return norm[len("base/") :]
    return norm


def _strip_prefix(rel_path: str, prefixes: tuple[str, ...]) -> tuple[str, bool]:
    norm = normalize_rel_path(rel_path)
    for prefix in prefixes:
        if norm.startswith(prefix):
            return norm[len(prefix) :], True
    return norm, False


def _bundle_file_map(bundle: dict[str, Any], *, platform: str = "") -> dict[str, tuple[int, str]]:
    result: dict[str, tuple[int, str]] = {}
    for item in bundle.get("files", []):
        rel = normalize_rel_path(str(item["path"]))
        if platform == "android":
            rel = _normalize_android_path(rel)
        elif platform == "ios":
            rel, _ = _strip_prefix(
                rel,
                ("Payload/Runner.app/", "Products/Applications/Runner.app/", "Runner.app/"),
            )
        elif platform == "macos":
            rel, _ = _strip_prefix(
                rel,
                ("Products/Applications/xconnect.app/", "Products/Applications/XConnect.app/", "xconnect.app/", "XConnect.app/"),
            )
        result[rel] = (int(item["size"]), str(item["sha256"]).lower())
    return result


def compare_bundle_manifests(
    left: dict[str, Any],
    right: dict[str, Any],
    allowed_diffs: list[str] | None = None,
) -> list[str]:
    """Compare two upstream bundle manifests, allowing only registered diff classes."""
    diffs = list(allowed_diffs or [])
    for diff_class in diffs:
        if diff_class not in ALLOWED_DIFF_PATTERNS:
            return [f"unregistered_allowed_diff: '{diff_class}' is not registered"]

    errors: list[str] = []
    platform = str(left.get("platform", ""))
    if platform != str(right.get("platform", "")):
        errors.append(f"platform_mismatch: left={platform} right={right.get('platform')}")
        return errors

    left_map = _bundle_file_map(left, platform=platform)
    right_map = _bundle_file_map(right, platform=platform)

    all_paths = sorted(set(left_map) | set(right_map))
    for rel in all_paths:
        in_left = rel in left_map
        in_right = rel in right_map
        if in_left and not in_right:
            if not path_matches_allowed_diffs(rel, diffs):
                errors.append(f"unregistered_removed_file: '{rel}' present in left bundle but missing in right bundle")
        elif in_right and not in_left:
            if not path_matches_allowed_diffs(rel, diffs):
                errors.append(f"unregistered_added_file: '{rel}' added in right bundle without registered allowedDiff")
        else:
            l_size, l_sha = left_map[rel]
            r_size, r_sha = right_map[rel]
            if l_size != r_size or l_sha != r_sha:
                if not path_matches_allowed_diffs(rel, diffs):
                    errors.append(
                        f"unregistered_payload_diff: '{rel}' differs "
                        f"(left={l_sha}:{l_size}, right={r_sha}:{r_size})"
                    )
    return errors


WINDOWS_MSIX_VCLIBS_DLLS: frozenset[str] = frozenset(
    {
        "msvcp140.dll",
        "vcruntime140.dll",
        "vcruntime140_1.dll",
        "concrt140.dll",
        "msvcp140_1.dll",
        "msvcp140_2.dll",
        "msvcp140_atomic_wait.dll",
        "msvcp140_codecvt_ids.dll",
        "vccorlib140.dll",
        "vcruntime140_threads.dll",
    }
)


def _compare_packaged_files_against_bundle(
    *,
    packaged_files: dict[str, tuple[int, str]],
    upstream_files: dict[str, tuple[int, str]],
    platform: str,
    variant: str,
    allowed_diffs: list[str],
    allow_android_manifest_encoding_diff: bool = False,
    allow_msix_vclibs_refresh: bool = False,
    packaged_raw_map: dict[str, bytes] | None = None,
) -> list[str]:
    errors: list[str] = []
    spec = VARIANT_REGISTRY[variant]

    # 1. Forbidden nested archives inside packaged payload
    for rel in sorted(packaged_files):
        if is_forbidden_nested_payload(rel):
            errors.append(f"forbidden_nested_payload: packaged artifact contains nested archive '{rel}'")

    # 2. Portable launcher rename mapping (xconnect.exe -> xconnect_runtime.exe)
    effective_packaged = dict(packaged_files)
    if (
        platform == "windows"
        and "portable-launcher" in allowed_diffs
        and "xconnect_runtime.exe" in effective_packaged
        and "xconnect.exe" not in effective_packaged
    ):
        effective_packaged["xconnect.exe"] = effective_packaged.pop("xconnect_runtime.exe")

    # 3. Required core files must exist in packaged artifact AND match upstream bundle SHA-256
    for required in spec.required_core_files:
        if required not in effective_packaged:
            errors.append(f"missing_core_file: required core file '{required}' missing in packaged artifact")
            continue
        if required in upstream_files:
            up_size, up_sha = upstream_files[required]
            pk_size, pk_sha = effective_packaged[required]
            if up_size != pk_size or up_sha != pk_sha:
                if (
                    allow_android_manifest_encoding_diff
                    and required == "AndroidManifest.xml"
                    and "android-bundle-container" in allowed_diffs
                ):
                    continue
                if (
                    allow_msix_vclibs_refresh
                    and required in WINDOWS_MSIX_VCLIBS_DLLS
                    and "store-metadata" in allowed_diffs
                ):
                    raw_dll = (packaged_raw_map or {}).get(required, b"")
                    if pk_size <= 0 or (packaged_raw_map is not None and not raw_dll.startswith(b"MZ")):
                        errors.append(
                            f"invalid_msix_vclibs_dll: '{required}' refreshed by msix:create is empty or lacks PE/MZ header"
                        )
                    continue
                errors.append(
                    f"core_file_hash_mismatch: '{required}' differs from upstream bundle "
                    f"(upstream={up_sha}:{up_size}, packaged={pk_sha}:{pk_size})"
                )

    # 4. Every upstream bundle file must be present and identical unless explicitly allowed to differ
    for rel, (up_size, up_sha) in sorted(upstream_files.items()):
        if rel not in effective_packaged:
            if path_matches_allowed_diffs(rel, allowed_diffs):
                continue
            errors.append(f"missing_upstream_file: '{rel}' from upstream bundle missing in packaged artifact")
            continue
        pk_size, pk_sha = effective_packaged[rel]
        if up_size != pk_size or up_sha != pk_sha:
            if (
                allow_android_manifest_encoding_diff
                and rel == "AndroidManifest.xml"
                and "android-bundle-container" in allowed_diffs
            ):
                continue
            if (
                allow_msix_vclibs_refresh
                and rel in WINDOWS_MSIX_VCLIBS_DLLS
                and "store-metadata" in allowed_diffs
            ):
                continue
            if path_matches_allowed_diffs(rel, allowed_diffs):
                continue
            errors.append(
                f"unregistered_payload_diff: '{rel}' mutated during packaging "
                f"(upstream={up_sha}:{up_size}, packaged={pk_sha}:{pk_size})"
            )

    # 5. Every extra file in packaged artifact not in upstream bundle must be explicitly registered
    for rel in sorted(set(effective_packaged) - set(upstream_files)):
        if not path_matches_allowed_diffs(rel, allowed_diffs):
            errors.append(
                f"unregistered_extra_file: '{rel}' present in packaged artifact but not in upstream bundle "
                f"or allowedDiffs ({', '.join(allowed_diffs) or 'none'})"
            )
        elif (
            allow_msix_vclibs_refresh
            and rel in WINDOWS_MSIX_VCLIBS_DLLS
            and packaged_raw_map is not None
        ):
            raw_dll = packaged_raw_map.get(rel, b"")
            if not raw_dll or not raw_dll.startswith(b"MZ"):
                errors.append(
                    f"invalid_msix_vclibs_dll: companion VC++ DLL '{rel}' is empty or lacks PE/MZ header"
                )

    return errors


def _read_zip_contents(zip_path: Path) -> tuple[dict[str, bytes], dict[str, tuple[int, str]]]:
    raw_map: dict[str, bytes] = {}
    digest_map: dict[str, tuple[int, str]] = {}
    with zipfile.ZipFile(zip_path, "r") as zf:
        for info in zf.infolist():
            if info.is_dir() or stat.S_ISLNK(info.external_attr >> 16):
                continue
            rel = normalize_rel_path(info.filename)
            if not rel:
                continue
            data = zf.read(info)
            raw_map[rel] = data
            digest_map[rel] = (len(data), sha256_bytes(data))
    return raw_map, digest_map


def _read_tar_contents(tar_path: Path) -> tuple[dict[str, bytes], dict[str, tuple[int, str]]]:
    raw_map: dict[str, bytes] = {}
    digest_map: dict[str, tuple[int, str]] = {}
    with tarfile.open(tar_path, "r:*") as tf:
        for member in tf.getmembers():
            if not member.isfile():
                continue
            rel = normalize_rel_path(member.name)
            if not rel:
                continue
            extracted = tf.extractfile(member)
            data = extracted.read() if extracted is not None else b""
            raw_map[rel] = data
            digest_map[rel] = (len(data), sha256_bytes(data))
    return raw_map, digest_map


def _read_dir_contents(dir_path: Path) -> tuple[dict[str, bytes], dict[str, tuple[int, str]]]:
    raw_map: dict[str, bytes] = {}
    digest_map: dict[str, tuple[int, str]] = {}
    for file_path in sorted(p for p in dir_path.rglob("*") if p.is_file() and not p.is_symlink()):
        rel = normalize_rel_path(str(file_path.relative_to(dir_path)))
        data = file_path.read_bytes()
        raw_map[rel] = data
        digest_map[rel] = (len(data), sha256_bytes(data))
    return raw_map, digest_map


def _parse_ar_archive(data: bytes) -> dict[str, bytes]:
    """Pure Python parser for Unix ar archives (.deb outer container)."""
    if not data.startswith(b"!<arch>\n"):
        raise ValueError("Not a valid Unix ar archive (missing !<arch> header)")
    offset = 8
    members: dict[str, bytes] = {}
    total = len(data)
    while offset + 60 <= total:
        header = data[offset : offset + 60]
        offset += 60
        name = header[0:16].decode("ascii", errors="replace").strip().rstrip("/")
        size_str = header[48:58].decode("ascii", errors="replace").strip()
        if not size_str.isdigit():
            raise ValueError(f"Invalid ar member size '{size_str}' for member '{name}'")
        size = int(size_str)
        members[name] = data[offset : offset + size]
        offset += size
        if offset % 2 == 1:
            offset += 1
    return members


def _parse_deb_control(control_text: str) -> dict[str, str]:
    fields: dict[str, str] = {}
    for line in control_text.splitlines():
        if ":" in line and not line.startswith((" ", "\t")):
            key, value = line.split(":", 1)
            fields[key.strip()] = value.strip()
    return fields


def _open_tar_bytes(member_name: str, member_bytes: bytes) -> tarfile.TarFile:
    if member_name.endswith(".zst"):
        # Optional zstd fallback via system tar if Python doesn't ship zstandard
        raise ValueError("zstd-compressed deb member requires system zstd/tar")
    return tarfile.open(fileobj=io.BytesIO(member_bytes), mode="r:*")


def _extract_deb_contents(deb_path: Path) -> tuple[dict[str, str], dict[str, tuple[int, str]]]:
    ar_members = _parse_ar_archive(deb_path.read_bytes())
    control_name = next((n for n in ar_members if n.startswith("control.tar")), None)
    data_name = next((n for n in ar_members if n.startswith("data.tar")), None)
    if not control_name or not data_name:
        raise ValueError("DEB archive missing control.tar.* or data.tar.*")

    control_fields: dict[str, str] = {}
    with _open_tar_bytes(control_name, ar_members[control_name]) as tf:
        for member in tf.getmembers():
            if member.isfile() and PurePosixPath(normalize_rel_path(member.name)).name == "control":
                f = tf.extractfile(member)
                if f is not None:
                    control_fields = _parse_deb_control(f.read().decode("utf-8", errors="replace"))
                    break

    files: dict[str, tuple[int, str]] = {}
    with _open_tar_bytes(data_name, ar_members[data_name]) as tf:
        for member in tf.getmembers():
            if not member.isfile():
                continue
            rel = normalize_rel_path(member.name)
            f = tf.extractfile(member)
            data = f.read() if f is not None else b""
            if rel.startswith("opt/xconnect/"):
                mapped = rel[len("opt/xconnect/") :]
                files[mapped] = (len(data), sha256_bytes(data))
            else:
                files[rel] = (len(data), sha256_bytes(data))

    return control_fields, files


def _parse_rpm_header(rpm_bytes: bytes) -> tuple[dict[str, str], bytes]:
    """Pure Python RPM v3/v4 lead + signature + header parser returning metadata & compressed payload."""
    if len(rpm_bytes) < 96 or rpm_bytes[:4] != b"\xed\xab\xee\xdb":
        raise ValueError("Invalid RPM magic bytes")

    def read_header_section(buf: bytes, pos: int, align8: bool) -> tuple[dict[int, Any], int]:
        if pos + 16 > len(buf) or buf[pos : pos + 3] != b"\x8e\xad\xe8":
            raise ValueError(f"Invalid RPM header magic at offset {pos}")
        nindex, hsize = struct.unpack(">II", buf[pos + 8 : pos + 16])
        index_start = pos + 16
        store_start = index_start + nindex * 16
        store_end = store_start + hsize
        if store_end > len(buf):
            raise ValueError("Truncated RPM header")
        tags: dict[int, Any] = {}
        for i in range(nindex):
            entry_pos = index_start + i * 16
            tag, dtype, offset, count = struct.unpack(">IIII", buf[entry_pos : entry_pos + 16])
            val_pos = store_start + offset
            if dtype == 6:  # STRING
                end = buf.find(b"\x00", val_pos, store_end)
                if end == -1:
                    end = store_end
                tags[tag] = buf[val_pos:end].decode("utf-8", errors="replace")
            elif dtype == 8 and count >= 1:  # STRING_ARRAY
                end = buf.find(b"\x00", val_pos, store_end)
                if end == -1:
                    end = store_end
                tags[tag] = buf[val_pos:end].decode("utf-8", errors="replace")
        next_pos = store_end
        if align8 and (next_pos % 8 != 0):
            next_pos += 8 - (next_pos % 8)
        return tags, next_pos

    _, pos = read_header_section(rpm_bytes, 96, align8=True)
    header_tags, payload_pos = read_header_section(rpm_bytes, pos, align8=False)
    meta = {
        "name": str(header_tags.get(1000, "")),
        "version": str(header_tags.get(1001, "")),
        "release": str(header_tags.get(1002, "")),
        "arch": str(header_tags.get(1022, "")),
        "payloadCompressor": str(header_tags.get(1125, "gzip")),
    }
    return meta, rpm_bytes[payload_pos:]


def _parse_cpio_newc(cpio_bytes: bytes) -> dict[str, tuple[int, str]]:
    """Pure Python SVR4 newc CPIO reader (used inside RPM payloads)."""
    files: dict[str, tuple[int, str]] = {}
    pos = 0
    total = len(cpio_bytes)
    while pos + 110 <= total:
        magic = cpio_bytes[pos : pos + 6]
        if magic not in (b"070701", b"070702"):
            break
        mode = int(cpio_bytes[pos + 14 : pos + 22], 16)
        filesize = int(cpio_bytes[pos + 54 : pos + 62], 16)
        namesize = int(cpio_bytes[pos + 94 : pos + 102], 16)
        name_start = pos + 110
        name_end = name_start + namesize
        name = cpio_bytes[name_start:name_end].rstrip(b"\x00").decode("utf-8", errors="replace")
        data_start = (name_end + 3) & ~3
        data_end = data_start + filesize
        pos = (data_end + 3) & ~3
        if name == "TRAILER!!!":
            break
        is_regular = (mode & 0o170000) == 0o100000
        if is_regular:
            rel = normalize_rel_path(name)
            payload = cpio_bytes[data_start:data_end]
            if rel.startswith("opt/xconnect/"):
                rel = rel[len("opt/xconnect/") :]
            files[rel] = (len(payload), sha256_bytes(payload))
    return files


def _extract_rpm_contents(rpm_path: Path) -> tuple[dict[str, str], dict[str, tuple[int, str]]]:
    meta, payload_blob = _parse_rpm_header(rpm_path.read_bytes())
    compressor = meta.get("payloadCompressor", "gzip").lower()
    cpio_bytes = b""
    if payload_blob.startswith(b"\x1f\x8b") or compressor == "gzip":
        cpio_bytes = zlib.decompress(payload_blob, 16 + zlib.MAX_WBITS)
    elif payload_blob.startswith(b"\xfd7zXZ\x00") or compressor == "xz":
        cpio_bytes = lzma.decompress(payload_blob)
    elif payload_blob.startswith(b"070701"):
        cpio_bytes = payload_blob
    else:
        # Try rpm2cpio if installed for zstd or other compressors
        if shutil.which("rpm2cpio"):
            proc = subprocess.run(["rpm2cpio", str(rpm_path)], capture_output=True, check=False)
            if proc.returncode == 0:
                cpio_bytes = proc.stdout
    files = _parse_cpio_newc(cpio_bytes) if cpio_bytes else {}
    return meta, files


def _extract_embedded_zip_from_pe(blob: bytes) -> dict[str, tuple[int, str]] | None:
    """Locate and read a Go `//go:embed payload.zip` archive embedded inside a PE binary."""
    search_pos = 0
    blob_len = len(blob)
    while True:
        eocd_pos = blob.find(b"PK\x05\x06", search_pos)
        if eocd_pos == -1:
            return None
        search_pos = eocd_pos + 4
        if eocd_pos + 22 > blob_len:
            continue
        _, _, _, _, _, cd_size, cd_offset, comment_len = struct.unpack_from("<4sHHHHIIH", blob, eocd_pos)
        zip_end = eocd_pos + 22 + comment_len
        if zip_end > blob_len:
            continue
        # Compute exact start of embedded ZIP archive from EOCD central directory offset/size
        zip_start = eocd_pos - cd_size - cd_offset
        if zip_start < 0 or zip_start >= eocd_pos:
            continue
        if blob[zip_start : zip_start + 4] != b"PK\x03\x04":
            continue
        try:
            with zipfile.ZipFile(io.BytesIO(blob[zip_start:zip_end]), "r") as zf:
                files: dict[str, tuple[int, str]] = {}
                for info in zf.infolist():
                    if info.is_dir() or stat.S_ISLNK(info.external_attr >> 16):
                        continue
                    rel = normalize_rel_path(info.filename)
                    if not rel:
                        continue
                    data = zf.read(info)
                    files[rel] = (len(data), sha256_bytes(data))
                if files:
                    return files
        except zipfile.BadZipFile:
            continue


def _remap_appimage_files(
    extracted: dict[str, tuple[int, str]],
    upstream_files: dict[str, tuple[int, str]],
) -> dict[str, tuple[int, str]]:
    """Map AppDir paths back to upstream Linux bundle paths without losing linuxdeploy usr/lib/* matching."""
    mapped: dict[str, tuple[int, str]] = {}
    for rel, pair in extracted.items():
        if rel == "usr/bin/xconnect":
            mapped["xconnect"] = pair
        elif rel.startswith("usr/lib/"):
            candidate_lib = "lib/" + rel[len("usr/lib/") :]
            if candidate_lib in upstream_files:
                mapped[candidate_lib] = pair
            else:
                mapped[rel] = pair
        elif rel.startswith("usr/bin/data/"):
            mapped["data/" + rel[len("usr/bin/data/") :]] = pair
        else:
            mapped[rel] = pair
    return mapped


def _verify_windows_artifact(
    *,
    artifact: Path,
    fmt: str,
    channel: str,
    arch: str,
    variant: str,
    version_map: dict[str, Any],
    upstream_files: dict[str, tuple[int, str]],
    allowed_diffs: list[str],
) -> list[str]:
    errors: list[str] = []
    win_ver = version_map["windows"]

    if fmt == "zip":
        if not zipfile.is_zipfile(artifact):
            return [f"invalid_zip: '{artifact.name}' is not a valid ZIP archive"]
        _, files = _read_zip_contents(artifact)
        errors.extend(
            _compare_packaged_files_against_bundle(
                packaged_files=files,
                upstream_files=upstream_files,
                platform="windows",
                variant=variant,
                allowed_diffs=allowed_diffs,
            )
        )
        return errors

    if fmt == "msix":
        if not zipfile.is_zipfile(artifact):
            return [f"invalid_msix: '{artifact.name}' is not a valid MSIX/ZIP archive"]
        raw_map, files = _read_zip_contents(artifact)
        manifest_bytes = raw_map.get("AppxManifest.xml")
        if not manifest_bytes:
            return ["missing_appx_manifest: MSIX missing AppxManifest.xml"]
        try:
            root = ET.fromstring(manifest_bytes)
        except ET.ParseError as exc:
            return [f"invalid_appx_manifest: failed to parse AppxManifest.xml: {exc}"]

        identity = next((el for el in root.iter() if el.tag.endswith("}Identity") or el.tag == "Identity"), None)
        if identity is None:
            errors.append("missing_appx_identity: AppxManifest.xml missing Identity element")
        else:
            expected_msix_ver = (
                win_ver["msixStoreVersion"] if channel == "microsoft-store" else win_ver["msixLocalVersion"]
            )
            actual_ver = identity.attrib.get("Version", "")
            actual_arch = identity.attrib.get("ProcessorArchitecture", "")
            if actual_ver != expected_msix_ver:
                errors.append(
                    f"msix_version_mismatch: AppxManifest Version={actual_ver}, expected {expected_msix_ver}"
                )
            if actual_arch != arch:
                errors.append(f"msix_arch_mismatch: ProcessorArchitecture={actual_arch}, expected {arch}")

        capabilities: set[str] = set()
        for el in root.iter():
            local = el.tag.split("}", 1)[-1]
            if local in {"Capability", "DeviceCapability"} or local.endswith("Capability"):
                cap_name = el.attrib.get("Name", "")
                if cap_name:
                    capabilities.add(cap_name)
        for req_cap in ("internetClient", "runFullTrust"):
            if req_cap not in capabilities:
                errors.append(f"missing_msix_capability: AppxManifest missing required capability '{req_cap}'")

        if channel == "microsoft-store" and "AppxSignature.p7x" in files:
            errors.append("store_msix_must_be_unsigned: Microsoft Store MSIX contains AppxSignature.p7x")

        errors.extend(
            _compare_packaged_files_against_bundle(
                packaged_files=files,
                upstream_files=upstream_files,
                platform="windows",
                variant=variant,
                allowed_diffs=allowed_diffs,
                allow_msix_vclibs_refresh=True,
                packaged_raw_map=raw_map,
            )
        )
        return errors

    if fmt == "exe":
        # Portable single-file EXE either appends payload.zip (standard SFX zip) or embeds
        # payload.zip inside .rdata via Go `//go:embed payload.zip` (followed by PE/Go symtab).
        if zipfile.is_zipfile(artifact):
            _, files = _read_zip_contents(artifact)
            errors.extend(
                _compare_packaged_files_against_bundle(
                    packaged_files=files,
                    upstream_files=upstream_files,
                    platform="windows",
                    variant=variant,
                    allowed_diffs=allowed_diffs,
                )
            )
            return errors
        blob = artifact.read_bytes()
        if not blob.startswith(b"MZ"):
            return [f"invalid_exe: '{artifact.name}' lacks MZ/PE header and is not a valid SFX ZIP"]
        embedded_files = _extract_embedded_zip_from_pe(blob)
        if embedded_files is not None:
            errors.extend(
                _compare_packaged_files_against_bundle(
                    packaged_files=embedded_files,
                    upstream_files=upstream_files,
                    platform="windows",
                    variant=variant,
                    allowed_diffs=allowed_diffs,
                )
            )
            return errors
        return [f"uninspectable_portable_exe: '{artifact.name}' does not contain an inspectable embedded ZIP payload"]

    if fmt == "msi":
        blob = artifact.read_bytes()
        if not blob.startswith(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"):
            return [f"invalid_msi: '{artifact.name}' is not a valid OLE/MSI compound file"]
        expected_msi_ver = win_ver["msiVersion"]
        # Check ProductVersion and UpgradeCode presence in MSI metadata (ASCII or UTF-16LE)
        has_ver = (
            expected_msi_ver.encode("ascii") in blob
            or expected_msi_ver.encode("utf-16le") in blob
        )
        if not has_ver:
            errors.append(f"msi_version_mismatch: expected MSI ProductVersion '{expected_msi_ver}' not found in MSI")
        has_upgrade_code = (
            EXPECTED_MSI_UPGRADE_CODE.encode("ascii") in blob
            or EXPECTED_MSI_UPGRADE_CODE.encode("utf-16le") in blob
            or EXPECTED_MSI_UPGRADE_CODE.lower().encode("ascii") in blob
        )
        if not has_upgrade_code:
            errors.append(f"msi_upgrade_code_missing: expected UpgradeCode '{EXPECTED_MSI_UPGRADE_CODE}' not found")
        if b"xconnect-windows.zip" in blob or "xconnect-windows.zip".encode("utf-16le") in blob:
            errors.append("forbidden_nested_payload: MSI contains polluted xconnect-windows.zip reference")

        # If 7z is available and can list/extract embedded CAB files, check them too.
        if shutil.which("msiinfo"):
            proc = subprocess.run(["msiinfo", "export", str(artifact), "Property"], capture_output=True, text=True, check=False)
            if proc.returncode == 0 and f"ProductVersion\t{expected_msi_ver}" not in proc.stdout:
                errors.append(f"msi_property_version_mismatch: msiinfo Property table missing ProductVersion={expected_msi_ver}")
        return errors

    return [f"unsupported_windows_format: '{fmt}'"]


def _verify_apple_bundle_dict(
    *,
    raw_map: dict[str, bytes],
    files: dict[str, tuple[int, str]],
    platform: str,
    variant: str,
    version_map: dict[str, Any],
    upstream_files: dict[str, tuple[int, str]],
    allowed_diffs: list[str],
) -> list[str]:
    errors: list[str] = []
    if platform == "macos":
        prefixes = (
            "Products/Applications/xconnect.app/",
            "Products/Applications/XConnect.app/",
            "xconnect.app/",
            "XConnect.app/",
        )
        main_plist_key = "Contents/Info.plist"
        ext_plist_key = "Contents/PlugIns/PacketTunnel.appex/Contents/Info.plist"
        expected_main_id = EXPECTED_MACOS_BUNDLE_ID
        expected_ext_id = EXPECTED_MACOS_EXTENSION_ID
        ver_info = version_map["macos"]
    else:
        prefixes = ("Payload/Runner.app/", "Products/Applications/Runner.app/", "Runner.app/")
        main_plist_key = "Info.plist"
        ext_plist_key = "PlugIns/PacketTunnel.appex/Info.plist"
        expected_main_id = EXPECTED_IOS_BUNDLE_ID
        expected_ext_id = EXPECTED_IOS_EXTENSION_ID
        ver_info = version_map["ios"]

    norm_raw: dict[str, bytes] = {}
    norm_files: dict[str, tuple[int, str]] = {}
    for rel, pair in files.items():
        stripped, _ = _strip_prefix(rel, prefixes)
        norm_files[stripped] = pair
        if rel in raw_map:
            norm_raw[stripped] = raw_map[rel]

    for label, plist_key, expected_id, short_key, build_key in (
        ("main_app", main_plist_key, expected_main_id, "CFBundleShortVersionString", "CFBundleVersion"),
        ("packet_tunnel", ext_plist_key, expected_ext_id, "packetTunnelShortVersion", "packetTunnelBuildVersion"),
    ):
        plist_bytes = norm_raw.get(plist_key)
        if not plist_bytes:
            errors.append(f"missing_info_plist: {label} missing '{plist_key}'")
            continue
        try:
            plist = plistlib.loads(plist_bytes)
        except Exception as exc:
            errors.append(f"invalid_info_plist: failed to parse {plist_key}: {exc}")
            continue

        actual_short = str(plist.get("CFBundleShortVersionString", ""))
        actual_build = str(plist.get("CFBundleVersion", ""))
        actual_id = str(plist.get("CFBundleIdentifier", ""))
        if actual_short != str(ver_info[short_key]):
            errors.append(
                f"{label}_version_mismatch: CFBundleShortVersionString={actual_short}, expected {ver_info[short_key]}"
            )
        if actual_build != str(ver_info[build_key]):
            errors.append(
                f"{label}_build_mismatch: CFBundleVersion={actual_build}, expected {ver_info[build_key]}"
            )
        if actual_id != expected_id:
            errors.append(f"{label}_bundle_id_mismatch: CFBundleIdentifier={actual_id}, expected {expected_id}")

    # Check entitlements if present in archive/app
    for ent_key in (
        "archived-expanded-entitlements.xcent",
        "Contents/Resources/archived-expanded-entitlements.xcent",
        "PlugIns/PacketTunnel.appex/archived-expanded-entitlements.xcent",
    ):
        ent_bytes = norm_raw.get(ent_key)
        if ent_bytes:
            try:
                ent = plistlib.loads(ent_bytes)
                groups = ent.get("com.apple.security.application-groups") or []
                ne = ent.get("com.apple.developer.networking.networkextension") or []
                if EXPECTED_APP_GROUP not in groups:
                    errors.append(f"missing_entitlement: {ent_key} missing app group '{EXPECTED_APP_GROUP}'")
                if EXPECTED_NE_ENTITLEMENT not in ne:
                    errors.append(f"missing_entitlement: {ent_key} missing NE entitlement '{EXPECTED_NE_ENTITLEMENT}'")
            except Exception as exc:
                errors.append(f"invalid_entitlements: {ent_key}: {exc}")

    # Unsigned sideload variant must never claim app-store/testflight signing
    if variant == "ios-arm64-appstore" and not any(
        "_CodeSignature" in p or "embedded.mobileprovision" in p for p in norm_files
    ):
        errors.append("missing_appstore_signature: ios-arm64-appstore artifact lacks _CodeSignature / mobileprovision")

    # Mac App Store variant must never ship bundled runtime-tools/xconnect-mcp
    if platform == "macos" and variant.endswith("-appstore"):
        mcp_files = [p for p in norm_files if "runtime-tools/xconnect-mcp" in p]
        if mcp_files:
            errors.append(
                f"appstore_hygiene_violation: {variant} must not bundle runtime-tools/xconnect-mcp ({mcp_files[0]})"
            )

    errors.extend(
        _compare_packaged_files_against_bundle(
            packaged_files=norm_files,
            upstream_files=upstream_files,
            platform=platform,
            variant=variant,
            allowed_diffs=allowed_diffs,
        )
    )
    return errors


def _verify_macos_artifact(
    *,
    artifact: Path,
    fmt: str,
    variant: str,
    version_map: dict[str, Any],
    upstream_files: dict[str, tuple[int, str]],
    allowed_diffs: list[str],
) -> list[str]:
    if artifact.is_dir():
        raw_map, files = _read_dir_contents(artifact)
        return _verify_apple_bundle_dict(
            raw_map=raw_map,
            files=files,
            platform="macos",
            variant=variant,
            version_map=version_map,
            upstream_files=upstream_files,
            allowed_diffs=allowed_diffs,
        )

    if fmt in {"zip", "app.zip", "xcarchive"}:
        if not zipfile.is_zipfile(artifact):
            return [f"invalid_macos_zip: '{artifact.name}' is not a valid ZIP"]
        raw_map, files = _read_zip_contents(artifact)
        return _verify_apple_bundle_dict(
            raw_map=raw_map,
            files=files,
            platform="macos",
            variant=variant,
            version_map=version_map,
            upstream_files=upstream_files,
            allowed_diffs=allowed_diffs,
        )

    if fmt == "dmg":
        # On macOS, attach read-only with hdiutil when real DMG; otherwise verify UDIF koly trailer or zip/iso fallback
        if shutil.which("hdiutil"):
            with tempfile.TemporaryDirectory() as mount_dir:
                proc = subprocess.run(
                    ["hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount_dir, str(artifact)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if proc.returncode == 0:
                    try:
                        apps = list(Path(mount_dir).glob("*.app"))
                        if not apps:
                            return ["missing_app_in_dmg: mounted DMG contains no .app bundle"]
                        raw_map, files = _read_dir_contents(apps[0])
                        return _verify_apple_bundle_dict(
                            raw_map=raw_map,
                            files=files,
                            platform="macos",
                            variant=variant,
                            version_map=version_map,
                            upstream_files=upstream_files,
                            allowed_diffs=allowed_diffs,
                        )
                    finally:
                        subprocess.run(["hdiutil", "detach", mount_dir, "-quiet"], check=False)
        blob = artifact.read_bytes()
        if len(blob) >= 512 and blob[-512:-508] == b"koly":
            return []
        return [f"invalid_dmg: '{artifact.name}' is neither mountable nor a valid UDIF (koly) DMG image"]

    if fmt == "pkg":
        blob = artifact.read_bytes()
        if not blob.startswith(b"xar!"):
            return [f"invalid_pkg: '{artifact.name}' lacks XAR ('xar!') header"]
        if shutil.which("pkgutil"):
            with tempfile.TemporaryDirectory() as tmp:
                expanded = Path(tmp) / "expanded"
                proc = subprocess.run(["pkgutil", "--expand-full", str(artifact), str(expanded)], capture_output=True, text=True, check=False)
                if proc.returncode == 0:
                    apps = list(expanded.rglob("*.app"))
                    if apps:
                        raw_map, files = _read_dir_contents(apps[0])
                        return _verify_apple_bundle_dict(
                            raw_map=raw_map,
                            files=files,
                            platform="macos",
                            variant=variant,
                            version_map=version_map,
                            upstream_files=upstream_files,
                            allowed_diffs=allowed_diffs,
                        )
        return []

    return [f"unsupported_macos_format: '{fmt}'"]


def _verify_ios_artifact(
    *,
    artifact: Path,
    fmt: str,
    variant: str,
    version_map: dict[str, Any],
    upstream_files: dict[str, tuple[int, str]],
    allowed_diffs: list[str],
) -> list[str]:
    if artifact.is_dir():
        raw_map, files = _read_dir_contents(artifact)
        return _verify_apple_bundle_dict(
            raw_map=raw_map,
            files=files,
            platform="ios",
            variant=variant,
            version_map=version_map,
            upstream_files=upstream_files,
            allowed_diffs=allowed_diffs,
        )

    if fmt in {"ipa", "app.zip", "zip", "xcarchive"}:
        if not zipfile.is_zipfile(artifact):
            return [f"invalid_ios_archive: '{artifact.name}' is not a valid ZIP/IPA archive"]
        raw_map, files = _read_zip_contents(artifact)
        return _verify_apple_bundle_dict(
            raw_map=raw_map,
            files=files,
            platform="ios",
            variant=variant,
            version_map=version_map,
            upstream_files=upstream_files,
            allowed_diffs=allowed_diffs,
        )
    return [f"unsupported_ios_format: '{fmt}'"]


def _verify_linux_artifact(
    *,
    artifact: Path,
    fmt: str,
    arch: str,
    variant: str,
    version_map: dict[str, Any],
    upstream_files: dict[str, tuple[int, str]],
    allowed_diffs: list[str],
) -> list[str]:
    errors: list[str] = []
    linux_ver = version_map["linux"]

    if fmt == "zip":
        if not zipfile.is_zipfile(artifact):
            return [f"invalid_zip: '{artifact.name}' is not a valid ZIP"]
        _, files = _read_zip_contents(artifact)
        errors.extend(
            _compare_packaged_files_against_bundle(
                packaged_files=files,
                upstream_files=upstream_files,
                platform="linux",
                variant=variant,
                allowed_diffs=allowed_diffs,
            )
        )
        return errors

    if fmt == "tar.gz":
        if not tarfile.is_tarfile(artifact):
            return [f"invalid_tar_gz: '{artifact.name}' is not a valid tar.gz archive"]
        _, files = _read_tar_contents(artifact)
        errors.extend(
            _compare_packaged_files_against_bundle(
                packaged_files=files,
                upstream_files=upstream_files,
                platform="linux",
                variant=variant,
                allowed_diffs=allowed_diffs,
            )
        )
        return errors

    if fmt == "deb":
        try:
            control, files = _extract_deb_contents(artifact)
        except Exception as exc:
            return [f"invalid_deb: failed to inspect '{artifact.name}': {exc}"]
        expected_deb_ver = linux_ver["debVersion"]
        if control.get("Version") != expected_deb_ver:
            errors.append(f"deb_version_mismatch: control Version={control.get('Version')}, expected {expected_deb_ver}")
        expected_deb_arch = "amd64" if arch in {"x64", "amd64", "x86_64"} else arch
        if control.get("Architecture") != expected_deb_arch:
            errors.append(
                f"deb_arch_mismatch: control Architecture={control.get('Architecture')}, expected {expected_deb_arch}"
            )
        errors.extend(
            _compare_packaged_files_against_bundle(
                packaged_files=files,
                upstream_files=upstream_files,
                platform="linux",
                variant=variant,
                allowed_diffs=allowed_diffs,
            )
        )
        return errors

    if fmt == "rpm":
        try:
            meta, files = _extract_rpm_contents(artifact)
        except Exception as exc:
            return [f"invalid_rpm: failed to inspect '{artifact.name}': {exc}"]
        if meta.get("version") != linux_ver["rpmVersion"]:
            errors.append(f"rpm_version_mismatch: RPM version={meta.get('version')}, expected {linux_ver['rpmVersion']}")
        if meta.get("release") != linux_ver["rpmRelease"]:
            errors.append(f"rpm_release_mismatch: RPM release={meta.get('release')}, expected {linux_ver['rpmRelease']}")
        expected_rpm_arch = "x86_64" if arch in {"x64", "amd64", "x86_64"} else arch
        if meta.get("arch") and meta.get("arch") != expected_rpm_arch:
            errors.append(f"rpm_arch_mismatch: RPM arch={meta.get('arch')}, expected {expected_rpm_arch}")
        if files:
            errors.extend(
                _compare_packaged_files_against_bundle(
                    packaged_files=files,
                    upstream_files=upstream_files,
                    platform="linux",
                    variant=variant,
                    allowed_diffs=allowed_diffs,
                )
            )
        else:
            errors.append("uninspectable_rpm_payload: RPM contained no extractable CPIO payload")
        return errors

    if fmt == "appimage":
        blob = artifact.read_bytes()
        if not blob.startswith(b"\x7fELF"):
            return [f"invalid_appimage: '{artifact.name}' lacks ELF header"]
        # AppImage type 2 embeds a SquashFS image ("hsqs") after the ELF runtime
        if b"hsqs" not in blob:
            errors.append("invalid_appimage: SquashFS payload signature ('hsqs') not found")
        if shutil.which("unsquashfs"):
            sq_off = blob.find(b"hsqs")
            if sq_off != -1:
                with tempfile.TemporaryDirectory() as tmp:
                    sq_file = Path(tmp) / "payload.sqfs"
                    sq_file.write_bytes(blob[sq_off:])
                    out_dir = Path(tmp) / "root"
                    proc = subprocess.run(
                        ["unsquashfs", "-d", str(out_dir), str(sq_file)],
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    if proc.returncode == 0 and out_dir.is_dir():
                        _, extracted = _read_dir_contents(out_dir)
                        mapped = _remap_appimage_files(extracted, upstream_files)
                        errors.extend(
                            _compare_packaged_files_against_bundle(
                                packaged_files=mapped,
                                upstream_files=upstream_files,
                                platform="linux",
                                variant=variant,
                                allowed_diffs=allowed_diffs,
                            )
                        )
        return errors

    return [f"unsupported_linux_format: '{fmt}'"]


def _extract_strings_from_android_manifest(manifest_bytes: bytes) -> str:
    """Extract readable ASCII/UTF-8 and UTF-16LE strings from plain XML, AXML, or proto AndroidManifest.xml."""
    parts: list[str] = []
    # UTF-8 / ASCII runs
    for m in re.finditer(rb"[\x20-\x7e]{4,}", manifest_bytes):
        parts.append(m.group(0).decode("ascii", errors="ignore"))
    # UTF-16LE runs (used by Android binary AXML string pool)
    for m in re.finditer(rb"(?:[\x20-\x7e]\x00){4,}", manifest_bytes):
        parts.append(m.group(0).decode("utf-16le", errors="ignore"))
    return "\n".join(parts)


def _verify_android_artifact(
    *,
    artifact: Path,
    fmt: str,
    channel: str,
    variant: str,
    version_map: dict[str, Any],
    upstream_files: dict[str, tuple[int, str]],
    allowed_diffs: list[str],
) -> list[str]:
    if fmt not in {"aab", "apk"}:
        return [f"unsupported_android_format: '{fmt}'"]
    if not zipfile.is_zipfile(artifact):
        return [f"invalid_android_archive: '{artifact.name}' is not a valid ZIP/{fmt.upper()}"]

    errors: list[str] = []
    if fmt == "apk" and channel == "google-play":
        errors.append(
            "variant_spoofing: APK cannot claim channel='google-play'; Google Play uses AAB and re-signs delivered APKs"
        )

    raw_map, zip_files = _read_zip_contents(artifact)
    norm_files: dict[str, tuple[int, str]] = {}
    for rel, pair in zip_files.items():
        norm_files[_normalize_android_path(rel)] = pair

    # Check AndroidManifest.xml presence & required VPN service / package markers
    manifest_key = "base/manifest/AndroidManifest.xml" if fmt == "aab" else "AndroidManifest.xml"
    manifest_bytes = raw_map.get(manifest_key) or raw_map.get("AndroidManifest.xml")
    if not manifest_bytes:
        errors.append(f"missing_android_manifest: '{manifest_key}' missing in {fmt.upper()}")
    else:
        android_ver = version_map["android"]
        text_view = manifest_bytes.lstrip()
        if text_view.startswith(b"<"):
            # Plain XML manifest (e.g. unit tests or decoded manifest)
            try:
                root = ET.fromstring(manifest_bytes)
                pkg_name = root.attrib.get("package", "")
                if pkg_name != EXPECTED_ANDROID_PACKAGE:
                    errors.append(f"android_package_mismatch: package={pkg_name}, expected {EXPECTED_ANDROID_PACKAGE}")
                ver_name = next((v for k, v in root.attrib.items() if k.endswith("versionName")), "")
                ver_code = next((v for k, v in root.attrib.items() if k.endswith("versionCode")), "")
                if ver_name and ver_name != str(android_ver["versionName"]):
                    errors.append(
                        f"android_version_name_mismatch: versionName={ver_name}, expected {android_ver['versionName']}"
                    )
                if ver_code and str(ver_code) != str(android_ver["versionCode"]):
                    errors.append(
                        f"android_version_code_mismatch: versionCode={ver_code}, expected {android_ver['versionCode']}"
                    )
            except ET.ParseError as exc:
                errors.append(f"invalid_android_manifest: {exc}")
        extracted_text = _extract_strings_from_android_manifest(manifest_bytes)
        for token in (EXPECTED_ANDROID_PACKAGE, "XConnectPacketTunnelService", "BIND_VPN_SERVICE"):
            if token not in extracted_text:
                errors.append(f"android_manifest_missing_token: '{token}' not found in AndroidManifest.xml")
        if text_view.startswith(b"<"):
            if "systemExempted" not in extracted_text:
                errors.append("android_manifest_missing_token: 'systemExempted' not found in AndroidManifest.xml")
        else:
            # In compiled binary AXML / proto-XML, foregroundServiceType="systemExempted" compiles to
            # integer flag 0x400 while FOREGROUND_SERVICE_SYSTEM_EXEMPTED remains in the string pool.
            if (
                "systemExempted" not in extracted_text
                and "FOREGROUND_SERVICE_SYSTEM_EXEMPTED" not in extracted_text
            ):
                errors.append(
                    "android_manifest_missing_token: neither 'FOREGROUND_SERVICE_SYSTEM_EXEMPTED' nor 'systemExempted' found in AndroidManifest.xml"
                )

    # Optional aapt2 version/package check when installed for APK
    if fmt == "apk" and shutil.which("aapt2"):
        proc = subprocess.run(["aapt2", "dump", "badging", str(artifact)], capture_output=True, text=True, check=False)
        if proc.returncode == 0:
            android_ver = version_map["android"]
            if f"package: name='{EXPECTED_ANDROID_PACKAGE}'" not in proc.stdout:
                errors.append(f"aapt2_package_mismatch: expected {EXPECTED_ANDROID_PACKAGE}")
            if f"versionCode='{android_ver['versionCode']}'" not in proc.stdout:
                errors.append(f"aapt2_version_code_mismatch: expected {android_ver['versionCode']}")
            if f"versionName='{android_ver['versionName']}'" not in proc.stdout:
                errors.append(f"aapt2_version_name_mismatch: expected {android_ver['versionName']}")

    # Signing metadata check: accept v1 JAR signature (META-INF/*.RSA|EC|DSA) OR APK Sig Block 42 (v2/v3)
    has_jar_sig = any(
        re.match(r"^META-INF/.*\.(RSA|EC|DSA)$", rel, re.IGNORECASE) for rel in zip_files
    )
    has_v2_v3_sig = fmt == "apk" and b"APK Sig Block 42" in artifact.read_bytes()
    if variant == "android-universal-release" and not (has_jar_sig or has_v2_v3_sig):
        errors.append(
            f"missing_android_signature: release variant '{variant}' artifact '{artifact.name}' lacks v1 JAR or v2/v3 APK signature"
        )
    if variant == "android-universal-release":
        for rel, data in raw_map.items():
            if re.match(r"^META-INF/.*\.(RSA|EC|DSA)$", rel, re.IGNORECASE) and b"Android Debug" in data:
                errors.append(
                    f"debug_signature_on_release: release variant '{variant}' artifact '{artifact.name}' is signed with Android Debug cert"
                )

    errors.extend(
        _compare_packaged_files_against_bundle(
            packaged_files=norm_files,
            upstream_files=upstream_files,
            platform="android",
            variant=variant,
            allowed_diffs=allowed_diffs,
            allow_android_manifest_encoding_diff=True,
        )
    )
    return errors


def verify_single_artifact(
    *,
    artifact: Path,
    bundle: dict[str, Any],
    platform: str,
    arch: str,
    variant: str,
    channel: str,
    fmt: str,
    app_version: str,
    build_number: str,
    allowed_diffs: list[str] | None = None,
) -> list[str]:
    if not artifact.is_file() and not artifact.is_dir():
        return [f"missing_artifact: '{artifact}' not found"]

    errors: list[str] = []
    try:
        validate_variant(variant, platform, arch)
        validate_channel_for_variant(variant, channel)
    except GovernanceError as exc:
        return [f"{exc.code}: {exc.message}"]

    if (
        str(bundle.get("platform")) != platform
        or str(bundle.get("arch")) != arch
        or str(bundle.get("variant")) != variant
    ):
        return [
            f"variant_mismatch: bundle is {bundle.get('platform')}/{bundle.get('arch')}/{bundle.get('variant')}, "
            f"artifact claims {platform}/{arch}/{variant}"
        ]

    diffs = list(allowed_diffs or [])
    for diff_class in diffs:
        if diff_class not in ALLOWED_DIFF_PATTERNS:
            return [f"unregistered_allowed_diff: '{diff_class}' is not registered"]

    version_map = compute_platform_version_map(app_version, build_number)
    upstream_files = _bundle_file_map(bundle, platform=platform)

    if platform == "windows":
        errors.extend(
            _verify_windows_artifact(
                artifact=artifact,
                fmt=fmt,
                channel=channel,
                arch=arch,
                variant=variant,
                version_map=version_map,
                upstream_files=upstream_files,
                allowed_diffs=diffs,
            )
        )
    elif platform == "macos":
        errors.extend(
            _verify_macos_artifact(
                artifact=artifact,
                fmt=fmt,
                variant=variant,
                version_map=version_map,
                upstream_files=upstream_files,
                allowed_diffs=diffs,
            )
        )
    elif platform == "linux":
        errors.extend(
            _verify_linux_artifact(
                artifact=artifact,
                fmt=fmt,
                arch=arch,
                variant=variant,
                version_map=version_map,
                upstream_files=upstream_files,
                allowed_diffs=diffs,
            )
        )
    elif platform == "ios":
        errors.extend(
            _verify_ios_artifact(
                artifact=artifact,
                fmt=fmt,
                variant=variant,
                version_map=version_map,
                upstream_files=upstream_files,
                allowed_diffs=diffs,
            )
        )
    elif platform == "android":
        errors.extend(
            _verify_android_artifact(
                artifact=artifact,
                fmt=fmt,
                channel=channel,
                variant=variant,
                version_map=version_map,
                upstream_files=upstream_files,
                allowed_diffs=diffs,
            )
        )
    else:
        errors.append(f"invalid_platform: {platform}")

    return list(dict.fromkeys(errors))


def verify_release(
    *,
    manifest_path: Path,
    artifacts_dir: Path,
    existing_manifest_path: Path | None = None,
    existing_matrix_path: Path | None = None,
    update_manifest_status: bool = False,
) -> dict[str, Any]:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    existing_manifest = (
        json.loads(existing_manifest_path.read_text(encoding="utf-8"))
        if existing_manifest_path and existing_manifest_path.is_file()
        else None
    )
    existing_matrix = (
        json.loads(existing_matrix_path.read_text(encoding="utf-8"))
        if existing_matrix_path and existing_matrix_path.is_file()
        else None
    )

    manifest_errors = validate_release_manifest(
        manifest,
        existing_manifest=existing_manifest,
        existing_matrix=existing_matrix,
    )

    # Index files in artifacts_dir by filename
    disk_files: dict[str, Path] = {}
    if artifacts_dir.is_dir():
        for path in sorted(p for p in artifacts_dir.rglob("*") if p.is_file()):
            disk_files.setdefault(path.name, path)

    bundles_by_id = {str(b["bundleId"]): b for b in manifest.get("upstreamBundles") or []}
    artifact_reports: list[dict[str, Any]] = []
    artifact_errors_total: list[str] = []

    app_version = str(manifest.get("appVersion", ""))
    build_number = str(manifest.get("buildNumber", ""))

    for art in manifest.get("artifacts") or []:
        name = str(art.get("name", ""))
        art_errors: list[str] = []
        disk_path = disk_files.get(name)
        if disk_path is None:
            art_errors.append(f"missing_artifact_file: '{name}' listed in manifest not found in {artifacts_dir}")
        else:
            actual_sha = sha256_file(disk_path)
            actual_size = disk_path.stat().st_size
            if actual_sha != str(art.get("sha256", "")).lower():
                art_errors.append(
                    f"artifact_sha256_mismatch: '{name}' disk sha256={actual_sha} != manifest {art.get('sha256')}"
                )
            if actual_size != int(art.get("size", -1)):
                art_errors.append(
                    f"artifact_size_mismatch: '{name}' disk size={actual_size} != manifest {art.get('size')}"
                )
            bundle = bundles_by_id.get(str(art.get("upstreamBundleId", "")))
            if bundle is None:
                art_errors.append(f"missing_upstream_bundle: '{art.get('upstreamBundleId')}'")
            else:
                art_errors.extend(
                    verify_single_artifact(
                        artifact=disk_path,
                        bundle=bundle,
                        platform=str(art.get("platform", "")),
                        arch=str(art.get("arch", "")),
                        variant=str(art.get("variant", "")),
                        channel=str(art.get("channel", "")),
                        fmt=str(art.get("format", "")),
                        app_version=app_version,
                        build_number=build_number,
                        allowed_diffs=list(art.get("allowedDiffs") or []),
                    )
                )

        status = "passed" if not art_errors else "failed"
        if update_manifest_status:
            art["verificationStatus"] = status
        artifact_reports.append(
            {
                "name": name,
                "platform": art.get("platform"),
                "arch": art.get("arch"),
                "variant": art.get("variant"),
                "channel": art.get("channel"),
                "format": art.get("format"),
                "upstreamBundleId": art.get("upstreamBundleId"),
                "status": status,
                "errors": art_errors,
            }
        )
        for err in art_errors:
            artifact_errors_total.append(f"{name}: {err}")

    if update_manifest_status and not manifest_errors and not artifact_errors_total:
        atomic_write_json(manifest_path, manifest)

    all_errors = [*manifest_errors, *artifact_errors_total]
    return {
        "schemaVersion": 1,
        "kind": "provenance_verification_report",
        "verifiedAt": utc_now_iso(),
        "releaseTag": manifest.get("releaseTag"),
        "gitCommitSha": manifest.get("gitCommitSha"),
        "buildRunId": manifest.get("buildRunId"),
        "status": "passed" if not all_errors else "failed",
        "manifestErrors": manifest_errors,
        "artifacts": artifact_reports,
        "errors": all_errors,
    }


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Verify XConnect pre-sign & post-package release provenance.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_cmp = sub.add_parser("compare-bundles", help="Compare two upstream bundle payload manifests.")
    p_cmp.add_argument("--left", required=True)
    p_cmp.add_argument("--right", required=True)
    p_cmp.add_argument("--allowed-diff", action="append", default=[])

    p_art = sub.add_parser("verify-artifact", help="Verify a single packaged artifact against its upstream bundle.")
    p_art.add_argument("--artifact", required=True)
    p_art.add_argument("--bundle-manifest", required=True)
    p_art.add_argument("--platform", required=True, choices=CANONICAL_PLATFORMS)
    p_art.add_argument("--arch", required=True)
    p_art.add_argument("--variant", required=True)
    p_art.add_argument("--channel", required=True, choices=CANONICAL_CHANNELS)
    p_art.add_argument("--format", dest="fmt", required=True, choices=CANONICAL_FORMATS)
    p_art.add_argument("--app-version", default="")
    p_art.add_argument("--build-number", default="")
    p_art.add_argument("--allowed-diff", action="append", default=[])
    p_art.add_argument("--report-json", default="")

    p_rel = sub.add_parser("verify-release", help="Verify full release-manifest.json and all staged artifacts.")
    p_rel.add_argument("--manifest", required=True)
    p_rel.add_argument("--artifacts-dir", required=True)
    p_rel.add_argument("--existing-manifest", default="")
    p_rel.add_argument("--existing-matrix", default="")
    p_rel.add_argument("--report-json", default="")
    p_rel.add_argument("--update-manifest-status", action="store_true")

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    try:
        if args.command == "compare-bundles":
            left = load_and_verify_bundle_manifest(Path(args.left))
            right = load_and_verify_bundle_manifest(Path(args.right))
            errors = compare_bundle_manifests(left, right, allowed_diffs=args.allowed_diff)
            report = {
                "status": "passed" if not errors else "failed",
                "command": "compare-bundles",
                "leftBundleId": left["bundleId"],
                "rightBundleId": right["bundleId"],
                "errors": errors,
            }
            print(json.dumps(report, indent=2))
            if errors:
                for err in errors:
                    print(f"ERROR: {err}", file=sys.stderr)
                return 1
            return 0

        if args.command == "verify-artifact":
            bundle = load_and_verify_bundle_manifest(Path(args.bundle_manifest))
            app_ver = args.app_version or str(bundle["appVersion"])
            build_num = args.build_number or str(bundle["buildNumber"])
            errors = verify_single_artifact(
                artifact=Path(args.artifact),
                bundle=bundle,
                platform=args.platform,
                arch=args.arch,
                variant=args.variant,
                channel=args.channel,
                fmt=args.fmt,
                app_version=app_ver,
                build_number=build_num,
                allowed_diffs=args.allowed_diff,
            )
            report = {
                "status": "passed" if not errors else "failed",
                "command": "verify-artifact",
                "artifact": str(args.artifact),
                "bundleId": bundle["bundleId"],
                "errors": errors,
            }
            if args.report_json:
                atomic_write_json(Path(args.report_json), report)
            print(json.dumps(report, indent=2))
            if errors:
                for err in errors:
                    print(f"ERROR: {err}", file=sys.stderr)
                return 1
            return 0

        if args.command == "verify-release":
            report = verify_release(
                manifest_path=Path(args.manifest),
                artifacts_dir=Path(args.artifacts_dir),
                existing_manifest_path=Path(args.existing_manifest) if args.existing_manifest else None,
                existing_matrix_path=Path(args.existing_matrix) if args.existing_matrix else None,
                update_manifest_status=args.update_manifest_status,
            )
            if args.report_json:
                atomic_write_json(Path(args.report_json), report)
            print(json.dumps(report, indent=2))
            if report["status"] != "passed":
                for err in report["errors"]:
                    print(f"ERROR: {err}", file=sys.stderr)
                return 1
            return 0
    except (GovernanceError, ValueError, FileNotFoundError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    return 1


if __name__ == "__main__":
    sys.exit(main())
