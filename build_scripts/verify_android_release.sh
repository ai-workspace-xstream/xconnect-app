#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=./mobile_provenance_helper.sh
source "$ROOT_DIR/build_scripts/mobile_provenance_helper.sh"

APK_PATH="$ROOT_DIR/build/app/outputs/flutter-apk/app-release.apk"
AAB_PATH="$ROOT_DIR/build/app/outputs/bundle/release/app-release.aab"
TEST_APK_PATH=""
EXPECTED_PACKAGE="${ANDROID_APPLICATION_ID:-plus.svc.xconnect}"
EXPECTED_VERSION=""
EXPECTED_VERSION_CODE=""
EXPECTED_ABIS="${ANDROID_EXPECTED_ABIS:-arm64-v8a,armeabi-v7a,x86_64}"
VARIANT=""
ALLOW_DEBUG_SIGNING=0
SKIP_SIGNATURE_TOOLS=0
PAYLOAD_MANIFEST=""
REPORT_JSON=""
HAS_EXPLICIT_APK=0
HAS_EXPLICIT_AAB=0

usage() {
  cat <<'USAGE'
Usage:
  build_scripts/verify_android_release.sh [options]

Options:
  --apk <path>                  Path to release/direct APK (default: build/app/outputs/flutter-apk/app-release.apk)
  --aab <path>                  Path to Play App Bundle AAB (default: build/app/outputs/bundle/release/app-release.aab)
  --test-apk <path>             Optional bundletool-derived universal test APK to cross-verify
  --variant <id>                Declared variant (e.g. android-universal-release, android-universal-debug-verify)
  --expected-package <id>       Expected Android package/applicationId (default: plus.svc.xconnect)
  --expected-version <X.Y.Z>    Expected Android versionName (default: pubspec.yaml)
  --expected-version-code <N>   Expected Android versionCode (default: pubspec.yaml +BUILD)
  --expected-abis <csv>         Required ABIs (default: arm64-v8a,armeabi-v7a,x86_64)
  --allow-debug-signing         Allow Android Debug cert (ONLY for debug-verify variant; forbidden for release)
  --skip-signature-tools        Skip external apksigner/jarsigner CLI checks (for synthetic structural unit tests)
  --payload-manifest <path>     Optional pre-sign payload manifest JSON to cross-check
  --report-json <path>          Optional JSON verification report output path
  -h, --help                    Show this help

Verifies:
  1. Required ABIs (arm64-v8a, armeabi-v7a, x86_64) & core native .so files
     (libgo_native_bridge.so, libpacket_tunnel_jni.so, libflutter.so, libapp.so, libsqlite3.so)
  2. Byte-for-byte SHA-256 identity of native .so files & flutter_assets across AAB, APK, and test APK
  3. Package ID, versionName, versionCode, BIND_VPN_SERVICE, FOREGROUND_SERVICE_SYSTEM_EXEMPTED,
     and XConnectPacketTunnelService foregroundServiceType="systemExempted" (0x400)
  4. Signing certificate validity (rejecting Android Debug cert on release variants)
  5. Variant & provenance sidecar guardrails (prohibiting treating local/bundletool APK as Play-delivered)
USAGE
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apk) APK_PATH="${2:-}"; HAS_EXPLICIT_APK=1; shift 2 ;;
    --aab) AAB_PATH="${2:-}"; HAS_EXPLICIT_AAB=1; shift 2 ;;
    --test-apk) TEST_APK_PATH="${2:-}"; shift 2 ;;
    --variant) VARIANT="${2:-}"; shift 2 ;;
    --expected-package) EXPECTED_PACKAGE="${2:-}"; shift 2 ;;
    --expected-version) EXPECTED_VERSION="${2:-}"; shift 2 ;;
    --expected-version-code) EXPECTED_VERSION_CODE="${2:-}"; shift 2 ;;
    --expected-abis) EXPECTED_ABIS="${2:-}"; shift 2 ;;
    --allow-debug-signing) ALLOW_DEBUG_SIGNING=1; shift ;;
    --skip-signature-tools) SKIP_SIGNATURE_TOOLS=1; shift ;;
    --payload-manifest) PAYLOAD_MANIFEST="${2:-}"; shift 2 ;;
    --report-json) REPORT_JSON="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

