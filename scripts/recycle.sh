#!/usr/bin/env bash
# Replace all work nodes with fresh ones (AKS keeps repair history per node).
# Scales the workloads to zero first, otherwise the PDB blocks the node pool scale-down.
set -euo pipefail
RG="${RG:-autorepair-rg}"
CLUSTER="${CLUSTER:-autorepair-aks}"

kubectl delete configmap remediator-config -n kube-system --ignore-not-found
kubectl scale deploy/podinfo -n demo --replicas=0
kubectl scale deploy/podinfo -n naive --replicas=0
# The CLI sometimes gets "Unauthorized" while polling a long operation; wait for the pool and retry.
scale() {
  local n
  for n in 1 2 3; do
    az aks nodepool scale -g "$RG" --cluster-name "$CLUSTER" -n work --node-count "$1" --only-show-errors -o none && break
    while [ "$(az aks nodepool show -g "$RG" --cluster-name "$CLUSTER" -n work --query provisioningState -o tsv 2>/dev/null)" = Scaling ]; do sleep 20; done
  done
  [ "$(az aks nodepool show -g "$RG" --cluster-name "$CLUSTER" -n work --query count -o tsv)" = "$1" ]
}
scale 0
scale 3
kubectl scale deploy/podinfo -n demo --replicas=3
kubectl scale deploy/podinfo -n naive --replicas=1
kubectl rollout status deploy/podinfo -n demo --timeout=300s
kubectl rollout status deploy/podinfo -n naive --timeout=300s
kubectl get nodes -l pool=work
