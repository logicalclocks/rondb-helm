#!/usr/bin/env bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Adds the data files of rondbConfig.InitialTablespaceAdditionalDataFilesGiB
# that the disk data tablespace ts_1 lacks (RONDB-1175). Runs after an upgrade
# through a temporary socket-only MySQLd on a spare API slot, while the data
# nodes may still be restarting: an add that meets a restart is retried.

set -euo pipefail

{{- $configIni := tpl (.Files.Get "files/configs/config.ini") . }}
{{- $directive := regexFind "(?m)^InitialTablespace=.*$" $configIni | trimPrefix "InitialTablespace=" | trim }}
{{- $waitMinutes := .Values.timeoutsMinutes.tablespaceDataFiles | default 120 | int }}

# The InitialTablespace value config.ini gives every data node.
DIRECTIVE='{{ $directive }}'
WAIT_SECONDS={{ mul $waitMinutes 60 }}
DEADLINE=$((SECONDS + WAIT_SECONDS))
SOCKET={{ include "rondb.dataDir" $ }}/mysql.sock
MYSQLD_DATA_DIR={{ include "rondb.mysqldDataDir" $ }}
GIB=1073741824

log() { echo "[tablespace data files] $*"; }
fail() { echo "[tablespace data files] ERROR: $*" >&2; exit 1; }

# For a file the list cannot describe: another name, or a size that is not a
# whole number of GiB.
WAY_OUT="A file that holds data cannot be dropped: empty rondbConfig.InitialTablespaceAdditionalDataFilesGiB instead, then upgrades succeed again and ts_1 keeps every file. Growing ts_1 through the chart after that takes a backup and a restore into a new cluster whose ts_1_data_file_0.dat is at least as large as all the files together."

# The files config.ini lists, in order, with their sizes in bytes.
EXPECTED_NAMES=()
EXPECTED_BYTES=()
IFS=';' read -ra parts <<< "$DIRECTIVE"
for part in "${parts[@]}"; do
    if [[ $part =~ ^(ts_1_data_file_[0-9]+\.dat):([0-9]+)G$ ]]; then
        EXPECTED_NAMES+=("${BASH_REMATCH[1]}")
        EXPECTED_BYTES+=($((BASH_REMATCH[2] * GIB)))
    fi
done

RAW_MYCNF_FILEPATH={{ include "rondb.dataDir" $ }}/my-raw.cnf
MYCNF_FILEPATH=$RONDB_DATA_DIR/my.cnf
cp $RAW_MYCNF_FILEPATH $MYCNF_FILEPATH

# Take a single empty slot
sed -i "/ndb-cluster-connection-pool/c\# ndb-cluster-connection-pool=1" $MYCNF_FILEPATH
sed -i "/ndb-cluster-connection-pool-nodeids/c\# ndb-cluster-connection-pool-nodeids" $MYCNF_FILEPATH
sed -i "/server-id/d" $MYCNF_FILEPATH

{{ include "rondb.initializeMySQLd" . }}

log "Starting a socket-only MySQLd"
"${CMD[@]}" --log-error-verbosity=3 --skip-networking --daemonize

stop_mysqld() {
    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysqladmin -uroot --socket="$SOCKET" shutdown 2>/dev/null \
        || mysqladmin -uroot --socket="$SOCKET" shutdown 2>/dev/null || true
}
trap stop_mysqld EXIT

attempt=0
until mysqladmin -uroot --socket="$SOCKET" ping --silent --connect-timeout=2; do
    attempt=$((attempt + 1))
    [ "$attempt" -le 30 ] || fail "the MySQLd socket did not answer within 30 attempts"
    sleep 1
done

# q <mysql option...>: the mysql client as root. Results are tab-separated
# without headers; errors go to stderr. Keeps mysql's exit status.
q() {
    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" command mysql -uroot -hlocalhost \
        --protocol=socket --socket="$SOCKET" --batch --skip-column-names \
        --init-command="SET @@SESSION.SQL_LOG_BIN=0;" "$@"
}
MYSQL_ERRORS=$(mktemp)

# Root gets its real password once the stored users reach this MySQLd, which
# needs an API slot. The setup-mysql-users Job can hold the last spare one
# until it ends, so keep waiting until the deadline.
log "Waiting for the cluster's stored users"
until q -e "SELECT 1" > /dev/null 2>&1; do
    [ "$SECONDS" -lt "$DEADLINE" ] \
        || fail "root could not log in within $((WAIT_SECONDS / 60)) minutes; see the MySQLd log in $MYSQLD_DATA_DIR"
    sleep 5
done

INVENTORY_SQL="SELECT DISTINCT FILE_NAME, TOTAL_EXTENTS * EXTENT_SIZE FROM INFORMATION_SCHEMA.FILES
  WHERE ENGINE = 'ndbcluster' AND TABLESPACE_NAME = 'ts_1' AND FILE_TYPE = 'DATAFILE'"

