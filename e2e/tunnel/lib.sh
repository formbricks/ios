#!/usr/bin/env bash
# Shared functions for the tunnel hand-off between the Linux server job and a macOS journey job.
# Source it; do not run it. Dependencies: bash, jq, curl, unzip, gh (all on GitHub's runners).
#
# GitHub's macOS runners cannot run Docker, so the server stays on Linux and a Cloudflare quick
# tunnel gives it an https:// URL. A job's outputs only publish when the job ends, but the Linux job
# must stay alive while the macOS job runs, so the two jobs swap run artifacts instead:
#   Linux  uploads e2e-server-attempt-<n>        (E2E_APP_URL=<tunnel>, or E2E_SERVER_FAILED=1)
#   macOS  uploads e2e-journey-done-attempt-<n>  (E2E_JOURNEY_RESULT=success|failure)
#   Linux  uploads e2e-server-verdict-attempt-<n> (E2E_SERVER_RESULT=<job status>) as its last step
# Each side polls for the other's artifact with await-artifact.sh.

E2E_TUNNEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
E2E_TUNNEL_STATE_DIR="${E2E_TUNNEL_STATE_DIR:-${E2E_TUNNEL_DIR}/.state}"

# --- pure -----------------------------------------------------------------------------------------

# parse_tunnel_url < cloudflared-log: prints the quick tunnel URL from cloudflared's banner.
parse_tunnel_url() {
  local url
  url="$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | grep -v '^https://api\.trycloudflare\.com$' | head -n 1)"
  [[ -n "${url}" ]] || return 1
  printf '%s\n' "${url}"
}

# tunnel_retry_delay <failed-tries>: seconds to wait before the next quick tunnel request, or
# nothing once the tries are used up. trycloudflare.com answers 429 to runner IPs it has seen a lot.
tunnel_retry_delay() {
  case "$1" in
    1) echo 15 ;;
    2) echo 30 ;;
    3) echo 60 ;;
    *) return 1 ;;
  esac
}

# is_https_origin <url>: true for a bare https origin (host and optional port, no path). The value
# crosses jobs in an artifact, so it is checked before an app or a shell uses it.
is_https_origin() {
  [[ "$1" =~ ^https://[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?(:[0-9]{1,5})?$ ]]
}

# origin_host <https-origin>: prints the host of a bare https origin, without its port.
origin_host() {
  local host="${1#https://}"
  printf '%s\n' "${host%%:*}"
}

# dns_json_ipv4 < DNS-over-HTTPS JSON answer: prints the first IPv4 address, or fails when the name
# has none (NXDOMAIN, or not published yet). CNAME records come before the address and are skipped.
dns_json_ipv4() {
  jq -er '[.Answer[]? | select(.type == 1) | .data][0] // empty'
}

# doh_ipv4 <host> [<resolver URL>]: resolves <host> over DNS-over-HTTPS (default: Cloudflare's
# resolver) and prints the first IPv4 address. Returns 1 when the name has none (NOERROR without an
# A record, or NXDOMAIN: not published yet) and 2 when the resolver gave no usable answer: no
# response, a body that is not a DNS answer, or another status such as SERVFAIL. The reason for a 2
# is on stderr. HTTPS because GitHub's runners block outside DNS.
doh_ipv4() {
  local body status
  body="$(curl -fsS --max-time 10 -H 'accept: application/dns-json' \
    "${2:-https://cloudflare-dns.com/dns-query}?name=${1}&type=A")" || return 2
  # Exactly one JSON object with a whole-number Status; anything else (empty, several values, not an
  # object, no numeric Status, invalid JSON) is "none".
  status="$(jq -rs 'if length == 1 and (.[0] | type) == "object" and (.[0].Status | type) == "number"
    and (.[0].Status | . == floor) then .[0].Status | floor else "none" end' <<<"${body}" 2>/dev/null)" ||
    status="none"
  case "${status}" in
    0 | 3) dns_json_ipv4 <<<"${body}" || return 1 ;;
    none) { echo "the answer is not a DNS-over-HTTPS response" >&2; return 2; } ;;
    *) { echo "DNS status ${status}" >&2; return 2; } ;;
  esac
}

# is_ipv4 <value>: succeeds when <value> is a dotted-quad IPv4 address with every octet 0-255 and no
# leading zeros (many tools read 010 as octal).
is_ipv4() {
  local octet
  [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for octet in ${1//./ }; do
    [[ "${octet}" != 0[0-9]* ]] && ((octet <= 255)) || return 1
  done
}

# one_line <file>: prints <file> as one line (newlines to spaces, no trailing space), so curl's error
# text and resolver answers can't start a new log line or a workflow command.
one_line() { tr '\n\r' '  ' <"$1" | sed 's/ *$//'; }

# kv_get <key> <file>: prints the value of a KEY=value line. Never sources or evaluates the file.
kv_get() {
  local line
  line="$(grep -m 1 -E "^$1=" "$2")" || return 1
  printf '%s\n' "${line#*=}"
}

# artifact_id <name> < run-artifacts-listing: prints the id of the newest unexpired artifact with
# exactly that name from GET /repos/{owner}/{repo}/actions/runs/{run_id}/artifacts.
artifact_id() {
  jq -er --arg name "$1" '
    [.artifacts[] | select(.name == $name and .expired == false)]
    | sort_by(.created_at) | last | .id // empty'
}

# --- I/O ------------------------------------------------------------------------------------------

log() { printf '==> %s\n' "$*" >&2; }

# die <message>: the ::error:: prefix becomes an annotation on GitHub Actions and is plain text elsewhere.
die() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}
