#!/usr/bin/env bash
# Tests for scripts/update-bundled-sdk-core.sh. `curl` is replaced by a fake server that answers
# from files, so no network is needed. The first case checks the real committed bundled copy's hash;
# `make script-tests` also runs the real `--check`, which reads GitHub.
# Run: scripts/tests/update-bundled-sdk-core-test.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../update-bundled-sdk-core.sh"
failures=0
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

check() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "ok - $name"
  else
    echo "not ok - $name: expected '$expected', got '$actual'"
    failures=$((failures + 1))
  fi
}

# The fake server: $work/server/routes has "<url> <file> [<url it redirects to>]" lines; every URL
# asked for is logged.
mkdir -p "$work/server"
cat >"$work/curl" <<EOF
#!/usr/bin/env bash
out=""; url=""
while (( \$# )); do
  case "\$1" in
    --output) out="\$2"; shift 2 ;;
    --proto | --max-time | --write-out) shift 2 ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
echo "\$url" >>"$work/server/requests"
file="\$(awk -v url="\$url" '\$1 == url { print \$2 }' "$work/server/routes")"
[[ -n "\$file" ]] || exit 22
cp "\$file" "\$out"
effective="\$(awk -v url="\$url" '\$1 == url { print \$3 }' "$work/server/routes")"
printf '%s' "\${effective:-\$url}"
EOF
chmod +x "$work/curl"

sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }

# Serves a manifest at $1 naming the file $2 under the url $3, with the sha256 $4 (the file's own by
# default), and the file at $5 (the url resolved by hand). Clears the request log and the output.
serve() {
  local manifest_url="$1" file="$2" url="$3" sha256="${4:-$(sha256_of "$2")}" file_url="$5"
  jq -n --arg url "$url" --arg sha256 "$sha256" \
    '{copies: [{protocol: 2, version: "2.0.0", sha256: "0000", url: "x"}, {protocol: 1, version: "1.3.0", sha256: $sha256, url: $url}]}' \
    >"$work/server/manifest.json"
  printf '%s %s\n%s %s\n' "$manifest_url" "$work/server/manifest.json" "$file_url" "$file" >"$work/server/routes"
  : >"$work/server/requests"
  rm -rf "$work/out"
}

# Serves formbricks/formbricks commit $1's packages/sdk-core/mobile-build.json with version $2 and
# sha256 $3.
serve_commit() {
  jq -n --arg version "$2" --arg sha256 "$3" '{version: $version, sha256: $sha256}' >"$work/server/$1.json"
  printf '%s %s\n' "$(github_url "$1")" "$work/server/$1.json" >>"$work/server/routes"
}

# The manifest's URL now redirects to $1, which serves the same manifest.
redirect_manifest_to() {
  awk -v url="$manifest" -v to="$1" '$1 == url { $3 = to } { print }' "$work/server/routes" >"$work/server/routes.new"
  mv "$work/server/routes.new" "$work/server/routes"
}

github_url() {
  echo "https://raw.githubusercontent.com/formbricks/formbricks/$1/packages/sdk-core/mobile-build.json"
}

run() {
  BUNDLED_DIR="$work/out" CURL="$work/curl" "$script" "$@" >/dev/null 2>&1 && echo pass || echo fail
}

printf 'var formbricksSdkCore = { createSdkCore: function () {} };\n' >"$work/server/core.cjs"
core_sha="$(sha256_of "$work/server/core.cjs")"
manifest="https://app.formbricks.test/js/sdk/mobile.json"
file_url="https://app.formbricks.test/js/sdk/mobile.umd.cjs?v=${core_sha:0:12}"
commit="$(printf 'c%.0s' {1..40})"
other_commit="$(printf 'd%.0s' {1..40})"

# --check

# The committed copy, with a commit added: its real commit is checked against GitHub by `make script-tests`.
mkdir -p "$work/committed"
cp "$here/../../Sources/FormbricksSDK/SdkCore/Bundled/"* "$work/committed/"
committed_version="$(jq -r .version "$work/committed/mobile-build.json")"
committed_sha="$(jq -r .sha256 "$work/committed/mobile-build.json")"
: >"$work/server/routes"
serve_commit "$commit" "$committed_version" "$committed_sha"
serve_commit "$other_commit" "$committed_version" "$(printf 'a%.0s' {1..64})"
with_commit() {
  jq --arg commit "$1" '.commit = $commit' "$here/../../Sources/FormbricksSDK/SdkCore/Bundled/mobile-build.json" \
    >"$work/committed/mobile-build.json"
}
check_committed() {
  BUNDLED_DIR="$work/committed" CURL="$work/curl" "$script" --check >/dev/null 2>&1 && echo pass || echo fail
}
with_commit "$commit"
check "the committed bundled copy matches its recorded hash" pass "$(check_committed)"
with_commit "$other_commit"
check "--check fails when the commit records another sha256" fail "$(check_committed)"
with_commit "$(tr c C <<<"$commit")"
check "--check fails on a commit that is not lower-case hex" fail "$(check_committed)"
with_commit "${commit:0:39}"
check "--check fails on a short commit" fail "$(check_committed)"
jq 'del(.commit)' "$work/committed/mobile-build.json" >"$work/committed/no-commit.json"
mv "$work/committed/no-commit.json" "$work/committed/mobile-build.json"
check "--check fails without a commit" fail "$(check_committed)"

