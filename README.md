# kargo-k3s-manifests

Kustomize-based k3s manifests for the KargoFlow platform (`kargoflow-backend`, `kargoflow-frontend`,
`kargoflow-database`, `kargoflow-ingress`), deployed to the `kargoflow` namespace on the `kargoflow`
GCE VM (`asia-south1-c`).

No secrets are committed here - they're created on the VM by `scripts/bootstrap-db.sh` and read
by the Deployments via `secretKeyRef`.

Images are built by GitHub Actions (Workload Identity Federation, no stored keys) in the
`KargoFlow` and `KargoFlow-client` repos and pushed to GCP Artifact Registry:
`asia-south1-docker.pkg.dev/project-96045fb3-d331-4605-a48/kargoflow/{backend,frontend}`.

## Order of operations (on the VM, via `gcloud compute ssh kargoflow --zone=asia-south1-c --tunnel-through-iap`)

**One-time setup:**
1. `scripts/bootstrap-db.sh` - creates secrets, the CNPG Postgres cluster, and bootstraps it with
   the backend repo's own real `docker/postgres/init/*` scripts (not reimplemented). Safe to
   re-run - it detects an existing cluster and skips.
2. `scripts/install-argocd.sh` - installs ArgoCD and the app-of-apps pointed at this repo.

**From then on, deploys are automatic:** CI in `KargoFlow`/`KargoFlow-client` builds the image,
pushes it to Artifact Registry, then commits the new tag into this repo
(`apps/.../overlays/prod/kustomization.yaml`). ArgoCD notices the commit (polls every ~3min) and
applies it. The `kargoflow-regcred-refresher` CronJob keeps the `regcred` imagePullSecret valid
every 45min (metadata-server token, no stored key) so kubelet can actually pull the new image.

**Still manual, whenever the backend has new migrations:** `scripts/migrate.sh` - runs
`manage.py migrate` as a one-off Job using the dedicated migration-only DB login. ArgoCD doesn't
run this for you (it's not a resource it manages).

**`scripts/deploy.sh` is now only a manual fallback** (e.g. if ArgoCD is down or you want to force
a sync immediately instead of waiting for its poll interval) - the normal path is CI → auto-commit
→ ArgoCD.

## Why `imagePullPolicy: IfNotPresent` and not `Always`

This VM has no ongoing registry credential for kubelet's normal pull path (no `imagePullSecret`,
no refreshing token, no credential-provider plugin configured) - only a one-off
`k3s ctr images pull` with a short-lived token works, which is what `scripts/deploy.sh` and
`scripts/migrate.sh` do before applying/running anything. `Always` would make kubelet try to
pull on every pod start and fail outside of that script.
# kargo-k3s-manifests-test
# kargo-k3s-manifests-test