# read_inventory: fills HAVE (file name -> bytes of extents) from RonDB.
# While no data node answers, as in a restart with one data replica, the query
# lists no file, fails or reads NULL sizes; keep trying until the deadline.
declare -A HAVE
read_inventory() {
    local out name bytes complete reason next_report=0
    while true; do
        HAVE=()
        complete=false
        reason="ts_1 lists no data file"
        if out=$(q -e "$INVENTORY_SQL" 2>"$MYSQL_ERRORS"); then
            while IFS=$'\t' read -r name bytes; do
                [ -n "$name" ] || continue
                complete=true
                if ! [[ $bytes =~ ^[0-9]+$ ]]; then
                    complete=false
                    reason="$name has no size ($bytes)"
                    break
                fi
                name=${name#./}
                HAVE[$name]=$bytes
            done <<< "$out"
        else
            reason=$(tail -1 "$MYSQL_ERRORS")
        fi
        [ "$complete" != true ] || return 0
        [ "$SECONDS" -lt "$DEADLINE" ] || fail "cannot read the ts_1 data files: $reason"
        if [ "$SECONDS" -ge "$next_report" ]; then
            log "Cannot read the ts_1 data files yet, retrying: $reason"
            next_report=$((SECONDS + 60))
        fi
        sleep 10
    done
}

print_inventory() {
    local name
    for name in "${!HAVE[@]}"; do echo "  $name: ${HAVE[$name]} bytes"; done | sort >&2
}

read_inventory
log "ts_1 has ${#HAVE[@]} data file(s)"

file0=${EXPECTED_NAMES[0]}
if [ -z "${HAVE[$file0]:-}" ]; then
    print_inventory
    fail "ts_1 has no $file0"
fi
if [ "${HAVE[$file0]}" != "${EXPECTED_BYTES[0]}" ]; then
    print_inventory
    fail "$file0 holds $((HAVE[$file0] / GIB)) GiB (${HAVE[$file0]} bytes), the values give it $((EXPECTED_BYTES[0] / GIB)) GiB: set rondbConfig.InitialTablespaceSizeGiB to $((HAVE[$file0] / GIB)) and keep resources.requests.storage.diskColumnGiB at least the total, also in the values used for a restore"
fi

MISSING=()
for ((i = 1; i < ${#EXPECTED_NAMES[@]}; i++)); do
    name=${EXPECTED_NAMES[$i]}
    if [ -z "${HAVE[$name]:-}" ]; then
        MISSING+=("$i")
    elif [ "${HAVE[$name]}" != "${EXPECTED_BYTES[$i]}" ]; then
        print_inventory
        if [ $((HAVE[$name] % GIB)) -eq 0 ]; then
            fail "$name holds $((HAVE[$name] / GIB)) GiB, the values give it $((EXPECTED_BYTES[$i] / GIB)): a data file cannot be resized," \
                "set entry $i of rondbConfig.InitialTablespaceAdditionalDataFilesGiB to $((HAVE[$name] / GIB))"
        fi
        fail "$name holds ${HAVE[$name]} bytes, not a whole number of GiB, so the list cannot give its size:" \
            "drop it while it holds no data (ALTER TABLESPACE ts_1 DROP DATAFILE '$name'). $WAY_OUT"
    fi
done
for name in "${!HAVE[@]}"; do
    known=false
    for expected in "${EXPECTED_NAMES[@]}"; do
        if [ "$name" = "$expected" ]; then known=true; fi
    done
    if [ "$known" != true ]; then
        print_inventory
        fail "ts_1 has $name, which rondbConfig.InitialTablespaceAdditionalDataFilesGiB does not list:" \
            "list its size if it is the next ts_1_data_file_<n>.dat, else drop it while it holds no data" \
            "(ALTER TABLESPACE ts_1 DROP DATAFILE '$name'). $WAY_OUT"
    fi
done

if [ "${#MISSING[@]}" -eq 0 ]; then
    log "Every listed data file exists; nothing to add"
    exit 0
fi

# What a failed ALTER reports while a data node restarts or is down: NDB error
# 711 (system busy with node restart), 157 (this MySQLd has no connection to
# the cluster) or any NDB temporary error.
RESTART_ERRORS="error (711|157) |temporary error"

for i in "${MISSING[@]}"; do
    name=${EXPECTED_NAMES[$i]}
    gib=$((EXPECTED_BYTES[$i] / GIB))
    log "Adding $name ($gib GiB) to ts_1"
    while true; do
        # The NDB error code of a failed ALTER is only among the warnings.
        # With the statements on stdin, --force carries on to SHOW WARNINGS
        # after a failed ALTER, which -e never does; the exit status is then
        # that of SHOW WARNINGS.
        out=$(printf '%s\n' "ALTER TABLESPACE ts_1 ADD DATAFILE '$name' INITIAL_SIZE ${gib}G;" \
            "SHOW WARNINGS;" | q --force 2>&1) || true
        # Only the inventory tells whether the file was added, also after a
        # lost connection; its size is checked below.
        read_inventory
        if [ -n "${HAVE[$name]:-}" ]; then break; fi
        if [[ $out =~ $RESTART_ERRORS ]] && [ "$SECONDS" -lt "$DEADLINE" ]; then
            log "A data node is restarting (${BASH_REMATCH[0]% }); retrying in 10 seconds"
            sleep 10
            continue
        fi
        print_inventory
        hint=""
        # 1509 does not say why; a full volume is logged by the data node.
        if [[ $out == *"error 1509"* ]]; then
            hint=" A data node could not create the file; its log names the cause, such as a full volume."
        fi
        fail "adding $name failed: $out$hint"
    done
    if [ "${HAVE[$name]:-}" != "${EXPECTED_BYTES[$i]}" ]; then
        print_inventory
        fail "$name reads back as '${HAVE[$name]:-}' bytes after ADD DATAFILE, expected ${EXPECTED_BYTES[$i]}"
    fi
    log "Added $name"
done
log "ts_1 has every listed data file"