xconnect_parse_pubspec_version "$ROOT_DIR"
EXPECTED_VERSION="${EXPECTED_VERSION:-$XCONNECT_PUBSPEC_APP_VERSION}"
EXPECTED_VERSION_CODE="${EXPECTED_VERSION_CODE:-$XCONNECT_PUBSPEC_BUILD_NUMBER}"

if [[ "$HAS_EXPLICIT_AAB" == "1" && "$HAS_EXPLICIT_APK" == "0" && ! -f "$APK_PATH" ]]; then
  APK_PATH=""
fi

if [[ -z "$VARIANT" ]]; then
  if [[ "$ALLOW_DEBUG_SIGNING" == "1" ]]; then
    VARIANT="android-universal-debug-verify"
  else
    VARIANT="android-universal-release"
  fi
fi

if [[ "$VARIANT" == "android-universal-release" && "$ALLOW_DEBUG_SIGNING" == "1" ]]; then
  fail "Variant 'android-universal-release' strictly forbids --allow-debug-signing."
fi

[[ -n "$AAB_PATH" && -f "$AAB_PATH" ]] || fail "Release App Bundle not found: ${AAB_PATH:-<unset>}"
if [[ -n "$APK_PATH" ]]; then
  [[ -f "$APK_PATH" ]] || fail "Release APK not found: $APK_PATH"
fi
if [[ -n "$TEST_APK_PATH" ]]; then
  [[ -f "$TEST_APK_PATH" ]] || fail "Test APK not found: $TEST_APK_PATH"
fi

ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
if [[ -z "$ANDROID_SDK_ROOT" && -f "$ROOT_DIR/android/local.properties" ]]; then
  ANDROID_SDK_ROOT="$(sed -n 's/^sdk.dir=//p' "$ROOT_DIR/android/local.properties" | head -n 1 | tr -d '\r')"
fi

APKSIGNER=""
AAPT2=""
if [[ -n "$ANDROID_SDK_ROOT" && -d "$ANDROID_SDK_ROOT/build-tools" ]]; then
  APKSIGNER="$(find "$ANDROID_SDK_ROOT/build-tools" -type f -name apksigner 2>/dev/null | sort -V | tail -n 1 || true)"
  AAPT2="$(find "$ANDROID_SDK_ROOT/build-tools" -type f -name aapt2 2>/dev/null | sort -V | tail -n 1 || true)"
fi
if [[ -z "$APKSIGNER" ]]; then
  APKSIGNER="$(command -v apksigner || true)"
fi
if [[ -z "$AAPT2" ]]; then
  AAPT2="$(command -v aapt2 || true)"
fi
JARSIGNER="$(command -v jarsigner || true)"

APK_SIGNER_OUTPUT=""
AAB_SIGNER_OUTPUT=""
TEST_APK_SIGNER_OUTPUT=""

