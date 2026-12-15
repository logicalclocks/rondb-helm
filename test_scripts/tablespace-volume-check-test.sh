#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Tests for the disk data tablespace volume check (RONDB-1175). Needs helm,
# bash and python3; no cluster.
#
# Part 1 — rendering: the volume sizes the check needs, the parts its
#   refusal lists for them, and renders that cannot read the cluster.
# Part 2 — a fixture matrix through the helper
#   rondb.tablespace.volumeErrors, given the PVCs lookup would return.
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

echo "Part 1 - rendering"

# The volume sizes the check requires, through a template in the chart copy.
cat > "$CHART/templates/zz_required_sizes.yaml" <<'TPL'
# dc={{ include "rondb.ndbmtd.diskColumnComputedGiB" . }} shared={{ include "rondb.tablespace.sharedVolumeGiB" . }}
TPL
render "$WORK_DIR/sizes.yaml" -s templates/zz_required_sizes.yaml \
  --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
REQUIRED_DC_GIB=$(sed -n 's/^# dc=\([0-9]*\) .*/\1/p' "$WORK_DIR/sizes.yaml")
REQUIRED_SHARED_GIB=$(sed -n 's/^# dc=[0-9]* shared=\([0-9]*\)$/\1/p' "$WORK_DIR/sizes.yaml")
# diskColumnGiB 4 + 3% + 2.
assert "dedicated volume size is diskColumnGiB + 3% + 2" '[ "$REQUIRED_DC_GIB" = 6 ]'
# The shared size is the smallest ndbmtdGiB a fresh install of these values
# accepts, so that a restore with the grown size renders.
install_accepts() { # <ndbmtdGiB>
  render "$WORK_DIR/install_$1.yaml" --set "resources.requests.storage.ndbmtdGiB=$1" \
    --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
}
assert "shared volume size is the smallest a fresh install accepts" \
  'install_accepts "$REQUIRED_SHARED_GIB" && ! install_accepts "$((REQUIRED_SHARED_GIB - 1))"'

# The refusal lists what the size is made of; the parts add up to it.
cat > "$CHART/templates/zz_volume_parts.yaml" <<'TPL'
# parts={{ include "rondb.tablespace.volumeParts" . }}
TPL
parts_sum() { # <output-file>: the sum of the "<n> GiB" parts in the render
  grep '^# parts=' "$1" | grep -o '[0-9]* GiB' | awk '{ sum += $1 } END { print sum }'
}
render "$WORK_DIR/parts_shared.yaml" -s templates/zz_volume_parts.yaml \
  --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
render "$WORK_DIR/parts_dc.yaml" -s templates/zz_volume_parts.yaml \
  --set resources.requests.storage.classes.diskColumns=csi-rbd \
  --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
assert "shared volume: the listed parts add up to the needed size" \
  '[ "$(parts_sum "$WORK_DIR/parts_shared.yaml")" = "$REQUIRED_SHARED_GIB" ] && grep -q "local checkpoints" "$WORK_DIR/parts_shared.yaml"'
assert "dedicated volume: the listed parts add up to the needed size" \
  '[ "$(parts_sum "$WORK_DIR/parts_dc.yaml")" = "$REQUIRED_DC_GIB" ] && ! grep -q "local checkpoints" "$WORK_DIR/parts_dc.yaml"'

# Without a cluster, lookup returns no PVC and the check refuses nothing.
# forceNodeGroupChange skips the node group count, the chart's other lookup.
assert "offline upgrade render without a list: renders" \
  'render "$WORK_DIR/offline.yaml" --is-upgrade --set forceNodeGroupChange=true'
assert "offline upgrade render with a list: renders" \
  'render "$WORK_DIR/offline_list.yaml" --is-upgrade --set forceNodeGroupChange=true \
     --set-json "rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]"'
assert "mode=upgrade (Argo CD) with a list: renders" \
  'render "$WORK_DIR/argo.yaml" --set mode=upgrade \
     --set-json "rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]"'

echo "Part 2 - fixture matrix"

