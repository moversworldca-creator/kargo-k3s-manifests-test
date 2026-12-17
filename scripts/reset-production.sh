#!/usr/bin/env bash
# Permanently reset all KargoFlow production data on the k3s VM.
# This removes PostgreSQL, media, static, and Valkey persistent data, creates
# fresh credentials, bootstraps PostgreSQL, restores GitOps, and runs Django
# migrations with the backend image pinned in the production overlay.
set -euo pipefail

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
NAMESPACE="kargoflow"
ARGO_NAMESPACE="argocd"
ARGO_CONTROLLER="argocd-application-controller"
CLUSTER_NAME="kargoflow-db"
ENV_FILE="$HOME/.kargoflow.env"
CONFIRMATION="RESET kargoflow"
ARGO_KIND=""
ARGO_STOPPED=false

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"
}

resume_argocd() {
  if [ "$ARGO_STOPPED" = true ] && [ -n "$ARGO_KIND" ]; then
    echo "Restoring the ArgoCD application controller..."
    kubectl -n "$ARGO_NAMESPACE" scale "$ARGO_KIND/$ARGO_CONTROLLER" --replicas=1
    kubectl -n "$ARGO_NAMESPACE" rollout status "$ARGO_KIND/$ARGO_CONTROLLER" --timeout=180s
    ARGO_STOPPED=false
  fi
}

on_error() {
  local exit_code=$?
  echo >&2
  echo "RESET FAILED with exit code $exit_code." >&2
  if [ "$ARGO_STOPPED" = true ]; then
    echo "ArgoCD remains stopped to prevent an incomplete state from being reconciled." >&2
    echo "After correcting the problem, restore it with:" >&2
    echo "  kubectl -n $ARGO_NAMESPACE scale $ARGO_KIND/$ARGO_CONTROLLER --replicas=1" >&2
  fi
  exit "$exit_code"
}

trap on_error ERR

require_command kubectl
require_command git
require_command openssl
require_command tar

kubectl cluster-info >/dev/null
kubectl get namespace "$NAMESPACE" >/dev/null
kubectl get namespace "$ARGO_NAMESPACE" >/dev/null

CURRENT_CONTEXT="$(kubectl config current-context)"
NODE_NAMES="$(kubectl get nodes -o name | paste -sd ',')"

if kubectl -n "$ARGO_NAMESPACE" get statefulset "$ARGO_CONTROLLER" >/dev/null 2>&1; then
  ARGO_KIND="statefulset"
elif kubectl -n "$ARGO_NAMESPACE" get deployment "$ARGO_CONTROLLER" >/dev/null 2>&1; then
  ARGO_KIND="deployment"
else
  fail "ArgoCD application controller not found as a StatefulSet or Deployment."
fi

mapfile -t DATABASE_PVCS < <(
  kubectl -n "$NAMESPACE" get pvc \
    -l "cnpg.io/cluster=$CLUSTER_NAME" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
)

APPLICATION_PVCS=(
  kargoflow-static-pvc
  kargoflow-media-pvc
  kargoflow-valkey-pvc
)

echo "KargoFlow production reset"
echo
echo "Kubernetes context: $CURRENT_CONTEXT"
echo "Kubernetes nodes:   $NODE_NAMES"
echo "Namespace:          $NAMESPACE"
echo "Postgres cluster:   $CLUSTER_NAME"
echo "Credential file:    $ENV_FILE"
echo "Backend SQL branch: ${KARGOFLOW_BACKEND_BRANCH:-Balance}"
echo
echo "Application PVC targets:"
printf '  %s\n' "${APPLICATION_PVCS[@]}"
echo "Database PVC targets discovered by cluster label:"
if [ "${#DATABASE_PVCS[@]}" -eq 0 ]; then
  echo "  none found"
else
  printf '  %s\n' "${DATABASE_PVCS[@]}"
fi
echo
echo "This permanently deletes the database, users, MFA records, audit records,"
echo "uploaded media, collected static files, and Valkey data."
echo
read -r -p "Type '$CONFIRMATION' to continue: " answer
[ "$answer" = "$CONFIRMATION" ] || fail "Confirmation did not match. Nothing was changed."

