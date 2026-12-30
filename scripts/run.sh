#!/usr/bin/env bash
# Usage: [RUN=r1] scripts/run.sh <stop|disable|persist> [default|drain-reimage|delete-scaleup|invalid] [node-index|naive]
#   stop     systemctl stop kubelet on one work node (comes back after a reboot)
#   disable  systemctl disable --now kubelet (AKS starts kubelet again on boot, so a reboot fixes it)
#   persist  systemd drop-in that makes kubelet fail to start (survives a reboot, only a reimage fixes it)
#   config invalid: applies drain-reimage, then a broken JSON on top; the events show which one stays in effect
#   node "naive": the node that hosts the single-replica workload in namespace naive
# Each scenario uses its own work node (0, 1, 2, or run scripts/recycle.sh) because AKS keeps repair history per node:
# a recently repaired node skips straight to the next repair action.
# Records node state, prober output and events into results/<scenario>-<config>/.
set -euo pipefail

SCENARIO="${1:?stop|disable}"
CONFIG="${2:-default}"
IDX="${3:-0}"
RG="${RG:-autorepair-rg}"
CLUSTER="${CLUSTER:-autorepair-aks}"
TIMEOUT="${TIMEOUT:-4500}"
cd "$(dirname "$0")/.."
# The API server sometimes answers with a TLS handshake timeout; retry everything except streaming calls.
kubectl() {
  local n
  for n in 1 2 3 4 5 6; do
    command kubectl "$@" && return 0
    case " $* " in *" -f "*|*" logs "*) return 1 ;; esac
    sleep 10
  done
  return 1
}
OUT="results/${SCENARIO}-${CONFIG}${IDX/#naive/-naive}${RUN:+-$RUN}"
mkdir -p "$OUT"

case "$CONFIG" in
  default) kubectl delete configmap remediator-config -n kube-system --ignore-not-found ;;
  drain-reimage) kubectl apply -f manifests/remediator-drain-reimage.yaml ;;
  delete-scaleup) kubectl apply -f manifests/remediator-delete-scaleup.yaml ;;
  invalid)
    kubectl apply -f manifests/remediator-drain-reimage.yaml
    echo "waiting 120 s for the valid config to load"; sleep 120
    kubectl apply -f manifests/remediator-invalid.yaml ;;
  *) echo "unknown config $CONFIG"; exit 1 ;;
esac
# The platform reads the ConfigMap at its own interval.
[ "$CONFIG" = default ] || { echo "waiting 120 s for the config to load"; sleep 120; }

kubectl rollout status deploy/podinfo deploy/prober -n demo --timeout=300s
kubectl rollout status deploy/podinfo -n naive --timeout=300s
if [ "$IDX" = naive ]; then
  VICTIM=$(kubectl get pod -n naive -l app=podinfo -o jsonpath='{.items[0].spec.nodeName}')
else
  VICTIM=$(kubectl get nodes -l pool=work -o jsonpath="{.items[$IDX].metadata.name}")
fi
PID=$(kubectl get node "$VICTIM" -o jsonpath='{.spec.providerID}')
VMSS=$(echo "$PID" | sed -E 's#.*/virtualMachineScaleSets/([^/]+)/.*#\1#')
IID=$(echo "$PID" | sed -E 's#.*/virtualMachines/([0-9]+)$#\1#')
NRG=$(echo "$PID" | sed -E 's#.*/resourceGroups/([^/]+)/.*#\1#')
echo "victim=$VICTIM vmss=$VMSS instance=$IID rg=$NRG" | tee "$OUT/victim.txt"
kubectl get pods -A -o wide | grep -E "^(demo|naive|NAMESPACE)" >"$OUT/pods-before.txt"

(while true; do kubectl logs -f deploy/prober -n demo -c prober --since=2s 2>/dev/null; sleep 1; done) >"$OUT/prober.log" &
LOGS=$!
(while true; do kubectl logs -f deploy/prober -n demo -c prober-naive --since=2s 2>/dev/null; sleep 1; done) >"$OUT/prober-naive.log" &
LOGS2=$!
(while true; do
  now=$(date +%s)
  kubectl get nodes -o json 2>/dev/null | python3 -c '
import json,sys
now=sys.argv[1]
for n in json.load(sys.stdin)["items"]:
    r=[c["status"] for c in n["status"]["conditions"] if c["type"]=="Ready"][0]
    print(now,n["metadata"]["name"],r,n["status"]["nodeInfo"]["bootID"][:8],sep="\t")
' "$now" >>"$OUT/nodes.tsv" || true
  sleep 5
done) &
POLL=$!
# kill the kubectl children too, otherwise they keep appending to the logs
cleanup() { for p in $LOGS $LOGS2 $POLL; do kill $(pgrep -P "$p") "$p" 2>/dev/null || true; done; }
trap cleanup EXIT

case "$SCENARIO" in
  stop)    CMD='systemctl stop kubelet' ;;
  disable) CMD='systemctl disable --now kubelet' ;;
  # a drop-in lives in /etc and survives a reboot (systemctl mask fails: the unit is in /etc already)
  persist) CMD='mkdir -p /etc/systemd/system/kubelet.service.d && printf "[Service]\nExecStartPre=/bin/false\n" > /etc/systemd/system/kubelet.service.d/99-break.conf && systemctl daemon-reload && systemctl restart kubelet || true' ;;
  *) echo "unknown scenario"; exit 1 ;;
esac

date +%s >"$OUT/t0"
echo "T0=$(cat "$OUT/t0") breaking: $CMD"
az vmss run-command invoke -g "$NRG" -n "$VMSS" --instance-id "$IID" \
  --command-id RunShellScript --scripts "$CMD" --only-show-errors -o none

# Wait for NotReady, then for the victim Ready again (or gone, with delete) and all work nodes Ready.
seen_notready=0
start=$(date +%s)
while :; do
  st=$(command kubectl get node "$VICTIM" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>&1 || true)
  # an API timeout is not a node state; only a NotFound error means the node is gone
  case "$st" in *NotFound*) st=Gone ;; True|False|Unknown) ;; *) sleep 5; continue ;; esac
  ready=$(kubectl get nodes -l pool=work --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l | tr -d ' ' || true)
  ready=${ready:-0}
  [ "$st" != True ] && seen_notready=1
  [ "$seen_notready" = 1 ] && [ "$st" != Unknown ] && [ "$st" != False ] && [ "$ready" -ge 3 ] && break
  [ $(($(date +%s) - start)) -gt "$TIMEOUT" ] && { echo "timeout"; break; }
  sleep 10
done
echo "recovered after $(($(date +%s) - $(cat "$OUT/t0"))) s"
sleep 90

for i in 1 2 3 4 5; do command kubectl get events -A -o json >"$OUT/events.json" && break; sleep 5; done
kubectl get node "$VICTIM" -o json >"$OUT/node.json" 2>/dev/null || true
kubectl get pods -A -o wide | grep -E "^(demo|naive|NAMESPACE)" >"$OUT/pods-after.txt"
kubectl describe node "$VICTIM" >"$OUT/describe-node.txt" 2>/dev/null || true
echo "done -> $OUT"
