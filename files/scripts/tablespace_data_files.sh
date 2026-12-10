#!/usr/bin/env bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Adds the data files of rondbConfig.InitialTablespaceAdditionalDataFilesGiB
# that the disk data tablespace ts_1 lacks (RONDB-1175). Runs after an upgrade
# through a temporary socket-only MySQLd on a spare API slot. A file is added
# only once every active data node runs this RonDB version with the new
# InitialTablespace, so the DDL does not meet the rolling restart.

set -euo pipefail

{{- $configIni := tpl (.Files.Get "files/configs/config.ini") . }}
{{- $directive := regexFind "(?m)^InitialTablespace=.*$" $configIni | trimPrefix "InitialTablespace=" | trim }}
{{- $nodeIds := list }}
{{- range $nodeGroup := until (int .Values.clusterSize.numNodeGroups) }}
{{- range $replica := until (int $.Values.clusterSize.activeDataReplicas) }}
{{- $nodeIds = append $nodeIds (add (mul $nodeGroup 3) $replica 1) }}
{{- end }}
{{- end }}
{{- $waitMinutes := 120 }}
{{- if hasKey .Values.timeoutsMinutes "tablespaceDataFiles" }}
{{- $waitMinutes = int .Values.timeoutsMinutes.tablespaceDataFiles }}
{{- end }}

# The InitialTablespace value config.ini gives every data node.
DIRECTIVE='{{ $directive }}'
ACTIVE_NODE_IDS=({{ join " " $nodeIds }})
WAIT_SECONDS={{ mul $waitMinutes 60 }}
DEADLINE=$((SECONDS + WAIT_SECONDS))
SOCKET={{ include "rondb.dataDir" $ }}/mysql.sock
MYSQLD_DATA_DIR={{ include "rondb.mysqldDataDir" $ }}
GIB=1073741824

log() { echo "[tablespace data files] $*"; }
fail() { echo "[tablespace data files] ERROR: $*" >&2; exit 1; }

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
[ "${#EXPECTED_NAMES[@]}" -gt 1 ] || fail "config.ini lists no additional data file: $DIRECTIVE"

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

# q [mysql option...] <sql>: runs SQL as root and prints the result
# tab-separated without headers; errors go to stderr. Keeps mysql's exit
# status.
q() {
    local sql="${*: -1}"
    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" command mysql -uroot -hlocalhost \
        --protocol=socket --socket="$SOCKET" --batch --skip-column-names \
        --init-command="SET @@SESSION.SQL_LOG_BIN=0;" "${@:1:$#-1}" -e "$sql"
}
# Statements on stdin. There --force carries on after a failed statement,
# which -e never does, so a SHOW WARNINGS after it reports the NDB error code;
# the exit status is then that of the last statement.
q_stdin() {
    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" command mysql -uroot -hlocalhost \
        --protocol=socket --socket="$SOCKET" --batch --skip-column-names \
        --init-command="SET @@SESSION.SQL_LOG_BIN=0;" --force
}
MYSQL_ERRORS=$(mktemp)

# Root gets its real password once the stored users reach this MySQLd, which
# needs an API slot. The setup-mysql-users Job can hold the last spare one
# until it ends, so keep waiting until the deadline.
log "Waiting for the cluster's stored users"
until q "SELECT 1" > /dev/null 2>&1; do
    if [ "$SECONDS" -ge "$DEADLINE" ]; then
        if grep -qs "No free node id" "$MYSQLD_DATA_DIR"/*.err; then
            fail "the MySQLd got no API slot within $((WAIT_SECONDS / 60)) minutes (\"No free node id\"): raise rondbConfig.EmptyApiSlots, or wait for the other Jobs using one to end, and run the upgrade again"
        fi
        fail "root could not log in within $((WAIT_SECONDS / 60)) minutes; see the MySQLd log in $MYSQLD_DATA_DIR"
    fi
    sleep 5
done

INVENTORY_SQL="SELECT DISTINCT FILE_NAME, TOTAL_EXTENTS * EXTENT_SIZE FROM INFORMATION_SCHEMA.FILES
  WHERE ENGINE = 'ndbcluster' AND TABLESPACE_NAME = 'ts_1' AND FILE_TYPE = 'DATAFILE'"

# read_inventory: fills HAVE (file name -> bytes of extents) from RonDB.
# While the cluster is down, as in a restart with one data replica, the query
# fails or reads NULL sizes; keep trying until the deadline.
declare -A HAVE
read_inventory() {
    local out name bytes complete reason next_report=0
    while true; do
        HAVE=()
        complete=false
        if out=$(q "$INVENTORY_SQL" 2>"$MYSQL_ERRORS"); then
            complete=true
            while IFS=$'\t' read -r name bytes; do
                [ -n "$name" ] || continue
                if ! [[ $bytes =~ ^[0-9]+$ ]]; then
                    complete=false
                    reason="$name has no size ($bytes)"
                    break
                fi
                name=${name#./}
                [[ $name != */* ]] || fail "ts_1 has a data file outside FileSystemPathDataFiles: $name"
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
        fail "$name holds ${HAVE[$name]} bytes, the values give it ${EXPECTED_BYTES[$i]}: a data file cannot be resized"
    elif [ "${#MISSING[@]}" -gt 0 ]; then
        print_inventory
        fail "$name exists but ${EXPECTED_NAMES[${MISSING[0]}]} does not: list the files in their creation order"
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
            "list its size if it is the next ts_1_data_file_<n>.dat, else drop it while it holds no data:" \
            "ALTER TABLESPACE ts_1 DROP DATAFILE '$name'"
    fi
