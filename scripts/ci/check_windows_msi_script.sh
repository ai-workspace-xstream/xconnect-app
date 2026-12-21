#!/usr/bin/env bash
set -euo pipefail

python3 - <<'PY'
from pathlib import Path
import re
import sys

msi_script = Path("build_scripts/package_windows_msi.ps1")
text = msi_script.read_text(encoding="utf-8")

match = re.search(
    r"function\s+Emit-DirectoryContents\s*\{.*?param\((?P<params>.*?)\n\s*\)\s*",
    text,
    re.S,
)
if not match:
    print("Unable to locate Emit-DirectoryContents parameter block.", file=sys.stderr)
    raise SystemExit(1)

params = match.group("params")
if "RelativeDirectory" not in params:
    print("RelativeDirectory parameter missing from Emit-DirectoryContents.", file=sys.stderr)
    raise SystemExit(1)

relative_block = re.search(
    r"\[.*?AllowEmptyString.*?\]\s*\[string\]\$RelativeDirectory",
    params,
    re.S,
)
if not relative_block:
    print("Expected AllowEmptyString() on the MSI directory recursion root parameter.", file=sys.stderr)
    raise SystemExit(1)

relative_line = re.search(r".*\$RelativeDirectory.*", params)
if relative_line and "Mandatory = $true" in relative_line.group(0):
    print("Emit-DirectoryContents must allow an empty root directory.", file=sys.stderr)
    raise SystemExit(1)

# Single-compile / immutable runtime bundle guards across all Windows packagers.
windows_packagers = [
    Path("build_scripts/package_windows_bundle.ps1"),
    Path("build_scripts/package_windows_single_file.ps1"),
    Path("build_scripts/package_windows_msi.ps1"),
    Path("build_scripts/package_windows_msix.ps1"),
]
for pkg_path in windows_packagers:
    pkg_text = pkg_path.read_text(encoding="utf-8")
    for required_token in ("$RuntimeBundleDir", "$PayloadManifestPath", "Assert-XConnectWindowsRuntimeBundleUnchanged"):
        if required_token not in pkg_text:
            print(f"{pkg_path} missing required single-compile contract token: {required_token}", file=sys.stderr)
            raise SystemExit(1)

# Ensure MSIX packager does not unconditionally invoke flutter build / build_windows.sh directly.
msix_text = Path("build_scripts/package_windows_msix.ps1").read_text(encoding="utf-8")
for forbidden_compile in ("flutter build windows", "build_windows.sh"):
    if forbidden_compile in msix_text:
        print(
            f"package_windows_msix.ps1 must not recompile directly ({forbidden_compile}); delegate to prepare_windows_runtime.ps1 when -RuntimeBundleDir is omitted.",
            file=sys.stderr,
        )
        raise SystemExit(1)

# Ensure ZIP and MSI do not write outputs back into runner/Release or runtime bundle.
for pkg_path in (Path("build_scripts/package_windows_bundle.ps1"), msi_script):
    pkg_text = pkg_path.read_text(encoding="utf-8")
    if "runner\\Release\\xconnect-windows" in pkg_text or "runner/Release/xconnect-windows" in pkg_text:
        print(f"{pkg_path} must write packaged artifacts outside runner/Release and runtime-bundle.", file=sys.stderr)
        raise SystemExit(1)

print("Windows MSI & single-compile packager guards passed.")
PY
