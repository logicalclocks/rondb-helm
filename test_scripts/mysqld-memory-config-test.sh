#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Tests for the memory settings of the MySQL servers (rondb.mysqld.memoryConfig):
# mysql.config.tableOpenCache, tableOpenCacheInstances, tableDefinitionCache,
# innodbBufferPoolSize and innodbLogBufferSize, and for mysql.config.mallocArenaMax
# (MALLOC_ARENA_MAX). Needs only helm and bash, no cluster.
#
# The MySQL servers mount their my.cnf through a subPath, which never sees a
# ConfigMap update, so a changed setting must change the pod templates of the
# serving and DDL MySQLds. The binlog servers and replica appliers keep theirs:
# restarting the only binlog server loses binlog events.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

PASS=0; FAIL=0
assert() { # <description> <command>
  if eval "$2"; then PASS=$((PASS + 1)); echo "  ok: $1"
  else FAIL=$((FAIL + 1)); echo "  FAIL: $1"; echo "    check: $2"; fi
}

# Render from a copy without venv/.git: helm loads every file in the chart
# directory, and a local venv makes each render take minutes.
CHART="$WORK_DIR/chart"
rsync -a --exclude venv --exclude .git --exclude .claude --exclude .agents "$REPO_ROOT/" "$CHART/"

render() { # <output-file> [helm args...]
  local out="$1"; shift
  helm template t "$CHART" \
    --values "$CHART/values/minikube/small.yaml" \
    "$@" > "$out" 2> "$out.err" \
    || { echo "helm template failed:"; tail -5 "$out.err"; exit 1; }
}

# doc <rendered-file> <kind> <name>: that object, without the rollout target,
# which changes with every values change.
doc() {
  awk -v kind="$2" -v name="$3" '
    function flush() { if (k == kind && n == name) printf "%s", buf; buf = ""; k = ""; n = "" }
    /^---/ { flush() }
    /^kind:/ { k = $2 }
    /^  name:/ && n == "" { n = $2 }
    { buf = buf $0 "\n" }
    END { flush() }
  ' "$1" | grep -v 'rondb.hopsworks.ai/rollout-target:'
}

memory_hash() { # <rendered-file> <statefulset>
  doc "$1" StatefulSet "$2" | sed -n 's/.*mysqldMemoryConfigHash: *//p'
}

arena_max() { # <rendered-file> <statefulset>: the MALLOC_ARENA_MAX value, empty without one
  doc "$1" StatefulSet "$2" | sed -n '/name: MALLOC_ARENA_MAX/{n;s/.*value: *"\{0,1\}\([0-9]*\)"\{0,1\}.*/\1/p}'
}

# Two missing objects compare equal and hold no MALLOC_ARENA_MAX, so the
# checks that compare or count first require the object.
present() { # <rendered-file> <kind> <name>
  [ -n "$(doc "$1" "$2" "$3")" ]
}

ALL=(--set meta.ddlMySQLd.enabled=true --set globalReplication.primary.enabled=true)
REPLICA=(--set globalReplication.secondary.enabled=true --set globalReplication.secondary.replicateFrom.clusterNumber=2)
NULLS=(--set mysql.config.tableOpenCache=null --set mysql.config.tableOpenCacheInstances=null
  --set mysql.config.tableDefinitionCache=null --set mysql.config.innodbBufferPoolSize=null
  --set mysql.config.innodbLogBufferSize=null --set mysql.config.mallocArenaMax=null)
render "$WORK_DIR/default.yaml" "${ALL[@]}"
render "$WORK_DIR/null.yaml" "${ALL[@]}" "${NULLS[@]}"
render "$WORK_DIR/cache.yaml" "${ALL[@]}" --set mysql.config.tableOpenCache=2000
render "$WORK_DIR/replica.yaml" "${REPLICA[@]}"
render "$WORK_DIR/replica_cache.yaml" "${REPLICA[@]}" --set mysql.config.tableOpenCache=2000
render "$WORK_DIR/arenas0.yaml" "${ALL[@]}" --set mysql.config.mallocArenaMax=0
render "$WORK_DIR/arenas2.yaml" "${ALL[@]}" --set mysql.config.mallocArenaMax=2
render "$WORK_DIR/replica_arenas2.yaml" "${REPLICA[@]}" --set mysql.config.mallocArenaMax=2

echo "Defaults"
assert "every my.cnf of the chart has the five settings" \
  '[ "$(grep -c -E "^ +(table-open-cache +=|table-open-cache-instances +=|table-definition-cache +=|innodb-buffer-pool-size +=|innodb-log-buffer-size +=)" "$WORK_DIR/default.yaml")" = "$((5 * $(doc "$WORK_DIR/default.yaml" ConfigMap mysqld-configs | grep -c "\.cnf: |")))" ]'
# grep -q stops reading early, which pipefail would report as a failure of doc.
doc "$WORK_DIR/default.yaml" ConfigMap mysqld-configs > "$WORK_DIR/default.cnfs"
assert "the defaults are 1000 tables in 4 partitions, 2000 definitions, 64M and 16M" \
  'grep -q "table-open-cache           = 1000" "$WORK_DIR/default.cnfs" &&
   grep -q "table-open-cache-instances = 4" "$WORK_DIR/default.cnfs" &&
   grep -q "table-definition-cache     = 2000" "$WORK_DIR/default.cnfs" &&
   grep -q "innodb-buffer-pool-size    = 64M" "$WORK_DIR/default.cnfs" &&
   grep -q "innodb-log-buffer-size     = 16M" "$WORK_DIR/default.cnfs"'

