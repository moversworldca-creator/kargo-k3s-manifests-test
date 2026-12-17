# kargo-k3s-manifests-test

Copy of `kargo-k3s-manifests` for the TEST server (its own GCE VM + k3s). Production lives in
`kargo-k3s-manifests` and is untouched by this repo.

- Public hosts: `test-app`, `test-admin`, `test-api.kargoflow.net`.
- CI on the `Balance` branch of `KargoFlow` / `KargoFlow-client` commits image tags into
  `apps/*/overlays/test/kustomization.yaml` here; this cluster's ArgoCD syncs them.
- Migrations run automatically (ArgoCD PreSync Job in `apps/kargoflow-backend/overlays/test`).
- Setup on the VM: `KARGOFLOW_BACKEND_BRANCH=Balance scripts/bootstrap-db.sh`, then `scripts/install-argocd.sh`.
- Use sandbox/test keys only (Twilio, Postmark, Stripe, Google OAuth). Never copy raw prod data here.
- `README.md` and `docs/` are inherited from prod and still describe prod hosts/names.
