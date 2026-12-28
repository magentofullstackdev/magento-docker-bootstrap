#!/usr/bin/env bash
# =====================================================================
# Database snapshots.
#
#   snapshot.sh create [name]          manual snapshot, kept until you delete it
#   snapshot.sh auto <reason>          safety snapshot before a destructive
#                                      command; only the newest SNAPSHOT_KEEP stay
#   snapshot.sh restore <name|latest>  replace the database with a snapshot
#   snapshot.sh list
#
# A snapshot is a gzipped SQL dump of MYSQL_DATABASE, taken inside the db
# container with the client tools of that server. A logical dump restores
# onto the same or a newer version of the same engine, so a snapshot
# survives a `make rebuild` that upgrades the database (a physical backup
# would be tied to the exact server it came from). Going back to an older
# version or across engines can fail: MariaDB 11.5+ dumps name collations
# that MySQL and MariaDB before 10.10 do not know.
#
# Manual snapshots live in db_dumps/snapshots/, automatic ones in
# db_dumps/snapshots/auto/. Only the auto/ folder is ever pruned.
# =====================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

SNAP_DIR="db_dumps/snapshots"
AUTO_DIR="${SNAP_DIR}/auto"
KEEP="${SNAPSHOT_KEEP:-5}"

say()  { printf '>> %s\n' "$*"; }
ok()   { printf '✓  %s\n' "$*"; }
warn() { printf '!  %s\n' "$*" >&2; }
die()  { printf '✗  %s\n' "$*" >&2; exit 1; }

# docker compose (v2) or docker-compose, as detected by the Makefile.
read -r -a COMPOSE <<< "${DC:-docker compose}"
dc() { "${COMPOSE[@]}" "$@"; }

# Run standalone (without make): take the project name from .env.
if [[ -z "${PROJECT_NAME:-}" && -f .env ]]; then
    set -a
    # shellcheck disable=SC1091
    . ./.env
    set +a
fi

stamp() { date +%Y%m%d-%H%M%S; }
size()  { du -h "$1" | cut -f1; }

db_running() {
    local cid
    cid="$(dc ps -q db 2>/dev/null | head -n1)"
    [[ -n "$cid" ]] && [[ "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)" == "true" ]]
}

# Run a bash snippet inside the db container. CLIENT and DUMP resolve to
# the binaries of that image (MariaDB 11+ no longer ships the mysql* names).
# TCP on purpose (-h 127.0.0.1): while the image initialises a new data
# directory its temporary server listens on the socket only.
db_bash() {
    dc exec -T db bash -c '
        set -e -o pipefail
        export MYSQL_PWD="$MYSQL_ROOT_PASSWORD"
        CLIENT="$(command -v mariadb || command -v mysql)"
        DUMP="$(command -v mariadb-dump || command -v mysqldump)"
        '"$1"
}

wait_db() {
    local _
    for _ in $(seq 1 60); do
        if db_bash '"$CLIENT" -uroot -h127.0.0.1 -e "SELECT 1" >/dev/null 2>&1'; then return 0; fi
        sleep 1
    done
    return 1
}

# Number of tables in MYSQL_DATABASE; 0 as well when the database is gone.
table_count() {
    db_bash '"$CLIENT" -uroot -h127.0.0.1 -N -B "$MYSQL_DATABASE" \
        -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()"' 2>/dev/null \
        || echo 0
}

# Dump to "<file>.partial" first: a dump that fails half way never leaves
# something behind that looks like a usable snapshot.
dump_to() {
    local target="$1" tmp="$1.partial"
    mkdir -p "$(dirname "$target")"
    if db_bash '"$DUMP" -uroot -h127.0.0.1 --single-transaction --quick --routines --triggers \
            "$MYSQL_DATABASE" | gzip -c' > "$tmp"; then
        mv "$tmp" "$target"
    else
        rm -f "$tmp"
        return 1
    fi
}

# Every snapshot, oldest first (file names start with the timestamp).
all_snapshots() {
    find "$SNAP_DIR" -maxdepth 2 -name '*.sql.gz' 2>/dev/null \
        | awk -F/ '{ print $NF "\t" $0 }' | sort | cut -f2
}

# "latest" is the newest manual snapshot. The automatic ones are left out on
# purpose: every restore saves the state it replaces, so counting them
# would make a repeated "restore latest" flip between two states instead of
# going back to the same restore point each time.
resolve() {
    local name="$1" candidate
    if [[ "$name" == "latest" ]]; then
        candidate="$(all_snapshots | grep -v "^${AUTO_DIR}/" | tail -n1 || true)"
        [[ -n "$candidate" ]] || return 1
        printf '%s\n' "$candidate"
        return 0
    fi
    for candidate in "$name" \
                     "${SNAP_DIR}/${name}" "${SNAP_DIR}/${name}.sql.gz" \
                     "${AUTO_DIR}/${name}" "${AUTO_DIR}/${name}.sql.gz"; do
        if [[ -f "$candidate" ]]; then printf '%s\n' "$candidate"; return 0; fi
    done
    return 1
}

