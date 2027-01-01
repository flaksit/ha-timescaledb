#!/usr/bin/env bash
# Proves that a new version of the app keeps the backups: it runs the whole app in
# Docker, with both encrypted repositories on an SFTP server and made-up data.
#
#   1. The old app makes a database and fills both repositories.
#   2. The new app opens that database, reads the old backups, and makes its own.
#   3. The old app comes back, on the database and the repositories that the new
#      one wrote to.
#
# In each step a restore to a moment in time must give the rows of that moment, and
# scripts/verify-restore must pass on the backups of the old and of the new app.
#
# Usage: tests/backups/run.sh <old image> <new image>
set -Eeuo pipefail

OLD="${1:?old image}"
NEW="${2:?new image}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ID="tsdb-backup-test-$$"
WORK="$(mktemp -d)"

cleanup() {
  docker rm -f "$ID-app" "$ID-sftp" >/dev/null 2>&1 || true
  docker volume rm "$ID" >/dev/null 2>&1 || true
  docker image rm "$ID-sftp" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'echo "FAILED at line $LINENO" >&2' ERR

say() { printf '\n== %s\n' "$*"; }
die() {
  printf 'FAILED: %s\nWarnings and errors of the app:\n' "$*" >&2
  docker logs "$ID-app" 2>&1 | grep -E 'ERROR|FATAL|WARN' | tail -20 >&2 || true
  exit 1
}

# ── The storage and the app's options ───────────────────────────────────────
mkdir "$WORK/keys"
for R in repo1 repo2; do ssh-keygen -q -t ed25519 -N '' -C "$R" -f "$WORK/keys/$R"; done
docker build -q -t "$ID-sftp" -f "$HERE/Dockerfile.sftp" "$HERE" >/dev/null
docker volume create "$ID" >/dev/null
docker run -d --name "$ID-sftp" "$ID-sftp" >/dev/null
# By address: verify-restore.sh starts a container of its own, on the default network.
STORAGE="$(docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' "$ID-sftp")"
docker exec "$ID-sftp" mkdir /keys
for R in repo1 repo2; do docker exec -i "$ID-sftp" sh -c "cat > /keys/$R.pub" <"$WORK/keys/$R.pub"; done
# Every type of key, as the client picks one.
HOST_KEYS="$(docker exec "$ID-sftp" sh -c 'cat /etc/ssh/ssh_host_*_key.pub' | sed "s/^/$STORAGE /")"

python3 -c '
import json, sys
repo = lambda n: {f"repo{n}_sftp_{k}": v for k, v in
                  dict(host=sys.argv[1], port=22, user=f"repo{n}", path="/").items()}
print(json.dumps(dict(
    database="homeassistant", shared_buffers="128MB", work_mem="16MB", effective_cache_size="256MB",
    max_connections=50, log_level="info", enable_jit=True, ha_db_password="",
    enable_readonly=True, readonly_password="", readonly_network="internal",
    enable_readwrite=False, enable_admin=False, enable_car_history=False,
    backup_enabled=True, archive_timeout_seconds=3600, **repo(1), **repo(2))))' "$STORAGE" >"$WORK/options.json"

docker run --rm -i -v "$ID:/data" --entrypoint sh "$NEW" -c 'cat > /data/options.json; mkdir -p /data/secrets' <"$WORK/options.json"
for R in repo1 repo2; do
  docker run --rm -i -v "$ID:/data" --entrypoint sh "$NEW" -c "cat > /data/secrets/pgbackrest_id_ed25519_$R" <"$WORK/keys/$R"
  docker run --rm -i -v "$ID:/data" --entrypoint sh "$NEW" -c "cat > /data/secrets/pgbackrest_known_hosts_$R" <<<"$HOST_KEYS"
done

# ── Steps ───────────────────────────────────────────────────────────────────
# Not with grep -q: it stops reading, and `docker logs` then fails.
logged() { docker logs "$ID-app" 2>&1 | grep "$1" >/dev/null; }

start() { # <image>: run the whole app, as Home Assistant would
  docker rm -f "$ID-app" >/dev/null 2>&1 || true
  docker run -d --name "$ID-app" -v "$ID:/data" \
    -v "$HERE/bashio:/usr/bin/bashio:ro" "$1" >/dev/null
  # The last service starts only when the database has taken over from the setup.
  for _ in $(seq 120); do
    logged 'entering schedule loop' && sql 'select 1' >/dev/null 2>&1 && break
    sleep 1
  done
  sql 'select 1' >/dev/null || die "the database does not start"
  logged 'stanza-create OK' || die "the repositories are not ready"
  docker exec "$ID-app" pgbackrest version
}
stop() { # with a client that stays connected, as the recorder does
  docker exec -d "$ID-app" psql -h /tmp -U postgres -d homeassistant -c 'select pg_sleep(600)'
  for _ in $(seq 10); do
    [ "$(sql "select count(*) from pg_stat_activity where query = 'select pg_sleep(600)'")" = 1 ] && break
    sleep 1
  done
  [ "$(sql "select count(*) from pg_stat_activity where query = 'select pg_sleep(600)'")" = 1 ] || die "no client is connected"
  docker stop -t 60 "$ID-app" >/dev/null
  [ "$(docker inspect -f '{{.State.ExitCode}}' "$ID-app")" != 137 ] || die "the app had to be killed"
  # A clean shutdown closes the last WAL segment too. PostgreSQL marks a segment that is not archived with .ready
  docker run --rm -v "$ID:/data" --entrypoint sh "$NEW" -c '
    pg_controldata /data/postgres | grep -q "^Database cluster state: *shut down$" || { echo "not shut down cleanly"; exit 1; }
    ! ls /data/postgres/pg_wal/archive_status/*.ready 2>/dev/null' || die "the stop of the database"
}

sql() { docker exec -i "$ID-app" psql -h /tmp -U postgres -d homeassistant -v ON_ERROR_STOP=1 -qAt -c "$1"; }

in_app() { # <command>: with the app's functions, and the passphrases as its backups get them
  docker exec -i "$ID-app" bash -c '
    printf "%s\n" "$1" > /tmp/command
    export PGBACKREST_REPO1_CIPHER_PASS="$(cat /data/secrets/pgbackrest_cipher_pass_repo1)"
    export PGBACKREST_REPO2_CIPHER_PASS="$(cat /data/secrets/pgbackrest_cipher_pass_repo2)"
    exec bashio /tmp/command' - "set -euo pipefail
      SECRETS_DIR=/data/secrets
      . /usr/lib/timescaledb/backup-lib.sh
      pgbr() { gosu postgres pgbackrest --stanza=timescaledb --log-level-console=warn \"\$@\"; }
      $1"
}

# The checkpoint keeps the test short: a backup waits for one, which PostgreSQL
# spreads over minutes if there is much to write.
backup() { sql checkpoint; in_app "pgbr --repo=$1 --type=$2 backup"; }

yearly() { # the full backup to the second repository, as the schedule makes it
  sql checkpoint
  in_app 'enable_dual_archive; WAL=$(force_wal_switch); wait_for_wal_in_repo2 "$WAL" 120
          pgbr --repo=2 --type=full backup; disable_dual_archive
          post_yearly_archive_cleanup'
}

fill() { # <rows>: new rows, and a change in old ones so that incremental backups have work
  sql "insert into states
         select start + n * interval '1 second', n % 50, random() from generate_series(1, $1) n,
           (select coalesce(max(last_updated), now() - interval '2 days') as start from states) m;
       update states set value = value + 1 where sensor = 7;"
}

fingerprint="select count(*) || ' rows, ' || md5(string_agg(r::text, ',' order by last_updated, sensor, value)) from states r"

moment() { # <name>: remember this moment and what the database holds
  sleep 1
  sql "select now()" >"$WORK/$1.at"
  sql "$fingerprint" >"$WORK/$1.rows"
  sleep 1
}

restore() { # <repository> <time|immediate: the end of the backup> <moment> [backup label]
  local target="--type=immediate"
  if [ "$2" = time ]; then target="--type=time --target='$(<"$WORK/$3.at")'"; fi
  sql 'select pg_switch_wal()' >/dev/null
  in_app "
    rm -rf /tmp/restored; install -d -o postgres -m 700 /tmp/restored
    pgbr --repo=$1 ${4:+--set=$4} --pg1-path=/tmp/restored $target --target-action=promote restore
    gosu postgres pg_ctl -D /tmp/restored -w -t 120 -l /tmp/restored.log \
      -o '-p 5499 -k /tmp -c archive_mode=off' start >/dev/null || { grep -E 'ERROR|FATAL' /tmp/restored.log; exit 1; }
    for _ in \$(seq 60); do
      [ \"\$(psql -h /tmp -p 5499 -U postgres -Atc 'select pg_is_in_recovery()')\" = f ] && break; sleep 1
    done"
  docker exec "$ID-app" psql -h /tmp -p 5499 -U postgres -d homeassistant -qAtc "$fingerprint" >"$WORK/restored.rows"
  docker exec "$ID-app" gosu postgres pg_ctl -D /tmp/restored -w -m fast stop >/dev/null
  cmp -s "$WORK/restored.rows" "$WORK/$3.rows" \
    || die "restored $(cat "$WORK/restored.rows"), expected $(cat "$WORK/$3.rows")"
  echo "restore from repository $1 ${4:-}: $(cut -d, -f1 "$WORK/restored.rows"), all the same"
}

labels() { in_app "pgbr --repo=$1 --output=json info" | jq -r '.[0].backup[].label'; }

# The script that the user checks backups with. `ssh` to the host of Home Assistant
# becomes a command on this machine, where the app runs.
mkdir "$WORK/bin"
printf '#!/bin/sh\nfor COMMAND; do :; done\nexec sh -c "$COMMAND"\n' >"$WORK/bin/ssh"
chmod +x "$WORK/bin/ssh"
verify_restore() { # <repository>
  # The made-up rows are 1 s apart. With the normal limit of over an hour it would
  # also pass when none of the WAL after the last backup is restored.
  PATH="$WORK/bin:$PATH" "$HERE/../../scripts/verify-restore/verify-restore.sh" \
    --container "$ID-app" --repo "$1" --max-recovery-lag 1 >"$WORK/user-check" 2>&1
}
user_check() {
  for R in 1 2; do
    verify_restore "$R" || { tail -40 "$WORK/user-check"; die "verify-restore.sh, repository $R"; }
    sed -n "s/^PASS: row count/verify-restore.sh, repository $R: row count/p" "$WORK/user-check"
  done
}
user_check_without_wal() { # the script must notice that the WAL after the last backup is gone
  local last
  last="$(in_app 'pgbr --repo=1 --output=json info' | jq -r '.[0].backup[-1].archive.stop')"
  docker exec "$ID-sftp" sh -c "mkdir /srv/hidden; cd /srv/repo1/archive/timescaledb
    for F in \$(find . -name '0*-*.zst'); do
      [ \"\$(basename \$F | cut -c1-24)\" \\> $last ] && mv \$F /srv/hidden/; done
    ls /srv/hidden | grep -q ." || die "there is no WAL after the last backup"
  ! verify_restore 1 || die "verify-restore.sh passes without the WAL after the last backup"
  grep -q '^FAIL: recovery lag' "$WORK/user-check" || { tail -40 "$WORK/user-check"; die "verify-restore.sh fails on something else"; }
  docker exec "$ID-sftp" sh -c 'cd /srv/repo1/archive/timescaledb/*/*/ && mv /srv/hidden/* . && rmdir /srv/hidden'
  echo "verify-restore.sh fails, as it should, without the WAL after the last backup"
}

verify() { # the check of the running setup, and the weekly check of every file
  # The check is with the config of the archiving: only the first repository gets all WAL.
  in_app 'pgbr --config=/etc/pgbackrest/pgbackrest-archive.conf check
          for R in 1 2; do pgbr --repo=$R --verbose --output=text verify; done' >"$WORK/verify" \
    || { cat "$WORK/verify"; die "verify"; }
  ! grep -iE 'status: error|(missing|invalid|other): [1-9]' "$WORK/verify" || die "verify found damage"
}

say "1. The old app"
start "$OLD"
sql "create table states (last_updated timestamptz not null, sensor int, value double precision);
     select create_hypertable('states', 'last_updated', chunk_time_interval => interval '6 hours')" >/dev/null
fill 100000
backup 1 full; fill 2000
backup 1 diff; fill 2000
backup 1 incr; moment old-backup; fill 500
yearly; moment old-yearly
OLD_LAST="$(labels 1 | tail -1)"
restore 2 immediate old-yearly
fill 500; moment old; fill 500
restore 1 time old
verify
user_check
sql "$fingerprint" >"$WORK/before"
stop

say "2. The new app on the old database and backups"
start "$NEW"
[ "$(sql "$fingerprint")" = "$(cat "$WORK/before")" ] || die "the database differs after the change of version"
verify
echo "The newest backups are still those of the old app:"
user_check
restore 1 time old
fill 2000; backup 1 incr
fill 2000; backup 1 diff; fill 500
moment new-chain; fill 500
restore 1 time new-chain
backup 1 full; fill 2000
backup 1 incr; fill 500
OLD_YEARLY="$(labels 2 | tail -1)"
yearly; moment new-yearly
fill 500; moment new; fill 500
restore 1 time new
# To the end of that backup: the WAL after it goes when a newer backup is there.
restore 1 immediate old-backup "$OLD_LAST"
restore 2 immediate new-yearly
restore 2 immediate old-yearly "$OLD_YEARLY"
verify
echo "The newest backups are those of the new app:"
user_check
user_check_without_wal
sql "$fingerprint" >"$WORK/before"
stop

say "3. Back to the old app"
start "$OLD"
[ "$(sql "$fingerprint")" = "$(cat "$WORK/before")" ] || die "the database differs after the way back"
verify
restore 1 time new
restore 2 immediate new-yearly
fill 2000; backup 1 incr; fill 500
moment back; fill 500
restore 1 time back
verify
stop

say "All passed"
