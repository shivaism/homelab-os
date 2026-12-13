#!/bin/sh
# Loaded by the postgres image's entrypoint (it sources *.sh files in docker-entrypoint-initdb.d)
# after initdb on an empty data directory, while the temporary server is up. It only acts during
# an upgrade started by entrypoint.sh (HOMELAB_PG_RESTORE=1); on a first install it does nothing.
# Sourced, so it must not use set -e or a bare exit on the success path. A failure exits, which
# ends the container: entrypoint.sh undoes the upgrade on the next start.
if [ "${HOMELAB_PG_RESTORE:-}" = 1 ]; then
    echo "homelab-pg: restoring the dump into the new PostgreSQL $PG_MAJOR cluster"
    # An explicit && chain: set -e is ignored in a command list that is the left side of ||.
    if pg_restore --exit-on-error --no-owner --no-privileges \
            -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$HOMELAB_PG_RESTORE_FILE" \
        && psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c 'ANALYZE;' > /dev/null \
        && touch "$PGDATA/.homelab-restore-complete"; then
        :
    else
        echo "homelab-pg: the restore failed" >&2
        rm -f "$HOMELAB_PG_RESTORE_FILE"
        exit 1
    fi
    rm -f "$HOMELAB_PG_RESTORE_FILE"
fi