if [[ "$SKIP_SIGNATURE_TOOLS" != "1" ]]; then
  if [[ -n "$APK_PATH" ]]; then
    [[ -n "$APKSIGNER" ]] || fail "apksigner was not found; set ANDROID_SDK_ROOT or install Android build-tools."
    APK_SIGNER_OUTPUT="$("$APKSIGNER" verify --verbose --print-certs "$APK_PATH" 2>&1)"
    if [[ "$ALLOW_DEBUG_SIGNING" != "1" ]] && grep -qi 'Android Debug' <<<"$APK_SIGNER_OUTPUT"; then
      fail "Release APK is signed with the Android debug certificate; it cannot be distributed as release."
    fi
  fi

  if [[ -n "$TEST_APK_PATH" ]]; then
    [[ -n "$APKSIGNER" ]] || fail "apksigner was not found; set ANDROID_SDK_ROOT or install Android build-tools."
    TEST_APK_SIGNER_OUTPUT="$("$APKSIGNER" verify --verbose --print-certs "$TEST_APK_PATH" 2>&1)"
    if [[ "$ALLOW_DEBUG_SIGNING" != "1" ]] && grep -qi 'Android Debug' <<<"$TEST_APK_SIGNER_OUTPUT"; then
      fail "Universal test APK is signed with the Android debug certificate under release variant '$VARIANT'."
    fi
  fi

  [[ -n "$JARSIGNER" ]] || fail "jarsigner was not found in JAVA_HOME/PATH."
  AAB_SIGNER_OUTPUT="$("$JARSIGNER" -verify -verbose:certs "$AAB_PATH" 2>&1)"
  # Support multiple locales for verification success message
  if ! grep -qE 'jar verified|jar 已验证' <<<"$AAB_SIGNER_OUTPUT"; then
    fail "Release App Bundle failed jarsigner verification."
  fi
  if [[ "$ALLOW_DEBUG_SIGNING" != "1" ]] && grep -qi 'Android Debug' <<<"$AAB_SIGNER_OUTPUT"; then
    fail "Release App Bundle is signed with the Android debug certificate; it cannot be uploaded to Google Play."
  fi
fi

python3 - \
  "$AAB_PATH" "$APK_PATH" "$TEST_APK_PATH" "$VARIANT" \
  "$EXPECTED_PACKAGE" "$EXPECTED_VERSION" "$EXPECTED_VERSION_CODE" "$EXPECTED_ABIS" \
  "$ALLOW_DEBUG_SIGNING" "$AAPT2" "$PAYLOAD_MANIFEST" "$REPORT_JSON" \
  "$APK_SIGNER_OUTPUT" "$AAB_SIGNER_OUTPUT" "$TEST_APK_SIGNER_OUTPUT" <<'PY'
import hashlib
import json
import pathlib
import re
import struct
import subprocess
import sys
import zipfile

(
    aab_path_s,
    apk_path_s,
    test_apk_path_s,
    variant,
    expected_package,
    expected_version,
    expected_version_code_s,
    expected_abis_csv,
    allow_debug_s,
    aapt2_bin,
    payload_manifest_s,
    report_json_s,
    apk_signer_out,
    aab_signer_out,
    test_apk_signer_out,
) = sys.argv[1:]

expected_version_code = int(expected_version_code_s)
expected_abis = [a.strip() for a in expected_abis_csv.split(",") if a.strip()]
allow_debug = allow_debug_s == "1"

REQUIRED_NATIVE_LIBS = [
    "libgo_native_bridge.so",
    "libpacket_tunnel_jni.so",
    "libflutter.so",
    "libapp.so",
    "libsqlite3.so",
]
REQUIRED_SERVICE = "XConnectPacketTunnelService"
REQUIRED_BIND_VPN = "android.permission.BIND_VPN_SERVICE"
REQUIRED_FGS_PERM = "android.permission.FOREGROUND_SERVICE_SYSTEM_EXEMPTED"
FGS_SYSTEM_EXEMPTED_BIT = 0x00000400  # 1024

errors: list[str] = []
warnings: list[str] = []


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def extract_cert_sha256(text: str) -> list[str]:
    found = re.findall(r"SHA-256 digest:\s*([0-9a-fA-F:]+)", text)
    if not found:
        found = re.findall(r"SHA256:\s*([0-9a-fA-F:]+)", text)
    return sorted({f.replace(":", "").lower() for f in found})