echo "Stopping ArgoCD reconciliation..."
kubectl -n "$ARGO_NAMESPACE" scale "$ARGO_KIND/$ARGO_CONTROLLER" --replicas=0
kubectl -n "$ARGO_NAMESPACE" wait \
  --for=jsonpath='{.status.readyReplicas}'=0 \
  "$ARGO_KIND/$ARGO_CONTROLLER" --timeout=120s 2>/dev/null || true
ARGO_STOPPED=true

echo "Stopping application workloads..."
for deployment in kargoflow-backend kargoflow-frontend kargoflow-valkey; do
  if kubectl -n "$NAMESPACE" get deployment "$deployment" >/dev/null 2>&1; then
    kubectl -n "$NAMESPACE" scale "deployment/$deployment" --replicas=0
  fi
done

echo "Deleting the CloudNativePG cluster..."
kubectl -n "$NAMESPACE" delete \
  "cluster.postgresql.cnpg.io/$CLUSTER_NAME" \
  --ignore-not-found --wait=true --timeout=180s

echo "Deleting application PVCs..."
for pvc in "${APPLICATION_PVCS[@]}"; do
  kubectl -n "$NAMESPACE" delete "pvc/$pvc" \
    --ignore-not-found --wait=true --timeout=120s
done

echo "Deleting database PVCs discovered before cluster removal..."
for pvc in "${DATABASE_PVCS[@]}"; do
  [ -n "$pvc" ] || continue
  kubectl -n "$NAMESPACE" delete "pvc/$pvc" \
    --ignore-not-found --wait=true --timeout=120s
done

mapfile -t REMAINING_DATABASE_PVCS < <(
  kubectl -n "$NAMESPACE" get pvc \
    -l "cnpg.io/cluster=$CLUSTER_NAME" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
)
[ "${#REMAINING_DATABASE_PVCS[@]}" -eq 0 ] || \
  fail "Database PVCs remain: ${REMAINING_DATABASE_PVCS[*]}"

echo "Deleting old application and database credentials..."
kubectl -n "$NAMESPACE" delete secret \
  kargoflow-db-superuser \
  kargoflow-db-secrets \
  kargoflow-app-secrets \
  --ignore-not-found

if [ -f "$ENV_FILE" ]; then
  rm -f -- "$ENV_FILE"
fi

echo "Bootstrapping a fresh database..."
bash "$SCRIPT_DIR/bootstrap-db.sh"

echo "Restoring ArgoCD reconciliation..."
resume_argocd

echo "Waiting for ArgoCD to restore the application deployments..."
for deployment in kargoflow-backend kargoflow-frontend kargoflow-valkey; do
  kubectl -n "$NAMESPACE" rollout status "deployment/$deployment" --timeout=300s
done

BACKEND_TAG="$(
  sed -n 's/^[[:space:]]*newTag:[[:space:]]*//p' \
    "$REPO_ROOT/apps/kargoflow-backend/overlays/test/kustomization.yaml" | head -n 1
)"
[ -n "$BACKEND_TAG" ] || fail "Could not read the production backend image tag."

echo "Running Django migrations with backend image tag $BACKEND_TAG..."
IMAGE_TAG="$BACKEND_TAG" bash "$SCRIPT_DIR/migrate.sh"

echo "Collecting Django static files..."
BACKEND_POD="$(
  kubectl -n "$NAMESPACE" get pod \
    -l app=kargoflow-backend \
    -o jsonpath='{.items[0].metadata.name}'
)"
kubectl -n "$NAMESPACE" exec "$BACKEND_POD" -- \
  python manage.py collectstatic --noinput

echo
echo "Reset complete. Current production resources:"
kubectl -n "$NAMESPACE" get pods,pvc
kubectl -n "$ARGO_NAMESPACE" get applications
echo
echo "Create the initial platform administrator with python manage.py seed_core_saas."
