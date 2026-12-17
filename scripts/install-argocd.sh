#!/usr/bin/env bash
# Run ONCE on the VM. Installs ArgoCD and bootstraps the app-of-apps pointed
# at this repo. After this, every push to kargo-k3s-manifests (including the
# image-tag bumps CI commits automatically) gets picked up and applied by
# ArgoCD on its own - no more manual scripts/deploy.sh needed.
set -euo pipefail

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "--> 1. Installing ArgoCD..."
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd --server-side --force-conflicts -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

echo "--> 2. Waiting for ArgoCD to be ready..."
kubectl -n argocd wait --for=condition=available deployment/argocd-server --timeout=180s
kubectl -n argocd wait --for=condition=available deployment/argocd-repo-server --timeout=180s

echo "--> 3. Bootstrapping the app-of-apps..."
kubectl apply -f "$REPO_ROOT/argocd-apps/00-root-apps.yaml"

echo "--> 4. Running the regcred refresher once immediately (CronJob only fires every 45min)..."
kubectl -n kargoflow create job --from=cronjob/regcred-refresher "regcred-refresher-manual-$(date +%s)" 2>&1 || \
  echo "   (expected to fail until ArgoCD syncs kargoflow-regcred-refresher at least once - retry after that)"

echo "--> 5. Initial admin password:"
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
echo
echo
echo "=================================================="
echo "✅ ArgoCD installed. Watch sync progress with:"
echo "   kubectl get applications -n argocd"
echo
echo "To reach the ArgoCD UI from your laptop, in a separate terminal run:"
echo "   gcloud compute ssh kargoflow --zone=asia-south1-c --tunnel-through-iap -- -L 8080:localhost:8080"
echo "   (then, on the VM in that same session) kubectl -n argocd port-forward svc/argocd-server 8080:443"
echo "   then open https://localhost:8080 (user: admin, password printed above)"
echo "=================================================="
