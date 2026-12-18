#!/usr/bin/env bash
# Opens a Cloudflare quick tunnel to the local Formbricks server and waits until the server answers
# through it. Writes E2E_APP_URL=<https URL> to $E2E_TUNNEL_STATE_DIR/server.env (the artifact the
# macOS job reads) and prints the URL. stop.sh closes the tunnel.
# Env: FORMBRICKS_URL (default http://localhost:3000), CLOUDFLARED (default cloudflared on PATH),
#      E2E_TUNNEL_TIMEOUT_SECONDS (default 180, for cloudflared to print the URL),
#      E2E_TUNNEL_REACH_TIMEOUT_SECONDS (default 600, for the hostname to be published and answer).
# Needs dig (bind9-dnsutils, on GitHub's Ubuntu runners).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

origin="${FORMBRICKS_URL:-http://localhost:3000}"
timeout="${E2E_TUNNEL_TIMEOUT_SECONDS:-180}"
reach_timeout="${E2E_TUNNEL_REACH_TIMEOUT_SECONDS:-600}"
log_file="${E2E_TUNNEL_STATE_DIR}/cloudflared.log"
mkdir -p "${E2E_TUNNEL_STATE_DIR}"

log "Opening a quick tunnel to ${origin} ($("${CLOUDFLARED:-cloudflared}" --version))"
deadline=$((SECONDS + timeout))
tries=0
while :; do
  tries=$((tries + 1))
  # A quick tunnel is refused when a cloudflared config file exists; none does on a runner.
  nohup "${CLOUDFLARED:-cloudflared}" tunnel --no-autoupdate --url "${origin}" >"${log_file}" 2>&1 &
  echo $! >"${E2E_TUNNEL_STATE_DIR}/cloudflared.pid"

  until url="$(parse_tunnel_url <"${log_file}")"; do
    if ! kill -0 "$(cat "${E2E_TUNNEL_STATE_DIR}/cloudflared.pid")" 2>/dev/null; then
      break
    fi
    if ((SECONDS >= deadline)); then
      cat "${log_file}" >&2
      die "cloudflared printed no tunnel URL within ${timeout}s"
    fi
    sleep 1
  done
  [[ -n "${url:-}" ]] && break

  # cloudflared quit without a URL, most often a 429 from trycloudflare.com. Try again, and say so.
  cat "${log_file}" >&2
  delay="$(tunnel_retry_delay "${tries}")" ||
    die "cloudflared exited before it printed a tunnel URL, ${tries} times"
  log "cloudflared exited before it printed a tunnel URL (try ${tries}); trying again in ${delay}s"
  sleep "${delay}"
  deadline=$((SECONDS + timeout))
done
is_https_origin "${url}" || die "cloudflared printed an unexpected URL: ${url}"

# Cloudflare publishes a new quick-tunnel hostname in DNS seconds to minutes after cloudflared
# prints it. A resolver asked before then caches the NXDOMAIN for trycloudflare.com's 60s negative
# TTL, so probing through the runner's resolver waited out that cache on about half of all runs and
# timed out once publication slowed (December 2026). Ask Cloudflare's authoritative nameservers
# instead, which never cache, and reach the server through the tunnel by IP. No resolver sees the
# name before it exists, so the macOS job's first lookup of it succeeds.
host="$(origin_host "${url}")"
mapfile -t nameservers < <(dig +short NS trycloudflare.com | sed 's/\.$//')
((${#nameservers[@]} > 0)) || die "could not look up the trycloudflare.com nameservers"
log "Waiting for ${url}/health (asking ${nameservers[*]} for ${host})"
deadline=$((SECONDS + reach_timeout))
next_report=$((SECONDS + 30))
state="not in DNS yet"
while :; do
  ip=""
  for ns in "${nameservers[@]}"; do
    ip="$(dig +short +norecurse +time=3 +tries=1 A "${host}" "@${ns}" | first_ipv4)" && break
  done
  if [[ -n "${ip}" ]]; then
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
      --resolve "${host}:443:${ip}" "${url}/health" 2>/dev/null)" || true
    [[ "${code}" == 2?? ]] && break
    state="in DNS as ${ip}, /health answered ${code:-nothing}"
  fi
  if ((SECONDS >= deadline)); then
    tail -n 50 "${log_file}" >&2
    die "the server did not answer through ${url} within ${reach_timeout}s (${state})"
  fi
  if ((SECONDS >= next_report)); then
    log "Still waiting after $((SECONDS + reach_timeout - deadline))s: ${state}"
    next_report=$((SECONDS + 30))
  fi
  sleep 3
done

printf 'E2E_APP_URL=%s\n' "${url}" >"${E2E_TUNNEL_STATE_DIR}/server.env"
log "Tunnel ready: ${url}"
printf '%s\n' "${url}"