def parse_axml_strings_and_attrs(data: bytes) -> dict:
    """Minimal pure-Python parser for compiled Android Binary XML (AXML) manifest."""
    if len(data) < 8:
        return {"ok": False, "error": "AXML too short"}
    chunk_type, header_size, total_size = struct.unpack_from("<HHI", data, 0)
    if chunk_type != 0x0003:
        return {"ok": False, "error": f"Not AXML (chunk_type=0x{chunk_type:04x})"}

    strings: list[str] = []
    manifest_attrs: dict[str, object] = {}
    service_attrs: list[dict[str, object]] = []
    uses_permissions: list[str] = []

    offset = header_size
    while offset + 8 <= len(data):
        c_type, c_hdr, c_size = struct.unpack_from("<HHI", data, offset)
        if c_size < 8 or offset + c_size > len(data):
            break
        if c_type == 0x0001:  # RES_STRING_POOL_TYPE
            str_count, _, flags, strings_start, _ = struct.unpack_from("<IIIII", data, offset + 8)
            is_utf8 = bool(flags & (1 << 8))
            offsets_base = offset + c_hdr
            pool_base = offset + strings_start
            for idx in range(str_count):
                s_rel = struct.unpack_from("<I", data, offsets_base + idx * 4)[0]
                pos = pool_base + s_rel
                if is_utf8:
                    # UTF-8 length encoded as 1 or 2 bytes (char len, then byte len)
                    b0 = data[pos]
                    pos += 2 if (b0 & 0x80) else 1
                    b1 = data[pos]
                    if b1 & 0x80:
                        byte_len = ((b1 & 0x7F) << 8) | data[pos + 1]
                        pos += 2
                    else:
                        byte_len = b1
                        pos += 1
                    s_val = data[pos : pos + byte_len].decode("utf-8", errors="replace")
                else:
                    u0 = struct.unpack_from("<H", data, pos)[0]
                    if u0 & 0x8000:
                        u1 = struct.unpack_from("<H", data, pos + 2)[0]
                        char_len = ((u0 & 0x7FFF) << 16) | u1
                        pos += 4
                    else:
                        char_len = u0
                        pos += 2
                    s_val = data[pos : pos + char_len * 2].decode("utf-16le", errors="replace")
                strings.append(s_val)
        elif c_type == 0x0102:  # RES_XML_START_ELEMENT_TYPE
            _, name_idx, attr_start, attr_size, attr_count = struct.unpack_from("<iiHHH", data, offset + 16)
            tag_name = strings[name_idx] if 0 <= name_idx < len(strings) else ""
            attrs: dict[str, object] = {}
            a_off = offset + c_hdr + attr_start
            for _ in range(attr_count):
                if a_off + attr_size > offset + c_size:
                    break
                _, a_name_idx, raw_val_idx, _, _, val_type, val_data = struct.unpack_from("<iiiHBBI", data, a_off)
                a_name = strings[a_name_idx] if 0 <= a_name_idx < len(strings) else ""
                if raw_val_idx >= 0 and raw_val_idx < len(strings):
                    attrs[a_name] = strings[raw_val_idx]
                elif val_type == 0x03 and 0 <= val_data < len(strings):
                    attrs[a_name] = strings[val_data]
                else:
                    attrs[a_name] = val_data
                a_off += attr_size
            if tag_name == "manifest":
                manifest_attrs = attrs
            elif tag_name == "uses-permission":
                perm = attrs.get("name")
                if isinstance(perm, str):
                    uses_permissions.append(perm)
            elif tag_name == "service":
                service_attrs.append(attrs)
        offset += c_size

    return {
        "ok": True,
        "manifest": manifest_attrs,
        "usesPermissions": uses_permissions,
        "services": service_attrs,
    }


def read_varint(buf: bytes, pos: int) -> tuple[int, int]:
    shift = 0
    result = 0
    while pos < len(buf):
        b = buf[pos]
        pos += 1
        result |= (b & 0x7F) << shift
        if not (b & 0x80):
            return result, pos
        shift += 7
    return result, pos


