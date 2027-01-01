#!/usr/bin/env bash
# Build the app's image for this machine, as Home Assistant does.
#
# Usage: tests/backups/build.sh <tag> [pgBackRest version, if not the one in build.yaml]
set -euo pipefail

APP="$(cd "$(dirname "$0")/../../timescaledb" && pwd)"
case "$(docker version --format '{{.Server.Arch}}')" in
  arm64) KEY=aarch64 ;;
  *)     KEY=amd64 ;;
esac
ARGS=(--build-arg "BUILD_FROM=$(sed -n "s/^  $KEY: *//p" "$APP/build.yaml")")
while read -r ARG; do
  ARGS+=(--build-arg "$ARG")
done < <(sed -n 's/^  \([A-Z0-9_]*_VERSION\): "\(.*\)"/\1=\2/p' "$APP/build.yaml")
[ -z "${2:-}" ] || ARGS+=(--build-arg "PGBACKREST_VERSION=$2")
docker build -t "$1" "${ARGS[@]}" "$APP"
