#!/usr/bin/env bash
# Opens a Cloudflare quick tunnel to the local Formbricks server and waits until the server answers
# through it. Writes E2E_APP_URL=<https URL> to $E2E_TUNNEL_STATE_DIR/server.env (the artifact the
# macOS job reads) and prints the URL. stop.sh closes the tunnel.
# Env: FORMBRICKS_URL (default http://localhost:3000), CLOUDFLARED (default cloudflared on PATH),
#      E2E_TUNNEL_TIMEOUT_SECONDS (default 180, for cloudflared to print the URL),
#      E2E_TUNNEL_REACH_TIMEOUT_SECONDS (default 300, for the server to answer through the tunnel and
#      the hostname to be published).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

origin="${FORMBRICKS_URL:-http://localhost:3000}"
timeout="${E2E_TUNNEL_TIMEOUT_SECONDS:-180}"
reach_timeout="${E2E_TUNNEL_REACH_TIMEOUT_SECONDS:-300}"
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
# timed out once publication slowed (December 2026). GitHub's runners also block DNS to outside
# servers, so the authoritative nameservers can't be asked directly. Instead:
# 1. Probe /health through Cloudflare's edge by IP (the edge routes by hostname), so this runner never
#    looks the new name up.
# 2. Then wait until the name is published, asking Cloudflare's and (when it answers) Google's
#    resolvers over HTTPS, so the macOS job's first lookup of it succeeds.
# --resolve below pins port 443; parse_tunnel_url never yields a port, so this only guards reuse.
[[ "${url}" != *:[0-9]* ]] || die "expected a quick tunnel URL without a port: ${url}"
host="$(origin_host "${url}")"
log "Waiting for ${url}/health (through Cloudflare's edge, then for the name to be published)"
deadline=$((SECONDS + reach_timeout))
next_report=$((SECONDS + 30))
err="${E2E_TUNNEL_STATE_DIR}/probe.err"
edge_ip=""
reached=0
while :; do
  if [[ -z "${edge_ip}" ]]; then
    # Any address of api.trycloudflare.com is an edge that serves every trycloudflare.com name.
    rc=0
    ip="$(doh_ipv4 api.trycloudflare.com 2>"${err}")" || rc=$?
    if ((rc == 0)) && is_ipv4 "${ip}"; then
      edge_ip="${ip}"
    elif ((rc == 0)); then
      printf '%s' "${ip}" >"${err}"
      state="the edge lookup answered with something that is not an IPv4 address ($(one_line "${err}"))"
    elif ((rc == 1)); then
      state="cloudflare-dns.com has no IPv4 address for api.trycloudflare.com"
    else
      state="could not look up the edge: cloudflare-dns.com gave no usable answer ($(one_line "${err}"))"
    fi
  fi
  if [[ -n "${edge_ip}" ]] && ((!reached)); then
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
      --resolve "${host}:443:${edge_ip}" "${url}/health" 2>"${err}")" || true
    if [[ "${code}" == 2?? ]]; then
      reached=1
      log "The server answers through the edge at ${edge_ip} after $((SECONDS + reach_timeout - deadline))s"
    elif [[ "${code}" =~ ^[1-9][0-9]{2}$ ]]; then
      # The edge answers 530 for a hostname it can't route to a tunnel yet.
      state="the edge at ${edge_ip} answered /health with HTTP ${code}"
    else
      state="no HTTP response from the edge at ${edge_ip} ($(one_line "${err}"))"
      edge_ip="" # Look the edge up again: the resolver may hand out another address next time.
    fi
  fi
  if ((reached)); then
    # Cloudflare's resolver must see the name. Google's, which has to ask the public nameservers, must
    # too when it answers; a Google outage alone does not fail a tunnel that works.
    rc=0
    doh_ipv4 "${host}" >/dev/null 2>"${err}" || rc=$?
    if ((rc == 1)); then
      state="the server answers, but cloudflare-dns.com does not resolve ${host} yet"
    elif ((rc != 0)); then
      state="the server answers, but cloudflare-dns.com gave no usable answer ($(one_line "${err}"))"
    else
      rc=0
      doh_ipv4 "${host}" https://dns.google/resolve >/dev/null 2>"${err}" || rc=$?
      if ((rc == 1)); then
        state="the server answers, but dns.google does not resolve ${host} yet"
      else
        ((rc == 0)) || log "dns.google gave no usable answer ($(one_line "${err}")); going on with cloudflare-dns.com's answer"
        break
      fi
    fi
  fi
  if ((SECONDS >= deadline)); then
    tail -n 50 "${log_file}" >&2
    die "the tunnel was not ready within ${reach_timeout}s (${state})"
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
