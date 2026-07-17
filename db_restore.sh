#!/bin/bash
set -euo pipefail

# === DEFAULT CONFIG ===
REMOTE_USER="youruser"
REMOTE_HOST="your.server.com"
REMOTE_CONTAINER="postgres"
REMOTE_DB_USER="postgres"
DATABASES=("yourdb")
BACKUP_DIR="./backups"
LOCAL_CONTAINER="sql_db"
LOCAL_DB_USER="postgres"
LOG_FILE="./db_sync.log"
DRY_RUN=false
SKIP_RESTORE=false
SSH_KEY=""

# === SPEED / RESUME CONFIG ===
JOBS=""                                      # empty -> auto: min(local_nproc, 8)
ZSTD_LEVEL=3                                 # 1 = faster CPU, 7+ = better ratio
REMOTE_TMP_DIR="/var/tmp/hattdump"           # host-fs path on remote for dump staging
SSH_CIPHER="aes128-gcm@openssh.com"          # AES-NI accelerated on x86 / Apple Silicon
KEEP_REMOTE_DUMP=false
KEEP_LOCAL_BACKUPS=3
RECENT_BACKUP_WINDOW_HOURS=24
PARALLEL_TRANSFERS=4                          # rsync workers; 1 = single stream, >1 = parallel TCP

# === COLORS ===
RED=$(tput setaf 1 2>/dev/null || true)
GREEN=$(tput setaf 2 2>/dev/null || true)
YELLOW=$(tput setaf 3 2>/dev/null || true)
RESET=$(tput sgr0 2>/dev/null || true)
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
RUN_ID="$TIMESTAMP"
PENDING_ACTION=""

# === FUNCTIONS ===
usage() {
    cat <<EOF
Usage: $0 [options]

Connection:
  --remote-user USER          Remote SSH user (default: $REMOTE_USER)
  --remote-host HOST          Remote server host (default: $REMOTE_HOST)
  --remote-container NAME     Remote Postgres docker container (default: $REMOTE_CONTAINER)
  --remote-db-user USER       Postgres user inside remote container (default: $REMOTE_DB_USER)
  --local-container NAME      Local docker container to restore into (default: $LOCAL_CONTAINER)
  --ssh-key FILE              SSH private key
  --ssh-cipher CIPHER         SSH cipher for rsync (default: $SSH_CIPHER)

Selection:
  --databases 'db1 db2'       Space-separated list of databases (default: ${DATABASES[*]})
  --backup-dir DIR            Local backup directory (default: $BACKUP_DIR)
  --remote-tmp DIR            Remote host-fs path for dump staging (default: $REMOTE_TMP_DIR)
  --config FILE               Load defaults from config file

Speed:
  --jobs N                    Parallel workers for pg_dump + pg_restore (default: auto, capped at 8)
  --zstd-level N              zstd compression level (default: $ZSTD_LEVEL)
  --parallel-transfers N      Parallel rsync workers for transfer (default: $PARALLEL_TRANSFERS, 1 = single stream)
  --keep-remote-dump          Don't rm the remote dump dir after rsync

Flow:
  --skip-restore              Only download backups, skip restore
  --dry-run                   Show actions without executing
  --clean                     Delete all local backups and exit
  --clean-legacy              Delete only legacy .sql.gz files and exit
  -h, --help                  Show this help
EOF
    exit 1
}

log() {
    local LEVEL="$1"
    shift
    echo -e "[$(date +"%Y-%m-%d %H:%M:%S")] [$LEVEL] $*" | tee -a "$LOG_FILE"
}

have() { command -v "$1" >/dev/null 2>&1; }

clean_backups() {
    log INFO "Deleting all local backups in $BACKUP_DIR..."
    rm -rf "$BACKUP_DIR"
    log INFO "Backups deleted."
    exit 0
}

clean_legacy_backups() {
    if [[ ! -d "$BACKUP_DIR" ]]; then
        log INFO "No backup dir; nothing to clean."
        exit 0
    fi
    local N
    N=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.sql.gz' 2>/dev/null | wc -l | tr -d ' ')
    log INFO "Deleting $N legacy .sql.gz files from $BACKUP_DIR..."
    find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.sql.gz' -delete
    log INFO "Done."
    exit 0
}

