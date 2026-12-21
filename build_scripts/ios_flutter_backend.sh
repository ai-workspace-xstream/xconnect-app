#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=./inject_xcode_dart_defines.sh
source "${script_dir}/inject_xcode_dart_defines.sh"

if [[ -z "${FLUTTER_ROOT:-}" || ! -f "${FLUTTER_ROOT}/packages/flutter_tools/bin/xcode_backend.sh" ]]; then
  echo "ERROR: FLUTTER_ROOT is unset or xcode_backend.sh not found: ${FLUTTER_ROOT:-<unset>}" >&2
  exit 1
fi

exec /bin/sh "${FLUTTER_ROOT}/packages/flutter_tools/bin/xcode_backend.sh" "$@"
