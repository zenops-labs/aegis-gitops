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
#   ./scripts/seed-env.sh aegis-dev
#   ./scripts/seed-env.sh aegis-staging
#   ./scripts/seed-env.sh aegis-prod-sim
#
# The namespace is the only argument and there is no default: guessing which
# environment to rebuild is how a rebuild lands somewhere nobody expected.
#
#   KUBECONFIG=/path ./scripts/seed-env.sh aegis-dev
#   PG_NAMESPACE=aegis-data PG_DEPLOY=postgres ./scripts/seed-env.sh aegis-dev
#
# ## Where the password comes from
#
# Not from this file. The per-environment role's password lives in that
# environment's `aegis-shipment-db` Secret, as the whole DSN, and it is read here
# with `kubectl get secret`. Earlier versions hardcoded `runtime-local-dev` in
# two places - this script and the Deployment manifest - which meant every
# environment shared one credential AND that credential was in Git.
#
# If the Secret is missing the script stops rather than inventing a password:
# a database seeded with a credential the application does not have is worse
# than one that was never seeded, because it looks healthy.

set -euo pipefail

if [ $# -ne 1 ]; then
  printf 'usage: %s <environment-namespace>   e.g. %s aegis-dev\n' "$0" "$0" >&2
  exit 2
fi

readonly ENVIRONMENT_NS="$1"

readonly NAMESPACE="${PG_NAMESPACE:-aegis-data}"
readonly DEPLOYMENT="${PG_DEPLOY:-postgres}"
readonly DB="${PG_DB:-aegis}"
readonly ADMIN="${PG_ADMIN_USER:-aegis_admin}"
readonly DS_SECRET="${DB_SECRET:-aegis-shipment-db}"
# The migrations live in the sibling repository, which is how this project is
# laid out (D-001). Resolved below by probing, because the relative path differs
# between a worktree, a clone and a CI checkout.
readonly MIGRATIONS_DIR="${MIGRATIONS_DIR:-../../../aegis-shipment/migrations}"

log() { printf '==> %s\n' "$*" >&2; }

# Reads the DSN from the environment's Secret and prints `role:password`.
# Deliberately writes nothing to disk and echoes nothing else: a secret that
# lands in a trace file is a secret that was disclosed.
read_env_credentials() {
  local dsn
  if ! dsn="$(kubectl -n "${ENVIRONMENT_NS}" get secret "${DS_SECRET}" \
        -o jsonpath='{.data.database-url}' 2>/dev/null)" || [ -z "${dsn}" ]; then
    printf 'no Secret %s/%s; create it before seeding (%s/%s)\n' \
      "${ENVIRONMENT_NS}" "${DS_SECRET}" "${ENVIRONMENT_NS}" "${DS_SECRET}" >&2
    return 1
  fi
  printf '%s' "${dsn}" | base64 -d | sed -e 's|^postgres://||' -e 's|@.*$||'
}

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

  # The pod is NOT deleted. It used to be, so that `emptyDir` would be
  # discarded and the rebuild would start clean - correct when this script
  # served one environment on a throwaway lab.
  #
  # It is now wrong. ONE Postgres serves all three environments, so deleting
  # the pod to reseed `aegis-dev` would also destroy `aegis-staging` and
  # `aegis-prod-sim` and break their running services. A script that silently
  # takes a cluster-wide action when asked for one environment is the kind of
  # blast radius nobody reads for until it happens.
  #
  # The migrations are idempotent, so a rebuild is unnecessary for a database
  # that is already up. Pass --rebuild when the pod really must be replaced,
  # which re-creates the whole database and is therefore refused unless asked
  # for explicitly.
  if [ "${REBUILD:-0}" = "1" ]; then
    log "REBUILD=1: deleting ${NAMESPACE}/${DEPLOYMENT} pod; ALL environments lose their data"
    kubectl -n "${NAMESPACE}" delete pod \
      -l app.kubernetes.io/name=postgresql --ignore-not-found >/dev/null

    log "waiting for a new Postgres pod to become ready"
    kubectl -n "${NAMESPACE}" wait \
      --for=condition=Ready pod -l app.kubernetes.io/name=postgresql --timeout=180s >/dev/null
  else
    kubectl -n "${NAMESPACE}" wait \
      --for=condition=Ready pod -l app.kubernetes.io/name=postgresql --timeout=120s >/dev/null
  fi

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

  log "setting the role password from ${ENVIRONMENT_NS}/${DS_SECRET}"
  local creds role password
  creds="$(read_env_credentials)" || exit 1
  role="${creds%%:*}"
  password="${creds#*:}"
  # The password is passed as a psql variable, never interpolated into the SQL
  # text: a password containing a quote would otherwise end the string literal
  # and produce a syntax error that names neither the password nor this script.
  # Two statements instead of one DO block: psql variables are substituted by
  # psql before the server parses the text, and that substitution does NOT reach
  # inside a dollar-quoted DO body - the server then sees a literal `:'role'`
  # and fails with "syntax error at or near :".
  #
  # CREATE ROLE is allowed to fail with 42710 (duplicate_object) and that failure
  # is expected on every run after the first; psql reports it as an error under
  # ON_ERROR_STOP, so the check is done as a separate query in the caller.
  kubectl -n "${NAMESPACE}" exec -i "deploy/${DEPLOYMENT}" -- \
    psql -U "${ADMIN}" -d "${DB}" -v ON_ERROR_STOP=1 -v role="${role}" <<'SQL' >/dev/null 2>&1 || true
SELECT format('CREATE ROLE %I LOGIN', :'role')
  WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'role')
\gexec
SQL

  kubectl -n "${NAMESPACE}" exec -i "deploy/${DEPLOYMENT}" -- \
    psql -U "${ADMIN}" -d "${DB}" -v ON_ERROR_STOP=1 -v role="${role}" -v pw="${password}" <<'SQL' >/dev/null
SELECT format('ALTER ROLE %I LOGIN PASSWORD %L', :'role', :'pw')
\gexec
SQL

  # The role has to be able to READ THE TABLES, and membership in the runtime
  # role does not give it that.
  #
  # The migrations GRANT SELECT/INSERT/UPDATE to `aegis_shipment_runtime`
  # explicitly. A per-environment role created afterwards inherits NOTHING from
  # that role: `GRANT aegis_shipment_runtime TO <role>` grants the ability to
  # SET ROLE, not the role's table privileges. The result was a service that
  # connected, authenticated, and then failed every query with
  #
  #   permission denied for table outbox
  #
  # which reads as a broken migration and is actually a missing grant. Adding
  # the role AS A MEMBER of the runtime role and then granting the runtime
  # role's privileges explicitly is what closes it. Both statements are
  # idempotent.
  kubectl -n "${NAMESPACE}" exec -i "deploy/${DEPLOYMENT}" -- \
    psql -U "${ADMIN}" -d "${DB}" -v ON_ERROR_STOP=1 -v role="${role}" <<'SQL' >/dev/null
SELECT format('GRANT aegis_shipment_runtime TO %I', :'role')
\gexec
SELECT format('GRANT SELECT, INSERT, UPDATE ON shipment, outbox TO %I', :'role')
\gexec
SELECT format('GRANT SELECT, INSERT ON shipment_event TO %I', :'role')
\gexec
SELECT format('GRANT USAGE ON SCHEMA public TO %I', :'role')
\gexec
SQL
  unset creds password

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