# The helper on the fixture, through a template in the chart copy.
cat > "$CHART/templates/zz_volume_check_fixture.yaml" <<'TPL'
# refusals
{{- $fixture := .Files.Get "volume_check_fixture.json" | fromJson }}
{{- range $line := splitList "\n" (include "rondb.tablespace.volumeErrors" (dict "root" $ "pvc" $fixture.pvc) | trim) }}
# {{ $line }}
{{- end }}
TPL

# Fixtures: each case starts from a cluster that passes (every data node PVC
# on the shared layout at exactly the needed size, list [1,1]) and changes it.
# Written as one JSON file per case; "dedicated" selects the dedicated layout.
python3 -I - "$WORK_DIR/cases" "$REQUIRED_SHARED_GIB" "$REQUIRED_DC_GIB" <<'CASES'
import copy, json, os, sys
out, shared, dc = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
GiB = 1073741824
os.makedirs(out)

def pvc(capacity):
    return {"status": {"capacity": {"storage": capacity}}}

base = {
    "dedicated": False, "expect": "",
    "pvc": {f"rondb-ndbmtd-node-group-{g}-{r}": pvc(f"{shared}Gi") for g in range(2) for r in range(2)},
}
dedicated_pvc = {f"rondb-ndbmtd-dc-node-group-{g}-{r}": pvc(f"{dc}Gi") for g in range(2) for r in range(2)}
# The main volumes are too small for the shared layout: not the ones checked.
dedicated_pvc.update({f"rondb-ndbmtd-node-group-{g}-{r}": pvc("1Gi") for g in range(2) for r in range(2)})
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
case("one decimal G short", "PVC rondb-ndbmtd-node-group-0-0 holds", pvc_0_0=pvc(f"{decimal_g - 1}G"))
case("two volumes short: the second is named too", "PVC rondb-ndbmtd-node-group-1-0 holds",
     pvc_0_0=pvc("1Gi"), pvc_1_0=pvc("1Gi"))
case("a claim lookup did not return: not checked", pvc_0_1=None)
case("no claim returned (offline, Argo CD)", pvc={})
case("claim without a capacity (Pending): not checked", pvc_0_0={"status": {"phase": "Pending"}})
case("unreadable capacity: not checked", pvc_1_0=pvc("30.5Gi"))
case("dedicated layout, exact fit", dedicated=True, pvc=dedicated_pvc)
p = copy.deepcopy(dedicated_pvc); p["rondb-ndbmtd-dc-node-group-1-0"] = pvc(f"{dc - 1}Gi")
case("dedicated layout, one GiB short", "PVC rondb-ndbmtd-dc-node-group-1-0 holds", dedicated=True, pvc=p)
p = copy.deepcopy(base["pvc"]); p["rondb-ndbmtd-node-group-2-0"] = pvc("1Gi"); p["other-claim"] = pvc("1Gi")
case("claims of other workloads and of node groups the values do not have: not checked", pvc=p)

for i, c in enumerate(cases):
    json.dump(c, open(os.path.join(out, f"{i:02d}.json"), "w"))
CASES

# field <case-file> <key>: a top-level field of a case.
field() {
  python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"
}

for case_file in "$WORK_DIR"/cases/*.json; do
  name=$(field "$case_file" name)
  expect=$(field "$case_file" expect)
  layout=()
  if [ "$(field "$case_file" dedicated)" = True ]; then
    layout=(--set resources.requests.storage.classes.diskColumns=csi-rbd)
  fi
  cp "$case_file" "$CHART/volume_check_fixture.json"
  if render "$WORK_DIR/helper.yaml" -s templates/zz_volume_check_fixture.yaml ${layout[@]+"${layout[@]}"} \
      --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'; then
    refusals=$(grep '^# - ' "$WORK_DIR/helper.yaml" | sed 's/^# //' || true)
  else
    refusals="helm template failed: $(tail -1 "$WORK_DIR/helper.yaml.err")"
  fi
  if [ -z "$expect" ]; then
    assert "$name: passes" '[ -z "$refusals" ]'
  else
    assert "$name: refused" 'grep -qF -- "$expect" <<< "$refusals"'
  fi
  [ "$FAIL" -eq 0 ] || [ -z "$refusals" ] || echo "    refusals: $refusals"
done
rm -f "$CHART/volume_check_fixture.json"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
