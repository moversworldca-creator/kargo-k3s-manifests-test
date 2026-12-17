#!/usr/bin/env bash
# Pre-deploy backup of KargoFlow on k3s (CloudNativePG cluster "kargoflow-db", namespace "kargoflow").
# Run on the VM. It only READS the live database: the dump is streamed out of the Postgres pod to a local
# directory, so it needs no extra space inside the cluster.
#
#   scripts/backup-db.sh backup [--with-k8s-secrets]   dump the database (+ roles, uploaded files) now
#   scripts/backup-db.sh verify [DIR]                  restore a dump into a scratch database, count rows, drop it
#   scripts/backup-db.sh all [--with-k8s-secrets]      backup, then verify it (do this before every release)
#
# BACKUP_DIR (default ~/kargoflow-backups) holds one directory per backup:
#   database.dump   pg_dump custom format (schema, functions, RLS, grants, data) - made by the Postgres 18 pod
#   globals.sql     roles, without passwords
#   files.tar.gz    uploaded media, report store and the encrypted credential store (from the backend pod)
#   k8s-secrets.yaml  only with --with-k8s-secrets: the credential-store key and DB passwords (keep it private!)
#   SHA256SUMS
# The cluster has no automated backup (no barman/object store in apps/kargoflow-database/cluster.yaml), so copy the
# result OFF this VM too (e.g. scp or an object-store bucket).
set -Eeuo pipefail

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
NS=kargoflow
DB_NAME="${KARGOFLOW_DB_NAME:-KargoFlowDB}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/kargoflow-backups}"
log() { printf '%s [backup] %s\n' "$(date -u +%FT%TZ)" "$*"; }

primary_pod() {
  local pod
  pod="$(kubectl -n "$NS" get pod -l "cnpg.io/cluster=kargoflow-db,role=primary" -o jsonpath='{.items[0].metadata.name}')"
  [[ -n "$pod" ]] || { log "no primary database pod found"; exit 1; }
  echo "$pod"
}
pg() { kubectl -n "$NS" exec -c postgres "$POD" -- "$@"; }

backup() {
  local with_secrets="${1:-}" stamp dir size
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"; dir="$BACKUP_DIR/$stamp"
  umask 077; mkdir -p "$dir.partial"
  POD="$(primary_pod)"
  size="$(pg psql -X -U postgres -d "$DB_NAME" -Atc "SELECT pg_size_pretty(pg_database_size(current_database()))")"
  log "backing up $DB_NAME ($size) from pod $POD"
  pg pg_dump -U postgres --format=custom --compress=6 --dbname="$DB_NAME" > "$dir.partial/database.dump"
  pg pg_dumpall -U postgres --globals-only --no-role-passwords > "$dir.partial/globals.sql"
  log "archiving uploaded files from the backend pod"
  kubectl -n "$NS" exec deploy/kargoflow-backend -- tar -C /app -czf - media var/files var/secrets > "$dir.partial/files.tar.gz"
  if [[ "$with_secrets" == "--with-k8s-secrets" ]]; then
    log "saving the Kubernetes secrets (contains keys and passwords: store it safely)"
    kubectl -n "$NS" get secret kargoflow-db-secrets kargoflow-app-secrets -o yaml > "$dir.partial/k8s-secrets.yaml"
  fi
  [[ -s "$dir.partial/database.dump" ]] || { log "EMPTY dump: backup failed"; exit 1; }
  (cd "$dir.partial" && sha256sum database.dump globals.sql files.tar.gz > SHA256SUMS)
  mv "$dir.partial" "$dir"
  echo "$dir" > "$BACKUP_DIR/.latest"
  log "backup complete: $dir ($(du -sh "$dir" | cut -f1))"
}

verify() {
  local dir="${1:-}" scratch
  [[ -n "$dir" ]] || dir="$(cat "$BACKUP_DIR/.latest" 2>/dev/null || true)"
  [[ -n "$dir" && -f "$dir/database.dump" ]] || { log "no backup found (give a directory)"; exit 1; }
  (cd "$dir" && sha256sum --check --quiet SHA256SUMS) && log "checksums ok"
  tar -tzf "$dir/files.tar.gz" >/dev/null && log "files archive readable"
  POD="$(primary_pod)"
  scratch="kargoflow_restore_check_$(date -u +%s)"
  log "restoring into scratch database $scratch (the live database is not touched; needs free disk about the size of the database)"
  pg psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 -qc "CREATE DATABASE \"$scratch\""
  trap 'kubectl -n "$NS" exec -c postgres "$POD" -- psql -X -U postgres -d postgres -qc "DROP DATABASE IF EXISTS \"'"$scratch"'\" WITH (FORCE)" >/dev/null 2>&1 || true' EXIT
  kubectl -n "$NS" exec -i -c postgres "$POD" -- pg_restore -U postgres --no-owner --exit-on-error --dbname="$scratch" < "$dir/database.dump"
  pg psql -X -U postgres -d "$scratch" -v ON_ERROR_STOP=1 -At -c "
    SELECT 'companies='||(SELECT count(*) FROM core_company)
        ||' leads='||(SELECT count(*) FROM leads_lead)
        ||' opportunities='||(SELECT count(*) FROM sales_opportunity)
        ||' estimates='||(SELECT count(*) FROM estimates_estimate)
        ||' tariffs='||(SELECT count(*) FROM tariff)
        ||' builder_templates='||(SELECT count(*) FROM builder_template)
        ||' notification_workflows='||(SELECT count(*) FROM automations_automationworkflow WHERE is_notifications)" \
    | sed 's/^/  restored: /'
  log "restore check passed. Compare these counts with the live database before you deploy."
}

case "${1:-all}" in
  backup) backup "${2:-}" ;;
  verify) verify "${2:-}" ;;
  all) backup "${2:-}"; verify ;;
  *) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