done

if [ "${#MISSING[@]}" -eq 0 ]; then
    log "Every listed data file exists; nothing to add"
    exit 0
fi

# ndbinfo.config_values reports a string parameter in up to 511 bytes.
WANT_DIRECTIVE=${DIRECTIVE:0:511}
NODE_STATE_SQL="SELECT n.node_id, n.status, IFNULL(p.node_version, ''), IFNULL(v.config_value, '')
  FROM ndbinfo.nodes n
  LEFT JOIN (SELECT DISTINCT node_id, node_version FROM ndbinfo.processes) p ON p.node_id = n.node_id
  LEFT JOIN ndbinfo.config_values v ON v.node_id = n.node_id
    AND v.config_param = (SELECT param_number FROM ndbinfo.config_params WHERE param_name = 'InitialTablespace')"

OWN_VERSION_SQL="SELECT DISTINCT node_version FROM ndbinfo.processes
  WHERE node_id = (SELECT VARIABLE_VALUE FROM performance_schema.global_status WHERE VARIABLE_NAME = 'Ndb_cluster_node_id')"
OWN_VERSION=""

# Plain helm upgrade starts this hook while the data nodes may still be
# restarting with the new configuration.
log "Waiting until data nodes ${ACTIVE_NODE_IDS[*]} are started with this MySQLd's RonDB version and the new InitialTablespace"
next_report=0
while true; do
    if [ -z "$OWN_VERSION" ]; then
        OWN_VERSION=$(q "$OWN_VERSION_SQL" 2>/dev/null) || OWN_VERSION=""
        if [ -n "$OWN_VERSION" ]; then log "This MySQLd runs RonDB $OWN_VERSION"; fi
    fi
    out=$(q "$NODE_STATE_SQL" 2>/dev/null) || out=""
    pending=()
    if [ -z "$OWN_VERSION" ]; then pending+=("this MySQLd's RonDB version not readable"); fi
    for id in "${ACTIVE_NODE_IDS[@]}"; do
        row=$(awk -F'\t' -v id="$id" '$1 == id' <<< "$out")
        IFS=$'\t' read -r _ status version value <<< "$row"
        if [ "${status:-}" != STARTED ]; then
            pending+=("$id: ${status:-not connected}")
        elif [ "${version:-}" != "$OWN_VERSION" ]; then
            pending+=("$id: RonDB ${version:-unknown}")
        elif [ "${value:-}" != "$WANT_DIRECTIVE" ]; then
            pending+=("$id: the previous InitialTablespace")
        fi
    done
    [ "${#pending[@]}" -gt 0 ] || break
    if [ "$SECONDS" -ge "$DEADLINE" ]; then
        fail "data nodes not ready after $((WAIT_SECONDS / 60)) minutes (${pending[*]}); no file was added. Run the upgrade again once they are."
    fi
    if [ "$SECONDS" -ge "$next_report" ]; then
        log "Waiting for data nodes: ${pending[*]}"
        next_report=$((SECONDS + 60))
    fi
    sleep 10
done

for i in "${MISSING[@]}"; do
    name=${EXPECTED_NAMES[$i]}
    gib=$((EXPECTED_BYTES[$i] / GIB))
    log "Adding $name ($gib GiB) to ts_1"
    while true; do
        # The NDB error code of a failed ALTER is only among the warnings.
        out=$(printf '%s\n' "ALTER TABLESPACE ts_1 ADD DATAFILE '$name' INITIAL_SIZE ${gib}G;" \
            "SHOW WARNINGS;" | q_stdin 2>&1) || true
        # Only the inventory tells whether the file was added, also after a
        # lost connection; its size is checked below.
        read_inventory
        if [ -n "${HAVE[$name]:-}" ]; then break; fi
        # 711: System busy with node restart, schema operations not allowed.
        if [[ $out == *"error 711"* ]] && [ "$SECONDS" -lt "$DEADLINE" ]; then
            log "A data node is restarting; retrying in 10 seconds"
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
    read_inventory
    if [ "${HAVE[$name]:-}" != "${EXPECTED_BYTES[$i]}" ]; then
        print_inventory
        fail "$name reads back as '${HAVE[$name]:-}' bytes after ADD DATAFILE, expected ${EXPECTED_BYTES[$i]}"
    fi
    log "Added $name"
done
log "ts_1 has every listed data file"
