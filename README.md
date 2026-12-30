# demo-node-auto-repair

How fast does AKS node auto-repair fix a broken node? This demo breaks the kubelet on an AKS node and records what auto-repair does, with the default sequence and with the preview `remediator-config`.

Results and explanation: **[How Fast Does AKS Node Auto-Repair Really Fix a Broken Node?](https://jonas.garden/posts/aks-node-auto-repair/)**

![architecture](docs/architecture.png)

Lab test, not production guidance. Destroy after use.

## Contents

- `infra/` - OpenTofu with the AVM module for AKS: system pool (1 node, prober) and `work` pool (3 nodes), Log Analytics, Activity Log alert on reimage and redeploy
- `manifests/app.yaml` - hardened app (3 replicas, PDB), naive app (1 replica) and the prober
- `manifests/remediator-*.yaml` - preview configurations: drain and reimage, delete with scale-up, invalid JSON
- `scripts/run.sh` - breaks one work node and records node state, probes and events into `results/`
- `scripts/campaign.sh` - runs all rounds, each on fresh nodes (`scripts/recycle.sh`)

## Run

```bash
cp example.tfvars my.tfvars   # set your subscription ID
cd infra && tofu init && tofu apply -var-file=../my.tfvars && cd ..
az aks get-credentials -g autorepair-rg -n autorepair-aks --file kubeconfig
export KUBECONFIG=$PWD/kubeconfig && kubelogin convert-kubeconfig -l azurecli
kubectl apply -f manifests/app.yaml

scripts/run.sh persist default 0   # one scenario on work node 0
scripts/campaign.sh                # or all rounds (about 3 hours)
```

Scenarios: `stop` (reboot fixes it), `disable` (reboot fixes it), `persist` (survives a reboot, needs a reimage).

Use a fresh node per run, because AKS keeps the repair history per node.

## Clean up

The PDB blocks `tofu destroy` on the node pool. Delete the resource group instead: `az group delete -n autorepair-rg`.
