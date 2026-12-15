#!/usr/bin/env bash
# archive_prune_pg.sh — back up rows older than RETENTION_DAYS from large
# append-only tables to /jfs, verify the archive, then delete them in batches.
#
# Targets (runtime services only read recent rows; see store/signal_calibration.go
# and store/decision_factor_snapshot.go):
#   nofx-v2.signal_calibration_samples
#   nofx-opt.decision_factor_snapshots
#
# Usage:
#   DRY_RUN=1 ./archive_prune_pg.sh   # report counts only, no backup, no delete
#   ./archive_prune_pg.sh             # backup -> verify -> delete -> vacuum
set -euo pipefail

CONTAINER="${CONTAINER:-dependencies-postgres-1}"
PGUSER="${PGUSER:-nfp}"
RETENTION_DAYS="${RETENTION_DAYS:-60}"
ARCHIVE_DIR="${ARCHIVE_DIR:-/jfs/backups/pg-archive}"
BATCH_SIZE="${BATCH_SIZE:-20000}"
DRY_RUN="${DRY_RUN:-0}"

# nofx-v2 was dropped on 2026-12-11 after the v2 business was shut down
# (final dump: /jfs/nofx-backups/final/nofx-v2-final-20261211.dump).
TARGETS=(
  "nofx-opt decision_factor_snapshots"
)

log() { echo "[$(date '+%F %T')] $*"; }

fail() { log "ERROR: $*"; exit 1; }

psql_q() { # psql_q <db> <sql>
  docker exec "$CONTAINER" psql -U "$PGUSER" -d "$1" -At -c "$2"
}

docker ps --format '{{.Names}}' | grep -qx "$CONTAINER" \
  || fail "postgres container $CONTAINER is not running"

if [ "$DRY_RUN" != "1" ]; then
  mkdir -p "$ARCHIVE_DIR"
  touch "$ARCHIVE_DIR/.write_test" && rm "$ARCHIVE_DIR/.write_test" \
    || fail "archive dir $ARCHIVE_DIR is not writable"
fi

STAMP="$(date +%Y%m%d)"

for target in "${TARGETS[@]}"; do
  read -r DB TABLE <<<"$target"
  log "=== $DB.$TABLE (retention ${RETENTION_DAYS}d) ==="

  CUTOFF=$(psql_q "$DB" "SELECT now() - interval '${RETENTION_DAYS} days'")
  CNT=$(psql_q "$DB" "SELECT count(*) FROM $TABLE WHERE created_at < '$CUTOFF'")
  log "cutoff=$CUTOFF rows_to_archive=$CNT"

  if [ "$CNT" = "0" ]; then
    log "nothing to do"
    continue
  fi

  if [ "$DRY_RUN" = "1" ]; then
    log "DRY_RUN: would archive and delete $CNT rows"
    continue
  fi

  FILE="$ARCHIVE_DIR/${DB}_${TABLE}_${STAMP}.csv.gz"
  [ -e "$FILE" ] && fail "$FILE already exists; refusing to overwrite"

  log "archiving to $FILE ..."
  docker exec "$CONTAINER" psql -U "$PGUSER" -d "$DB" -c \
    "COPY (SELECT * FROM $TABLE WHERE created_at < '$CUTOFF' ORDER BY created_at) TO STDOUT WITH (FORMAT csv, HEADER true)" \
    | gzip > "$FILE.tmp"
  mv "$FILE.tmp" "$FILE"

  ARCHIVED=$(( $(zcat "$FILE" | wc -l) - 1 ))
  log "archive verification: db_rows=$CNT archived_rows=$ARCHIVED"
  [ "$ARCHIVED" = "$CNT" ] || fail "archive row count mismatch for $DB.$TABLE; NOT deleting"

  log "deleting $CNT rows in batches of $BATCH_SIZE ..."
  while :; do
    DELETED=$(psql_q "$DB" \
      "WITH d AS (DELETE FROM $TABLE WHERE ctid IN (SELECT ctid FROM $TABLE WHERE created_at < '$CUTOFF' LIMIT $BATCH_SIZE) RETURNING 1) SELECT count(*) FROM d")
    log "  batch deleted=$DELETED"
    [ "$DELETED" = "0" ] && break
  done

  REMAIN=$(psql_q "$DB" "SELECT count(*) FROM $TABLE WHERE created_at < '$CUTOFF'")
  [ "$REMAIN" = "0" ] || fail "delete incomplete for $DB.$TABLE ($REMAIN rows left)"

  log "vacuuming $TABLE ..."
  docker exec "$CONTAINER" psql -U "$PGUSER" -d "$DB" -c "VACUUM ANALYZE $TABLE" >/dev/null

  log "done: $DB.$TABLE archived=$FILE deleted=$CNT"
done

log "all targets processed"
