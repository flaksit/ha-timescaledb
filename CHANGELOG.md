# Changelog

All notable changes to this addon are documented here. Format loosely follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html). Pre-release suffixes
(`-phaseN.M`) mark in-flight development iterations and are not released to
HACS.

## [1.2.1] — 2027-01-01

### Fixed

- Stopping the app waited until all clients had left the database. As the
  recorder stays connected, the app was killed after 60 seconds, and the
  database had to recover at the next start. It now disconnects the clients and
  shuts down cleanly.

## [1.2.0] — 2027-01-01

### Added

- Option `enable_car_history`: the role `car_history` with a schema of its own,
  for the [Car Trip History](https://github.com/flaksit/ha-car-trip-history)
  app. Off by default.

### Changed

- pgBackRest 2.59.3 → 2.60.2, built from its release source. A restore now stops
  with an error when a page of the database has a wrong checksum, and leaves a
  cluster that can't start; `--no-checksum-page-error` makes it warn instead
  (see "A restore stops at a wrong page checksum" in the documentation). Old
  backups do not expire while the oldest one that is kept has such a page.
- `verify-restore.sh` restores with the app's own version of pgBackRest and
  TimescaleDB. It needs a clone of this repository.

### Fixed

- The image could not be built, and so the app not installed or updated: it
  pinned a version of pgBackRest that Alpine no longer has.

## [1.1.5] — 2026-12-17

### Fixed

- The app could fail to start with `database "homeassistant" already exists`:
  a race in the database existence check reported an existing database as
  missing.

## [1.1.4] — 2026-10-15

### Fixed

- The manual verify retry command from the verify-failure notification
  (`docker exec <container> /usr/lib/timescaledb/run-verify.sh repoN`) failed
  with `execlineb: fatal: unable to exec ifelse`; `/command` is now on the
  image `PATH`.

## [1.1.3] — 2026-10-15

Dependency update release.

### Changed

- TimescaleDB 2.27.0 → 2.30.2 (image `timescale/timescaledb:2.30.2-pg18`,
  PostgreSQL 18.6). The extension is upgraded automatically on first start
  (`ALTER EXTENSION timescaledb UPDATE`); downgrading afterwards requires a
  pgBackRest restore.
- pgBackRest 2.58.0 → 2.59.3. Fixes possibly weak encryption subkeys when
  system random data is unavailable (see the pgBackRest 2.59.3 release
  notes for how to check existing repositories).
- s6-overlay 3.2.3.2, bashio 0.19.0, tempio 2026.07.0.
- The pgBackRest build stage is now based on the runtime image and copies
  only the libraries the runtime lacks; it no longer replaces the runtime's
  musl/OpenSSL.
- s6 user bundle moved to `/etc/s6-overlay/user-bundles.d` (s6-overlay 3.2.3
  layout).

### Fixed

- `scripts/verify-restore`: works with pgBackRest 2.59 (`info` runs as
  `postgres`), restores with `--archive-mode=off`, and the `pass` offline
  path reads secrets and `pgbackrest.conf` from one prefix. The quarterly
  drill playbook now includes an offline-path run.

## [1.1.2] — 2026-05-21

v1.1.x backup hardening release. Consolidates the three `-phase10.N` dev
iterations into a single tagged release. End-user changes:

### Added

- **BKUP-15** — Weekly `pgbackrest verify` runs on both repos every Sunday at
  02:00 UTC via the existing `pgbackrest-cron` longrun (one new branch in
  `dispatch_for_date`, run after the daily backup so the freshest backup
  gets its integrity signal earliest). Non-zero exit fires
  `notify_verify_failure` once (no retry loop); the failure notification body
  includes the exact `docker exec … run-verify.sh repoN` retry command and a
  pointer to Settings → System → Logs → TimescaleDB.
- **BKUP-16** — Quarterly drill reminder on Jan/Apr/Jul/Oct 1 at 02:00 UTC.
  Fires both `notify.notify` (phone push) and `persistent_notification.create`
  (sticky HA UI). Body links to the new playbook at
  [`scripts/verify-restore/QUARTERLY-DRILL.md`](./scripts/verify-restore/QUARTERLY-DRILL.md).
- Two new HA sensors grouped under the existing "TimescaleDB Backup" device:
  `sensor.timescaledb_backup_last_verify_repo1` and `_repo2`. Success-only
  ISO-8601 timestamps with `device_class: timestamp`; the staleness window
  (>~8 days) is the failure signal in dashboards.
- New executable `run-verify.sh` — single-code-path verify runner shared by
  the Sunday cron branch and the operator's manual SSH retry.
- New `backup-lib.sh` helpers: `update_ha_verify_sensor`,
  `notify_verify_failure`, `notify_quarterly_drill_due`.
- New playbook `scripts/verify-restore/QUARTERLY-DRILL.md` — manual deep
  restore drill steps for both repos. Public-repo safe (no deployment-specific
  values inline).

### Notes

- `pgbackrest verify` runs without `--no-pitr` (that flag is `restore`-only
  in pgBackRest 2.58 — early planning artifacts incorrectly assumed it was
  verify-compatible; see git history of run-verify.sh and the planning repo's
  Phase 10 RESEARCH.md for the corrective trail).
- This release matches what dev iterations `1.1.2-phase10.1` through
  `1.1.2-phase10.3` had on `main`; the suffixed versions were never tagged.

## [1.1.2-phase10.3] — 2026-05-21

Drop stale "Sign-off log at the bottom of the playbook." sentence from the
quarterly-drill reminder notification body. The sign-off log section was
removed from `QUARTERLY-DRILL.md` (this is a public repo; git history is
the sign-off log) and the notification no longer references it.

## [1.1.2-phase10.2] — 2026-05-20

Phase 10 (v1.1.x backup hardening) — fix invalid `--no-pitr` flag on
`pgbackrest verify`. The verify command does not accept `--no-pitr` (it is a
restore-only option); `run-verify.sh` exited 31 ("invalid option") on every
invocation, so the two new verify sensors never published their first
discovery payload. Removed the flag; verify against repo1 now completes
successfully in ~4.5 min. Documentation that previously cited
`pgbackrest verify --no-pitr` was updated accordingly.

## [1.1.2-phase10.1] — 2026-05-20

Phase 10 (v1.1.x backup hardening) — initial development iteration.

### Added

- **BKUP-15** — Weekly `pgbackrest verify` on both repos via the
  existing `pgbackrest-cron` longrun. Sunday branch in `dispatch_for_date`
  runs `/usr/lib/timescaledb/run-verify.sh repo1` then `repo2`, sequentially,
  immediately after the daily backup. Fail-fast — non-zero exit fires
  `notify_verify_failure` once (no retry loop); the operator runs the same
  script via SSH to retry.
- **BKUP-16** — Quarterly HA notification (Jan/Apr/Jul/Oct 1). Unconditional
  branch in `dispatch_for_date` calls `notify_quarterly_drill_due` which
  fires both `notify.notify` (mobile push) and `persistent_notification.create`
  (sticky HA UI). Message body links to the canonical playbook at
  [`scripts/verify-restore/QUARTERLY-DRILL.md`](./scripts/verify-restore/QUARTERLY-DRILL.md).
- Two new HA sensors: `sensor.timescaledb_backup_last_verify_repo1` and
  `sensor.timescaledb_backup_last_verify_repo2` (success-only ISO-8601
  timestamps; `device_class=timestamp`; grouped under the existing
  "TimescaleDB Backup" device).
- New helpers in `backup-lib.sh`: `update_ha_verify_sensor`,
  `notify_verify_failure`, `notify_quarterly_drill_due`.
- New executable `run-verify.sh` — single-code-path verify runner used by
  both the cron branch and the operator's manual SSH retry.
- New playbook `scripts/verify-restore/QUARTERLY-DRILL.md` — manual deep
  restore drill steps for both repos.

### Changed

- New failure notification path `pgbackrest-verify-<repo>-failed` (stable
  notification_id so flapping verifies dedupe in the HA UI).
- `update_ha_sensor` `case` block now recognises `timescaledb_backup_last_verify_*`
  and emits `device_class=timestamp` in the MQTT discovery config for the new
  sensors.

## [1.1.1] — earlier

See git history.

[1.1.2]: https://github.com/flaksit/ha-timescaledb/releases/tag/v1.1.2
[1.1.1]: https://github.com/flaksit/ha-timescaledb/releases/tag/v1.1.1
