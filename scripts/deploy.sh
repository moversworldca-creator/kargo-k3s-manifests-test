#!/usr/bin/env bash
# Run this ON THE VM after a new backend/frontend image has been pushed to
# Artifact Registry by CI. Refreshes the :latest image in containerd's local
# cache (using the VM's own identity - no stored key, no Docker needed),
# applies the manifests, force-restarts both Deployments so they pick up the
# freshly-cached image, then waits for rollout.
set -euo pipefail

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REGISTRY="asia-south1-docker.pkg.dev/project-96045fb3-d331-4605-a48/kargoflow"

echo "--> 1. Getting a fresh access token for Artifact Registry..."
TOKEN=$(gcloud auth print-access-token)

echo "--> 2. Refreshing backend:latest in containerd's local image cache..."
sudo k3s ctr images pull "$REGISTRY/backend:latest" --user "oauth2accesstoken:$TOKEN"

echo "--> 3. Refreshing frontend:latest in containerd's local image cache..."
sudo k3s ctr images pull "$REGISTRY/frontend:latest" --user "oauth2accesstoken:$TOKEN"

echo "--> 4. Applying manifests (valkey, backend, frontend, ingress)..."
sudo kubectl apply -k "$REPO_ROOT/apps/kargoflow-valkey/base"
sudo kubectl -n kargoflow rollout status deployment/kargoflow-valkey --timeout=60s
sudo kubectl apply -k "$REPO_ROOT/apps/kargoflow-backend/overlays/test"
sudo kubectl apply -k "$REPO_ROOT/apps/kargoflow-frontend/overlays/test"
sudo kubectl apply -f "$REPO_ROOT/apps/kargoflow-ingress/ingress.yaml"

echo "--> 5. Force-restarting both Deployments so they pick up the refreshed image..."
sudo kubectl -n kargoflow rollout restart deployment/kargoflow-backend
sudo kubectl -n kargoflow rollout restart deployment/kargoflow-frontend

echo "--> 6. Waiting for rollout..."
sudo kubectl -n kargoflow rollout status deployment/kargoflow-backend --timeout=180s
sudo kubectl -n kargoflow rollout status deployment/kargoflow-frontend --timeout=120s

echo "--> 7. Collecting Django static files to the shared volume..."
BACKEND_POD=$(sudo kubectl -n kargoflow get pod -l app=kargoflow-backend -o jsonpath='{.items[0].metadata.name}')
sudo kubectl -n kargoflow exec "$BACKEND_POD" -- python manage.py collectstatic --noinput || true

echo
echo "✅ Deploy complete."