load_config() {
    local CONFIG_FILE="$1"
    if [[ -f "$CONFIG_FILE" ]]; then
        log INFO "Loading config from $CONFIG_FILE"
        # shellcheck source=/dev/null
        source "$CONFIG_FILE"
    else
        log ERROR "Config file $CONFIG_FILE not found!"
        exit 1
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --remote-user) REMOTE_USER="$2"; shift 2;;
            --remote-host) REMOTE_HOST="$2"; shift 2;;
            --remote-container) REMOTE_CONTAINER="$2"; shift 2;;
            --remote-db-user) REMOTE_DB_USER="$2"; shift 2;;
            --databases) IFS=' ' read -r -a DATABASES <<< "$2"; shift 2;;
            --local-container) LOCAL_CONTAINER="$2"; shift 2;;
            --backup-dir) BACKUP_DIR="$2"; shift 2;;
            --config) load_config "$2"; shift 2;;
            --skip-restore) SKIP_RESTORE=true; shift;;
            --dry-run) DRY_RUN=true; shift;;
            --clean) PENDING_ACTION=clean; shift;;
            --clean-legacy) PENDING_ACTION=clean-legacy; shift;;
            --ssh-key) SSH_KEY="$2"; shift 2;;
            --jobs) JOBS="$2"; shift 2;;
            --zstd-level) ZSTD_LEVEL="$2"; shift 2;;
            --remote-tmp) REMOTE_TMP_DIR="$2"; shift 2;;
            --ssh-cipher) SSH_CIPHER="$2"; shift 2;;
            --keep-remote-dump) KEEP_REMOTE_DUMP=true; shift;;
            --parallel-transfers) PARALLEL_TRANSFERS="$2"; shift 2;;
            -h|--help) usage;;
            *) log ERROR "Unknown option: $1"; usage;;
        esac
    done
}

# === SSH ===
build_ssh() {
    local CTRL_PATH="/tmp/hattdump-ssh-%r@%h:%p"
    SSH_OPTS=(
        -o BatchMode=yes
        -o StrictHostKeyChecking=accept-new
        -o ControlMaster=auto
        -o "ControlPath=$CTRL_PATH"
        -o ControlPersist=10m
        -c "$SSH_CIPHER"
    )
    if [[ -n "$SSH_KEY" ]]; then
        if [[ -r "$SSH_KEY" ]]; then
            SSH_OPTS+=(-i "$SSH_KEY")
            USE_SSH_KEY=true
        else
            log WARN "SSH_KEY '$SSH_KEY' not readable; falling back to ssh-agent / default keys"
            USE_SSH_KEY=false
        fi
    else
        USE_SSH_KEY=false
    fi
    SSH_CMD=(ssh "${SSH_OPTS[@]}")

    RSYNC_SSH="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
    RSYNC_SSH="$RSYNC_SSH -o ControlMaster=auto -o ControlPath=$CTRL_PATH -o ControlPersist=10m"
    RSYNC_SSH="$RSYNC_SSH -c $SSH_CIPHER"
    if $USE_SSH_KEY; then
        RSYNC_SSH="$RSYNC_SSH -i $SSH_KEY"
    fi

    # Parallel rsync uses its OWN ssh per worker (no ControlMaster) so each
    # worker gets its own TCP connection — sharing one TCP via ControlMaster
    # would defeat the parallelism.
    RSYNC_SSH_PAR="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -c $SSH_CIPHER"
    if $USE_SSH_KEY; then
        RSYNC_SSH_PAR="$RSYNC_SSH_PAR -i $SSH_KEY"
    fi
}

ssh_remote() {
    "${SSH_CMD[@]}" "$REMOTE_USER@$REMOTE_HOST" "$@"
}

