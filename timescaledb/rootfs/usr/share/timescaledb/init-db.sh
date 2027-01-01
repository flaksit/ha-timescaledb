#!/command/with-contenv bashio
set -euo pipefail

PGDATA="/data/postgres"
SECRETS_DIR="/data/secrets"
DB_NAME=$(bashio::config 'database')

# Guard against single quotes in DB_NAME — they would break the SQL check query at line ~151.
# Auto-generated names are safe; this catches user-configured values with special chars.
if echo "${DB_NAME}" | grep -q "'"; then
    bashio::log.fatal "Database name '${DB_NAME}' contains a single quote — not supported. Use only alphanumeric characters, underscores, or hyphens."
    exit 1
fi

mkdir -p "${SECRETS_DIR}"

# Load shared backup helper functions (extracted to single source of truth for Phase 9).
# shellcheck source=rootfs/usr/lib/timescaledb/backup-lib.sh
. /usr/lib/timescaledb/backup-lib.sh

# Generate a random password, or use the configured one if set.
# Stores the effective password in SECRETS_DIR for retrieval.
# Usage: ensure_password <role_name> <config_key>
ensure_password() {
    local role="$1"
    local config_key="$2"
    local secret_file="${SECRETS_DIR}/${role}_password"
    local configured_pw

    configured_pw=$(bashio::config "${config_key}")

    if [ -n "${configured_pw}" ]; then
        # Reject single quotes: the SQL heredocs embed passwords as SQL string literals
        # ('${PW}'), so a quote in the password would break the SQL syntax. Auto-generated
        # passwords use [A-Za-z0-9] only and are always safe; this guards user-set values.
        if echo "${configured_pw}" | grep -q "'"; then
            bashio::log.fatal "Password for '${role}' contains a single quote — not supported. Use only alphanumeric characters."
            exit 1
        fi
        echo "${configured_pw}" > "${secret_file}"
    elif [ ! -f "${secret_file}" ]; then
        head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32 > "${secret_file}"
        bashio::log.info "Generated password for '${role}' — stored in ${secret_file}"
    fi

    chmod 600 "${secret_file}"
    cat "${secret_file}"
}

# Auto-generate a per-repo pgBackRest cipher passphrase if not already present.
# Idempotent: once written the file is NEVER overwritten (cipher immutability after stanza-create).
# The passphrase is NOT echoed to stdout — callers read the file directly at pgbackrest invocation time.
# Usage: ensure_cipher_passphrase <repo_id>   (repo_id ∈ repo1 | repo2)
ensure_cipher_passphrase() {
    local repo_id="$1"
    local pass_file="${SECRETS_DIR}/pgbackrest_cipher_pass_${repo_id}"

    # Detect zero-byte file separately from "file absent". A zero-byte file is NOT the same
    # as a missing file: it indicates a truncated write (disk-full, process-killed mid-write).
    # Silently regenerating would make all existing encrypted backups permanently unrecoverable.
    if [ -f "${pass_file}" ] && [ ! -s "${pass_file}" ]; then
        bashio::log.error "pgBackRest cipher passphrase file for ${repo_id} exists but is empty (${pass_file}). This may indicate a corrupted write. NOT regenerating — fix manually to avoid backup loss."
        return 1
    fi

    if [ ! -s "${pass_file}" ]; then
        head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32 > "${pass_file}"
        # Log warning (not info) so it stands out — loss of this passphrase = permanent backup loss
        bashio::log.warning "Generated pgBackRest cipher passphrase for ${repo_id} — copy ${pass_file} to a password manager immediately (loss = permanent backup loss)"
    fi
    chmod 600 "${pass_file}"
    chown postgres:postgres "${pass_file}"
}

# Ensure data directory exists and is owned by postgres
mkdir -p "${PGDATA}"
chown -R postgres:postgres "${PGDATA}"

# Initialize cluster if not exists (guard with PG_VERSION check to prevent data loss on restart)
if [ ! -f "${PGDATA}/PG_VERSION" ]; then
    bashio::log.info "Initializing PostgreSQL cluster at ${PGDATA}..."
    gosu postgres initdb \
        --pgdata="${PGDATA}" \
        --username=postgres \
        --encoding=UTF-8 \
        --locale=en_US.UTF-8 \
        --auth-local=trust \
        --auth-host=scram-sha-256
    bashio::log.info "PostgreSQL cluster initialized."
fi

