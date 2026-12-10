#!/usr/bin/env bash

function try_find_file {
  app="$1"

  # Work out the database hostname
  case "$app" in
    "bouncer")
      # Bouncer and Transition share the transition database
      db_hostname="transition-postgres"
      ;;
    "govuk-chat")
      # We drop the govuk- prefix from the product name on our infrastructure.
      db_hostname="chat-postgres"
      ;;
    *)
      db_hostname="${app}-postgres"
      ;;
  esac

  set +e
  # Find the most recent database dump from that host
  out="$(aws s3 ls --region "$bucket_region" "s3://${bucket}/${db_hostname}/" | grep "\.gz$" | sed 's/.* //' | sort | tail -n1)"
  set -e

  if [[ -n "$out" ]]; then
    echo "${db_hostname}/${out}"
  fi
}

set -eu

if [[ "$#" == "0" ]]; then
  echo "usage: $0 \$app"
  exit 1
fi

app="${1//_/-}"

replication_dir="${GOVUK_DOCKER_REPLICATION_DIR:-${GOVUK_DOCKER_DIR:-${GOVUK_ROOT_DIR:-$HOME/govuk}/govuk-docker}/replication}"

bucket="govuk-integration-database-backups"
# The bucket lives in eu-west-1; always use that rather than whatever region
# the caller's AWS environment defaults to (often eu-west-2).
bucket_region="eu-west-1"

archive_dir="${replication_dir}/postgresql"
archive_file="${app//-/_}_production.dump.gz"
archive_path="${archive_dir}/${archive_file}"

echo "Replicating postgres for $app"

if [[ -e "$archive_path" ]]; then
  echo "Skipping download - remove ${archive_path} to force"
else
  mkdir -p "$archive_dir"
  s3_file=$(try_find_file "$app")
  if [[ -z "$s3_file" ]]; then
    echo "couldn't figure out backup filename in S3 - if you're sure the app uses PostgreSQL, file an issue in alphagov/govuk-docker."
    exit 1
  fi
  # Download to a temporary name so an interrupted download is never mistaken
  # for a complete archive (and skipped) on the next run.
  partial_path="${archive_path}.partial"
  rm -f "$partial_path"
  if command -v s5cmd >/dev/null; then
    # s5cmd downloads many parts of the object in parallel, which is much
    # faster than the AWS CLI defaults on a fast connection.
    s5cmd_concurrency="${S3_DOWNLOAD_CONCURRENCY:-32}"
    s5cmd_part_size_mb="${S3_DOWNLOAD_PART_SIZE_MB:-64}"
    echo "downloading with s5cmd (concurrency=${s5cmd_concurrency}, part size=${s5cmd_part_size_mb}MB)..."
    AWS_REGION="$bucket_region" AWS_DEFAULT_REGION="$bucket_region" \
      s5cmd cp --show-progress \
        --concurrency "$s5cmd_concurrency" --part-size "$s5cmd_part_size_mb" \
        "s3://${bucket}/${s3_file}" "$partial_path"
  else
    echo "downloading with the AWS CLI (install s5cmd for a faster download)..."
    aws s3 cp --region "$bucket_region" "s3://${bucket}/${s3_file}" "$partial_path"
  fi
  mv "$partial_path" "$archive_path"
fi

if [[ -n "${SKIP_IMPORT:-}" ]]; then
  echo "Skipping import as \$SKIP_IMPORT is set"
  exit 0
fi

echo "stopping running govuk-docker containers..."
govuk-docker down

postgres_container="$(govuk-docker config | ruby -ryaml -e "puts YAML::load(STDIN.read).dig('services', '${app}-lite', 'depends_on').keys.select { |k| k.start_with? 'postgres-' }")"
postgres_major_version="$(sed -E 's/^postgres-([0-9]*)(-postgis)?/\1/' <<<"$postgres_container")"
PGPASSWORD=

if [ "$postgres_major_version" -ge "18" ]; then
  PGPASSWORD="password"
fi

function run_psql {
  govuk-docker run -e "PGPASSWORD=$PGPASSWORD" --rm -T "$postgres_container" /usr/bin/psql -h "$postgres_container" -U postgres -v ON_ERROR_STOP=1 -c "$1"
}

function stop_monitor {
  if [[ -n "${monitor_pid:-}" ]]; then
    kill "$monitor_pid" 2>/dev/null || true
    wait "$monitor_pid" 2>/dev/null || true
    monitor_pid=
  fi
}

function cleanup {
  stop_monitor
  # Restore the server's normal (durable) settings before stopping it, so the
  # bulk-load settings below never outlive this script.
  echo "resetting postgres settings..."
  run_psql "ALTER SYSTEM RESET ALL" >/dev/null || echo "warning: failed to reset postgres settings - run 'ALTER SYSTEM RESET ALL' manually"
  run_psql "SELECT pg_reload_conf()" >/dev/null || true
  govuk-docker down
}

govuk-docker up -d "$postgres_container"
trap cleanup EXIT

echo "waiting for postgres..."
until run_psql 'SELECT 1' &>/dev/null; do
  sleep 1
done

# Parallel pg_restore: one job per CPU available to the container runtime by default.
container_runtime="${GOVUK_DOCKER_CONTAINER_RUNTIME:-docker}"
restore_jobs="${PG_RESTORE_JOBS:-$("$container_runtime" info --format '{{.NCPU}}' 2>/dev/null || echo 4)}"
# Memory per index build. Each restore job may use this much, so keep
# (restore_jobs x maintenance_work_mem) well within the container runtime's memory.
maintenance_work_mem="${PG_RESTORE_MAINTENANCE_WORK_MEM:-512MB}"