# === PREREQS ===
check_prereqs() {
    log INFO "Checking prerequisites..."

    have rsync  || { log ERROR "rsync not installed locally"; exit 1; }
    have docker || { log ERROR "docker not installed locally"; exit 1; }
    have ssh    || { log ERROR "ssh not installed locally"; exit 1; }

    # Detect local rsync capability; macOS bundles rsync 2.6.9 which lacks
    # --append-verify and --info=progress2. Adapt flags accordingly.
    local RSYNC_VER RSYNC_MAJOR RSYNC_MINOR
    RSYNC_VER=$(rsync --version 2>/dev/null | awk 'NR==1{print $3}')
    RSYNC_MAJOR=${RSYNC_VER%%.*}
    RSYNC_MINOR=$(echo "$RSYNC_VER" | cut -d. -f2)
    : "${RSYNC_MAJOR:=0}"; : "${RSYNC_MINOR:=0}"
    if [[ "$RSYNC_MAJOR" -ge 3 ]]; then
        RSYNC_RESUME_OPT="--append-verify"
    else
        RSYNC_RESUME_OPT="--append"
        log WARN "Local rsync $RSYNC_VER is < 3.0; using --append (no checksum verify). For safer resumes: brew install rsync"
    fi
    if [[ "$RSYNC_MAJOR" -gt 3 || ( "$RSYNC_MAJOR" -eq 3 && "$RSYNC_MINOR" -ge 1 ) ]]; then
        RSYNC_INFO_OPT="--info=progress2,stats2"
    else
        RSYNC_INFO_OPT="--progress --stats"
    fi
    log INFO "Local rsync $RSYNC_VER -> resume=$RSYNC_RESUME_OPT progress=$RSYNC_INFO_OPT"

    if ! docker inspect -f '{{.State.Running}}' "$LOCAL_CONTAINER" 2>/dev/null | grep -q true; then
        log ERROR "Local container '$LOCAL_CONTAINER' is not running"
        exit 1
    fi

    log INFO "Opening SSH connection to $REMOTE_USER@$REMOTE_HOST..."
    if ! ssh_remote "true"; then
        log ERROR "Cannot SSH to $REMOTE_USER@$REMOTE_HOST"
        exit 1
    fi

    ssh_remote "command -v docker >/dev/null"  || { log ERROR "docker missing on remote"; exit 1; }
    ssh_remote "command -v rsync  >/dev/null"  || { log ERROR "rsync missing on remote"; exit 1; }

    if ! ssh_remote "docker inspect -f '{{.State.Running}}' $REMOTE_CONTAINER 2>/dev/null | grep -q true"; then
        log ERROR "Remote container '$REMOTE_CONTAINER' is not running"
        exit 1
    fi

    local PG_VER
    PG_VER=$(ssh_remote "docker exec $REMOTE_CONTAINER psql --version" | awk '{print $3}' | cut -d. -f1)
    if [[ -z "$PG_VER" || "$PG_VER" -lt 16 ]]; then
        log ERROR "Remote Postgres major version is '$PG_VER'; need >= 16 (native -Z zstd + -Fd -j)."
        exit 1
    fi
    log INFO "Remote Postgres major version: $PG_VER"

    ssh_remote "mkdir -p '$REMOTE_TMP_DIR'"

    for DB in "${DATABASES[@]}"; do
        local DB_BYTES AVAIL_BYTES NEEDED DB_GB AVAIL_GB NEED_GB
        DB_BYTES=$(ssh_remote "docker exec $REMOTE_CONTAINER psql -U $REMOTE_DB_USER -tAc \"SELECT pg_database_size('$DB')\"" 2>/dev/null | tr -d '[:space:]') || DB_BYTES=0
        AVAIL_BYTES=$(ssh_remote "df -kP '$REMOTE_TMP_DIR' | awk 'NR==2{print \$4*1024}'")
        if [[ "${DB_BYTES:-0}" -gt 0 ]]; then
            NEEDED=$(( DB_BYTES * 3 / 2 ))
            DB_GB=$(( DB_BYTES / 1024 / 1024 / 1024 ))
            AVAIL_GB=$(( AVAIL_BYTES / 1024 / 1024 / 1024 ))
            NEED_GB=$(( NEEDED / 1024 / 1024 / 1024 ))
            log INFO "DB '$DB': size ~${DB_GB} GB | remote tmp free ~${AVAIL_GB} GB | want ~${NEED_GB} GB"
            if [[ "$AVAIL_BYTES" -lt "$NEEDED" ]]; then
                log ERROR "Insufficient free space at $REMOTE_TMP_DIR on remote for '$DB' (have ${AVAIL_GB} GB, need ${NEED_GB} GB)"
                exit 1
            fi
        else
            log WARN "Could not determine size of DB '$DB' on remote; skipping disk-space check"
        fi
    done
}

detect_jobs() {
    if [[ -z "$JOBS" ]]; then
        local L_NPROC
        L_NPROC=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)
        JOBS=$(( L_NPROC > 8 ? 8 : L_NPROC ))
        log INFO "Auto-selected JOBS=$JOBS (local cores=$L_NPROC, capped at 8)"
    else
        log INFO "Using JOBS=$JOBS (configured)"
    fi
}