def iter_proto_fields(buf: bytes):
    pos = 0
    while pos < len(buf):
        tag, pos = read_varint(buf, pos)
        field_num = tag >> 3
        wire_type = tag & 0x07
        if wire_type == 0:
            val, pos = read_varint(buf, pos)
            yield field_num, wire_type, val
        elif wire_type == 2:
            length, pos = read_varint(buf, pos)
            val = buf[pos : pos + length]
            pos += length
            yield field_num, wire_type, val
        elif wire_type == 5:
            val = struct.unpack_from("<I", buf, pos)[0]
            pos += 4
            yield field_num, wire_type, val
        elif wire_type == 1:
            val = struct.unpack_from("<Q", buf, pos)[0]
            pos += 8
            yield field_num, wire_type, val
        else:
            break


def parse_proto_xml_node(buf: bytes) -> dict | None:
    """Parse Android aapt.pb.XmlNode (used in AAB base/manifest/AndroidManifest.xml)."""
    for fnum, wtype, val in iter_proto_fields(buf):
        if fnum == 1 and wtype == 2:  # XmlElement element = 1
            elem = {"name": "", "attrs": {}, "children": []}
            for ef, ew, ev in iter_proto_fields(val):
                if ef == 3 and ew == 2:  # string name = 3
                    elem["name"] = ev.decode("utf-8", errors="replace")
                elif ef == 4 and ew == 2:  # repeated XmlAttribute attribute = 4
                    a_name = ""
                    a_val_str = None
                    a_prim_int = None
                    for af, aw, av in iter_proto_fields(ev):
                        if af == 2 and aw == 2:  # name
                            a_name = av.decode("utf-8", errors="replace")
                        elif af == 3 and aw == 2:  # value
                            a_val_str = av.decode("utf-8", errors="replace")
                        elif af == 6 and aw == 2:  # Item compiled_item = 6
                            for ifn, iw, iv in iter_proto_fields(av):
                                if ifn == 6 and iw == 2:  # Primitive prim = 6
                                    for pf, pw, pv in iter_proto_fields(iv):
                                        if pf in (10, 11, 12) and pw == 0:  # int/hex/bool values
                                            a_prim_int = pv
                    if a_name:
                        if a_val_str is not None and a_val_str != "":
                            elem["attrs"][a_name] = a_val_str
                        elif a_prim_int is not None:
                            elem["attrs"][a_name] = a_prim_int
                elif ef == 5 and ew == 2:  # repeated XmlNode child = 5
                    child = parse_proto_xml_node(ev)
                    if child is not None:
                        elem["children"].append(child)
            return elem
    return None


def flatten_proto_manifest(root_elem: dict | None) -> dict:
    if not root_elem or root_elem.get("name") != "manifest":
        return {"ok": False, "error": "Root proto XmlElement is not <manifest>"}
    uses_permissions: list[str] = []
    services: list[dict] = []

    def walk(node: dict) -> None:
        name = node.get("name")
        if name == "uses-permission":
            perm = node.get("attrs", {}).get("name")
            if isinstance(perm, str):
                uses_permissions.append(perm)
        elif name == "service":
            services.append(node.get("attrs", {}))
        for ch in node.get("children", []):
            walk(ch)

    walk(root_elem)
    return {
        "ok": True,
        "manifest": root_elem.get("attrs", {}),
        "usesPermissions": uses_permissions,
        "services": services,
    }