# This is a disposable local copy, so trade crash-safety for bulk-load speed.
# All of these apply on reload (no restart) and are reset by cleanup on exit.
echo "applying bulk-load settings (jobs=${restore_jobs}, maintenance_work_mem=${maintenance_work_mem})..."
bulk_load_settings=(
  "fsync = off"
  "synchronous_commit = off"
  "full_page_writes = off"
  "autovacuum = off"
  "max_wal_size = '4GB'"
  "checkpoint_timeout = '30min'"
  "maintenance_work_mem = '${maintenance_work_mem}'"
)
# Compress large (TOASTed) values with lz4 rather than the much slower default,
# pglz. Large single-table loads such as publishing-api's editions (big jsonb
# columns) are otherwise bound by compression on one CPU core. Values already
# stored as lz4 stay readable after the setting is reset. Requires PostgreSQL 14+.
if [ "${postgres_major_version%%-*}" -ge "14" ]; then
  bulk_load_settings+=("default_toast_compression = 'lz4'")
fi
for setting in "${bulk_load_settings[@]}"; do
  run_psql "ALTER SYSTEM SET ${setting}" >/dev/null
done
run_psql "SELECT pg_reload_conf()" >/dev/null

# Extract the local database name from the app's DATABASE_URL environment variable
database="$(govuk-docker config | ruby -ryaml -e "puts YAML::load(STDIN.read).dig('services', '${app}-app', 'environment', 'DATABASE_URL').split('/').last")"

run_psql "DROP DATABASE IF EXISTS \"${database}\""
govuk-docker run -e "PGPASSWORD=$PGPASSWORD" --rm -T "$postgres_container" /usr/bin/createdb -h "$postgres_container" -U postgres "$database"

# Mount the archive rather than piping it via stdin: parallel restore (--jobs)
# needs a seekable file, and it avoids streaming the dump through the Docker CLI.
echo "restoring ${archive_file} into ${database} with ${restore_jobs} jobs..."

# pg_stat_progress_copy only exists from PostgreSQL 14.
copy_progress_join="LEFT JOIN LATERAL (SELECT NULL::text AS detail) c ON true"
if [ "${postgres_major_version%%-*}" -ge "14" ]; then
  copy_progress_join="LEFT JOIN LATERAL (
    SELECT pg_size_pretty(p.bytes_processed) || ', ' || p.tuples_processed || ' rows' AS detail
    FROM pg_stat_progress_copy p WHERE p.pid = a.pid
  ) c ON true"
fi

# Database size, then one line per active restore worker: how long its current
# statement has been running, what it is, and COPY/CREATE INDEX progress.
progress_sql="$(cat <<SQL
SELECT 'database size: ' || pg_size_pretty(pg_database_size(current_database()))
UNION ALL
(SELECT format('  %s  %s%s',
    to_char(now() - a.query_start, 'HH24:MI:SS'),
    left(regexp_replace(a.query, '\s+', ' ', 'g'), 80),
    coalesce('  [' || coalesce(c.detail, i.detail) || ']', ''))
  FROM pg_stat_activity a
  ${copy_progress_join}
  LEFT JOIN LATERAL (
    SELECT p.phase || coalesce(', ' || CASE
        WHEN p.phase LIKE '%scanning table%' AND p.blocks_total > 0
          THEN round(100.0 * p.blocks_done / p.blocks_total) || '%'
        WHEN p.tuples_total > 0
          THEN round(100.0 * p.tuples_done / p.tuples_total) || '%'
      END, '') AS detail
    FROM pg_stat_progress_create_index p WHERE p.pid = a.pid
  ) i ON true
  WHERE a.datname = current_database()
    AND a.state = 'active'
    AND a.backend_type = 'client backend'
    AND a.pid <> pg_backend_pid()
  ORDER BY a.query_start)
SQL
)"

progress_interval="${PG_RESTORE_PROGRESS_INTERVAL:-30}"
restore_start="$(date +%s)"

function monitor_restore {
  while sleep "$progress_interval"; do
    elapsed=$(( $(date +%s) - restore_start ))
    echo "--- progress at $(date +%H:%M:%S), $((elapsed / 60))m $((elapsed % 60))s elapsed ---"
    govuk-docker exec -T -e "PGPASSWORD=$PGPASSWORD" "$postgres_container" \
      psql -U postgres -d "$database" -XAtq -c "$progress_sql" 2>/dev/null || true
  done
}

monitor_restore &
monitor_pid=$!

# --verbose logs each item (table data, index, constraint) as it starts and finishes.
govuk-docker run -e "PGPASSWORD=$PGPASSWORD" --rm -T \
  -v "${archive_dir}:/replication:ro" \
  "$postgres_container" \
  /usr/bin/pg_restore -h "$postgres_container" -U postgres -d "$database" \
    --no-owner --no-privileges --jobs "$restore_jobs" --verbose \
    "/replication/${archive_file}"

stop_monitor
elapsed=$(( $(date +%s) - restore_start ))
echo "restore finished in $((elapsed / 60))m $((elapsed % 60))s"

# Autovacuum was off during the load, so gather planner statistics now.
echo "analysing ${database}..."
govuk-docker run -e "PGPASSWORD=$PGPASSWORD" --rm -T "$postgres_container" /usr/bin/vacuumdb -h "$postgres_container" -U postgres -d "$database" --analyze-only --jobs "$restore_jobs"