# === DUMP / TRANSFER ===

find_recent_dump() {
    # Echo the path of the most recent valid (toc.dat present) dump dir for $DB within window.
    local DB="$1"
    local cand
    while IFS= read -r cand; do
        [[ -z "$cand" ]] && continue
        [[ -f "$cand/toc.dat" ]] && { echo "$cand"; return 0; }
    done < <(find "$BACKUP_DIR" -maxdepth 1 -type d -name "${DB}_*.d" \
             -mmin "-$(( RECENT_BACKUP_WINDOW_HOURS * 60 ))" 2>/dev/null | sort -r)
}

quarantine_partial_locals() {
    local DB="$1"
    local d
    while IFS= read -r d; do
        [[ -z "$d" ]] && continue
        if [[ ! -f "$d/toc.dat" ]]; then
            log WARN "Quarantining partial local dump: $d -> ${d}.failed-${RUN_ID}"
            mv "$d" "${d}.failed-${RUN_ID}" 2>/dev/null || true
        fi
    done < <(find "$BACKUP_DIR" -maxdepth 1 -type d -name "${DB}_*.d" 2>/dev/null)
}

remote_dump() {
    local DB="$1"
    local DUMP_DIRNAME="${DB}_${TIMESTAMP}.d"
    local REMOTE_DUMP_PATH="${REMOTE_TMP_DIR%/}/${DUMP_DIRNAME}"

    log INFO "Remote pg_dump for $DB (jobs=$JOBS, zstd=$ZSTD_LEVEL) -> $REMOTE_DUMP_PATH"

    local REMOTE_SCRIPT
    REMOTE_SCRIPT=$(cat <<EOF
set -euo pipefail
exec 2>&1
echo "[remote] >>> dump start: DB=$DB JOBS=$JOBS ZSTD=$ZSTD_LEVEL"
echo "[remote] mkdir -p $REMOTE_TMP_DIR"
mkdir -p "$REMOTE_TMP_DIR"

trap 'echo "[remote] !!! ERROR (exit=\$?); renaming partial dump"; mv "$REMOTE_DUMP_PATH" "${REMOTE_DUMP_PATH}.failed-\$(date +%s)" 2>/dev/null || true' ERR

echo "[remote] rm -rf $REMOTE_DUMP_PATH (clean any stale target)"
rm -rf "$REMOTE_DUMP_PATH"

echo "[remote] resolving container image + postgres uid/gid"
IMAGE=\$(docker inspect -f '{{.Config.Image}}' "$REMOTE_CONTAINER")
PG_UID=\$(docker exec "$REMOTE_CONTAINER" id -u postgres)
PG_GID=\$(docker exec "$REMOTE_CONTAINER" id -g postgres)
echo "[remote] image=\$IMAGE  postgres uid=\$PG_UID gid=\$PG_GID"

echo "[remote] chown $REMOTE_TMP_DIR to \${PG_UID}:\${PG_GID} (or chmod 0777 fallback)"
chown "\${PG_UID}:\${PG_GID}" "$REMOTE_TMP_DIR" 2>/dev/null || chmod 0777 "$REMOTE_TMP_DIR"
ls -ld "$REMOTE_TMP_DIR"

echo "[remote] launching sidecar pg_dump..."
docker run --rm \\
  --network "container:$REMOTE_CONTAINER" \\
  -v "$REMOTE_TMP_DIR:/work" \\
  --user "\${PG_UID}:\${PG_GID}" \\
  --entrypoint pg_dump \\
  "\$IMAGE" \\
  -h 127.0.0.1 -U "$REMOTE_DB_USER" \\
  -Fd -j $JOBS -Z "zstd:${ZSTD_LEVEL}" \\
  --no-owner --no-acl --verbose \\
  -f "/work/${DUMP_DIRNAME}" "$DB"

echo "[remote] pg_dump finished; verifying toc.dat"
if [[ ! -f "$REMOTE_DUMP_PATH/toc.dat" ]]; then
    echo "[remote] ERROR: toc.dat missing - dump is incomplete"
    exit 1
fi
echo "[remote] toc.dat present; dump dir size:"
du -sh "$REMOTE_DUMP_PATH"

echo "[remote] pruning .failed-* older than 7 days"
find "$REMOTE_TMP_DIR" -maxdepth 1 -type d -name "*.failed-*" -mtime +7 -exec rm -rf {} + 2>/dev/null || true

echo "[remote] <<< dump done"
EOF
)

    if $DRY_RUN; then
        log INFO "DRY RUN: would ssh remote bash -s <<-script:"
        echo "$REMOTE_SCRIPT" | sed 's/^/    /'
        return 0
    fi

    ssh_remote bash -s <<<"$REMOTE_SCRIPT"
}

