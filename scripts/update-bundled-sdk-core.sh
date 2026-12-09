#!/usr/bin/env bash
# The bundled SDK Core: the copy that ships inside the SDK and runs whenever no downloaded copy can
# (spec section 5). It lives in Sources/FormbricksSDK/SdkCore/Bundled as mobile.umd.cjs, next to the
# {version, sha256, commit} it was published with in mobile-build.json. `commit` is the
# formbricks/formbricks commit whose packages/sdk-core/mobile-build.json records the same version and
# sha256, so a reviewer can trace the file to its source.
#
#   scripts/update-bundled-sdk-core.sh --commit <40-hex> [manifest-url]
#     Reads a server's manifest (Formbricks Cloud's by default), downloads the copy it names for this
#     shell's protocol and checks its SHA-256. Then checks that the commit's mobile-build.json on GitHub
#     records the same version and sha256, and writes the file and its {version, sha256, commit}.
#     Nothing is written unless every check passes. Commit both files together.
#
#   scripts/update-bundled-sdk-core.sh --check
#     Fails unless the committed file matches its recorded sha256 and the recorded commit's
#     mobile-build.json on GitHub records the same version and sha256. CI runs it through
#     `make script-tests`.
#
# Env: BUNDLED_DIR (default: the SDK's Bundled folder), PROTOCOL (default 1, this shell's protocol),
#      CURL (default curl; tests swap in a fake server).
# Tests: scripts/tests/update-bundled-sdk-core-test.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bundled_dir="${BUNDLED_DIR:-$here/../Sources/FormbricksSDK/SdkCore/Bundled}"
protocol="${PROTOCOL:-1}"
curl_cmd="${CURL:-curl}"
cloud_manifest="https://app.formbricks.com/js/sdk/mobile.json"

die() {
  echo "error: $*" >&2
  exit 1
}

sha256_of() {
  shasum -a 256 "$1" | cut -d' ' -f1
}

# scheme://host[:port] of a URL, lower-cased.
origin_of() {
  sed -E 's#^([a-zA-Z][a-zA-Z0-9+.-]*://[^/?#]+).*#\1#' <<<"$1" | tr '[:upper:]' '[:lower:]'
}

# $2 resolved against the manifest URL $1, as the SDK's Loader resolves it.
resolve() {
  local base="${1%%[?#]*}" ref="$2"
  case "$ref" in
    *://*) echo "$ref" ;;
    //*) echo "${base%%://*}:$ref" ;;
    /*) echo "$(origin_of "$base")$ref" ;;
    *) echo "${base%/*}/$ref" ;;
  esac
}

# Follows redirects on the same origin only, like the SDK's Loader.
fetch() {
  local effective
  effective="$("$curl_cmd" --fail --silent --show-error --location --proto '=https' --max-time 60 \
    --write-out '%{url_effective}' --output "$2" "$1")" || return 1
  [[ "$(origin_of "$effective")" == "$(origin_of "$1")" ]] || {
    echo "error: refused the redirect from $1 to $effective" >&2
    return 1
  }
}

# Fails unless the formbricks/formbricks commit $1 records version $2 and sha256 $3 for SDK Core.
check_commit() {
  local commit="$1" version="$2" sha256="$3" url source found
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "the commit must be 40 lower-case hex characters: '$commit'"
  url="https://raw.githubusercontent.com/formbricks/formbricks/$commit/packages/sdk-core/mobile-build.json"
  source="$(mktemp)"
  fetch "$url" "$source" || { rm -f -- "$source"; die "could not read $url"; }
  found="$(jq -r '"\(.version) \(.sha256)"' "$source" 2>/dev/null || true)"
  rm -f -- "$source"
  [[ "$found" == "$version $sha256" ]] \
    || die "commit $commit records SDK Core '$found', not '$version $sha256'"
}

check() {
  local recorded actual version commit
  recorded="$(jq -er '.sha256' "$bundled_dir/mobile-build.json")"
  version="$(jq -er '.version' "$bundled_dir/mobile-build.json")"
  actual="$(sha256_of "$bundled_dir/mobile.umd.cjs")"
  if [[ "$recorded" != "$actual" ]]; then
    die "the bundled SDK Core does not match mobile-build.json: recorded $recorded, file is $actual." \
      "Run scripts/update-bundled-sdk-core.sh --commit <commit> and commit both files."
  fi
  commit="$(jq -r '.commit // empty' "$bundled_dir/mobile-build.json")"
  [[ -n "$commit" ]] || die "mobile-build.json records no commit. Run scripts/update-bundled-sdk-core.sh --commit <commit>."
  check_commit "$commit" "$version" "$recorded"
  echo "The bundled SDK Core $version matches its recorded sha256 and commit."
}

update() {
  local manifest_url="$1" commit="$2" work copy version sha256 url file_url actual
  [[ -n "$commit" ]] || die "pass --commit <the formbricks/formbricks commit SDK Core was built from>"
  [[ "$manifest_url" == https://* ]] || die "the manifest URL must be https: $manifest_url"
  work="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand now: the trap runs after this function returns.
  trap "rm -rf -- '$work'" EXIT

  fetch "$manifest_url" "$work/manifest.json" || die "could not read the manifest at $manifest_url"
  copy="$(jq -ec --argjson protocol "$protocol" \
    '[.copies[]? | select(.protocol == $protocol)][0] // empty' "$work/manifest.json")" \
    || die "the manifest names no copy for protocol $protocol"
  version="$(jq -er '.version' <<<"$copy")"
  sha256="$(jq -er '.sha256' <<<"$copy" | tr '[:upper:]' '[:lower:]')"
  url="$(jq -er '.url' <<<"$copy")"
  [[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || die "the manifest's sha256 is not a SHA-256: $sha256"

  file_url="$(resolve "$manifest_url" "$url")"
  [[ "$(origin_of "$file_url")" == "$(origin_of "$manifest_url")" ]] \
    || die "refused $file_url: the file must be on the manifest's origin"

  fetch "$file_url" "$work/mobile.umd.cjs" || die "could not download $file_url"
  actual="$(sha256_of "$work/mobile.umd.cjs")"
  [[ "$actual" == "$sha256" ]] \
    || die "SDK Core $version failed the hash check: the manifest says $sha256, the download is $actual"

  check_commit "$commit" "$version" "$sha256"

  jq -n --arg version "$version" --arg sha256 "$sha256" --arg commit "$commit" \
    '{version: $version, sha256: $sha256, commit: $commit}' \
    >"$work/mobile-build.json"
  mkdir -p "$bundled_dir"
  cp "$work/mobile.umd.cjs" "$work/mobile-build.json" "$bundled_dir/"
  echo "Bundled SDK Core $version ($sha256) from $file_url"
}

case "${1:-}" in
  --check) check ;;
  -h | --help) sed -n '2,22p' "$0" ;;
  --commit) update "${3:-$cloud_manifest}" "${2:-}" ;;
  *) update "${1:-$cloud_manifest}" "" ;;
esac
