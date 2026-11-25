#!/usr/bin/env bash
#
# Rebuild the local Postgres from scratch: delete the pod, wait for a new one,
# apply the migrations in the only order that works, and set the role passwords.
#
# ## Why this exists
#
# Postgres uses `emptyDir`, so every pod restart destroys every row AND the
# schema. That is acceptable for a throwaway lab -- a PVC would outlive the lab
# and leave something to clean up -- but only if restoring is one command rather
# than a paragraph someone has to remember.
#
# ## Why the migration order is not numeric
#
#   0001_shipment                      tables, from the owner role
#   0002_roles                         runtime and migrate roles, still NOLOGIN
#   0005_migration_role_can_create     GRANTS CREATE, which 0003 and 0004 need
#   0003_deferrable_event_fk           ALTER, needs the CREATE from 0005
#   0004_outbox_idempotency_key        index, needs the CREATE from 0005
#
# Numeric order silently produces a database MISSING the deferrable constraint,
# and then every create returns Unavailable at runtime. That mistake happened
# once; the fix is a migration that cannot be edited retroactively, so the
# documented order is the fix.
#
# Idempotent: running it twice is safe. The second run deletes a healthy pod and
# rebuilds it, which is slower than doing nothing but never produces a
# half-migrated database.
#
# Usage:
#   ./scripts/reseed-dev.sh                 # uses k3d-aegis-lab from k3d
#   KUBECONFIG=/path ./scripts/reseed-dev.sh
#   PG_NAMESPACE=aegis-data PG_DEPLOY=postgres ./scripts/reseed-dev.sh

set -euo pipefail

readonly NAMESPACE="${PG_NAMESPACE:-aegis-data}"
readonly DEPLOYMENT="${PG_DEPLOY:-postgres}"
readonly DB="${PG_DB:-aegis}"
readonly ADMIN="${PG_ADMIN_USER:-aegis_admin}"
# Shellcheck cannot follow the repo path; the migrations live in the sibling
# repository, which is how this project is laid out (D-001).
readonly MIGRATIONS_DIR="${MIGRATIONS_DIR:-../../../aegis-shipment/migrations}"

log() { printf '==> %s\n' "$*" >&2; }

require_kubectl() {
  command -v kubectl >/dev/null 2>&1 || {
    printf 'kubectl is required and was not found\n' >&2
    exit 1
  }
}

resolve_migrations() {
  local candidate
  for candidate in \
    "${MIGRATIONS_DIR}" \
    "$(cd "$(dirname "$0")/.." && pwd)/../../aegis-shipment/migrations" \
    "${HOME}/Documents/projects/aegis-shipment/migrations"; do
    if [ -f "${candidate}/0001_shipment.sql" ]; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  printf 'could not locate the aegis-shipment migrations directory; set MIGRATIONS_DIR\n' >&2
  return 1
}

psql_admin() {
  kubectl -n "${NAMESPACE}" exec -i "deploy/${DEPLOYMENT}" -- \
    psql -U "${ADMIN}" -d "${DB}" -v ON_ERROR_STOP=1 "$@"
}

main() {
  require_kubectl

  local migrations
  migrations="$(resolve_migrations)"

  log "deleting ${NAMESPACE}/${DEPLOYMENT} pod so emptyDir is discarded"
  kubectl -n "${NAMESPACE}" delete pod \
    -l app.kubernetes.io/name=postgresql --ignore-not-found >/dev/null

  log "waiting for a new Postgres pod to become ready"
  kubectl -n "${NAMESPACE}" wait \
    --for=condition=Ready pod -l app.kubernetes.io/name=postgresql --timeout=180s >/dev/null

  log "applying migrations in the documented non-numeric order"
  local migration
  for migration in \
    0001_shipment \
    0002_roles \
    0005_migration_role_can_create \
    0003_deferrable_event_fk \
    0004_outbox_idempotency_key; do
    printf '    %-32s' "${migration}"
    if psql_admin < "${migrations}/${migration}.sql" >/dev/null 2>&1; then
      printf 'ok\n'
    else
      printf 'FAILED\n' >&2
      printf 'reseed aborted; the database is half-built and must be rebuilt\n' >&2
      exit 1
    fi
  done

  log "setting role passwords (lab values, loopback only, never committed)"
  psql_admin -c "ALTER ROLE aegis_shipment_migrate LOGIN PASSWORD 'migrate-local-dev';" \
             -c "ALTER ROLE aegis_shipment_runtime LOGIN PASSWORD 'runtime-local-dev';" >/dev/null

  log "verifying the deferrable constraint survived"
  local deferrable
  deferrable="$(psql_admin -tAc "select condeferrable from pg_constraint where contype='f' limit 1" | tr -d '[:space:]')"
  if [ "${deferrable}" != "t" ]; then
    printf 'the deferrable foreign key is missing; migration order was wrong\n' >&2
    exit 1
  fi

  log "done: schema rebuilt, roles can log in, constraint verified"
  psql_admin -tAc "select 'shipment rows: ' || count(*) from shipment"
}

main "$@"
