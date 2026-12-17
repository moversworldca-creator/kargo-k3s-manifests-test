#!/usr/bin/env bash
# Run Django migrations as a one-off Job, using the migration-only DB login
# (never the runtime tenant/platform logins). Pulls all credentials straight
# from the existing kargoflow-db-secrets / kargoflow-app-secrets Secrets - no
# local plaintext file needed.
set -euo pipefail

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
TAG="${IMAGE_TAG:-latest}"
REGISTRY="asia-south1-docker.pkg.dev/project-96045fb3-d331-4605-a48/kargoflow"
JOB_NAME="kargoflow-migrate-$(date +%s)"

# No manual pre-pull here: the 'regcred' Secret (kept fresh by the
# regcred-refresher CronJob) lets kubelet pull this itself, same as every
# other deployment. A prior version of this script pre-pulled via `k3s ctr`
# directly, but that writes into containerd's default namespace, not the
# k8s.io namespace kubelet/CRI actually reads from - it never did anything
# useful and masked the real requirement (imagePullSecrets below).
kubectl -n kargoflow delete job -l app=kargoflow-migrate --ignore-not-found

cat <<EOF | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: $JOB_NAME
  namespace: kargoflow
  labels:
    app: kargoflow-migrate
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        app: kargoflow-migrate
    spec:
      restartPolicy: Never
      imagePullSecrets:
        - name: regcred
      containers:
        - name: migrate
          image: $REGISTRY/backend:$TAG
          imagePullPolicy: IfNotPresent
          # --fake-initial: the real schema is loaded once via raw SQL by
          # bootstrap_postgres.sh (docker/postgres/init/20-schema.sql), not
          # by Django. This tells migrate "these tables already exist,
          # record them as applied" instead of trying CREATE TABLE on top
          # of what's already there. Safe on every run, not just the first:
          # it only affects an app's not-yet-recorded initial migration,
          # and only when the matching table is already present.
          command: ["python", "manage.py", "migrate", "--noinput", "--fake-initial"]
          env:
            - name: DJANGO_SETTINGS_MODULE
              value: "kargoflow_project.settings"
            - name: DJANGO_DEBUG
              value: "false"
            - name: ALLOWED_HOSTS
              value: "test-app.kargoflow.net,test-admin.kargoflow.net"
            - name: PASSWORD_RESET_URL
              value: "https://test-app.kargoflow.net/reset-password"
            - name: KARGOFLOW_DB_MODE
              value: "migration"
            # settings.py rejects DB_PASSWORD/PLATFORM_DB_PASSWORD as
            # insecure placeholders if unset, BEFORE it applies the
            # migration-mode credential override below - so these must be
            # real values even though they get replaced immediately after.
            - name: DB_PASSWORD
              valueFrom:
                secretKeyRef: {name: kargoflow-db-secrets, key: KARGOFLOW_TENANT_DB_PASSWORD}
            - name: PLATFORM_DB_PASSWORD
              valueFrom:
                secretKeyRef: {name: kargoflow-db-secrets, key: KARGOFLOW_PLATFORM_DB_PASSWORD}
            - name: DB_HOST
              value: "kargoflow-db-rw"
            - name: DB_PORT
              value: "5432"
            - name: DB_NAME
              valueFrom:
                secretKeyRef: {name: kargoflow-db-secrets, key: KARGOFLOW_DB_NAME}
            - name: MIGRATION_DB_USER
              valueFrom:
                secretKeyRef: {name: kargoflow-db-secrets, key: KARGOFLOW_MIGRATION_DB_USER}
            - name: MIGRATION_DB_PASSWORD
              valueFrom:
                secretKeyRef: {name: kargoflow-db-secrets, key: KARGOFLOW_MIGRATION_DB_PASSWORD}
            - name: DJANGO_SECRET_KEY
              valueFrom:
                secretKeyRef: {name: kargoflow-app-secrets, key: DJANGO_SECRET_KEY}
EOF

echo "--> Waiting for migration to complete..."
kubectl -n kargoflow wait --for=condition=complete "job/$JOB_NAME" --timeout=180s || {
  echo "❌ Migration failed. Logs:"
  kubectl -n kargoflow logs "job/$JOB_NAME"
  exit 1
}
kubectl -n kargoflow logs "job/$JOB_NAME"

echo "--> Granting runtime SELECT on django_migrations..."
PRIMARY_POD=$(kubectl -n kargoflow get pod -l "cnpg.io/cluster=kargoflow-db,role=primary" -o jsonpath='{.items[0].metadata.name}')
DB_NAME=$(kubectl -n kargoflow get secret kargoflow-db-secrets -o jsonpath='{.data.KARGOFLOW_DB_NAME}' | base64 -d)
kubectl -n kargoflow exec -i "$PRIMARY_POD" -c postgres -- psql -U postgres -d "$DB_NAME" <<'SQL'
GRANT SELECT ON TABLE public.django_migrations TO crm_app_readwrite, crm_platform_runtime;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.django_migrations FROM crm_app_readwrite, crm_platform_runtime;
SQL

echo
echo "✅ Migrations applied."
