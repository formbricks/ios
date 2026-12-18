#!/usr/bin/env bash
# Unit tests for the pure functions in e2e/tunnel/lib.sh. Needs bash and jq only.
# Run: e2e/tunnel/test/lib.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=../lib.sh
source "${HERE}/../lib.sh"

failures=0
passes=0

pass() { passes=$((passes + 1)); }
fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$1" >&2
  [[ $# -gt 1 ]] && printf '  %s\n' "${@:2}" >&2
  return 0
}

assert_eq() {
  if [[ "$2" == "$3" ]]; then pass; else fail "$1" "expected: $3" "actual:   $2"; fi
}

assert_fails() {
  local name="$1"
  shift
  if "$@" >/dev/null 2>&1; then fail "${name}"; else pass; fi
}

# --- parse_tunnel_url -----------------------------------------------------------------------------

# What cloudflared 2026.10 prints on stderr for `tunnel --no-autoupdate --url http://localhost:3000`.
cloudflared_log='2026-11-15T10:00:00Z INF Thank you for trying Cloudflare Tunnel. Doing so, without a Cloudflare account, is a quick way to experiment and try it out.
2026-11-15T10:00:00Z INF Requesting new quick Tunnel on trycloudflare.com...
2026-11-15T10:00:01Z INF +--------------------------------------------------------------------------------------------+
2026-11-15T10:00:01Z INF |  Your quick Tunnel has been created! Visit it at (it may take some time to be reachable):  |
2026-11-15T10:00:01Z INF |  https://brave-lion-eight-sample.trycloudflare.com                                         |
2026-11-15T10:00:01Z INF +--------------------------------------------------------------------------------------------+
2026-11-15T10:00:01Z INF Version 2026.10.7 (Checksum 1f99fb51)
2026-11-15T10:00:02Z INF Registered tunnel connection connIndex=0 location=fra08 protocol=quic'

assert_eq "reads the quick tunnel URL out of the cloudflared banner" \
  "$(parse_tunnel_url <<<"${cloudflared_log}")" "https://brave-lion-eight-sample.trycloudflare.com"

assert_eq "ignores the api.trycloudflare.com request URL in an error line" \
  "$(parse_tunnel_url <<<'2026-11-15T10:00:00Z ERR Error unmarshaling QuickTunnel response url=https://api.trycloudflare.com/tunnel
2026-11-15T10:00:05Z INF |  https://second-try-works.trycloudflare.com  |')" "https://second-try-works.trycloudflare.com"

assert_fails "finds nothing before the banner is printed" parse_tunnel_url <<<'2026-11-15T10:00:00Z INF Requesting new quick Tunnel on trycloudflare.com...'

# --- tunnel_retry_delay ---------------------------------------------------------------------------

assert_eq "waits 15 s after the first failed try" "$(tunnel_retry_delay 1)" "15"
assert_eq "waits longer after each failed try" "$(tunnel_retry_delay 2) $(tunnel_retry_delay 3)" "30 60"
assert_fails "gives up after the fourth try" tunnel_retry_delay 4

# --- is_https_origin ------------------------------------------------------------------------------

if is_https_origin "https://brave-lion-eight-sample.trycloudflare.com"; then pass; else fail "a quick tunnel URL is an https origin"; fi
if is_https_origin "https://qa.example.com:8443"; then pass; else fail "an https origin may carry a port"; fi
assert_fails "http is not accepted (the iOS SDK rejects it)" is_https_origin "http://localhost:3000"
assert_fails "a path is not an origin" is_https_origin "https://x.trycloudflare.com/api"
assert_fails "a trailing newline or command is not accepted" is_https_origin $'https://x.trycloudflare.com\nrm -rf /'
assert_fails "an empty value is not accepted" is_https_origin ""

# --- origin_host ----------------------------------------------------------------------------------

assert_eq "takes the host out of a quick tunnel URL" \
  "$(origin_host "https://brave-lion-eight-sample.trycloudflare.com")" "brave-lion-eight-sample.trycloudflare.com"
assert_eq "drops the port" "$(origin_host "https://qa.example.com:8443")" "qa.example.com"

# --- dns_json_ipv4 --------------------------------------------------------------------------------

assert_eq "reads the address out of a DNS-over-HTTPS answer" \
  "$(dns_json_ipv4 <<<'{"Status":0,"Answer":[{"type":1,"data":"104.16.230.132"},{"type":1,"data":"104.16.231.132"}]}')" \
  "104.16.230.132"
assert_eq "skips a CNAME before the address" \
  "$(dns_json_ipv4 <<<'{"Status":0,"Answer":[{"type":5,"data":"edge.example.net."},{"type":1,"data":"104.16.231.132"}]}')" \
  "104.16.231.132"
assert_fails "finds nothing while the name is not published (NXDOMAIN)" \
  dns_json_ipv4 <<<'{"Status":3,"Authority":[{"type":6,"data":"kevin.ns.cloudflare.com. dns.cloudflare.com. 1 10000 2400 604800 60"}]}'
assert_fails "an IPv6-only answer has no IPv4 address" \
  dns_json_ipv4 <<<'{"Status":0,"Answer":[{"type":28,"data":"2606:4700::6810:e684"}]}'
assert_fails "fails on a body that is not JSON" dns_json_ipv4 <<<'<html>502</html>'

# --- is_ipv4 --------------------------------------------------------------------------------------

assert_eq "accepts a dotted-quad address" "$(is_ipv4 104.16.230.132 && echo yes)" "yes"
assert_fails "rejects a hostname" is_ipv4 edge.example.net
assert_fails "rejects an empty value" is_ipv4 ""
assert_fails "rejects an IPv6 address" is_ipv4 2606:4700::6810:e684
assert_fails "rejects an octet over 255" is_ipv4 999.1.1.1
assert_fails "rejects 256" is_ipv4 256.0.0.1
assert_eq "accepts 255 in every octet" "$(is_ipv4 255.255.255.255 && echo yes)" "yes"
assert_fails "rejects 08 before any arithmetic" is_ipv4 08.0.0.1
assert_eq "accepts 0 and 255 as octets" "$(is_ipv4 0.0.0.255 && echo yes)" "yes"
assert_fails "rejects a leading zero, which many tools read as octal" is_ipv4 010.0.0.1

# --- doh_ipv4 -------------------------------------------------------------------------------------
# curl is replaced by a function, so these run offline. CURL_BODY is what it prints; CURL_FAIL makes
# it fail like an unreachable resolver; CURL_URL records the URL it was asked for.

curl() {
  CURL_URL="${*: -1}"
  printf '%s\n' "${CURL_URL}" >"${doh_url_file}"
  [[ -z "${CURL_FAIL:-}" ]] || { echo "curl: (28) Connection timed out" >&2; return 28; }
  printf '%s' "${CURL_BODY}"
}
doh_url_file="$(mktemp)"
doh_rc() { local rc=0; doh_ipv4 "$@" >/dev/null 2>&1 || rc=$?; echo "${rc}"; }

CURL_BODY='{"Status":0,"Answer":[{"type":1,"data":"104.16.230.132"}]}'
assert_eq "prints the address of a published name" "$(doh_ipv4 api.trycloudflare.com)" "104.16.230.132"
assert_eq "returns 0 for a published name" "$(doh_rc api.trycloudflare.com)" "0"
assert_eq "asks Cloudflare's resolver by default" "$(head -n 1 "${doh_url_file}")" \
  "https://cloudflare-dns.com/dns-query?name=api.trycloudflare.com&type=A"
doh_ipv4 api.trycloudflare.com https://dns.google/resolve >/dev/null
assert_eq "asks the resolver it is given" "$(head -n 1 "${doh_url_file}")" \
  "https://dns.google/resolve?name=api.trycloudflare.com&type=A"
CURL_BODY='{"Status":3}'
assert_eq "returns 1 for a name that is not published" "$(doh_rc zz.trycloudflare.com)" "1"
CURL_BODY='{"Status":0,"Answer":[{"type":5,"data":"edge.example.net."}]}'
assert_eq "returns 1 for an answer without an A record" "$(doh_rc zz.trycloudflare.com)" "1"
CURL_BODY='<html>bad gateway</html>'
assert_eq "returns 2 for a body that is not a DNS answer" "$(doh_rc zz.trycloudflare.com)" "2"
assert_eq "names invalid JSON as not a DNS answer" "$(doh_ipv4 zz.trycloudflare.com 2>&1 >/dev/null)" \
  "the answer is not a DNS-over-HTTPS response"
CURL_BODY='{"Status":2}'
assert_eq "returns 2 for SERVFAIL, which is not 'not published'" "$(doh_rc zz.trycloudflare.com)" "2"
assert_eq "says why it returned 2" "$(doh_ipv4 zz.trycloudflare.com 2>&1 >/dev/null)" "DNS status 2"
assert_eq "returns 2 even when the reason can't be written" \
  "$( (rc=0; doh_ipv4 zz.trycloudflare.com >/dev/null 2>&- || rc=$?; echo "${rc}") 2>/dev/null)" "2"
CURL_BODY=''
assert_eq "returns 2 for an empty body" "$(doh_rc zz.trycloudflare.com)" "2"
assert_eq "names an empty body as not a DNS answer" "$(doh_ipv4 zz.trycloudflare.com 2>&1 >/dev/null)" \
  "the answer is not a DNS-over-HTTPS response"
CURL_BODY='0'
assert_eq "returns 2 for a JSON body that is not an object" "$(doh_rc zz.trycloudflare.com)" "2"
CURL_BODY='{}'
assert_eq "returns 2 for a missing status" "$(doh_rc zz.trycloudflare.com)" "2"
CURL_BODY='{"Status":"0"}'
assert_eq "returns 2 for a status that is a string, not NOERROR" "$(doh_rc zz.trycloudflare.com)" "2"
CURL_BODY='{"Status":3.0}'
assert_eq "reads 3.0 as NXDOMAIN" "$(doh_rc zz.trycloudflare.com)" "1"
CURL_BODY=$'{"Status":0}\n{"Status":2}'
assert_eq "returns 2 for more than one JSON value" "$(doh_rc zz.trycloudflare.com)" "2"
assert_eq "returns 2 when the resolver does not answer" "$(CURL_FAIL=1 doh_rc api.trycloudflare.com)" "2"
unset -f curl
rm -f "${doh_url_file}"

# --- kv_get ---------------------------------------------------------------------------------------

kv_file="$(mktemp)"
trap 'rm -f "${kv_file}"' EXIT
printf '%s\n' 'E2E_APP_URL=https://brave-lion-eight-sample.trycloudflare.com' 'E2E_JOURNEY_RESULT=success' >"${kv_file}"

assert_eq "reads a value by key" "$(kv_get E2E_JOURNEY_RESULT "${kv_file}")" "success"
assert_eq "keeps everything after the first =" \
  "$(kv_get E2E_APP_URL "${kv_file}")" "https://brave-lion-eight-sample.trycloudflare.com"
assert_fails "a missing key fails" kv_get E2E_SERVER_FAILED "${kv_file}"
# shellcheck disable=SC2016 # the literal text is the point
printf '%s\n' 'X=$(touch /tmp/pwned)' >"${kv_file}"
# shellcheck disable=SC2016
assert_eq "never evaluates the value" "$(kv_get X "${kv_file}")" '$(touch /tmp/pwned)'

# --- artifact_id ----------------------------------------------------------------------------------

# GET /repos/{owner}/{repo}/actions/runs/{run_id}/artifacts?name=<name>, trimmed.
listing='{"total_count":3,"artifacts":[
  {"id":101,"name":"e2e-server-attempt-1","expired":false,"created_at":"2026-11-15T10:00:00Z"},
  {"id":103,"name":"e2e-server-attempt-1","expired":true,"created_at":"2026-11-15T10:09:00Z"},
  {"id":102,"name":"e2e-server-attempt-1","expired":false,"created_at":"2026-11-15T10:05:00Z"},
  {"id":104,"name":"e2e-server-attempt-10","expired":false,"created_at":"2026-11-15T10:10:00Z"}]}'

assert_eq "picks the newest unexpired artifact with exactly that name" \
  "$(artifact_id e2e-server-attempt-1 <<<"${listing}")" "102"
assert_fails "finds nothing while the artifact is not uploaded yet" \
  artifact_id e2e-journey-done-attempt-1 <<<'{"total_count":0,"artifacts":[]}'

printf '%d passed, %d failed\n' "${passes}" "${failures}"
[[ ${failures} -eq 0 ]]
