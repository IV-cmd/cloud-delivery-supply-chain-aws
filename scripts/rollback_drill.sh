#!/usr/bin/env bash
# Rollback drill: pushes a release whose /healthz fails, times how long until the canary is aborted
# (from the push, so ArgoCD's poll counts), checks stable still answers, then reverts.
# Run on a clean main with kubectl access to the cluster.
set -euo pipefail
cd "$(dirname "$0")/.."
f=deploy/app/rollout.yaml
get() { kubectl -n prod get rollout delivery-app -o jsonpath="$1"; }
get '{.metadata.name}' >/dev/null # fails until Argo Rollouts runs the app
git pull -q --rebase
sed -i 's|^          ports:|          env: [{ name: FAIL_HEALTH, value: "1" }]\n          ports:|' "$f"
git commit -qm "drill: release with a failing /healthz" -- "$f"
git push -q origin HEAD:main
drill=$(git rev-parse HEAD)
undo() { # one command per line: set -e stops a failed revert loudly instead of skipping it
  git pull -q --rebase # CI may have committed on top
  git revert --no-edit "$drill" >/dev/null
  git push -q origin HEAD:main
}
trap undo EXIT # prod must end healthy whether the drill passes or fails
start=$(date +%s)
until [ "$(get '{.status.abort}')" = true ]; do
  if [ $(( $(date +%s) - start )) -gt 300 ]; then echo "no abort within 5 minutes, the SPEC target" >&2; exit 1; fi
  sleep 5
done
took=$(( $(date +%s) - start ))
kubectl get --raw /api/v1/namespaces/prod/services/delivery-app:80/proxy/healthz # stable still serves
echo " aborted after ${took}s"