# Render postgresql.conf from app options
bashio::log.info "Rendering postgresql.conf from app options..."
tempio \
    -conf /data/options.json \
    -template /etc/postgresql/postgresql.conf.tmpl \
    -out "${PGDATA}/postgresql.conf"

# Render pg_hba.conf from app options (role-based access control)
bashio::log.info "Rendering pg_hba.conf from app options..."
tempio \
    -conf /data/options.json \
    -template /etc/postgresql/pg_hba.conf.tmpl \
    -out "${PGDATA}/pg_hba.conf"

mkdir -p "${PGDATA}/log"
chown -R postgres:postgres "${PGDATA}"

# Start PostgreSQL temporarily for initialization
bashio::log.info "Starting PostgreSQL temporarily for initialization..."
gosu postgres pg_ctl -D "${PGDATA}" -w -o "-p 5432 -k /tmp" start
pg_isready --host=/tmp --username=postgres --timeout=30

# Create database if not exists
# Capture, don't pipe into `grep -q`: grep exits on the first match, psql can then die
# of SIGPIPE, and pipefail reports the existing database as missing.
DB_EXISTS=$(psql -U postgres -h /tmp -Atc "SELECT 1 FROM pg_database WHERE datname = '${DB_NAME}'")
if [[ "${DB_EXISTS}" != "1" ]]; then
    bashio::log.info "Creating database '${DB_NAME}'..."
    psql -U postgres -h /tmp -c "CREATE DATABASE \"${DB_NAME}\" ENCODING 'UTF8' LC_COLLATE 'en_US.UTF-8' LC_CTYPE 'en_US.UTF-8' TEMPLATE template0;"
fi

# Create TimescaleDB extension if not loaded
psql -U postgres -h /tmp -d "${DB_NAME}" -c "CREATE EXTENSION IF NOT EXISTS timescaledb CASCADE;"

# Align the extension catalog with whatever timescaledb-X.Y.Z.so the current
# image ships. CREATE EXTENSION IF NOT EXISTS leaves pg_extension.extversion
# pinned to whatever was installed when the database was first created — so
# after an image bump from e.g. 2.25.x to 2.26.x, the running database keeps
# loading the older .so until ALTER EXTENSION ... UPDATE is run. This call is
# idempotent (no-op when the catalog already matches default_version) and runs
# before any pgbackrest invocation so backups always reflect the live binary.
TS_VERSION_BEFORE=$(psql -U postgres -h /tmp -d "${DB_NAME}" -At -c \
    "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'")
psql -U postgres -h /tmp -d "${DB_NAME}" -c "ALTER EXTENSION timescaledb UPDATE;" >/dev/null
TS_VERSION_AFTER=$(psql -U postgres -h /tmp -d "${DB_NAME}" -At -c \
    "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'")
if [ "${TS_VERSION_BEFORE}" != "${TS_VERSION_AFTER}" ]; then
    bashio::log.info "TimescaleDB extension upgraded: ${TS_VERSION_BEFORE} → ${TS_VERSION_AFTER}"
else
    bashio::log.info "TimescaleDB extension at ${TS_VERSION_AFTER} (already current)."
fi

# === Role management ===

# homeassistant role — always created, owns the database
HA_PW=$(ensure_password "homeassistant" "ha_db_password")
psql -U postgres -h /tmp -d "${DB_NAME}" <<-EOSQL
    DO \$\$
    BEGIN
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'homeassistant') THEN
            CREATE ROLE homeassistant LOGIN PASSWORD '${HA_PW}';
            RAISE NOTICE 'Created role homeassistant';
        ELSE
            ALTER ROLE homeassistant PASSWORD '${HA_PW}';
        END IF;
    END
    \$\$;
    ALTER DATABASE "${DB_NAME}" OWNER TO homeassistant;
    GRANT ALL PRIVILEGES ON DATABASE "${DB_NAME}" TO homeassistant;
    GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO homeassistant;
    GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO homeassistant;
    ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL PRIVILEGES ON TABLES TO homeassistant;
    ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL PRIVILEGES ON SEQUENCES TO homeassistant;
EOSQL
bashio::log.info "Role 'homeassistant' ready."

