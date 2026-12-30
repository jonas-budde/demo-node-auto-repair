#!/usr/bin/env bash
# Runs all scenarios of the blog post in rounds. Each round gets fresh work nodes (recycle.sh).
# In a round the hardened victim (a node without the naive pod) and the naive victim fail at the same time.
# Usage: scripts/campaign.sh [config:run ...]   (all rounds: about 3 hours, logs into results/campaign.log)
set -uo pipefail
cd "$(dirname "$0")/.."
mkdir -p results

round() { # <config> <run-id> [only-hardened]
  local config="$1" run="$2" only="${3:-}"
  scripts/recycle.sh || { echo "recycle failed"; exit 1; }
  local naive_node idx=0 i=0 n
  naive_node=$(kubectl get pod -n naive -l app=podinfo -o jsonpath='{.items[0].spec.nodeName}')
  for n in $(kubectl get nodes -l pool=work -o jsonpath='{.items[*].metadata.name}'); do
    [ "$n" != "$naive_node" ] && { idx=$i; break; }
    i=$((i + 1))
  done
  echo "=== round $config $run: hardened victim index $idx, naive victim $naive_node"
  RUN="$run" scripts/run.sh persist "$config" "$idx" >"results/log-$config-$run-hardened.txt" 2>&1 &
  local a=$!
  if [ -z "$only" ]; then
    sleep 20
    RUN="$run" scripts/run.sh persist "$config" naive >"results/log-$config-$run-naive.txt" 2>&1 &
    local b=$!
    wait "$b"
  fi
  wait "$a"
  for f in results/log-$config-$run-*.txt; do grep -q "^done ->" "$f" || { echo "run failed: $f"; exit 1; }; done
}

if [ $# -gt 0 ]; then # scripts/campaign.sh default:r2 delete-scaleup:r2 ...
  for spec in "$@"; do round "${spec%%:*}" "${spec##*:}"; done
else
  round default r1
  round drain-reimage r1
  round delete-scaleup r1
  round invalid r1 only
  round default r2
  round default r3
fi
echo "campaign done"