prune_auto() {
    local files=() extra i
    mapfile -t files < <(find "$AUTO_DIR" -maxdepth 1 -name '*.sql.gz' 2>/dev/null | sort)
    extra=$(( ${#files[@]} - KEEP ))
    for (( i = 0; i < extra; i++ )); do
        rm -f "${files[$i]}"
    done
}

cmd_create() {
    local name file
    db_running || die "the db container is not running - start the stack first (make up)"
    wait_db    || die "the database does not answer - see 'make logs'"
    name="$(printf '%s' "${1:-}" | tr -c 'A-Za-z0-9._-' '-')"
    file="${SNAP_DIR}/$(stamp)${name:+-$name}.sql.gz"
    say "saving the database to ${file}"
    dump_to "$file" || die "snapshot failed"
    ok "snapshot saved: ${file} ($(size "$file"))"
}

# Called before a command that destroys the database. Exits non-zero, which
# stops that command, when there is data that could not be saved.
cmd_auto() {
    local reason="${1:-manual}" file volume tables
    [[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die "SNAPSHOT_KEEP must be a positive number (got '${KEEP}')"

    if [[ "${SNAPSHOT:-yes}" == "no" ]]; then
        say "SNAPSHOT=no: not saving the database first"
        return 0
    fi
    [[ -f .env && -f compose.yaml ]] || return 0

    if ! db_running; then
        # Never started, or the volume is already gone: nothing to lose.
        volume="${COMPOSE_PROJECT_NAME:-${PROJECT_NAME:-}}_${PROJECT_NAME:-}-db"
        docker volume inspect "$volume" >/dev/null 2>&1 || return 0
        say "the db container is stopped: starting it to save the database first"
        # "start" brings back the container as it was created; "up" is only
        # for the case where the container itself has been removed.
        dc start db >/dev/null 2>&1 || dc up -d db >/dev/null \
            || die "could not start the db container - nothing was removed. Fix it, or repeat with SNAPSHOT=no to skip the snapshot."
    fi
    wait_db || die "the database does not answer - nothing was removed. Fix it, or repeat with SNAPSHOT=no to skip the snapshot."

    tables="$(table_count)"
    if [[ "$tables" == "0" ]]; then
        say "the database is empty: no snapshot needed"
        return 0
    fi

    file="${AUTO_DIR}/$(stamp)-before-${reason}.sql.gz"
    say "saving the database first: ${file} (${tables} tables, SNAPSHOT=no skips this)"
    dump_to "$file" \
        || die "snapshot failed - nothing was removed. Fix the error above, or repeat with SNAPSHOT=no to skip the snapshot."
    ok "snapshot saved ($(size "$file")). Bring it back with: make snapshot-restore NAME=$(basename "$file" .sql.gz)"
    prune_auto
}

cmd_restore() {
    local name="${1:-}" file
    if [[ -z "$name" ]]; then
        cmd_list
        die "usage: make snapshot-restore NAME=<name|latest>"
    fi
    if ! file="$(resolve "$name")"; then
        [[ "$name" == "latest" ]] && die "no manual snapshot yet - automatic ones are restored by name, see 'make snapshots'"
        die "no snapshot named '${name}' - see 'make snapshots'"
    fi
    db_running || die "the db container is not running - start the stack first (make up)"
    wait_db    || die "the database does not answer - see 'make logs'"

    # The current database is about to be replaced: keep a copy of it too.
    cmd_auto restore

    say "restoring ${file}"
    # MariaDB dumps open with a "sandbox mode" comment that the mysql client
    # of MySQL rejects; dropping it lets a snapshot move between engines.
    db_bash '
        "$CLIENT" -uroot -h127.0.0.1 -e "DROP DATABASE IF EXISTS \`$MYSQL_DATABASE\`; CREATE DATABASE \`$MYSQL_DATABASE\`"
        gzip -dc | sed "1{/^\/\*M!999999/d}" | "$CLIENT" -uroot -h127.0.0.1 "$MYSQL_DATABASE"' < "$file" \
        || die "restore failed - the database may be incomplete. The state from before is in ${AUTO_DIR}/ (make snapshots)."
    ok "database restored from $(basename "$file" .sql.gz)"

    if [[ -f httpdocs/app/etc/env.php ]]; then
        if dc exec -T -u www-data php-fpm php /var/www/html/bin/magento cache:flush >/dev/null 2>&1; then
            ok "Magento cache flushed"
        else
            warn "could not flush the Magento cache - run 'make cache-flush'"
        fi
    fi
}

cmd_list() {
    local f found=0 kind
    while IFS= read -r f; do
        found=1
        kind="manual"
        [[ "$f" == "${AUTO_DIR}/"* ]] && kind="automatic"
        printf '  %-46s %6s  %s\n' "$(basename "$f" .sql.gz)" "$(size "$f")" "$kind"
    done < <(all_snapshots)
    if [[ "$found" -eq 0 ]]; then
        echo "  no snapshots yet - 'make snapshot' creates one"
    fi
}

case "${1:-}" in
    create)  cmd_create  "${2:-}" ;;
    auto)    cmd_auto    "${2:-}" ;;
    restore) cmd_restore "${2:-}" ;;
    list)    cmd_list ;;
    *)       die "usage: ${0##*/} create [name] | auto <reason> | restore <name|latest> | list" ;;
esac