# homeassistant_ro role — optional, SELECT only
if bashio::config.true 'enable_readonly'; then
    RO_PW=$(ensure_password "homeassistant_ro" "readonly_password")
    psql -U postgres -h /tmp -d "${DB_NAME}" <<-EOSQL
        DO \$\$
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'homeassistant_ro') THEN
                CREATE ROLE homeassistant_ro LOGIN PASSWORD '${RO_PW}';
                RAISE NOTICE 'Created role homeassistant_ro';
            ELSE
                ALTER ROLE homeassistant_ro PASSWORD '${RO_PW}';
            END IF;
        END
        \$\$;
        GRANT CONNECT ON DATABASE "${DB_NAME}" TO homeassistant_ro;
        GRANT USAGE ON SCHEMA public TO homeassistant_ro;
        GRANT SELECT ON ALL TABLES IN SCHEMA public TO homeassistant_ro;
        ALTER DEFAULT PRIVILEGES FOR ROLE homeassistant IN SCHEMA public GRANT SELECT ON TABLES TO homeassistant_ro;
EOSQL
    bashio::log.info "Role 'homeassistant_ro' ready."
fi

# homeassistant_rw role — optional, DML only (no DDL)
if bashio::config.true 'enable_readwrite'; then
    RW_PW=$(ensure_password "homeassistant_rw" "readwrite_password")
    psql -U postgres -h /tmp -d "${DB_NAME}" <<-EOSQL
        DO \$\$
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'homeassistant_rw') THEN
                CREATE ROLE homeassistant_rw LOGIN PASSWORD '${RW_PW}';
                RAISE NOTICE 'Created role homeassistant_rw';
            ELSE
                ALTER ROLE homeassistant_rw PASSWORD '${RW_PW}';
            END IF;
        END
        \$\$;
        GRANT CONNECT ON DATABASE "${DB_NAME}" TO homeassistant_rw;
        GRANT USAGE ON SCHEMA public TO homeassistant_rw;
        GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO homeassistant_rw;
        GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO homeassistant_rw;
        ALTER DEFAULT PRIVILEGES FOR ROLE homeassistant IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO homeassistant_rw;
        ALTER DEFAULT PRIVILEGES FOR ROLE homeassistant IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO homeassistant_rw;
EOSQL
    bashio::log.info "Role 'homeassistant_rw' ready."
fi

# car_history role — optional, for the Car Trip History app. Owns its schema; in public it may only read,
# so that a fault in that app can't harm the recorded history.
if bashio::config.true 'enable_car_history'; then
    CAR_PW=$(ensure_password "car_history" "car_history_password")
    psql -U postgres -h /tmp -d "${DB_NAME}" <<-EOSQL
        DO \$\$
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'car_history') THEN
                CREATE ROLE car_history LOGIN PASSWORD '${CAR_PW}';
                RAISE NOTICE 'Created role car_history';
            ELSE
                ALTER ROLE car_history PASSWORD '${CAR_PW}';
            END IF;
        END
        \$\$;
        GRANT CONNECT ON DATABASE "${DB_NAME}" TO car_history;
        GRANT USAGE ON SCHEMA public TO car_history;
        GRANT SELECT ON ALL TABLES IN SCHEMA public TO car_history;
        ALTER DEFAULT PRIVILEGES FOR ROLE homeassistant IN SCHEMA public GRANT SELECT ON TABLES TO car_history;
        CREATE SCHEMA IF NOT EXISTS car_history AUTHORIZATION car_history;
EOSQL
    bashio::log.info "Role 'car_history' ready."
fi

# postgres superuser — optional, just set a password
if bashio::config.true 'enable_admin'; then
    ADMIN_PW=$(ensure_password "postgres" "admin_password")
    psql -U postgres -h /tmp -c "ALTER ROLE postgres PASSWORD '${ADMIN_PW}';"
    bashio::log.info "Admin role 'postgres' password set."
fi

# Log connection info
APP_HOSTNAME=$(hostname)
HA_PW_LOG=$(cat "${SECRETS_DIR}/homeassistant_password")
bashio::log.info "---"
bashio::log.info "Connection info (copy to secrets.yaml):"
bashio::log.info "  db_url: postgresql://homeassistant:${HA_PW_LOG}@${APP_HOSTNAME}:5432/${DB_NAME}"
if bashio::config.true 'enable_readonly'; then
    RO_PW_LOG=$(cat "${SECRETS_DIR}/homeassistant_ro_password")
    bashio::log.info "  homeassistant_ro: postgresql://homeassistant_ro:${RO_PW_LOG}@${APP_HOSTNAME}:5432/${DB_NAME}"
fi
if bashio::config.true 'enable_readwrite'; then
    RW_PW_LOG=$(cat "${SECRETS_DIR}/homeassistant_rw_password")
    bashio::log.info "  homeassistant_rw: postgresql://homeassistant_rw:${RW_PW_LOG}@${APP_HOSTNAME}:5432/${DB_NAME}"