def check_manifest_semantics(label: str, parsed: dict) -> None:
    if not parsed.get("ok"):
        errors.append(f"{label}: failed to parse AndroidManifest.xml ({parsed.get('error')})")
        return
    m = parsed["manifest"]
    pkg = str(m.get("package", ""))
    vname = str(m.get("versionName", ""))
    raw_vcode = m.get("versionCode")
    try:
        vcode = int(str(raw_vcode), 0) if raw_vcode is not None else None
    except ValueError:
        vcode = None

    if pkg != expected_package:
        errors.append(f"{label}: package={pkg!r} != expected {expected_package!r}")
    if vname != expected_version:
        errors.append(f"{label}: versionName={vname!r} != expected {expected_version!r}")
    if vcode != expected_version_code:
        errors.append(f"{label}: versionCode={vcode!r} != expected {expected_version_code!r}")

    perms = set(parsed.get("usesPermissions", []))
    if REQUIRED_FGS_PERM not in perms:
        errors.append(f"{label}: missing <uses-permission android:name=\"{REQUIRED_FGS_PERM}\"/>")

    vpn_service = None
    for svc in parsed.get("services", []):
        sname = str(svc.get("name", ""))
        if sname.endswith(REQUIRED_SERVICE):
            vpn_service = svc
            break
    if vpn_service is None:
        errors.append(f"{label}: missing VPN service {REQUIRED_SERVICE} in AndroidManifest.xml")
    else:
        perm = str(vpn_service.get("permission", ""))
        if perm != REQUIRED_BIND_VPN:
            errors.append(f"{label}: {REQUIRED_SERVICE} permission={perm!r} != {REQUIRED_BIND_VPN!r}")
        fgs_raw = vpn_service.get("foregroundServiceType")
        fgs_ok = False
        if isinstance(fgs_raw, int):
            fgs_ok = bool(fgs_raw & FGS_SYSTEM_EXEMPTED_BIT)
        elif isinstance(fgs_raw, str):
            if "systemExempted" in fgs_raw:
                fgs_ok = True
            else:
                try:
                    fgs_ok = bool(int(fgs_raw, 0) & FGS_SYSTEM_EXEMPTED_BIT)
                except ValueError:
                    fgs_ok = False
        if not fgs_ok:
            errors.append(
                f"{label}: {REQUIRED_SERVICE} foregroundServiceType={fgs_raw!r} missing 'systemExempted' (0x400)"
            )


def inspect_android_archive(label: str, path: pathlib.Path, is_aab: bool) -> dict:
    if not path.is_file() or not zipfile.is_zipfile(path):
        errors.append(f"{label}: file missing or not a valid zip archive: {path}")
        return {}
    lib_prefix = "base/lib/" if is_aab else "lib/"
    assets_prefix = "base/assets/flutter_assets/" if is_aab else "assets/flutter_assets/"
    manifest_entry = "base/manifest/AndroidManifest.xml" if is_aab else "AndroidManifest.xml"

    so_hashes: dict[str, str] = {}
    asset_hashes: dict[str, str] = {}
    abis_found: set[str] = set()
    manifest_bytes: bytes | None = None

    with zipfile.ZipFile(path, "r") as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            name = info.filename
            if name.startswith(lib_prefix) and name.endswith(".so"):
                rel = name[len(lib_prefix):]
                parts = rel.split("/")
                if len(parts) == 2:
                    abis_found.add(parts[0])
                    data = zf.read(info)
                    if not data:
                        errors.append(f"{label}: empty native library {name}")
                    so_hashes[rel] = sha256_bytes(data)
            elif name.startswith(assets_prefix):
                rel = name[len(assets_prefix):]
                asset_hashes[rel] = sha256_bytes(zf.read(info))
            elif name == manifest_entry:
                manifest_bytes = zf.read(info)

    for abi in expected_abis:
        if abi not in abis_found:
            errors.append(f"{label}: missing required ABI '{abi}' (found: {sorted(abis_found)})")
        for lib_name in REQUIRED_NATIVE_LIBS:
            rel_key = f"{abi}/{lib_name}"
            if rel_key not in so_hashes:
                errors.append(f"{label}: missing core native library {lib_prefix}{rel_key}")

    if not asset_hashes:
        errors.append(f"{label}: missing Flutter assets under {assets_prefix}")

    parsed_manifest: dict = {"ok": False, "error": f"{manifest_entry} missing"}
    if manifest_bytes is not None:
        if is_aab:
            parsed_manifest = flatten_proto_manifest(parse_proto_xml_node(manifest_bytes))
        else:
            parsed_manifest = parse_axml_strings_and_attrs(manifest_bytes)
    check_manifest_semantics(label, parsed_manifest)

    # Secondary confirmation with aapt2 when available on APK
    if not is_aab and aapt2_bin:
        badging = subprocess.run([aapt2_bin, "dump", "badging", str(path)], capture_output=True, text=True, check=False)
        if badging.returncode == 0:
            if f"package: name='{expected_package}'" not in badging.stdout:
                errors.append(f"{label}: aapt2 badging package mismatch (expected {expected_package})")
            if f"versionCode='{expected_version_code}'" not in badging.stdout:
                errors.append(f"{label}: aapt2 badging versionCode mismatch (expected {expected_version_code})")
            if f"versionName='{expected_version}'" not in badging.stdout:
                errors.append(f"{label}: aapt2 badging versionName mismatch (expected {expected_version})")

    return {
        "path": str(path),
        "abis": sorted(abis_found),
        "nativeLibCount": len(so_hashes),
        "nativeLibs": so_hashes,
        "flutterAssetCount": len(asset_hashes),
        "flutterAssets": asset_hashes,
        "manifest": parsed_manifest.get("manifest", {}),
    }