transfer_dump_single() {
    local REMOTE_DUMP_PATH="$1"
    local LOCAL_DUMP_PATH="$2"

    rsync -a \
        --partial \
        $RSYNC_RESUME_OPT \
        $RSYNC_INFO_OPT \
        --human-readable \
        -e "$RSYNC_SSH" \
        "$REMOTE_USER@$REMOTE_HOST:${REMOTE_DUMP_PATH}/" \
        "${LOCAL_DUMP_PATH}/"
}

transfer_dump_parallel() {
    local REMOTE_DUMP_PATH="$1"
    local LOCAL_DUMP_PATH="$2"
    local N="$3"

    mkdir -p "$LOCAL_DUMP_PATH"
    local TMP
    TMP=$(mktemp -d)

    log INFO "Listing remote files..."
    ssh_remote "cd '$REMOTE_DUMP_PATH' && find . -type f -printf '%s %P\n'" > "$TMP/sized.txt"
    local NUM_FILES TOTAL_MB
    NUM_FILES=$(wc -l < "$TMP/sized.txt" | tr -d ' ')
    TOTAL_MB=$(awk '{s+=$1} END {printf "%.0f", s/1024/1024}' "$TMP/sized.txt")
    log INFO "Found $NUM_FILES files, total ${TOTAL_MB} MB; splitting into $N balanced chunks"

    # Greedy size-balanced split: sort by size desc, assign each file to the
    # currently-least-loaded worker. Keeps one giant table from dominating one worker.
    local i
    for ((i=0; i<N; i++)); do : > "$TMP/chunk_$i.txt"; done
    awk -v n="$N" -v tmp="$TMP" '
        BEGIN { for (i=0; i<n; i++) load[i]=0 }
        {
            size=$1; $1=""; sub(/^ /, ""); path=$0
            min=0; for (i=1; i<n; i++) if (load[i] < load[min]) min=i;
            print path > (tmp "/chunk_" min ".txt")
            load[min] += size
        }
    ' < <(sort -rn "$TMP/sized.txt")

    log INFO "Launching $N parallel rsync workers (each prints filenames as it transfers)..."
    local pids=()
    for ((i=0; i<N; i++)); do
        if [[ -s "$TMP/chunk_$i.txt" ]]; then
            local chunk_bytes chunk_count
            chunk_count=$(wc -l < "$TMP/chunk_$i.txt" | tr -d ' ')
            log INFO "  worker $i: $chunk_count files"
            (
                rsync -a --partial $RSYNC_RESUME_OPT -v --stats \
                    --files-from="$TMP/chunk_$i.txt" \
                    -e "$RSYNC_SSH_PAR" \
                    "$REMOTE_USER@$REMOTE_HOST:${REMOTE_DUMP_PATH}/" \
                    "${LOCAL_DUMP_PATH}/" \
                    2>&1 | awk -v p="[w$i] " '{print p $0; fflush()}'
            ) &
            pids+=($!)
        fi
    done

    local failed=0 pid
    for pid in "${pids[@]}"; do
        wait "$pid" || failed=1
    done
    rm -rf "$TMP"

    if [[ $failed -ne 0 ]]; then
        log ERROR "One or more parallel rsync workers failed"
        return 1
    fi
}

