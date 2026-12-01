#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Tests for mysql.config.disabledStorageEngines (rondb.disabledStorageEngines).
# Needs only helm and bash, no cluster.
#
# The serving MySQLds mount their my.cnf through a subPath, which never sees a
# ConfigMap update, so every change to the effective list must change their
# pod template, and a value that disables nothing must leave it as it is.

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

# mounts <rendered-file> [<statefulset>]: the my-raw.cnf subPaths in container
# order. In the serving MySQLds the first is the init container, whose
# --initialize ignores disabled-storage-engines.
mounts() {
  doc "$1" StatefulSet "${2:-mysqlds}" | grep -A1 'my-raw.cnf$' | sed -n 's/.*subPath: *//p' | tr '\n' ' '
}

engines_hash() { # <rendered-file> [<statefulset>]
  doc "$1" StatefulSet "${2:-mysqlds}" | sed -n 's/.*disabledStorageEnginesHash: *//p'
}

DDL=(--set meta.ddlMySQLd.enabled=true)
render "$WORK_DIR/default.yaml" "${DDL[@]}"
render "$WORK_DIR/null.yaml" "${DDL[@]}" --set mysql.config.disabledStorageEngines=null
render "$WORK_DIR/two.yaml" "${DDL[@]}" --set 'mysql.config.disabledStorageEngines=InnoDB\,MyISAM'
render "$WORK_DIR/one.yaml" "${DDL[@]}" --set mysql.config.disabledStorageEngines=InnoDB
render "$WORK_DIR/no_ddl.yaml" --set 'mysql.config.disabledStorageEngines=InnoDB\,MyISAM'

echo "Nothing disabled"
assert "the default mounts my.cnf" \
  '[ "$(mounts "$WORK_DIR/default.yaml")" = "my.cnf my.cnf " ]'
assert "the default renders no serving config, no engine line and no hash" \
  '! grep -q -e "my-serving-mysqlds.cnf" -e "disabled-storage-engines" -e "disabledStorageEnginesHash" "$WORK_DIR/default.yaml"'
assert "null renders the same serving StatefulSet as the default" \
  'diff <(doc "$WORK_DIR/default.yaml" StatefulSet mysqlds) <(doc "$WORK_DIR/null.yaml" StatefulSet mysqlds) > /dev/null'
assert "null renders the same mysqld-configs as the default" \
  'diff <(doc "$WORK_DIR/default.yaml" ConfigMap mysqld-configs) <(doc "$WORK_DIR/null.yaml" ConfigMap mysqld-configs) > /dev/null'
assert "without a DDL MySQLd a list disables nothing" \
  '[ "$(mounts "$WORK_DIR/no_ddl.yaml")" = "my.cnf my.cnf " ] && ! grep -q -e "disabled-storage-engines" -e "disabledStorageEnginesHash" "$WORK_DIR/no_ddl.yaml"'

echo "A list beside a DDL MySQLd"
assert "the serving MySQLd container mounts my-serving-mysqlds.cnf" \
  '[ "$(mounts "$WORK_DIR/two.yaml")" = "my.cnf my-serving-mysqlds.cnf " ]'
assert "only the serving config carries the engine line" \
  '[ "$(grep -c "disabled-storage-engines = InnoDB,MyISAM$" "$WORK_DIR/two.yaml")" -eq 1 ]'
assert "the DDL MySQLd keeps its config and gets no hash" \
  '[ "$(mounts "$WORK_DIR/two.yaml" ddl-mysqld)" = "my-ddl-mysqld.cnf my-ddl-mysqld.cnf " ] && [ -z "$(engines_hash "$WORK_DIR/two.yaml" ddl-mysqld)" ]'
assert "the serving pod template carries a hash of the list" \
  '[ -n "$(engines_hash "$WORK_DIR/two.yaml")" ]'
assert "changing a nonempty list changes the serving pod template" \
  '[ "$(engines_hash "$WORK_DIR/two.yaml")" != "$(engines_hash "$WORK_DIR/one.yaml")" ]'

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
