#!/usr/bin/env bash
# Recover SLPI / SSC sensor chain after SLPI SSR crash or FastRPC disconnect.
set -euo pipefail

TAG="gaokun3-ssc-recover"
STATE_FILE="/run/gaokun3-ssc-recover.state"
MAX_RUNS=5
MIN_GAP=120

say() { logger -t "$TAG" "$*" 2>/dev/null || echo "[$TAG] $*"; }
uptime_s() { awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0; }

slpi_state() {
  local r
  for r in /sys/class/remoteproc/remoteproc*; do
    [[ "$(cat "$r/name" 2>/dev/null || true)" == "slpi" ]] || continue
    cat "$r/state" 2>/dev/null || true
    return 0
  done
  return 0
}

now="$(uptime_s)"
runs=0
last_end=0
if [[ -r "$STATE_FILE" ]]; then
  . "$STATE_FILE" || true
fi

if (( runs >= MAX_RUNS )); then
  say "Already recovered $runs times this boot (max $MAX_RUNS); skipping."
  exit 0
fi
if (( last_end > 0 && now - last_end < MIN_GAP )); then
  say "Last recovery was $((now - last_end))s ago (< ${MIN_GAP}s); skipping."
  exit 0
fi

runs=$((runs + 1))
printf 'runs=%d\nlast_end=%d\n' "$runs" "$last_end" > "$STATE_FILE"
say "Starting recovery #$runs (slpi=$(slpi_state))"

i=0
while [[ "$(slpi_state)" != "running" ]] && (( i < 60 )); do
  sleep 1
  i=$((i + 1))
done
if [[ "$(slpi_state)" != "running" ]]; then
  say "SLPI did not return to running within 60s (state=$(slpi_state)); aborting."
  printf 'runs=%d\nlast_end=%d\n' "$runs" "$(uptime_s)" > "$STATE_FILE"
  exit 1
fi
sleep 5

systemctl stop iio-sensor-proxy.service 2>/dev/null || true
systemctl stop hexagonrpcd-sdsp.service 2>/dev/null || true
pids="$(pidof hexagonrpcd 2>/dev/null || true)"
if [[ -n "$pids" ]]; then
  say "Cleaning stray hexagonrpcd pids: $pids"
  kill $pids 2>/dev/null || true
  sleep 2
  pids="$(pidof hexagonrpcd 2>/dev/null || true)"
  [[ -n "$pids" ]] && kill -9 $pids 2>/dev/null || true
fi
sleep 2

systemctl start hexagonrpcd-sdsp.service || true
sleep 5
systemctl start iio-sensor-proxy.service || true

printf 'runs=%d\nlast_end=%d\n' "$runs" "$(uptime_s)" > "$STATE_FILE"
say "Recovery #$runs complete."