mkdir -p "$work/tampered"
cp "$here/../../Sources/FormbricksSDK/SdkCore/Bundled/"* "$work/tampered/"
printf '// edited by hand\n' >>"$work/tampered/mobile.umd.cjs"
check "--check fails on a file that no longer matches" fail \
  "$(BUNDLED_DIR="$work/tampered" "$script" --check >/dev/null 2>&1 && echo pass || echo fail)"

# Updating

serve "$manifest" "$work/server/core.cjs" "mobile.umd.cjs?v=${core_sha:0:12}" "" "$file_url"
serve_commit "$commit" "1.3.0" "$core_sha"
check "downloads the copy for protocol 1" pass "$(run --commit "$commit" "$manifest")"
check "resolves the relative url against the manifest, then reads the commit" \
  "$manifest $file_url $(github_url "$commit")" "$(paste -sd' ' "$work/server/requests")"
check "writes the file as served" "$core_sha" "$(sha256_of "$work/out/mobile.umd.cjs")"
check "records its version, sha256 and commit" "1.3.0 $core_sha $commit" \
  "$(jq -r '"\(.version) \(.sha256) \(.commit)"' "$work/out/mobile-build.json")"
check "the written copy passes --check" pass \
  "$(BUNDLED_DIR="$work/out" CURL="$work/curl" "$script" --check >/dev/null 2>&1 && echo pass || echo fail)"

serve "$manifest" "$work/server/core.cjs" "mobile.umd.cjs?v=${core_sha:0:12}" "" "$file_url"
check "refuses an update without --commit" fail "$(run "$manifest")"
check "fetches nothing without --commit" "" "$(paste -sd' ' "$work/server/requests")"
check "refuses a malformed --commit" fail "$(run --commit "${commit:0:12}" "$manifest")"
check "writes nothing for a malformed --commit" no "$([[ -e "$work/out" ]] && echo yes || echo no)"

serve "$manifest" "$work/server/core.cjs" "mobile.umd.cjs?v=${core_sha:0:12}" "" "$file_url"
serve_commit "$commit" "1.3.0" "$(printf 'a%.0s' {1..64})"
check "refuses a commit that records another sha256" fail "$(run --commit "$commit" "$manifest")"
check "a commit mismatch writes nothing" no "$([[ -e "$work/out" ]] && echo yes || echo no)"

serve "$manifest" "$work/server/core.cjs" "mobile.umd.cjs?v=${core_sha:0:12}" "" "$file_url"
check "refuses a commit whose file is missing" fail "$(run --commit "$commit" "$manifest")"

serve "$manifest" "$work/server/core.cjs" "/js/sdk/core.cjs" "" "https://app.formbricks.test/js/sdk/core.cjs"
serve_commit "$commit" "1.3.0" "$core_sha"
check "resolves a root-relative url" pass "$(run --commit "$commit" "$manifest")"

serve "$manifest" "$work/server/core.cjs" "mobile.umd.cjs?v=${core_sha:0:12}" "" "$file_url"
serve_commit "$commit" "1.3.0" "$core_sha"
redirect_manifest_to "https://app.formbricks.test/moved/mobile.json"
check "follows a redirect on the same origin" pass "$(run --commit "$commit" "$manifest")"
serve "$manifest" "$work/server/core.cjs" "mobile.umd.cjs?v=${core_sha:0:12}" "" "$file_url"
serve_commit "$commit" "1.3.0" "$core_sha"
redirect_manifest_to "https://evil.test/mobile.json"
check "refuses a redirect to another origin" fail "$(run --commit "$commit" "$manifest")"
check "a refused redirect writes nothing" no "$([[ -e "$work/out" ]] && echo yes || echo no)"

serve "$manifest" "$work/server/core.cjs" "mobile.umd.cjs?v=${core_sha:0:12}" "$(printf 'a%.0s' {1..64})" "$file_url"
check "a hash mismatch fails" fail "$(run --commit "$commit" "$manifest")"
check "a hash mismatch writes nothing" no "$([[ -e "$work/out" ]] && echo yes || echo no)"

for other in "https://cdn.test/mobile.umd.cjs" "//cdn.test/mobile.umd.cjs" "http://app.formbricks.test/mobile.umd.cjs"; do
  serve "$manifest" "$work/server/core.cjs" "$other" "" "$other"
  check "refuses a file on another origin: $other" fail "$(run --commit "$commit" "$manifest")"
  check "never fetches it: $other" "$manifest" "$(paste -sd' ' "$work/server/requests")"
done

serve "$manifest" "$work/server/core.cjs" "x" "" "$file_url"
check "fails when the file is missing" fail "$(run --commit "$commit" "$manifest")"
check "refuses an http manifest" fail "$(run --commit "$commit" "http://app.formbricks.test/js/sdk/mobile.json")"
check "fails when the manifest is missing" fail "$(run --commit "$commit" "https://app.formbricks.test/other.json")"
check "fails when no copy has the protocol" fail "$(PROTOCOL=3 run --commit "$commit" "$manifest")"

exit "$failures"
