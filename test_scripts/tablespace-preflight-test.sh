#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Tests for the disk data tablespace upgrade checks (RONDB-1175). Needs helm,
# bash and python3; no cluster.
#
# Part 1 — rendering: where the checks run and what the guard Job gets.
# Part 2 — one fixture matrix through both branches: the render-time helper
#   rondb.tablespace.preflightErrors, given the objects lookup would return,
#   and the guard Job's script (files/scripts/tablespace_preflight.sh) against
#   a fake kubectl serving the same objects. Both must refuse the same way.
#
# Values: small.yaml with 2 node groups x 2 active replicas, file 0 2 GiB,
# diskColumnGiB 4, so the additional files may add up to 2 GiB.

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

BASE_ARGS=(--values "$CHART/values/minikube/small.yaml"
  --set clusterSize.numNodeGroups=2
  --set rondbConfig.InitialTablespaceSizeGiB=2)

render() { # <output-file> [helm args...]; exit status of helm template
  local out="$1"; shift
  helm template t "$CHART" "${BASE_ARGS[@]}" "$@" > "$out" 2> "$out.err"
}

GUARD=templates/topology-immutability.yaml

# job_env <rendered-file> <name>: the value of an env var of the guard Job.
job_env() {
  awk -v name="$2" '
    $0 ~ "^        - name: " name "$" {getline; sub(/^ *value: */, ""); gsub(/"/, ""); print; exit}
  ' "$1"
}

# extract_script <rendered-file>: the guard Job's bash script, dedented.
extract_script() {
  awk '
    /^      - name: check$/ {incheck=1; next}
    incheck && /^        - \|/ {inscript=1; next}
    inscript && (/^          / || /^ *$/) {print substr($0, 11); next}
    inscript {exit}
  ' "$1"
}

echo "Part 1 - rendering"

render "$WORK_DIR/job.yaml" -s $GUARD --set mode=upgrade \
  --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
REQUIRED_DC_GIB=$(job_env "$WORK_DIR/job.yaml" REQUIRED_DC_GIB)
REQUIRED_SHARED_GIB=$(job_env "$WORK_DIR/job.yaml" REQUIRED_SHARED_GIB)
# diskColumnGiB 4 + 3% + 2.
assert "guard Job gets the dedicated volume size (diskColumnGiB + 3% + 2)" \
  '[ "$REQUIRED_DC_GIB" = 6 ]'
# The shared size is the smallest ndbmtdGiB a fresh install of these values
# accepts, so that a restore with the grown size renders.
install_accepts() { # <ndbmtdGiB>
  render "$WORK_DIR/install_$1.yaml" --set "resources.requests.storage.ndbmtdGiB=$1" \
    --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
}
assert "guard Job gets the shared volume size, the smallest a fresh install accepts" \
  'install_accepts "$REQUIRED_SHARED_GIB" && ! install_accepts "$((REQUIRED_SHARED_GIB - 1))"'
assert "guard Job gets the additional sizes" \
  '[ "$(job_env "$WORK_DIR/job.yaml" DATA_FILES_GIB)" = "1 1" ]'
assert "guard Job may read the data node claims of both layouts, by name" \
  'grep -q "^  - rondb-ndbmtd-dc-node-group-1-1$" "$WORK_DIR/job.yaml" && grep -q "^  - rondb-ndbmtd-node-group-0-0$" "$WORK_DIR/job.yaml"'

render "$WORK_DIR/job_empty.yaml" -s $GUARD --set mode=upgrade
assert "empty list: the guard Job reads mgmd-configs only, no claims or StatefulSets by name" \
  'grep -q "resourceNames: \[\"mgmd-configs\"\]" "$WORK_DIR/job_empty.yaml" && ! grep -q persistentvolumeclaims "$WORK_DIR/job_empty.yaml"'

render "$WORK_DIR/job_force.yaml" -s $GUARD --set mode=upgrade --set forceNodeGroupChange=true
assert "forceNodeGroupChange: the guard Job still runs, without the node group count" \
  'grep -q "Tablespace checks passed" "$WORK_DIR/job_force.yaml" && ! grep -q "Topology check passed" "$WORK_DIR/job_force.yaml"'

# Offline, lookup returns nothing: the lookup branch must refuse, also with
# forceNodeGroupChange, which skips only the node group count.
if render "$WORK_DIR/lookup.yaml" --is-upgrade --set forceNodeGroupChange=true; then
  assert "lookup branch without cluster access refuses the upgrade" false
else
  assert "lookup branch without cluster access refuses the upgrade (mgmd-configs unreadable)" \
    'grep -q "ConfigMap mgmd-configs: not found, or not readable by this Helm user" "$WORK_DIR/lookup.yaml.err"'
fi

render "$WORK_DIR/install.yaml" --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
assert "install: no guard" '! grep -q "rondb-topology-check" "$WORK_DIR/install.yaml"'

echo "Part 2 - one fixture matrix, both branches"

# The fake kubectl serves the fixture's objects for the jsonpath queries the
# guard Job's script makes; "forbidden" lists kind/name pairs it refuses.
cat > "$WORK_DIR/fake_kubectl.py" <<'FAKE'
import json, os, sys
args = sys.argv[1:]
fixture = json.load(open(os.environ["FIXTURE"]))
i = args.index("get")
kind = args[i + 1]
name = args[i + 2] if len(args) > i + 2 and not args[i + 2].startswith("-") else None
plural = {"sts": "statefulsets.apps", "statefulset": "statefulsets.apps",
          "persistentvolumeclaim": "persistentvolumeclaims", "configmap": "configmaps"}[kind]
if name is None:
    for sts in fixture["sts"]:
        print(sts)
    sys.exit(0)
if f"{kind}/{name}" in fixture.get("forbidden", []):
    sys.stderr.write(f'Error from server (Forbidden): {plural} "{name}" is forbidden: no access\n')
    sys.exit(1)
obj = {"statefulset": fixture["sts"], "persistentvolumeclaim": fixture["pvc"],
       "configmap": {"mgmd-configs": fixture["configMap"]} if fixture["configMap"] is not None else {}}[kind].get(name)
if obj is None:
    sys.stderr.write(f'Error from server (NotFound): {plural} "{name}" not found\n')
    sys.exit(1)
if kind == "statefulset":
    print(obj["spec"].get("replicas", ""))
    for t in obj["spec"].get("volumeClaimTemplates", []):
        print(f'{t["metadata"]["name"]}={t["spec"]["resources"]["requests"].get("storage", "")}')
elif kind == "persistentvolumeclaim":
    sys.stdout.write(obj.get("status", {}).get("capacity", {}).get("storage", ""))
else:
    sys.stdout.write(obj.get("data", {}).get("config.ini", ""))
FAKE
mkdir -p "$WORK_DIR/bin"
printf '#!/bin/bash\nexec python3 -I %q "$@"\n' "$WORK_DIR/fake_kubectl.py" > "$WORK_DIR/bin/kubectl"
chmod +x "$WORK_DIR/bin/kubectl"

# The render-time helper on the fixture, through a template in the chart copy.
cat > "$CHART/templates/zz_preflight_fixture.yaml" <<'TPL'
# refusals
{{- $cluster := .Files.Get "preflight_fixture.json" | fromJson }}
{{- range $line := splitList "\n" (include "rondb.tablespace.preflightErrors" (dict "root" $ "cluster" $cluster) | trim) }}
# {{ $line }}
{{- end }}
TPL

# Fixtures: each case starts from a cluster that passes (both node groups on
# the shared layout at exactly the needed size, nothing published after file
# 0, list [1,1]) and changes it. Written as one JSON file per case.
python3 -I - "$WORK_DIR/cases" "$REQUIRED_SHARED_GIB" "$REQUIRED_DC_GIB" <<'CASES'
import copy, json, os, sys
out, shared, dc = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
GiB = 1073741824
os.makedirs(out)

def sts(replicas, *templates):
    return {"spec": {"replicas": replicas, "volumeClaimTemplates": [
        {"metadata": {"name": n}, "spec": {"resources": {"requests": {"storage": s}}}} for n, s in templates]}}

def pvc(capacity):
    return {"status": {"capacity": {"storage": capacity}}}

def config(directive):
    return {"data": {"config.ini": f"[ndbd default]\nNoOfReplicas=3\n\n{directive}\n\n[ndb_mgmd]\n"}}

base = {
    "list": [1, 1], "force": False, "expect": "",
    "sts": {f"node-group-{g}": sts(2, ("rondb-ndbmtd", f"{shared}Gi")) for g in range(2)},
    "pvc": {f"rondb-ndbmtd-node-group-{g}-{r}": pvc(f"{shared}Gi") for g in range(2) for r in range(2)},
    "configMap": config("InitialTablespace=name=ts_1;extent_size=1M;ts_1_data_file_0.dat:2G"),
}
dedicated = {f"node-group-{g}": sts(2, ("rondb-ndbmtd", "30Gi"), ("rondb-ndbmtd-dc", f"{dc}Gi")) for g in range(2)}
dedicated_pvc = {f"rondb-ndbmtd-dc-node-group-{g}-{r}": pvc(f"{dc}Gi") for g in range(2) for r in range(2)}
dedicated_pvc.update({f"rondb-ndbmtd-node-group-{g}-{r}": pvc("100Gi") for g in range(2) for r in range(2)})
decimal_g = -(-shared * GiB // 1000000000)

cases = []
def case(name, expect="", **change):
    c = copy.deepcopy(base)
    for key, value in change.items():
        if key.startswith("pvc_"):
            pvc_name = "rondb-ndbmtd-node-group-" + key[4:].replace("_", "-")
            if value is None:
                del c["pvc"][pvc_name]
            else:
                c["pvc"][pvc_name] = value
        else:
            c[key] = value
    c["expect"] = expect
    c["name"] = name
    cases.append(c)

case("exact fit, Gi")
case("exact fit, Mi", pvc_0_1=pvc(f"{shared * 1024}Mi"))
case("exact fit, Ki", pvc_1_0=pvc(f"{shared * 1048576}Ki"))
case("exact fit, bytes", pvc_1_1=pvc(f"{shared * GiB}"))
case("fit, decimal G", pvc_0_0=pvc(f"{decimal_g}G"))
case("one GiB short", "PVC rondb-ndbmtd-node-group-1-1 holds", pvc_1_1=pvc(f"{shared - 1}Gi"))
case("one byte short", "PVC rondb-ndbmtd-node-group-0-1 holds", pvc_0_1=pvc(f"{shared * GiB - 1}"))
case("claim of a running replica missing", "PVC rondb-ndbmtd-node-group-0-1: not found", pvc_0_1=None)
s = copy.deepcopy(base["sts"]); s["node-group-0"]["spec"]["replicas"] = 1
case("claim of a replica not created yet missing (scale-up)", sts=s, pvc_0_1=None)
case("retained claim of a replica not created yet too small", "PVC rondb-ndbmtd-node-group-0-1 holds",
     sts=s, pvc_0_1=pvc(f"{shared - 1}Gi"))
case("claim without a capacity (Pending)", "PVC rondb-ndbmtd-node-group-0-0 reports no status.capacity.storage",
     pvc_0_0={"status": {"phase": "Pending"}})
case("unreadable capacity", 'PVC rondb-ndbmtd-node-group-1-0 reports an unreadable capacity "30.5Gi"',
     pvc_1_0=pvc("30.5Gi"))
s = copy.deepcopy(base["sts"]); s["node-group-1"] = sts(2, ("rondb-ndbmtd", f"{shared - 1}Gi"))
case("claim template too small", "StatefulSet node-group-1: volume claim template rondb-ndbmtd requests", sts=s)
case("dedicated layout, exact fit", sts=dedicated, pvc=dedicated_pvc)
p = copy.deepcopy(dedicated_pvc); del p["rondb-ndbmtd-dc-node-group-0-0"]
case("dedicated claim missing, main claim large", "PVC rondb-ndbmtd-dc-node-group-0-0: not found",
     sts=dedicated, pvc=p)
s = copy.deepcopy(dedicated); s["node-group-1"] = sts(2, ("rondb-ndbmtd", "100Gi"), ("rondb-ndbmtd-dc", f"{dc - 1}Gi"))
case("dedicated claim template too small", "StatefulSet node-group-1: volume claim template rondb-ndbmtd-dc requests",
     sts=s, pvc=dedicated_pvc)
s = copy.deepcopy(base["sts"]); del s["node-group-1"]
case("node group without a StatefulSet", sts=s)
case("forceNodeGroupChange with a claim too small", "PVC rondb-ndbmtd-node-group-1-1 holds",
     force=True, pvc_1_1=pvc(f"{shared - 1}Gi"))
case("empty list skips the volume checks", list=[], pvc_0_0=pvc("1Gi"))
case("shortened list", "is [1] but must start with [1 1]", list=[1],
     configMap=config("InitialTablespace=name=ts_1;extent_size=1M;ts_1_data_file_0.dat:2G;ts_1_data_file_1.dat:1G;ts_1_data_file_2.dat:1G"))
case("changed entry", "is [1 1] but must start with [1 2]",
     configMap=config("InitialTablespace=name=ts_1;extent_size=1M;ts_1_data_file_0.dat:1G;ts_1_data_file_1.dat:1G;ts_1_data_file_2.dat:2G"))
case("published entries kept, one appended",
     configMap=config("InitialTablespace=name=ts_1;extent_size=1M;ts_1_data_file_0.dat:2G;ts_1_data_file_1.dat:1G"))
case("legacy directive (0.6, 0.7 and 25.10 charts)",
     configMap=config("InitialTablespace=name=ts_1;extent_size=16M;ts_1_data_file_0.dat:4G"))
case("missing ConfigMap", "ConfigMap mgmd-configs: not found", configMap=None)
case("missing ConfigMap, empty list", "ConfigMap mgmd-configs: not found", configMap=None, list=[])
case("ConfigMap without config.ini", "ConfigMap mgmd-configs has no config.ini", configMap={"data": {}})
case("no InitialTablespace directive", "ConfigMap mgmd-configs has no InitialTablespace directive",
     configMap=config("InitialLogFileGroup=name=lg_1;undo_buffer_size=128M;undo_log_0.log:4G"))
case("unknown file name", "ConfigMap mgmd-configs: cannot parse the InitialTablespace directive",
     configMap=config("InitialTablespace=name=ts_1;extent_size=1M;ts_1_data_file_0.dat:2G;extra.dat:1G"))
case("files out of order", "ConfigMap mgmd-configs: cannot parse the InitialTablespace directive",
     configMap=config("InitialTablespace=name=ts_1;extent_size=1M;ts_1_data_file_0.dat:2G;ts_1_data_file_2.dat:1G"))
case("another tablespace", "ConfigMap mgmd-configs: cannot parse the InitialTablespace directive",
     configMap=config("InitialTablespace=name=ts_2;extent_size=1M;ts_2_data_file_0.dat:2G"))
case("two refusals at once", "PVC rondb-ndbmtd-node-group-0-0 holds", list=[1],
     pvc_0_0=pvc("1Gi"),
     configMap=config("InitialTablespace=name=ts_1;extent_size=1M;ts_1_data_file_0.dat:2G;ts_1_data_file_1.dat:1G;ts_1_data_file_2.dat:1G"))
case("forbidden claim (guard Job only)", "PVC rondb-ndbmtd-node-group-1-0 cannot be read", forbidden=["persistentvolumeclaim/rondb-ndbmtd-node-group-1-0"])
case("forbidden ConfigMap (guard Job only)", "ConfigMap mgmd-configs cannot be read", forbidden=["configmap/mgmd-configs"])

for i, c in enumerate(cases):
    json.dump(c, open(os.path.join(out, f"{i:02d}.json"), "w"))
CASES

extract_script "$WORK_DIR/job.yaml" > "$WORK_DIR/guard.sh"
extract_script "$WORK_DIR/job_force.yaml" > "$WORK_DIR/guard_force.sh"
assert "guard Job script extracted" '[ -s "$WORK_DIR/guard.sh" ] && [ -s "$WORK_DIR/guard_force.sh" ]'

# field <case-file> <key>: a top-level field of a case.
field() {
  python3 -I -c 'import json, sys; v = json.load(open(sys.argv[1]))[sys.argv[2]]; print(" ".join(map(str, v)) if isinstance(v, list) else v)' "$1" "$2"
}

for case_file in "$WORK_DIR"/cases/*.json; do
  name=$(field "$case_file" name)
  expect=$(field "$case_file" expect)
  list=$(field "$case_file" list)
  force=$(field "$case_file" force)
  json_list="[${list// /,}]"
  failed_before=$FAIL

  # Render-time helper. Cases about kubectl errors have no lookup
  # counterpart: lookup returns nothing for a forbidden object.
  helper_refusals=""
  if [[ $name != *"(guard Job only)"* ]]; then
    cp "$case_file" "$CHART/preflight_fixture.json"
    if render "$WORK_DIR/helper.yaml" -s templates/zz_preflight_fixture.yaml \
        --set-json "rondbConfig.InitialTablespaceAdditionalDataFilesGiB=$json_list"; then
      helper_refusals=$(grep '^# - ' "$WORK_DIR/helper.yaml" | sed 's/^# //' || true)
    else
      helper_refusals="helm template failed: $(tail -1 "$WORK_DIR/helper.yaml.err")"
    fi
  fi

  # Guard Job script.
  script="$WORK_DIR/guard.sh"
  if [ "$force" = True ]; then script="$WORK_DIR/guard_force.sh"; fi
  rc=0
  env PATH="$WORK_DIR/bin:$PATH" FIXTURE="$case_file" NS=test EXPECTED=$(python3 -I -c 'import json, sys; print(len(json.load(open(sys.argv[1]))["sts"]))' "$case_file") \
      NUM_NODE_GROUPS=2 ACTIVE_DATA_REPLICAS=2 DATA_FILES_GIB="$list" \
      REQUIRED_DC_GIB="$REQUIRED_DC_GIB" REQUIRED_SHARED_GIB="$REQUIRED_SHARED_GIB" \
      bash "$script" > "$WORK_DIR/guard.log" 2>&1 || rc=$?
  job_refusals=$(grep '^- ' "$WORK_DIR/guard.log" || true)

  if [ -z "$expect" ]; then
    assert "$name: both pass" \
      '[ -z "$helper_refusals" ] && [ "$rc" -eq 0 ] && [ -z "$job_refusals" ]'
  elif [[ $name == *"(guard Job only)"* ]]; then
    assert "$name: refused" \
      '[ "$rc" -eq 1 ] && grep -qF -- "$expect" <<< "$job_refusals"'
  else
    # The Job can tell a missing object from a forbidden one, lookup cannot.
    normalized=$(sed 's/: not found, or not readable by this Helm user$/: not found/' <<< "$helper_refusals")
    assert "$name: both refuse alike" \
      '[ "$rc" -eq 1 ] && grep -qF -- "$expect" <<< "$job_refusals" && [ "$normalized" = "$job_refusals" ]'
  fi
  if [ "$FAIL" -gt "$failed_before" ]; then
    echo "    helper: $helper_refusals"
    echo "    guard Job (exit $rc): $(cat "$WORK_DIR/guard.log")"
  fi
done
rm -f "$CHART/preflight_fixture.json"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
