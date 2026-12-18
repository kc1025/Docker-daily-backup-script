#!/bin/sh
# sync-from-primary.sh — restore a primary host's per-service Docker backups
# onto a standby host, so the standby can take over if the primary fails.
#
# Design notes (learned the hard way, see README.md in this directory):
#   1. Lock against overlapping runs.
#   2. Verify EVERY backup tar (exists, non-empty, readable) BEFORE stopping
#      anything. A missing/corrupt backup must never take the standby down.
#   3. Confirm containers really stopped before restoring; abort and restart
#      them if not.
#   4. Extract to a staging directory first; swap into place only after the
#      extract (and optional database check) succeeds. The previous copy is
#      kept as <service>.prev for rollback.
#   5. Optional SQLite integrity check for one designated service.
#   6. Final verification: every expected container must be running (and
#      healthy where a healthcheck exists), otherwise log ERROR and exit
#      non-zero so your monitoring / morning check notices.
#
# Everything site-specific is a parameter. Copy sync-from-primary.env.example
# to sync-from-primary.env next to this script (or export the variables) and
# fill in your own paths and service names. Do not hard-code real hostnames,
# addresses or service inventories into a copy you publish.

set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ENV_FILE=${ENV_FILE:-"$SCRIPT_DIR/sync-from-primary.env"}
# shellcheck disable=SC1090
[ -f "$ENV_FILE" ] && . "$ENV_FILE"

# --- parameters (override in the env file or the environment) ---------------
# Directory on the standby host that holds one subdirectory per service.
BASE=${BASE:-/srv/docker-services}
# Directory where the primary host's backups are visible on the standby
# (e.g. an NFS/SMB mount). Backup files are expected to be named
#   <service>-backup-YYYY-MM-DD.tar
# and each tar must contain a top-level <service>/ directory.
SRC=${SRC:-/mnt/backup-share/primary}
# Space-separated service directory names to restore.
SERVICES=${SERVICES:-"service-a service-b service-c"}
# Space-separated container names to stop before / start after the restore.
# Defaults to the service names; override when one service runs several
# containers or container names differ from directory names.
CONTAINERS=${CONTAINERS:-$SERVICES}
# Optional: mount point that must be present before trusting $SRC.
# Leave empty to skip the mount check. Strongly recommended when $SRC is a
# network mount: without it, an unmounted empty directory looks like
# "backups missing" at best, and a stale local copy at worst.
REQUIRED_MOUNT=${REQUIRED_MOUNT:-}
# Optional SQLite check: service name + path of the database file relative
# to that service's directory, e.g.
#   DB_CHECK_SERVICE=service-a
#   DB_CHECK_RELATIVE_PATH=data/app.sqlite3
DB_CHECK_SERVICE=${DB_CHECK_SERVICE:-}
DB_CHECK_RELATIVE_PATH=${DB_CHECK_RELATIVE_PATH:-}
# Optional path rewrite applied to docker-compose.yml files after restore,
# for backups created on a host with a different directory layout.
#   REWRITE_FROM=/old/host/path
#   REWRITE_TO=/srv/docker-services
REWRITE_FROM=${REWRITE_FROM:-}
REWRITE_TO=${REWRITE_TO:-}
# Backup date to restore (default: today). Override to re-run an older day.
DATE=${DATE:-$(date +%F)}
LOG=${LOG:-/var/log/sync-from-primary.log}
LOCK=${LOCK:-/tmp/sync-from-primary.lock}
# DRY_RUN=1 runs the preflight checks only and stops nothing.
DRY_RUN=${DRY_RUN:-0}
# Seconds to wait for containers to become running/healthy at the end.
VERIFY_TIMEOUT=${VERIFY_TIMEOUT:-90}

STAGE="$BASE/.sync-staging"

exec >> "$LOG" 2>&1
echo "=== $(date) sync start ($DATE) ==="

if ! mkdir "$LOCK" 2>/dev/null; then
  echo "ERROR: another sync run holds $LOCK, aborting"
  exit 1
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM

# --- preflight: mount + tar integrity, nothing stopped yet ------------------
if [ -n "$REQUIRED_MOUNT" ] && ! mount | grep -q " $REQUIRED_MOUNT "; then
  echo "ERROR: $REQUIRED_MOUNT not mounted"
  exit 1
fi
count=0
for s in $SERVICES; do
  f="$SRC/${s}-backup-${DATE}.tar"
  if [ ! -s "$f" ]; then
    echo "ERROR: missing or empty $f"
    exit 1
  fi
  if ! tar -tf "$f" >/dev/null 2>&1; then
    echo "ERROR: tar integrity check failed: $f"
    exit 1
  fi
  count=$((count + 1))
