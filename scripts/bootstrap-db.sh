#!/usr/bin/env bash
# Run ONCE on the VM, before the first deploy. Creates the DB secrets, the
# CNPG Postgres cluster, and bootstraps it with the REAL, unmodified init
# scripts from the KargoFlow backend repo (docker/postgres/init/*) - nothing
# here reimplements that SQL, it just runs the repo's own files in order.
set -euo pipefail

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$HOME/.kargoflow.env"
BACKEND_REPO_URL="${KARGOFLOW_BACKEND_REPO_URL:-https://github.com/moversworldca-creator/KargoFlow.git}"
BACKEND_BRANCH="${KARGOFLOW_BACKEND_BRANCH:-Balance}"
SRC_DIR="$HOME/kargoflow-src"

# Recovery is explicit and never reads or overwrites local credentials.
RECOVER_EMPTY=false
UPGRADE=false
case "${1:-}" in
  "") ;;
  --recover-empty) RECOVER_EMPTY=true ;;
  --upgrade) UPGRADE=true ;;
  *) echo "Usage: $0 [--recover-empty|--upgrade]" >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { echo "Too many arguments" >&2; exit 2; }

if kubectl -n kargoflow get secret kargoflow-db-secrets >/dev/null 2>&1; then
  if [[ "$RECOVER_EMPTY" != true && "$UPGRADE" != true ]]; then
    echo "Existing DB Secrets found; leaving credentials and database unchanged."
    echo "Use --upgrade for an existing database, or --recover-empty for an empty database."
    exit 0
  fi
  echo "--> Reading existing credentials from Kubernetes Secrets..."
  for key in POSTGRES_USER POSTGRES_PASSWORD KARGOFLOW_DB_NAME \
    KARGOFLOW_TENANT_DB_USER KARGOFLOW_TENANT_DB_PASSWORD \
    KARGOFLOW_PLATFORM_DB_USER KARGOFLOW_PLATFORM_DB_PASSWORD \
    KARGOFLOW_MIGRATION_DB_USER KARGOFLOW_MIGRATION_DB_PASSWORD; do
    value=$(kubectl -n kargoflow get secret kargoflow-db-secrets \
      -o "jsonpath={.data.$key}" | base64 -d)
    [[ -n "$value" ]] || { echo "Missing Secret key: $key" >&2; exit 1; }
    export "$key=$value"
  done
  PRIMARY_POD=$(kubectl -n kargoflow get pod -l "cnpg.io/cluster=kargoflow-db,role=primary" -o jsonpath='{.items[0].metadata.name}')
  [[ -n "$PRIMARY_POD" ]] || { echo "No primary database pod found" >&2; exit 1; }
  TABLE_COUNT=$(kubectl -n kargoflow exec "$PRIMARY_POD" -c postgres -- \
    psql -X -U postgres -d "$KARGOFLOW_DB_NAME" -tAc \
    "SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema');")
  if [[ "$RECOVER_EMPTY" == true ]]; then
  [[ "$TABLE_COUNT" == "0" ]] || {
    echo "Refusing recovery: database is not empty. Use the canonical backend repair/restore procedure." >&2
    exit 1
  }
  fi
elif [[ "$RECOVER_EMPTY" == true || "$UPGRADE" == true ]]; then
  echo "Upgrade/recovery requires existing kargoflow-db-secrets; refusing to generate credentials." >&2
  exit 1
else
if [ ! -f "$ENV_FILE" ]; then
  echo "--> Generating credentials (first run only)..."
  cat << EOF > "$ENV_FILE"
POSTGRES_DB=KargoFlowDB
POSTGRES_USER=postgres
POSTGRES_PASSWORD=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)
KARGOFLOW_DB_NAME=KargoFlowDB
KARGOFLOW_TENANT_DB_USER=kargoflow_tenant_user
KARGOFLOW_TENANT_DB_PASSWORD=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)
KARGOFLOW_PLATFORM_DB_USER=kargoflow_platform_user
KARGOFLOW_PLATFORM_DB_PASSWORD=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)
KARGOFLOW_MIGRATION_DB_USER=kargoflow_migration_user
KARGOFLOW_MIGRATION_DB_PASSWORD=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)
DJANGO_SECRET_KEY=$(openssl rand -base64 48 | tr -dc 'a-zA-Z0-9')
EOF
  chmod 600 "$ENV_FILE"
  echo "✅ Saved to $ENV_FILE - keep this file safe."
