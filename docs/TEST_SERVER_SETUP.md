# Test server setup (same stages as the prod K3s Deployment Guide)

Hosts: `test-app`, `test-admin`, `test-api.kargoflow.net`. Branch deployed: `Balance`.
Stages 0-3 of the prod guide (project, `karo` network + firewall, service account, Artifact
Registry, WIF) are shared and already done - do not repeat them.

## Names
```bash
export PROJECT_ID="project-96045fb3-d331-4605-a48"
export REGION="asia-south1" ZONE="asia-south1-c"
export VPC_NAME="karo" SUBNET_NAME="kargo" SA_NAME="kargoflow"
export VM_NAME="kargoflow-test"
```

## Stage 4 - Create the VM (laptop)
```bash
gcloud compute addresses create kargoflow-test-ip --region="$REGION"
gcloud compute instances create "$VM_NAME" \
  --project="$PROJECT_ID" --zone="$ZONE" \
  --machine-type=e2-standard-2 \
  --network="$VPC_NAME" --subnet="$SUBNET_NAME" \
  --address=kargoflow-test-ip \
  --image-family=ubuntu-minimal-2404-lts-amd64 --image-project=ubuntu-os-cloud \
  --boot-disk-size=50GB --boot-disk-type=pd-balanced \
  --service-account="$SA_NAME@$PROJECT_ID.iam.gserviceaccount.com" --scopes=cloud-platform \
  --tags=http-server,https-server
gcloud compute addresses describe kargoflow-test-ip --region="$REGION" --format='get(address)'
```
Add 3 DNS A-records (`test-app`, `test-admin`, `test-api`) pointing to that IP.

## Stage 5 - Connect and prepare
```bash
gcloud compute ssh "$VM_NAME" --zone="$ZONE" --tunnel-through-iap
sudo apt-get update && sudo apt-get install -y curl git openssl apt-transport-https ca-certificates
```

## Stage 6 - K3s (same flags as prod)
```bash
curl -sfL https://get.k3s.io | sh -s - --write-kubeconfig-mode 644 --disable servicelb
mkdir -p ~/.kube && sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config
sudo chown "$(id -u):$(id -g)" ~/.kube/config && chmod 600 ~/.kube/config
echo 'export KUBECONFIG=~/.kube/config' >> ~/.bashrc && export KUBECONFIG=~/.kube/config
kubectl get nodes -o wide          # Ready
```

## Stage 7 - cert-manager, ClusterIssuer, CloudNativePG
Use the SAME versions as prod (guide: cert-manager v1.14.4, CNPG 1.22.2; confirm on prod with
`kubectl -n cnpg-system get deploy -o wide`).
```bash
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.14.4/cert-manager.yaml
kubectl -n cert-manager wait --for=condition=available deployment --all --timeout=180s
cat <<'YAML' | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt
spec:
  acme:
    email: admin@kargoflow.net
    privateKeySecretRef:
      name: letsencrypt-account-key
    server: https://acme-v02.api.letsencrypt.org/directory
    solvers:
      - http01:
          ingress:
            class: traefik
YAML
kubectl get clusterissuer letsencrypt
kubectl apply --server-side --force-conflicts -f \
  https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-1.22/releases/cnpg-1.22.2.yaml
kubectl -n cnpg-system wait --for=condition=available deployment --all --timeout=180s
```

## Stage 8 - Clone the TEST repo, DB secrets + database
`bootstrap-db.sh` creates the namespace, the DB + app secrets and the CNPG cluster itself, so do
NOT hand-create `kargoflow-db-*` secrets first (it would then refuse without `--upgrade`).
```bash
git clone https://github.com/moversworldca-creator/kargo-k3s-manifests-test.git
cd kargo-k3s-manifests-test
KARGOFLOW_BACKEND_BRANCH=Balance bash scripts/bootstrap-db.sh
kubectl -n kargoflow get cluster kargoflow-db
```
Two more secrets the backend needs that no script creates (use TEST values, not prod's):
```bash
kubectl -n kargoflow create secret generic kargoflow-credential-encryption \
  --from-literal=KARGOFLOW_SECRET_STORE_KEY="$(openssl rand -base64 32 | tr '+/' '-_')" \
  --dry-run=client -o yaml | kubectl apply -f -
# Google mailbox OAuth: separate test client; redirect URI must be registered in Google console
kubectl -n kargoflow create secret generic kargoflow-google-oauth \
  --from-literal=GOOGLE_OAUTH_CLIENT_ID='<test client id or placeholder>' \
  --from-literal=GOOGLE_OAUTH_CLIENT_SECRET='<test secret or placeholder>' \
  --from-literal=KARGOFLOW_MAILBOX_OAUTH_REDIRECT_URI='https://test-app.kargoflow.net/<oauth-callback-path-used-in-prod>' \
  --dry-run=client -o yaml | kubectl apply -f -
```

## Stage 9 - ArgoCD + App-of-Apps (watches this repo's argocd-apps/)
```bash
bash scripts/install-argocd.sh
kubectl get applications -n argocd
```
Backend/frontend stay Progressing until CI pushes a real image tag (overlay tags start as `placeholder`).

## Stage 12 - Registry login (do BEFORE the first migration/sync)
This server is not a GCE VM, so there is no metadata-server token; the
regcred-refresher CronJob was removed. Use a read-only service-account key
(non-expiring, so nothing needs renewing). On a machine with gcloud:
```bash
gcloud iam service-accounts create kargoflow-test-pull --project=project-96045fb3-d331-4605-a48
gcloud artifacts repositories add-iam-policy-binding kargoflow --location=asia-south1 --project=project-96045fb3-d331-4605-a48 \
  --member="serviceAccount:kargoflow-test-pull@project-96045fb3-d331-4605-a48.iam.gserviceaccount.com" --role=roles/artifactregistry.reader
gcloud iam service-accounts keys create ~/kargoflow-test-pull.json --iam-account=kargoflow-test-pull@project-96045fb3-d331-4605-a48.iam.gserviceaccount.com
```
Copy the JSON to the server (never commit it), then:
```bash
kubectl create namespace kargoflow --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kargoflow create secret docker-registry regcred \
  --docker-server=asia-south1-docker.pkg.dev --docker-username=_json_key \
  --docker-password="$(cat ~/kargoflow-test-pull.json)"
shred -u ~/kargoflow-test-pull.json
```
Rotate: create a new key, recreate the secret, delete the old key.

## Stage 11 - Migrations
Automatic: ArgoCD PreSync Job `kargoflow-migrate` runs on every sync of the backend app.
Manual fallback: `IMAGE_TAG=<sha> bash scripts/migrate.sh`.

## Stage 15 - First deploy (from your laptop)
Add repo secret `TEST_MANIFESTS_REPO_PAT` (write access to this repo) in `KargoFlow` and
`KargoFlow-client`, then push to `Balance`. CI builds `:<sha>`, bumps `apps/*/overlays/test`,
ArgoCD syncs. Watch: `kubectl -n argocd get applications -w`.

## Stage 13/14 - Certificates and smoke tests
```bash
kubectl -n kargoflow get certificates          # kargoflow-app-tls, kargoflow-admin-tls, kargoflow-api-tls READY True
curl -i https://test-api.kargoflow.net/api/health/
curl -i https://test-app.kargoflow.net/
curl -i https://test-admin.kargoflow.net/      # 302 -> /platform-admin/
```

## Rules for this server
Sandbox keys only (Twilio, Postmark, Stripe, Google). Never load raw prod data.
Never run these scripts against the prod VM (they default to the test overlay).