done
echo "preflight ok: $count backup tar(s) present and readable"
df -h "$BASE" | tail -1

if [ "$DRY_RUN" = "1" ]; then
  echo "DRY_RUN=1: preflight only, nothing stopped or restored"
  echo "=== $(date) sync done (dry run) ==="
  exit 0
fi

# --- stop containers and confirm they stopped -------------------------------
# shellcheck disable=SC2086
docker stop $CONTAINERS 2>/dev/null
sleep 2
still=""
for c in $CONTAINERS; do
  running=$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)
  [ "$running" = "true" ] && still="$still $c"
done
if [ -n "$still" ]; then
  echo "ERROR: containers still running after stop:$still -- aborting restore, restarting stopped ones"
  # shellcheck disable=SC2086
  docker start $CONTAINERS 2>/dev/null
  exit 1
fi
echo "containers stopped"

# --- restore via staging, one service at a time -----------------------------
fail=0
rm -rf "$STAGE"
mkdir -p "$STAGE"
for s in $SERVICES; do
  rm -rf "$STAGE/$s"
  if ! tar -xf "$SRC/${s}-backup-${DATE}.tar" -C "$STAGE"; then
    echo "FAILED: extract $s, keeping current $BASE/$s untouched"
    fail=1
    continue
  fi
  if [ ! -d "$STAGE/$s" ]; then
    echo "FAILED: backup for $s has no top-level $s/ directory, keeping current copy"
    fail=1
    continue
  fi
  if [ -n "$DB_CHECK_SERVICE" ] && [ "$s" = "$DB_CHECK_SERVICE" ] && [ -n "$DB_CHECK_RELATIVE_PATH" ]; then
    db="$STAGE/$s/$DB_CHECK_RELATIVE_PATH"
    if [ ! -s "$db" ]; then
      echo "FAILED: $s database $DB_CHECK_RELATIVE_PATH missing/empty in backup, keeping current copy"
      fail=1
      continue
    fi
    if command -v sqlite3 >/dev/null 2>&1; then
      result=$(sqlite3 "$db" 'PRAGMA integrity_check;' 2>&1)
      if [ "$result" != "ok" ]; then
        echo "FAILED: $s sqlite integrity_check: $result -- keeping current copy"
        fail=1
        continue
      fi
      echo "$s sqlite integrity_check ok"
    else
      echo "note: sqlite3 not available, $s database presence/size checked only"
    fi
  fi
  rm -rf "$BASE/$s.prev"
  [ -d "$BASE/$s" ] && mv "$BASE/$s" "$BASE/$s.prev"
  if mv "$STAGE/$s" "$BASE/$s"; then
    echo "restored: $s"
  else
    echo "FAILED: swap $s, rolling back"
    rm -rf "$BASE/$s"
    [ -d "$BASE/$s.prev" ] && mv "$BASE/$s.prev" "$BASE/$s"
    fail=1
  fi
done
rm -rf "$STAGE"

# Optional compose path rewrite for cross-host layout differences.
if [ -n "$REWRITE_FROM" ] && [ -n "$REWRITE_TO" ]; then
  for s in $SERVICES; do
    for compose in "$BASE/$s/docker-compose.yml" "$BASE/$s/compose.yml"; do
      [ -f "$compose" ] && sed -i "s|$REWRITE_FROM|$REWRITE_TO|g" "$compose"
    done
  done
fi

# --- start containers ---------------------------------------------------------
# Containers are expected to already exist on the standby host (create them
# once, mirroring the primary). A missing container is an error, not
# something to silently invent here.
# shellcheck disable=SC2086
docker start $CONTAINERS 2>/dev/null

# --- verify: wait for running + healthy (health may sit in "starting") ------
waited=0
while [ "$waited" -lt "$VERIFY_TIMEOUT" ]; do
  pending=0
  for c in $CONTAINERS; do
    running=$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)
    health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$c" 2>/dev/null)
    if [ "$running" != "true" ] || { [ -n "$health" ] && [ "$health" != "healthy" ]; }; then
      pending=1
    fi
  done
  [ "$pending" -eq 0 ] && break
  sleep 10
  waited=$((waited + 10))
done
docker ps -a --format "{{.Names}} {{.Status}}" | sort
for c in $CONTAINERS; do
  running=$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)
  health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$c" 2>/dev/null)
  if [ "$running" != "true" ]; then
    echo "ERROR: $c not running after sync"
    fail=1
  elif [ -n "$health" ] && [ "$health" != "healthy" ]; then
    echo "ERROR: $c health=$health after sync"
    fail=1
  fi
done

if [ "$fail" -ne 0 ]; then
  echo "=== $(date) sync done WITH ERRORS ==="
  exit 1
fi
echo "=== $(date) sync done ==="