else
  echo "ℹ️  Using existing credentials from $ENV_FILE"
fi
set -a; source "$ENV_FILE"; set +a

echo "--> Creating namespace..."
kubectl create namespace kargoflow --dry-run=client -o yaml | kubectl apply -f -

echo "--> Creating secrets..."
kubectl -n kargoflow create secret generic kargoflow-db-superuser \
  --from-literal=username="$POSTGRES_USER" --from-literal=password="$POSTGRES_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n kargoflow create secret generic kargoflow-db-secrets \
  --from-literal=POSTGRES_DB="$POSTGRES_DB" \
  --from-literal=POSTGRES_USER="$POSTGRES_USER" \
  --from-literal=POSTGRES_PASSWORD="$POSTGRES_PASSWORD" \
  --from-literal=KARGOFLOW_DB_NAME="$KARGOFLOW_DB_NAME" \
  --from-literal=KARGOFLOW_TENANT_DB_USER="$KARGOFLOW_TENANT_DB_USER" \
  --from-literal=KARGOFLOW_TENANT_DB_PASSWORD="$KARGOFLOW_TENANT_DB_PASSWORD" \
  --from-literal=KARGOFLOW_PLATFORM_DB_USER="$KARGOFLOW_PLATFORM_DB_USER" \
  --from-literal=KARGOFLOW_PLATFORM_DB_PASSWORD="$KARGOFLOW_PLATFORM_DB_PASSWORD" \
  --from-literal=KARGOFLOW_MIGRATION_DB_USER="$KARGOFLOW_MIGRATION_DB_USER" \
  --from-literal=KARGOFLOW_MIGRATION_DB_PASSWORD="$KARGOFLOW_MIGRATION_DB_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n kargoflow create secret generic kargoflow-app-secrets \
  --from-literal=DJANGO_SECRET_KEY="$DJANGO_SECRET_KEY" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "--> Deploying CNPG Postgres cluster..."
kubectl apply -f "$REPO_ROOT/apps/kargoflow-database/cluster.yaml"
kubectl -n kargoflow wait --for=jsonpath='{.status.phase}'="Cluster in healthy state" \
  cluster.postgresql.cnpg.io/kargoflow-db --timeout=180s

fi # fresh-install-only Secret and cluster setup

# Upgrade from the exact deployed backend, avoiding branch/image schema drift.
if [[ "$UPGRADE" == true ]]; then
  echo "--> Upgrading with the deployed backend's canonical bootstrap (no reset)..."
  STAGING_DIR=$(kubectl -n kargoflow exec "$PRIMARY_POD" -c postgres -- \
    sh -c 'mktemp -d "${PGDATA:?PGDATA is required}/kargoflow-upgrade.XXXXXX"')
  cleanup_upgrade() {
    kubectl -n kargoflow exec "$PRIMARY_POD" -c postgres -- rm -rf -- "$STAGING_DIR" || true
  }
  trap cleanup_upgrade EXIT
  kubectl -n kargoflow exec deployment/kargoflow-backend -- \
    tar -C /app -cf - scripts/bootstrap_postgres.sh docker/postgres/init | \
    kubectl -n kargoflow exec -i "$PRIMARY_POD" -c postgres -- tar -C "$STAGING_DIR" -xf -
  # Send credentials through stdin rather than remote command arguments.
  {
    for key in POSTGRES_USER POSTGRES_PASSWORD KARGOFLOW_DB_NAME \
      KARGOFLOW_TENANT_DB_USER KARGOFLOW_TENANT_DB_PASSWORD \
      KARGOFLOW_PLATFORM_DB_USER KARGOFLOW_PLATFORM_DB_PASSWORD \
      KARGOFLOW_MIGRATION_DB_USER KARGOFLOW_MIGRATION_DB_PASSWORD; do
      printf 'export %s=%q\n' "$key" "${!key}"
    done
    cat <<'UPGRADE_SCRIPT'
set -euo pipefail
cd "$1"
export RESET_DATABASE=false RESET_PUBLIC_SCHEMA=false DB_EXEC_MODE=local
export KARGOFLOW_BOOTSTRAP_SEQUENCE_DIR="$PWD/docker/postgres/init"
# Use the same local owner socket already used by the initial checks.
SOCKET_DIR=$(psql -X -U postgres -d "$KARGOFLOW_DB_NAME" -Atc 'SHOW unix_socket_directories')
export POSTGRES_HOST="${SOCKET_DIR%%,*}"
export POSTGRES_PORT="$(psql -X -U postgres -d "$KARGOFLOW_DB_NAME" -Atc 'SHOW port')"
bash scripts/bootstrap_postgres.sh
bash scripts/bootstrap_postgres.sh --verify
UPGRADE_SCRIPT
  } | kubectl -n kargoflow exec -i "$PRIMARY_POD" -c postgres -- bash -s -- "$STAGING_DIR"
  echo "Database SQL upgrade and verification completed. Run Django migrations next."
  exit 0