transfer_dump() {
    local DB="$1"
    local DUMP_DIRNAME="${DB}_${TIMESTAMP}.d"
    local REMOTE_DUMP_PATH="${REMOTE_TMP_DIR%/}/${DUMP_DIRNAME}"
    local LOCAL_DUMP_PATH="${BACKUP_DIR%/}/${DUMP_DIRNAME}"

    mkdir -p "$BACKUP_DIR"

    if [[ "${PARALLEL_TRANSFERS:-1}" -gt 1 ]]; then
        log INFO "Parallel rsync ($PARALLEL_TRANSFERS workers): $REMOTE_HOST:$REMOTE_DUMP_PATH/ -> $LOCAL_DUMP_PATH/"
    else
        log INFO "rsync $REMOTE_HOST:$REMOTE_DUMP_PATH/ -> $LOCAL_DUMP_PATH/"
    fi

    if $DRY_RUN; then
        log INFO "DRY RUN: would rsync (parallel=$PARALLEL_TRANSFERS) ${REMOTE_DUMP_PATH}/ -> ${LOCAL_DUMP_PATH}/"
        return 0
    fi

    if [[ "${PARALLEL_TRANSFERS:-1}" -gt 1 ]]; then
        transfer_dump_parallel "$REMOTE_DUMP_PATH" "$LOCAL_DUMP_PATH" "$PARALLEL_TRANSFERS"
    else
        transfer_dump_single "$REMOTE_DUMP_PATH" "$LOCAL_DUMP_PATH"
    fi

    if [[ ! -f "${LOCAL_DUMP_PATH}/toc.dat" ]]; then
        log ERROR "transfer finished but ${LOCAL_DUMP_PATH}/toc.dat is missing - local dump is incomplete."
        exit 1
    fi
    log INFO "${GREEN}Dump transferred: $LOCAL_DUMP_PATH${RESET}"
}

cleanup_remote_dump() {
    local DB="$1"
    local DUMP_DIRNAME="${DB}_${TIMESTAMP}.d"
    local REMOTE_DUMP_PATH="${REMOTE_TMP_DIR%/}/${DUMP_DIRNAME}"

    if $KEEP_REMOTE_DUMP; then
        log INFO "KEEP_REMOTE_DUMP=true; leaving $REMOTE_DUMP_PATH on remote"
        return 0
    fi
    if $DRY_RUN; then
        log INFO "DRY RUN: ssh remote rm -rf $REMOTE_DUMP_PATH"
        return 0
    fi

    log INFO "Removing $REMOTE_DUMP_PATH on remote"
    ssh_remote "rm -rf '$REMOTE_DUMP_PATH'" || log WARN "Failed to clean up remote dump"
}

prune_old_backups() {
    local DB="$1"
    local olds
    olds=$(find "$BACKUP_DIR" -maxdepth 1 -type d -name "${DB}_*.d" 2>/dev/null \
           | sort -r | tail -n +$((KEEP_LOCAL_BACKUPS + 1)) || true)
    if [[ -n "$olds" ]]; then
        log INFO "Pruning older backups (keeping newest $KEEP_LOCAL_BACKUPS):"
        while IFS= read -r d; do
            [[ -z "$d" ]] && continue
            log INFO "  rm -rf $d"
            $DRY_RUN || rm -rf "$d"
        done <<< "$olds"
    fi
    find "$BACKUP_DIR" -maxdepth 1 -type d -name "*.failed-*" -mtime +7 -exec rm -rf {} + 2>/dev/null || true
}

warn_legacy_backups() {
    [[ -d "$BACKUP_DIR" ]] || return 0
    local N
    N=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.sql.gz' 2>/dev/null | wc -l | tr -d ' ')
    if [[ "$N" -gt 0 ]]; then
        local SIZE_MB
        SIZE_MB=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.sql.gz' -exec du -k {} + \
                  | awk '{s+=$1} END {printf "%.1f", s/1024}')
        log WARN "Found $N legacy .sql.gz files (~${SIZE_MB} MB) in $BACKUP_DIR. Run --clean-legacy to remove."
    fi
}

download_backup() {
    mkdir -p "$BACKUP_DIR"
    warn_legacy_backups

    for DB in "${DATABASES[@]}"; do
        local RECENT
        RECENT=$(find_recent_dump "$DB" || true)
        if [[ -n "$RECENT" ]]; then
            log INFO "${YELLOW}Found recent valid dump for $DB at $RECENT. Skipping dump+transfer.${RESET}"
            continue
        fi

        quarantine_partial_locals "$DB"
        remote_dump "$DB"
        transfer_dump "$DB"
        cleanup_remote_dump "$DB"
        prune_old_backups "$DB"
    done
}

# === RESTORE ===

find_latest_dump() {
    local DB="$1"
    local cand
    while IFS= read -r cand; do
        [[ -z "$cand" ]] && continue
        [[ -f "$cand/toc.dat" ]] && { echo "$cand"; return 0; }
    done < <(find "$BACKUP_DIR" -maxdepth 1 -type d -name "${DB}_*.d" 2>/dev/null | sort -r)
}