fi
if bashio::config.true 'enable_car_history'; then
    CAR_PW_LOG=$(cat "${SECRETS_DIR}/car_history_password")
    bashio::log.info "  car_history: postgresql://car_history:${CAR_PW_LOG}@${APP_HOSTNAME}:5432/${DB_NAME}"
fi
if bashio::config.true 'enable_admin'; then
    ADMIN_PW_LOG=$(cat "${SECRETS_DIR}/postgres_password")
    bashio::log.info "  postgres: postgresql://postgres:${ADMIN_PW_LOG}@${APP_HOSTNAME}:5432/postgres"
fi
bashio::log.info "---"

# === pgBackRest backup provisioning ===
# Gated on backup_enabled. When false: zero pgbackrest calls, no cipher generation,
# no conf render, archive_mode=off in postgresql.conf. Exactly v1.0.x behaviour.
if bashio::config.true 'backup_enabled'; then

    # Create log/config directories; pgbackrest refuses to start without its log path
    mkdir -p /var/log/pgbackrest /etc/pgbackrest
    chown postgres:postgres /var/log/pgbackrest

    # local is only valid inside functions; use plain vars at script top level.
    # Prefix with _ to signal these are internal to the pgbackrest block.
    _backup_any_success=false
    # _archive_conf_ok tracks whether BOTH config files rendered successfully (D-24).
    # Initialized here (before either render) so failure branches can override it without
    # being clobbered by a later initialisation.
    _archive_conf_ok=true

    bashio::log.info "Rendering pgbackrest.conf from app options..."
    if ! tempio \
        -conf /data/options.json \
        -template /etc/pgbackrest/pgbackrest.conf.tmpl \
        -out /etc/pgbackrest/pgbackrest.conf; then
        # Remove any stale file from a prior boot — if it remains, stanza-create could run
        # against wrong config, succeed, and silently activate archive_mode with bad settings.
        rm -f /etc/pgbackrest/pgbackrest.conf
        notify_supervisor "pgBackRest config render failed" \
            "tempio failed to render pgbackrest.conf. Check that all required options are set in the app configuration." \
            "pgbackrest-config-render-failed"
        bashio::log.error "pgBackRest config render failed — backup disabled for this boot"
        _archive_conf_ok=false  # ensure archive_mode=off fires below even if stanza-create is skipped
    fi
    chown postgres:postgres /etc/pgbackrest/pgbackrest.conf 2>/dev/null || true
    chmod 640 /etc/pgbackrest/pgbackrest.conf 2>/dev/null || true

    # Render archive-only config (D-22a/D-24): repo1-only view for PG's archive_command.
    # Hard-fail if render fails: a missing pgbackrest-archive.conf causes every WAL push
    # to error, accumulating WAL until /data/postgres/pg_wal/ fills and PG crashes (D-05 violation).
    # Per D-24: render failure of the archive-only config is treated as a full backup setup failure.
    # _archive_conf_ok guards the stanza-create success path — stanza-create alone is insufficient
    # to enable WAL archiving when the file archive_command points at does not exist.
    bashio::log.info "Rendering pgbackrest-archive.conf (archive-only, repo1) from app options..."
    if ! tempio \
        -conf /data/options.json \
        -template /etc/pgbackrest/pgbackrest-archive.conf.tmpl \
        -out /etc/pgbackrest/pgbackrest-archive.conf; then
        notify_supervisor "pgBackRest archive-only config render failed" \
            "tempio failed to render pgbackrest-archive.conf — init-db.sh will disable archive_mode (D-24)." \
            "pgbackrest-archive-config-render-failed"
        bashio::log.error "pgBackRest archive-only config render failed (D-24 hard-fail)"
        _backup_any_success=false
        _archive_conf_ok=false
    fi
    chown postgres:postgres /etc/pgbackrest/pgbackrest-archive.conf 2>/dev/null || true
    chmod 640 /etc/pgbackrest/pgbackrest-archive.conf 2>/dev/null || true

    # Render the dual-repo variant once at init time. Stored next to the
    # repo1-only file; swapped in by enable_dual_archive() during yearly
    # repo2 backups so archive-push briefly fans WAL to repo2 too. This
    # makes pgbackrest's archive-copy=y embed the consistency-window WAL
    # into the repo2 backup directory, producing a self-contained backup
    # without a year-round repo2 WAL stream.
    bashio::log.info "Rendering pgbackrest-archive-dual.conf (archive-push, repo1+repo2) from app options..."
    if ! tempio \
        -conf /data/options.json \
        -template /etc/pgbackrest/pgbackrest-archive-dual.conf.tmpl \
        -out /etc/pgbackrest/pgbackrest-archive-dual.conf; then
        # Soft-fail: if rendering the dual variant fails, archive-push still
        # works (the repo1-only file is rendered above). The yearly repo2
        # backup will fail later, surfaced via the existing notification path,
        # but daily repo1 backups remain unaffected.
        bashio::log.warning "pgBackRest dual-archive config render failed — yearly repo2 backup will fail until next restart"
    fi
    chown postgres:postgres /etc/pgbackrest/pgbackrest-archive-dual.conf 2>/dev/null || true
    chmod 640 /etc/pgbackrest/pgbackrest-archive-dual.conf 2>/dev/null || true

    # Phase 1: per-repo secrets check and cipher generation.
    # stanza-create does NOT accept --repo (it operates on ALL configured repos at once),
    # so this loop only validates secrets and accumulates ready repos — stanza-create runs
    # once below after all repos are checked.
    _repos_ready=0
    for REPO_ID in repo1 repo2; do
        SFTP_HOST=$(bashio::config "${REPO_ID}_sftp_host")

        if [ -z "${SFTP_HOST}" ]; then
            bashio::log.info "pgBackRest ${REPO_ID}: sftp_host not configured — skipping"
            continue
        fi

        # Auto-generate cipher passphrase (idempotent: never overwrites an existing file).
        # Guard with || continue: ensure_cipher_passphrase returns 1 for a zero-byte passphrase
        # file (truncated write). Under set -euo pipefail an unguarded return-1 inside a for
        # loop aborts the entire script, leaving the temp PG instance running and all remaining
        # init steps (archive_mode degrade, pg_ctl stop) unreachable. The guard skips this repo
        # and lets the loop continue to the next without killing init-db.sh.
        ensure_cipher_passphrase "${REPO_ID}" || {
            bashio::log.error "pgBackRest ${REPO_ID}: cipher passphrase error — skipping repo"
            continue
        }
        KEY_FILE="${SECRETS_DIR}/pgbackrest_id_ed25519_${REPO_ID}"
        KNOWN_FILE="${SECRETS_DIR}/pgbackrest_known_hosts_${REPO_ID}"

        # Verify user-provided secrets exist and are non-empty before attempting stanza-create
        _missing=""
        [ ! -s "${KEY_FILE}" ] && _missing="${_missing} ${KEY_FILE}"
        [ ! -s "${KNOWN_FILE}" ] && _missing="${_missing} ${KNOWN_FILE}"
        if [ -n "${_missing}" ]; then
            notify_supervisor "pgBackRest ${REPO_ID} secrets missing" \
                "The following files are required but missing or empty:${_missing}. See DOCS.md for provisioning steps." \
                "pgbackrest-${REPO_ID}-secrets-missing"
            bashio::log.error "pgBackRest ${REPO_ID}: missing secrets —${_missing}"
            continue
        fi

        # Enforce 600 on user-provided files (user may have copied them with looser perms)
        chmod 600 "${KEY_FILE}" "${KNOWN_FILE}"
        chown postgres:postgres "${KEY_FILE}" "${KNOWN_FILE}"
        _repos_ready=$(( _repos_ready + 1 ))
    done

    # Phase 2: stanza-create once for all configured repos.
    # pgBackRest does not accept --repo on stanza-create; it always operates on all
    # repos defined in pgbackrest.conf. Both cipher passphrases are injected via env vars
    # (files may be absent for unconfigured repos — 2>/dev/null returns empty string, which
    # pgBackRest ignores for repos not present in the config).
    if [ "${_repos_ready}" -gt 0 ]; then
        if ! pg_isready --host=/tmp --username=postgres --timeout=30 >/dev/null 2>&1; then
            notify_supervisor "pgBackRest pre-check failed" \
                "PostgreSQL was not ready before stanza-create attempt. Restart the app to retry." \
                "pgbackrest-stanza-precheck-failed"
            bashio::log.error "pgBackRest: PG not ready — skipping stanza-create"
        else
            _stanza_ok=false
            _attempt=0
            _stderr_file=$(mktemp)
            for _delay in 0 30 120; do
                _attempt=$(( _attempt + 1 ))
                [ "${_delay}" -gt 0 ] && sleep "${_delay}"

                bashio::log.info "pgBackRest: stanza-create attempt ${_attempt}/3..."
                _exit_code=0
                # Inject all cipher passphrases; pgbackrest uses only those matching
                # repos present in the rendered pgbackrest.conf.
                env \
                    "PGBACKREST_REPO1_CIPHER_PASS=$(cat "${SECRETS_DIR}/pgbackrest_cipher_pass_repo1" 2>/dev/null)" \
                    "PGBACKREST_REPO2_CIPHER_PASS=$(cat "${SECRETS_DIR}/pgbackrest_cipher_pass_repo2" 2>/dev/null)" \
                    gosu postgres /usr/bin/pgbackrest \
                    --stanza=timescaledb \
                    stanza-create >"${_stderr_file}" 2>&1 || _exit_code=$?

                # Forward pgbackrest's per-attempt output to the init log so
                # operators still see INFO/ERROR detail. See pgbackrest-cron
                # run_backup for the same fix and rationale.
                cat "${_stderr_file}" || true

                if [ "${_exit_code}" -eq 0 ]; then
                    bashio::log.info "pgBackRest: stanza-create OK (attempt ${_attempt})"
                    _stanza_ok=true
                    break
                fi

                _classification=$(classify_pgbackrest_error "${_exit_code}" "${_stderr_file}")
                _stderr_tail=$(tail -c 1024 "${_stderr_file}" 2>/dev/null || true)

                if [ "${_classification}" = "non-transient" ]; then
                    notify_supervisor \
                        "pgBackRest stanza-create failed (non-transient)" \
                        "Exit ${_exit_code}. Last error: ${_stderr_tail}. Fix secrets/SSH key/host and restart." \
                        "pgbackrest-stanza-create-failed"
                    bashio::log.error "pgBackRest: non-transient error (exit ${_exit_code}) — not retrying"
                    break
                fi

                if [ "${_attempt}" -eq 3 ]; then
                    notify_supervisor \
                        "pgBackRest stanza-create failed (retries exhausted)" \
                        "Exit ${_exit_code} after 3 attempts. Last error: ${_stderr_tail}. Fix connectivity and restart." \
                        "pgbackrest-stanza-create-failed"
                    bashio::log.error "pgBackRest: stanza-create failed after 3 attempts (exit ${_exit_code})"
                else
                    bashio::log.warning "pgBackRest: transient error (exit ${_exit_code}), retrying..."
                fi
            done
            rm -f "${_stderr_file}"

            # Only enable WAL archiving if BOTH stanza-create succeeded AND the archive-only
            # config rendered successfully (D-24). If _archive_conf_ok=false, archive_command
            # points at a missing file — enabling archive_mode would flood pg_wal/ until crash.
            if [ "${_stanza_ok}" = "true" ] && [ "${_archive_conf_ok}" = "true" ]; then
                _backup_any_success=true
            fi
        fi
    fi

    # Fail-safe archive_mode degrade: if every configured repo failed stanza-create (or none were
    # configured/ready), disable WAL archiving for this boot by patching the rendered postgresql.conf.
    # This prevents unbounded WAL accumulation on disk when pgbackrest cannot accept archive-push.
    # archive_mode requires a full PG restart to re-enable — the user must fix and restart the app.
    if [ "${_backup_any_success}" = "false" ]; then
        # Differentiate "nothing attempted" (misconfiguration/PG-unavailable) from "all repos failed"
        # so the log message guides the user to the right remediation step.
        if [ "${_repos_ready}" -eq 0 ]; then
            bashio::log.warning "pgBackRest: no repos configured or ready — disabling archive_mode for this boot (archive_mode=off)"
        else
            bashio::log.warning "pgBackRest: all repos failed stanza-create — disabling archive_mode for this boot (archive_mode=off)"
        fi
        sed -i 's/^archive_mode = on$/archive_mode = off/' "${PGDATA}/postgresql.conf"
        bashio::log.warning "pgBackRest: Fix the above errors and restart the container to re-enable WAL archiving."
    fi

    if [ "${_backup_any_success}" = "true" ]; then
        bashio::log.info "pgBackRest: backup provisioning complete — WAL archiving active"
    else
        bashio::log.info "pgBackRest: backup provisioning failed — running without WAL archiving (check HA notifications)"
    fi

fi

bashio::log.info "Backup: $(bashio::config.true 'backup_enabled' && echo 'enabled' || echo 'disabled')"

# Stop temporary PostgreSQL (the longrun service will start it properly)
gosu postgres pg_ctl -D "${PGDATA}" -w stop
bashio::log.info "Database '${DB_NAME}' with TimescaleDB ready."