fi

echo "--> Fetching the backend repo for its real Postgres init scripts..."
mkdir -p "$SRC_DIR"
if [ -d "$SRC_DIR/KargoFlow/.git" ]; then
  git -C "$SRC_DIR/KargoFlow" fetch origin "$BACKEND_BRANCH"
  git -C "$SRC_DIR/KargoFlow" checkout "$BACKEND_BRANCH"
  git -C "$SRC_DIR/KargoFlow" pull --ff-only
else
  git clone --branch "$BACKEND_BRANCH" "$BACKEND_REPO_URL" "$SRC_DIR/KargoFlow"
fi
INIT_DIR="$SRC_DIR/KargoFlow/docker/postgres/init"
[ -d "$INIT_DIR" ] || { echo "❌ $INIT_DIR not found"; exit 1; }

echo "--> Running the real bootstrap sequence inside the cluster..."
PRIMARY_POD=$(kubectl -n kargoflow get pod -l "cnpg.io/cluster=kargoflow-db,role=primary" -o jsonpath='{.items[0].metadata.name}')
# CNPG runs with a read-only root filesystem; PGDATA is writable.
STAGING_DIR=$(kubectl -n kargoflow exec "$PRIMARY_POD" -c postgres -- \
  sh -c 'mktemp -d "${PGDATA:?PGDATA is required}/kargoflow-bootstrap.XXXXXX"')
cleanup_bootstrap() {
  kubectl -n kargoflow exec "$PRIMARY_POD" -c postgres -- rm -rf -- "$STAGING_DIR" || true
}
trap cleanup_bootstrap EXIT
tar -C "$INIT_DIR" -cf - . | kubectl -n kargoflow exec -i "$PRIMARY_POD" -c postgres -- tar -C "$STAGING_DIR" -xf -
kubectl -n kargoflow exec -i "$PRIMARY_POD" -c postgres -- env \
  PGPASSWORD="$POSTGRES_PASSWORD" POSTGRES_USER="$POSTGRES_USER" \
  PGDATABASE="$KARGOFLOW_DB_NAME" KARGOFLOW_BOOTSTRAP_DB="$KARGOFLOW_DB_NAME" \
  KARGOFLOW_TENANT_DB_USER="$KARGOFLOW_TENANT_DB_USER" KARGOFLOW_TENANT_DB_PASSWORD="$KARGOFLOW_TENANT_DB_PASSWORD" \
  KARGOFLOW_PLATFORM_DB_USER="$KARGOFLOW_PLATFORM_DB_USER" KARGOFLOW_PLATFORM_DB_PASSWORD="$KARGOFLOW_PLATFORM_DB_PASSWORD" \
  KARGOFLOW_MIGRATION_DB_USER="$KARGOFLOW_MIGRATION_DB_USER" KARGOFLOW_MIGRATION_DB_PASSWORD="$KARGOFLOW_MIGRATION_DB_PASSWORD" \
  bash -c '
    set -euo pipefail
    cd "$1"
    for f in *; do
      echo "==> $f"
      if [[ "$f" == *.sh ]]; then bash "$f"
      elif [[ "$f" == *.sql ]]; then psql -v ON_ERROR_STOP=1 -U postgres -d "$PGDATABASE" -f "$f" > /dev/null
      fi
    done
  ' bootstrap "$STAGING_DIR"

echo "--> Verifying roles exist..."
kubectl -n kargoflow exec "$PRIMARY_POD" -c postgres -- psql -U postgres -d "$KARGOFLOW_DB_NAME" -tAc \
  "SELECT rolname FROM pg_roles WHERE rolname IN ('kargoflow_tenant_user','kargoflow_platform_user','kargoflow_migration_user');"

echo
echo "✅ Database bootstrap complete."
