#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Entrypoint of a management server when the cluster has two of them
# (clusterSize.numMgmds=2). docs/management_servers.md describes the protocol.

set -euo pipefail

ORDINAL=${HOSTNAME##*-}
NODE_ID=$((65 + ORDINAL))
PEER_ID=$((65 + 1 - ORDINAL))
MGMD_HOSTS=({{ range $i := until (include "rondb.numMgmds" $ | int) }}{{ if $i }} {{ end }}{{ include "rondb.mgmdPodHostname" (dict "root" $ "index" $i) }}{{ end }})
PEER_CONNECTSTRING=${MGMD_HOSTS[$((1 - ORDINAL))]}:1186
CONFIG_INI="$RONDB_DATA_DIR/config.ini"
CONFIG_DIR={{ include "rondb.dataDir" $ }}/mgmd
# The readiness probe requires this file: a management server is Ready once it
# serves the configuration of its own config.ini.
CONFIG_APPLIED_MARKER=/tmp/mgmd-config-applied
GRACE_S={{ include "rondb.gracePeriod" (dict "v" $.Values "component" "mgmds") }}

log() { echo "[K8s Entrypoint mgmd $NODE_ID] $*"; }

peer_mgm() {
    timeout 15 ndb_mgm --ndb-connectstring="$PEER_CONNECTSTRING" --connect-retries=1 -e "$1"
}

DAEMON_PID=""   # set by rondb.runDaemonAndWait once ndb_mgmd runs
TRAPPED=0       # tells its wait loop that this trap interrupted the wait

# A management server that stops while it is active blocks every configuration
# change, a data node's deactivate and activate included, until it is back. So
# a planned stop first deactivates this node through the other management
# server, which also stops it. Without a peer to ask, ndb_mgmd is stopped
# directly.
handle_sigterm() {
    TRAPPED=1
    if [ -z "$DAEMON_PID" ]; then
        log "SIGTERM before ndb_mgmd start; exiting"
        exit 0
    fi
    local budget_s=$((GRACE_S * 2 / 3)); [ "$budget_s" -ge 5 ] || budget_s=5
    log "SIGTERM received, deactivating node id $NODE_ID through node id $PEER_ID"
    if timeout "$budget_s" ndb_mgm --ndb-connectstring="$PEER_CONNECTSTRING" --connect-retries=1 -e "$NODE_ID deactivate"; then
        log "Deactivated node id $NODE_ID"
    else
        log "Could not deactivate node id $NODE_ID; stopping ndb_mgmd directly" >&2
    fi
    # The deactivate stops ndb_mgmd; this covers a failed one and is harmless
    # after a successful one.
    kill -TERM "$DAEMON_PID" 2>/dev/null || true
}
trap handle_sigterm TERM

# Send "reload config" to the local ndb_mgmd over the management protocol. The
# ndb_mgm client has no command for it. Prints the result line.
reload_config() {
    local reply=""
    exec 3<>/dev/tcp/127.0.0.1/1186 || return 1
    printf 'reload config\nconfig_filename: %s\nmycnf: 0\n\n' "$CONFIG_INI" >&3
    reply=$(timeout 120 sed -n '/^result:/{p;q}' <&3) || true
    exec 3<&- 3>&-
    echo "$reply"
    [ "$reply" = "result: Ok" ]
}

# Runs next to ndb_mgmd after a start from the peer's configuration: apply this
# pod's config.ini, which differs from it after a chart upgrade.
apply_config_ini() {
    until ndb_mgm --connect-retries=1 -e show > /dev/null 2>&1; do
        sleep 1
    done
    local reply
    while :; do
        if reply=$(reload_config); then
            log "config.ini is in effect on every management server"
            touch "$CONFIG_APPLIED_MARKER"
            return 0
        fi
        log "Reloading config.ini failed (${reply:-no reply}); retrying in 5s" >&2
        sleep 5
    done
}

rm -f "$CONFIG_APPLIED_MARKER"

# The other management server counts as running when it serves a confirmed
# configuration that lists this node. One that does not list it is a single
# management server from before numMgmds was raised: this node then starts
# from its own config.ini, and that server takes the configuration over when
# the upgrade restarts it.
PEER_SHOW=$(peer_mgm show 2> /dev/null) || PEER_SHOW=""
if grep -q "^id=$NODE_ID[[:space:]]" <<< "$PEER_SHOW"; then
    log "Node id $PEER_ID is running; activating node id $NODE_ID through it"
    # A no-op unless this node was deactivated when it last stopped.
    until peer_mgm "$NODE_ID activate"; do
        log "Activation failed. Retrying..." >&2
        sleep 2
    done
    # Start from the peer's configuration rather than config.ini: the running
    # one differs while a data node is deactivated, and ndb_mgmd refuses to
    # start from a file that differs from what its peer serves.
    log "Starting from the configuration of node id $PEER_ID"
    apply_config_ini &
    START_ARGS="--ndb-connectstring=$PEER_CONNECTSTRING"
else
    log "Node id $PEER_ID does not serve a configuration with this node; starting from config.ini without waiting for it"
    touch "$CONFIG_APPLIED_MARKER"
    START_ARGS="-f $CONFIG_INI --nowait-nodes=$PEER_ID"
fi

# Always an initial start: the configuration database is not persisted.
{{ include "rondb.runDaemonAndWait" (dict
    "cmd" "ndb_mgmd --initial --nodaemon --ndb-nodeid=$NODE_ID $START_ARGS --configdir=\"$CONFIG_DIR\""
    "log" "${LOG_DIR}/ndb_mgmd.log"
) }}
