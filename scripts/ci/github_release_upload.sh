#!/usr/bin/env bash
set -euo pipefail

artifact_dir="${1:-release-artifacts}"
tag="${RELEASE_TAG:-daily-${GITHUB_RUN_NUMBER:-0}}"
title="${RELEASE_TITLE:-Daily Build ${GITHUB_RUN_NUMBER:-0}}"
notes="${RELEASE_NOTES:-Automated build}"
release_channel="${RELEASE_CHANNEL:-}"
allow_non_formal_overwrite="${ALLOW_NON_FORMAL_OVERWRITE:-true}"
gh_bin="${GH_BIN:-gh}"

if [[ ! -d "$artifact_dir" ]]; then
  echo "Artifact directory not found: $artifact_dir" >&2
  exit 1
fi

is_formal_tag() {
  local candidate_tag="$1"
  local candidate_channel="$2"
  if [[ "$candidate_channel" == "stable" ]]; then
    return 0
  fi
  if [[ "$candidate_tag" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+(-[0-9]+)?|-[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2})?$ ]]; then
    return 0
  fi
  return 1
}

files=()
while IFS= read -r -d '' file_path; do
  files+=("$file_path")
done < <(find "$artifact_dir" -type f -print0 | sort -z)

if [[ "${#files[@]}" -eq 0 ]]; then
  echo "No release artifacts found in $artifact_dir" >&2
  exit 1
fi

if "$gh_bin" release view "$tag" --repo "${GITHUB_REPOSITORY}" >/dev/null 2>&1; then
  if is_formal_tag "$tag" "$release_channel"; then
    echo "ERROR [immutability_guard]: Formal release '${tag}' already exists on ${GITHUB_REPOSITORY}." >&2
    echo "Refusing to silently replace or clobber published formal release artifacts; bump version/buildNumber and cut a new tag." >&2
    exit 1
  fi
  if [[ "$allow_non_formal_overwrite" != "true" ]]; then
    echo "ERROR [immutability_guard]: Release '${tag}' already exists and ALLOW_NON_FORMAL_OVERWRITE=${allow_non_formal_overwrite}." >&2
    exit 1
  fi
  echo "Non-formal release $tag exists. Updating release metadata and uploading artifacts..."
  "$gh_bin" release edit "$tag" --repo "${GITHUB_REPOSITORY}" --title "$title" --notes "$notes" || true
  "$gh_bin" release upload "$tag" "${files[@]}" --repo "${GITHUB_REPOSITORY}" --clobber
else
  echo "Creating release $tag with ${#files[@]} artifacts..."
  "$gh_bin" release create "$tag" "${files[@]}" --repo "${GITHUB_REPOSITORY}" --title "$title" --notes "$notes"
fi
