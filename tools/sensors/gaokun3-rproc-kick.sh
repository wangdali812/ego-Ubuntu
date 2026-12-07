#!/usr/bin/env bash
# Idempotent boot-time kick for any offline ADSP/CDSP/SLPI remoteproc
set -euo pipefail
for r in /sys/class/remoteproc/remoteproc*; do
  [[ -e "$r/state" ]] || continue
  st="$(cat "$r/state" 2>/dev/null || true)"
  name="$(cat "$r/name" 2>/dev/null || basename "$r")"
  case "$st" in
    running|attached) ;;
    *)
      logger -t gaokun3-rproc "Starting $name ($r) from state '$st'" 2>/dev/null || true
      echo start > "$r/state" 2>/dev/null || true
      ;;
  esac
done