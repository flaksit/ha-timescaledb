# verify-restore

Restore a pgBackRest backup to a throwaway Docker container and verify the backup is valid and
row counts match the live TimescaleDB instance. Used for periodic disaster-recovery validation
and the "restore to new instance" scenario (e.g. restoring to a laptop or cloud server
without access to the live HAOS host).

The script pulls secrets from the HAOS host over SSH, starts a disposable container, restores
the latest backup from the chosen repo, starts PostgreSQL, and checks both backup freshness and
row count integrity. The container is removed automatically on exit — even on failure.

The restore runs with `--archive-mode=off`, so the promoted test cluster never pushes WAL into the live repos.

## Prerequisites

- A clone of this repository at the version of the installed app: the script builds its image from `timescaledb/`
- `docker` (running locally on the operator's workstation)
- `ssh` with the HAOS host reachable via the configured alias (default: `ha`)
- `jq` (for parsing pgBackRest info JSON)
- `pass` (optional — required only for `--pass-path` offline fallback)
- Linux amd64 workstation (script tested on this platform; `gosu` and `pg_ctl` are inside the container)

## Quick start

```bash
./verify-restore.sh --repo 1
```

This uses SSH alias `ha` (default) to pull secrets directly from the live HAOS host and queries
the live TimescaleDB instance for row count comparison. Run from the repo root or from
`scripts/verify-restore/`.

## Flags reference

| Flag | Default | Description |
|------|---------|-------------|
| `--ha-ssh <alias>` | `ha` | SSH alias for the HAOS host. Overrides the `HA_SSH` env var. |
| `--container <name>` | auto-detected | TimescaleDB container name on the HAOS host. Auto-detected via `docker ps \| grep -i timescale` if not set. |
| `--repo <1\|2>` | `1` | pgBackRest repo to restore from. repo1 = rolling operational; repo2 = annual archival. |
| `--secrets-dir <path>` | none | Path to a local directory containing pre-copied secret files (last resort, priority 3). |
| `--pass-path <prefix>` | none | Pass store path prefix for offline secret retrieval (priority 2), e.g. `ha-timescaledb`. Offline, `pgbackrest.conf` is also read from `<prefix>/pgbackrest.conf` unless `--pgbackrest-conf` is given. |
| `--pgbackrest-conf <path>` | none | Path to a local `pgbackrest.conf` file, used instead of the live container's (offline DR scenario). Takes precedence over the `pass` copy. |
| `--max-recovery-lag <s>` | `3900` | For repo1: how many seconds the restored database may be behind the live one. See [Recovery lag](#recovery-lag-repo1). |
| `--keep` | off | After a successful verify, leave the verify container and PostgreSQL running so the restored database can be inspected interactively. The script prints the exact `docker exec … psql` connection command and the `docker rm -f` cleanup command when it exits. On failure the container is still removed. |

## Credential acquisition

Secrets (cipher passphrase, SSH private key, known hosts file) are fetched in priority order.
The script tries each method in sequence and uses the first that succeeds.

### Priority 1: Live HAOS host via SSH (recommended)

```bash
ssh <ha-ssh> "docker exec <container> cat /data/secrets/<filename>"
```

Secrets live inside the TimescaleDB app container at `/data/secrets/`; that path is
not visible on the HAOS host filesystem, so the script pipes `cat` output through
`docker exec`. Requires SSH access to the HAOS host and a running container (auto-detected
unless `--container` is supplied). No SCP needed — HAOS SSH does not support SCP. This is
the default and works for routine drills when the HAOS host is online.

### Priority 2: `pass` password store (offline fallback)

Use `--pass-path <prefix>`. The script calls `pass show <prefix>/<name>` for each secret, where `<name>` is the secret filename without its `pgbackrest_` prefix.

Use this when the HAOS host is offline (disaster scenario). Expected entries under the prefix:

- `cipher_pass_repo1`, `id_ed25519_repo1`, `known_hosts_repo1` (and the `_repo2` variants)
- `pgbackrest.conf` — copy of the live `/etc/pgbackrest/pgbackrest.conf` (contains no secrets)

Populate or refresh them from the live app container (requires the HAOS host online):

```bash
C=$(ssh ha "docker ps --format '{{.Names}}' | grep -i timescale")
for f in cipher_pass id_ed25519 known_hosts; do for r in 1 2; do
  ssh ha "docker exec $C cat /data/secrets/pgbackrest_${f}_repo${r}" \
    | pass insert -m -f "ha-timescaledb/${f}_repo${r}"
done; done
ssh ha "docker exec $C cat /etc/pgbackrest/pgbackrest.conf" \
  | pass insert -m -f ha-timescaledb/pgbackrest.conf
```

### Priority 3: Local secrets directory (last resort)

Use `--secrets-dir <path>`. The script copies files from that directory using the canonical
filenames. Use this when secrets were manually extracted to a USB drive or local backup.

If all three methods fail for any secret, the script exits with an error describing which
methods were attempted.

## Verification logic

### Primary: Backup freshness (pgBackRest stop timestamp)

The script calls `pgbackrest info --output=json` and extracts the `timestamp.stop` field from
the most recent backup entry for the selected repo. This is the Unix epoch when pgBackRest
finished writing the backup to Hetzner.

This is the authoritative freshness signal. Row timestamps (`max(last_updated)` in the `states` table)
are NOT used as the primary gate: if no Home Assistant entity changed state recently, even a
current and valid backup would fail a `max(last_updated)` freshness check, producing false alarms.

Thresholds:

| Repo | Schedule | Max age |
|------|----------|---------|
| repo1 | Daily | 25 hours (90 000 s) |
| repo2 | Annual (Jan 1) | 1 year (31 536 000 s) |

### Recovery lag (repo1)

The restored database must reach almost the same moment as the live one, which shows that the WAL after the backup is in the repository and is replayed. The default limit is 3900 s: PostgreSQL archives a WAL segment when it is full, but at least every `archive_timeout_seconds` (3600 s by default), so that much can be missing while all is well; 300 s are for the restore itself.

So within 3900 s after a backup the check also passes without any WAL. The script then prints a warning: run it again later.

### Secondary: Row count exact match

Requires live HAOS host access. The script queries `count(*), max(last_updated), min(last_updated)` from the
`states` table in the restored database, then queries the live TimescaleDB with a
`WHERE last_updated <= <restored max>` filter to get a comparable slice. Results must match
exactly. If the live HAOS host is offline (offline mode), this check is skipped with an `INFO`
message.

`max(last_updated)` from the restored database is also logged separately as a data sanity indicator.

## Offline DR scenario

When the HAOS host is unavailable, use the `pass` fallback:

```bash
./verify-restore.sh --repo 1 --pass-path ha-timescaledb
```

Offline mode starts when the container can't be resolved over SSH (10 s connect timeout). To exercise it while the host is online, pass an unreachable alias, e.g. `--ha-ssh offline-test`. Without a `pass` copy of `pgbackrest.conf`, provide one with `--pgbackrest-conf` (reconstruct it from the `timescaledb/DOCS.md` configuration reference if needed).

In offline mode, the row count exact match is skipped because there is no live database to
compare against. The primary backup freshness check still runs.

## Cleanup

The `EXIT` trap removes the temporary Docker container (`pgbackrest-verify-<PID>`) and the
secrets temp directory on every exit path — failures, interrupts, and default successful
runs alike. The one exception is `--keep` on a successful run: the trap is disarmed so the
container and its PostgreSQL stay reachable, and the script prints the `docker rm -f` line
the operator should run when finished inspecting.

The restore container is started with a `sleep infinity` entrypoint so PostgreSQL does not
run until the pgBackRest restore completes. This is by design: PostgreSQL cannot be running
while pgBackRest restores into its data directory.
