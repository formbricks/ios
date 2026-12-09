#!/usr/bin/env bash
# Tests for check-sdk-version.sh. Run: bash scripts/release/test-check-sdk-version.sh
set -uo pipefail

script="$(cd "$(dirname "$0")" && pwd)/check-sdk-version.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

# swift_file <name> <sdkVersion line>: a stand-in for SdkCoreStartMessage.swift.
swift_file() {
  printf 'enum SdkCoreStartMessage {\n    static let protocolVersion = 1\n%s\n}\n' "$2" >"$work/$1"
  echo "$work/$1"
}

expect_pass() {
  if ! out="$(bash "$script" "$1" "$2" 2>&1)"; then
    echo "FAIL: expected tag '$1' to match $2, got: $out"
    failures=$((failures + 1))
  fi
}

expect_fail() {
  if out="$(bash "$script" "$1" "$2" 2>&1)"; then
    echo "FAIL: expected tag '$1' to be refused for $2, got: $out"
    failures=$((failures + 1))
  fi
}

v240="$(swift_file v240.swift '    static let sdkVersion = "2.4.0"')"

# The tag's MAJOR.MINOR.PATCH must equal the constant; suffixes don't count.
expect_pass "2.4.0" "$v240"
expect_pass "2.4.0-rc.1" "$v240"
expect_pass "2.4.0+build.5" "$v240"
expect_pass "2.4.0-rc.1+build.5" "$v240"

# A stale or different constant fails the release.
expect_fail "2.4.1" "$v240"
expect_fail "2.5.0" "$v240"
expect_fail "3.0.0-rc.1" "$v240"
expect_fail "2.3.1" "$v240"
expect_fail "" "$v240"

# A file without the constant fails rather than passing silently.
expect_fail "2.4.0" "$(swift_file none.swift '    static let platform = "ios"')"
expect_fail "2.4.0" "$(swift_file commented.swift '    // static let sdkVersion = "2.4.0"')"
expect_fail "2.4.0" "$work/missing.swift"

# The real file holds a constant the check can read (0.0.0 never matches it, so it names the constant).
out="$(bash "$script" 0.0.0 2>&1)"
if [[ $out != *"sdkVersion is '"* ]]; then
  echo "FAIL: the check could not read the real SdkCoreStartMessage.swift: $out"
  failures=$((failures + 1))
fi

if [[ $failures -gt 0 ]]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "check-sdk-version: all tests passed"
