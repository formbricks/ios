#!/usr/bin/env bash
# Usage: check-sdk-version.sh <tag> [swift file]
#
# Exits 0 when `SdkCoreStartMessage.sdkVersion` equals the tag's MAJOR.MINOR.PATCH (a prerelease or
# build suffix is ignored, so 2.4.0-rc.1 and 2.4.0 both need "2.4.0"). Exits 1 otherwise.
#
# The tag is the release, so the version can't be generated at build time. A stale constant would send
# SDK Core the wrong `start.sdkVersion` and keep the Loader from forgetting a bad hash on a new release.
set -euo pipefail

tag="${1:-}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
file="${2:-$root/Sources/FormbricksSDK/SdkCore/SdkCoreStartMessage.swift}"

if [[ -z "$tag" ]]; then
  echo "::error::Usage: check-sdk-version.sh <tag> [swift file]" >&2
  exit 1
fi

pattern='^[[:space:]]*static let sdkVersion = "([^"]*)"'
constant=""
while IFS= read -r line; do
  if [[ $line =~ $pattern ]]; then
    constant="${BASH_REMATCH[1]}"
    break
  fi
done <"$file"

if [[ -z "$constant" ]]; then
  echo "::error::No 'static let sdkVersion = \"...\"' found in $file." >&2
  exit 1
fi

version="${tag%%+*}"
version="${version%%-*}"

if [[ "$constant" != "$version" ]]; then
  echo "::error::SdkCoreStartMessage.sdkVersion is '$constant', but tag '$tag' needs '$version'. Bump it (RELEASING.md)." >&2
  exit 1
fi

echo "SdkCoreStartMessage.sdkVersion '$constant' matches tag '$tag'."