echo "Values without the keys, as --reuse-values keeps from an older release"
assert "render the same mysqld-configs as the defaults" \
  'present "$WORK_DIR/default.yaml" ConfigMap mysqld-configs &&
   diff <(doc "$WORK_DIR/default.yaml" ConfigMap mysqld-configs) <(doc "$WORK_DIR/null.yaml" ConfigMap mysqld-configs) > /dev/null'
assert "render the same serving and DDL StatefulSets as the defaults" \
  'present "$WORK_DIR/default.yaml" StatefulSet mysqlds && present "$WORK_DIR/default.yaml" StatefulSet ddl-mysqld &&
   diff <(doc "$WORK_DIR/default.yaml" StatefulSet mysqlds) <(doc "$WORK_DIR/null.yaml" StatefulSet mysqlds) > /dev/null &&
   diff <(doc "$WORK_DIR/default.yaml" StatefulSet ddl-mysqld) <(doc "$WORK_DIR/null.yaml" StatefulSet ddl-mysqld) > /dev/null'

echo "A changed setting"
assert "changes the pod templates of the serving and DDL MySQLds" \
  '[ -n "$(memory_hash "$WORK_DIR/default.yaml" mysqlds)" ] &&
   [ "$(memory_hash "$WORK_DIR/default.yaml" mysqlds)" != "$(memory_hash "$WORK_DIR/cache.yaml" mysqlds)" ] &&
   [ "$(memory_hash "$WORK_DIR/default.yaml" ddl-mysqld)" != "$(memory_hash "$WORK_DIR/cache.yaml" ddl-mysqld)" ]'
assert "leaves the pod template of the binlog servers as it is" \
  'present "$WORK_DIR/default.yaml" StatefulSet mysqld-binlog-servers &&
   diff <(doc "$WORK_DIR/default.yaml" StatefulSet mysqld-binlog-servers) <(doc "$WORK_DIR/cache.yaml" StatefulSet mysqld-binlog-servers) > /dev/null'
assert "leaves the pod template of the replica appliers as it is" \
  'present "$WORK_DIR/replica.yaml" StatefulSet mysqld-replica-appliers &&
   diff <(doc "$WORK_DIR/replica.yaml" StatefulSet mysqld-replica-appliers) <(doc "$WORK_DIR/replica_cache.yaml" StatefulSet mysqld-replica-appliers) > /dev/null'

echo "MALLOC_ARENA_MAX"
assert "is 8 on the serving and DDL MySQLds by default" \
  '[ "$(arena_max "$WORK_DIR/default.yaml" mysqlds)" = 8 ] && [ "$(arena_max "$WORK_DIR/default.yaml" ddl-mysqld)" = 8 ]'
assert "is not set on the binlog servers or replica appliers" \
  'present "$WORK_DIR/default.yaml" StatefulSet mysqld-binlog-servers &&
   present "$WORK_DIR/replica.yaml" StatefulSet mysqld-replica-appliers &&
   [ "$(doc "$WORK_DIR/default.yaml" StatefulSet mysqld-binlog-servers | grep -c MALLOC_ARENA_MAX)" = 0 ] &&
   [ "$(doc "$WORK_DIR/replica.yaml" StatefulSet mysqld-replica-appliers | grep -c MALLOC_ARENA_MAX)" = 0 ]'
assert "is left out when mallocArenaMax is 0" \
  'present "$WORK_DIR/arenas0.yaml" StatefulSet mysqlds && present "$WORK_DIR/arenas0.yaml" StatefulSet ddl-mysqld &&
   [ "$(doc "$WORK_DIR/arenas0.yaml" StatefulSet mysqlds | grep -c MALLOC_ARENA_MAX)" = 0 ] &&
   [ "$(doc "$WORK_DIR/arenas0.yaml" StatefulSet ddl-mysqld | grep -c MALLOC_ARENA_MAX)" = 0 ]'
assert "follows mallocArenaMax on the serving and DDL MySQLds" \
  '[ "$(arena_max "$WORK_DIR/arenas2.yaml" mysqlds)" = 2 ] && [ "$(arena_max "$WORK_DIR/arenas2.yaml" ddl-mysqld)" = 2 ]'
assert "a changed value leaves the pod templates of the binlog servers and replica appliers as they are" \
  'present "$WORK_DIR/default.yaml" StatefulSet mysqld-binlog-servers &&
   present "$WORK_DIR/replica.yaml" StatefulSet mysqld-replica-appliers &&
   diff <(doc "$WORK_DIR/default.yaml" StatefulSet mysqld-binlog-servers) <(doc "$WORK_DIR/arenas2.yaml" StatefulSet mysqld-binlog-servers) > /dev/null &&
   diff <(doc "$WORK_DIR/replica.yaml" StatefulSet mysqld-replica-appliers) <(doc "$WORK_DIR/replica_arenas2.yaml" StatefulSet mysqld-replica-appliers) > /dev/null'
assert "a negative value is refused" \
  '! helm template t "$CHART" --set mysql.config.mallocArenaMax=-1 > /dev/null 2>&1'

echo "Sizes mysqld does not parse"
for size in 0.5G 64MB "" -1; do
  assert "innodbBufferPoolSize '$size' is refused" \
    "! helm template t \"\$CHART\" --set-string mysql.config.innodbBufferPoolSize='$size' > /dev/null 2>&1"
done
assert "innodbLogBufferSize 16 MiB is refused" \
  "! helm template t \"\$CHART\" --set-string mysql.config.innodbLogBufferSize='16 MiB' > /dev/null 2>&1"

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
