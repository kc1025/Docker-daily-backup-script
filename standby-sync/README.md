# Standby sync: primary Docker backups → standby host

A small pattern for home-lab / small-office Docker hosts: one **primary**
host runs your services, a second **standby** host keeps a daily-restored
copy of the important ones, ready to take over when the primary's services
freeze, die, or need maintenance.

This directory contains a de-identified, parameterized version of a script
that runs in production in a home lab. All hostnames, addresses, paths and
service names here are examples — put your real values in
`sync-from-primary.env` (see `sync-from-primary.env.example`) and keep that
file out of version control.

## Architecture

```
primary host                          standby host
────────────                          ────────────
services run here                     same containers exist here
     │                                     ▲
     │  nightly per-service backup         │  nightly restore
     ▼                                     │
<service>-backup-YYYY-MM-DD.tar ──► shared backup area (e.g. NFS mount)
        (one tar per service,              sync-from-primary.sh
         top-level <service>/ dir)         stops containers, swaps in
                                           the fresh copy, restarts,
                                           verifies running/healthy
```

Both hosts also back up **themselves** first. The standby's own backup is
its rollback if a restore goes wrong; the primary's backup is the payload.

## Daily rhythm (example times)

| Time  | What happens |
|-------|--------------|
| 02:00 | Standby backs up its own service directories. |
| 03:00 | Primary backs up its service directories to the shared area. |
| 03:30 | Standby runs `sync-from-primary.sh`: preflight → stop → restore → start → verify. |
| later | A separate morning check reads the sync log and container health; silence means success. |

Stagger the jobs so each step's output is complete before the next step
consumes it, and leave a gap for a slow backup to finish.

## Lessons baked into the script

### Sync per service, never swap the whole Docker directory

On many NAS/router-style hosts the service directories live **inside the
Docker root** (next to `overlay2/`, `containers/`, `volumes/`). Replacing
that whole tree would corrupt the engine state. Restore one service
directory at a time and never touch the engine or named volumes.

### Preflight before stopping anything

Verify the backup mount is really mounted and **every** expected tar
exists, is non-empty and is readable (`tar -tf`) *before* stopping a single
container. A missing backup must be a log line, not an outage. The mount
check matters: an unmounted network share leaves an empty local directory
that otherwise looks like "backups vanished" — or worse, a stale local copy
that looks like a successful restore.

### Stage, verify, then swap — keep `.prev`

Extract each tar into a staging directory first. Only after the extract
succeeds (and, for the one service you care about most, after a SQLite
`PRAGMA integrity_check` passes) swap it into place, keeping the previous
copy as `<service>.prev`. If the swap itself fails, roll back from `.prev`.
A corrupt backup therefore never overwrites the last good copy.

### Confirm containers actually stopped

`docker stop` returning is not proof. Inspect each container and abort —
restarting whatever did stop — if anything is still running. Restoring
files under a live container invites exactly the data corruption the
standby exists to prevent.

### Verify at the end, fail loudly

Wait for every expected container to be running (and `healthy` where a
healthcheck exists), print `docker ps`, and exit non-zero with `ERROR` in
the log otherwise. A sync that "ran" but left a service down is a failed
sync; make sure your monitoring can tell the difference. Never report
"normal" when no record was found.

### Choose the sync list deliberately

Not everything belongs on the standby:

- **Exclude services whose configuration legitimately differs per host**
  (for example a reverse proxy pointing at different domains per host).
  Overwriting them breaks the standby's own routing.
- **Exclude bulk/media services** that are large, reproducible, or already
  replicated another way.
- **Standby-only services** (things that exist only on the standby) must
  not be touched by the restore at all.

### The no-tar limitation

A per-service tar backup only captures **bind-mounted directories**. It
misses:

- data kept in the container's writable layer (no mount at all), and
- data in **named Docker volumes**.

Services built that way silently produce no backup — or an empty one — and
cannot join this sync until their data moves to a bind mount or you add a
separate volume-backup step. Audit each service's mounts before trusting
the sync list; "container exists on both hosts" is not "data is synced".

### Other operational notes

- **Lock against overlap** (`mkdir` as an atomic lock) so a slow run and
  the next cron tick cannot interleave.
- **Create standby containers once, mirroring the primary.** The sync
  script starts existing containers; it does not invent them. A missing
  container is an error to fix deliberately, not paper over at 03:30.
- **Path rewrites**: backups created under a different directory layout may
  embed absolute paths in `docker-compose.yml`. The optional
  `REWRITE_FROM`/`REWRITE_TO` pair fixes that after restore.
- **Dry-run first**: `DRY_RUN=1` runs preflight only. Then do one manual
  run and watch it, before trusting cron.
- **Keep a copy of the script with the backups.** If the standby host is
  rebuilt, the script and its env file should be recoverable from the
  backup area, not only from the dead host.
- **Mind split-brain**: while the primary is healthy, the standby copy is
  overwritten nightly — do not write to standby services in normal
  operation, or the next sync will silently discard those writes (and for
  stateful services like password managers, divergent copies are a real
  hazard during an actual failover).

## Usage

```sh
cp sync-from-primary.env.example sync-from-primary.env
# edit sync-from-primary.env: BASE, SRC, SERVICES, REQUIRED_MOUNT, ...
DRY_RUN=1 ./sync-from-primary.sh   # preflight only
./sync-from-primary.sh             # manual run, watch the log
# then schedule it after the primary's backup, e.g.:
# 30 3 * * * /path/to/sync-from-primary.sh
```

Requirements: POSIX `sh`, `docker`, `tar`; optional `sqlite3` for the
database integrity check.

## Status

Example/parameterized version of a production home-lab script. The logic
(preflight, staging, rollback, verification) is exercised nightly in its
original form; this generalized copy has only been syntax-checked, so
dry-run it against your own layout before scheduling.