recreate_local_db() {
    local DB="$1"
    log INFO "Recreating $DB (terminate connections, drop, create)..."
    local SQL
    SQL=$(cat <<SQL
SELECT pg_terminate_backend(pid) FROM pg_stat_activity
  WHERE datname = '$DB' AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS "$DB";
CREATE DATABASE "$DB";
SQL
)
    if $DRY_RUN; then
        log INFO "DRY RUN: pipe to docker exec -i $LOCAL_CONTAINER psql -U $LOCAL_DB_USER -d postgres -v ON_ERROR_STOP=1:"
        echo "$SQL" | sed 's/^/    /'
        return 0
    fi
    docker exec -i "$LOCAL_CONTAINER" psql -U "$LOCAL_DB_USER" -d postgres -v ON_ERROR_STOP=1 <<<"$SQL" >/dev/null
}

run_pg_restore() {
    local DB="$1"
    local DUMP_PATH="$2"
    local DUMP_DIRNAME
    DUMP_DIRNAME=$(basename "$DUMP_PATH")
    local BACKUP_DIR_ABS
    BACKUP_DIR_ABS=$(cd "$BACKUP_DIR" && pwd)

    log INFO "pg_restore (sidecar, j=$JOBS) for $DB from $DUMP_PATH"
    if $DRY_RUN; then
        log INFO "DRY RUN: docker run --rm --network container:$LOCAL_CONTAINER -v $BACKUP_DIR_ABS:/work:ro --entrypoint pg_restore <local-image> -h 127.0.0.1 -U $LOCAL_DB_USER -d $DB -Fd -j $JOBS --no-owner --no-acl --exit-on-error /work/$DUMP_DIRNAME"
        return 0
    fi

    local LOCAL_IMAGE
    LOCAL_IMAGE=$(docker inspect -f '{{.Config.Image}}' "$LOCAL_CONTAINER")

    docker run --rm \
        --network "container:${LOCAL_CONTAINER}" \
        -v "${BACKUP_DIR_ABS}:/work:ro" \
        --entrypoint pg_restore \
        "$LOCAL_IMAGE" \
        -h 127.0.0.1 -U "$LOCAL_DB_USER" -d "$DB" \
        -Fd -j "$JOBS" \
        --no-owner --no-acl \
        --exit-on-error \
        "/work/${DUMP_DIRNAME}"
}

restore_backup() {
    if $SKIP_RESTORE; then
        log INFO "Skipping restore (per --skip-restore)"
        return
    fi

    for DB in "${DATABASES[@]}"; do
        local DUMP_PATH
        DUMP_PATH=$(find_latest_dump "$DB" || true)
        if [[ -z "$DUMP_PATH" ]]; then
            log ERROR "No valid dump dir for $DB in $BACKUP_DIR"
            continue
        fi
        log INFO "Restoring $DB from $DUMP_PATH"
        recreate_local_db "$DB"
        if ! run_pg_restore "$DB" "$DUMP_PATH"; then
            log ERROR "${RED}Restore failed for $DB; DB is in an inconsistent state. Re-run to retry.${RESET}"
            continue
        fi
        log INFO "${GREEN}Restore complete for $DB${RESET}"
    done
}

list_remote_databases() {
    log INFO "Fetching list of databases from remote Postgres..."
    if $DRY_RUN; then
        log INFO "DRY RUN: ssh remote docker exec -i $REMOTE_CONTAINER psql -U $REMOTE_DB_USER -lqt"
    else
        ssh_remote "docker exec -i $REMOTE_CONTAINER psql -U $REMOTE_DB_USER -lqt" \
            | cut -d \| -f 1 | awk '{$1=$1};1' | grep -vE '^(|template0|template1)$' \
            | tee /dev/stderr
    fi
}

on_exit() {
    # Quarantine any local dump dir from THIS run that's missing toc.dat (rsync killed, dump errored).
    for DB in "${DATABASES[@]:-}"; do
        local d="${BACKUP_DIR%/}/${DB}_${TIMESTAMP}.d"
        if [[ -d "$d" && ! -f "$d/toc.dat" ]]; then
            mv "$d" "${d}.failed-${RUN_ID}" 2>/dev/null || true
        fi
    done
}

# === MAIN ===
parse_args "$@"

case "$PENDING_ACTION" in
    clean) clean_backups;;
    clean-legacy) clean_legacy_backups;;
esac

mkdir -p "$(dirname "$LOG_FILE")"
build_ssh
check_prereqs
detect_jobs
trap on_exit EXIT

download_backup
restore_backup
