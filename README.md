# Home Assistant TimescaleDB App

[![License](https://img.shields.io/github/license/flaksit/ha-timescaledb)](LICENSE)

A Home Assistant app providing PostgreSQL 18 with [TimescaleDB](https://www.timescale.com/) — a high-performance time-series database optimized for the Raspberry Pi 5.

## Features

- PostgreSQL 18 with the TimescaleDB extension pre-loaded
- Optimized defaults for Raspberry Pi 5 (4GB/8GB)
- Configurable tuning via the app UI (shared_buffers, work_mem, etc.)
- Role-based access control with auto-generated passwords
- Proper process management with s6-overlay (graceful shutdown, signal handling)
- Health monitoring via pg_isready watchdog

## Getting Started

1. Add this repository to your Home Assistant app store:

   `https://github.com/flaksit/ha-timescaledb`

2. Install the "TimescaleDB" app
3. Start the app

See the [full documentation](timescaledb/DOCS.md) for configuration options.

## Architecture

| Component | Version |
|-----------|---------|
| PostgreSQL | 18 |
| TimescaleDB | 2.30.2 |
| Target | aarch64 (Raspberry Pi 5) |

Other component versions are pinned in [`timescaledb/build.yaml`](timescaledb/build.yaml) and [`timescaledb/Dockerfile`](timescaledb/Dockerfile).

## Testing

`tests/backups/` runs the whole app in Docker, with two encrypted repositories on an SFTP server and made-up data. It proves that a new version opens the database of the old one, reads its backups and makes its own, and that the old version can return:

```bash
tests/backups/build.sh new
tests/backups/build.sh old 2.59.3   # with another pgBackRest version
tests/backups/run.sh old new
```

GitHub runs the same on amd64 and arm64 for each pull request that changes the app.

## License

See [LICENSE](LICENSE).