def check_provenance_sidecar(label: str, artifact_path: pathlib.Path, is_aab: bool, is_test_apk: bool) -> None:
    sidecar = pathlib.Path(str(artifact_path) + ".provenance.json")
    if not sidecar.is_file():
        return
    data = json.loads(sidecar.read_text(encoding="utf-8"))
    if data.get("variant") != variant:
        errors.append(f"{label}: provenance sidecar variant={data.get('variant')!r} != {variant!r}")
    if data.get("appVersion") != expected_version or str(data.get("buildNumber")) != str(expected_version_code):
        errors.append(
            f"{label}: provenance version={data.get('appVersion')}+{data.get('buildNumber')} != {expected_version}+{expected_version_code}"
        )
    channel = data.get("channel")
    meta = data.get("metadata") or {}
    if not is_aab:
        if channel == "google-play":
            errors.append(f"{label}: locally built/derived APK must NEVER claim channel='google-play'")
        if str(meta.get("playStoreDeliveredPackage", "")).lower() == "true":
            errors.append(f"{label}: locally built/derived APK must NEVER claim playStoreDeliveredPackage=true")
    elif variant == "android-universal-debug-verify" and channel == "google-play":
        errors.append(f"{label}: debug-verify AAB must NOT claim channel='google-play'")
    if is_test_apk and channel != "bundletool-test":
        errors.append(f"{label}: bundletool test APK sidecar must use channel='bundletool-test' (got {channel!r})")


aab_path = pathlib.Path(aab_path_s)
aab_info = inspect_android_archive("AAB", aab_path, is_aab=True)
check_provenance_sidecar("AAB", aab_path, is_aab=True, is_test_apk=False)

apk_info = None
if apk_path_s:
    apk_path = pathlib.Path(apk_path_s)
    apk_info = inspect_android_archive("APK", apk_path, is_aab=False)
    check_provenance_sidecar("APK", apk_path, is_aab=False, is_test_apk=False)
    # Enforce byte-for-byte identity of native .so files & flutter_assets between AAB and APK
    for rel, aab_sha in sorted(aab_info.get("nativeLibs", {}).items()):
        apk_sha = apk_info.get("nativeLibs", {}).get(rel)
        if apk_sha != aab_sha:
            errors.append(f"Native lib hash mismatch between AAB and APK for {rel}: aab={aab_sha} apk={apk_sha}")
    for rel, aab_sha in sorted(aab_info.get("flutterAssets", {}).items()):
        apk_sha = apk_info.get("flutterAssets", {}).get(rel)
        if apk_sha != aab_sha:
            errors.append(f"Flutter asset hash mismatch between AAB and APK for {rel}")

test_apk_info = None
if test_apk_path_s:
    test_apk_path = pathlib.Path(test_apk_path_s)
    test_apk_info = inspect_android_archive("TEST-APK", test_apk_path, is_aab=False)
    check_provenance_sidecar("TEST-APK", test_apk_path, is_aab=False, is_test_apk=True)
    for rel, aab_sha in sorted(aab_info.get("nativeLibs", {}).items()):
        t_sha = test_apk_info.get("nativeLibs", {}).get(rel)
        if t_sha != aab_sha:
            errors.append(f"Native lib hash mismatch between AAB and TEST-APK for {rel}: aab={aab_sha} test_apk={t_sha}")

if payload_manifest_s:
    mp = pathlib.Path(payload_manifest_s)
    if not mp.is_file():
        errors.append(f"Payload manifest not found: {mp}")
    else:
        manifest = json.loads(mp.read_text(encoding="utf-8"))
        if manifest.get("schemaVersion") != 1 or manifest.get("kind") != "upstream_bundle":
            errors.append("Payload manifest has invalid schemaVersion or kind")
        if manifest.get("platform") != "android":
            errors.append(f"Payload manifest platform={manifest.get('platform')!r} != 'android'")
        if manifest.get("variant") != variant:
            errors.append(f"Payload manifest variant={manifest.get('variant')!r} != {variant!r}")
        if manifest.get("appVersion") != expected_version or str(manifest.get("buildNumber")) != str(expected_version_code):
            errors.append(
                f"Payload manifest version={manifest.get('appVersion')}+{manifest.get('buildNumber')} != {expected_version}+{expected_version_code}"
            )
        by_norm_path = {}
        for item in manifest.get("files", []):
            p = item["path"]
            if p.startswith("base/"):
                p = p[len("base/"):]
            by_norm_path[p] = item["sha256"]
        for rel, aab_sha in sorted(aab_info.get("nativeLibs", {}).items()):
            m_sha = by_norm_path.get(f"lib/{rel}")
            if m_sha != aab_sha:
                errors.append(f"Payload manifest mismatch for lib/{rel}: manifest={m_sha} aab={aab_sha}")

report = {
    "status": "passed" if not errors else "failed",
    "platform": "android",
    "variant": variant,
    "expectedPackage": expected_package,
    "expectedVersion": expected_version,
    "expectedVersionCode": expected_version_code,
    "expectedAbis": expected_abis,
    "allowDebugSigning": allow_debug,
    "signing": {
        "aabCertSha256": extract_cert_sha256(aab_signer_out),
        "apkCertSha256": extract_cert_sha256(apk_signer_out),
        "testApkCertSha256": extract_cert_sha256(test_apk_signer_out),
        "playAppSigningNote": "Google Play re-signs AAB with Play App Signing key; local/bundletool APKs are never Play-delivered packages.",
    },
    "aab": {k: v for k, v in aab_info.items() if k not in ("nativeLibs", "flutterAssets")},
    "apk": ({k: v for k, v in apk_info.items() if k not in ("nativeLibs", "flutterAssets")} if apk_info else None),
    "testApk": ({k: v for k, v in test_apk_info.items() if k not in ("nativeLibs", "flutterAssets")} if test_apk_info else None),
    "warnings": warnings,
    "errors": errors,
}

if report_json_s:
    out = pathlib.Path(report_json_s)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

for w in warnings:
    print(f"WARNING: {w}", file=sys.stderr)

if errors:
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)
    raise SystemExit(1)

print(
    f">>> Android release verification PASSED: package={expected_package} "
    f"version={expected_version}({expected_version_code}) variant={variant} "
    f"abis={','.join(expected_abis)} fgs=systemExempted"
)
print(f"    AAB: {aab_path}")
if apk_path_s:
    print(f"    APK: {apk_path_s}")
if test_apk_path_s:
    print(f"    Test APK (bundletool, NOT Play-delivered): {test_apk_path_s}")
PY
