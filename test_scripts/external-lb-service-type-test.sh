#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Tests for the type of the external MySQL and RDRS Services
# (meta.{mysqld,rdrs}.externalLoadBalancer.serviceType).
# Needs only helm and bash, no cluster.
#
# Part 1, default: empty keeps LoadBalancer when managed and NodePort when not.
# Part 2, ClusterIP: no load balancer field and no node port, managed or not.
# Part 3, overrides: NodePort over managed pins the nodePort, LoadBalancer over
#   unmanaged keeps the class.
# Part 4, refusals: an unknown type, and ClusterIP with unmanaged load balancers
#   on AWS, whose target groups reach the Services through their node ports.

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
rsync -a --exclude venv --exclude .git --exclude .claude "$REPO_ROOT/" "$CHART/"

render() { # <output-file> <managed> [helm args...]
  local out="$1" managed="$2"; shift 2
  helm template t "$CHART" -s templates/mysqlds/mysqld.yaml -s templates/rdrs.yaml \
    --values "$CHART/values/minikube/small.yaml" \
    --set meta.mysqld.externalLoadBalancer.enabled=true \
    --set meta.mysqld.externalLoadBalancer.managed="$managed" \
    --set meta.mysqld.externalLoadBalancer.class=lb-class \
    --set meta.mysqld.externalLoadBalancer.nodePort=31306 \
    --set meta.rdrs.externalLoadBalancer.enabled=true \
    --set meta.rdrs.externalLoadBalancer.managed="$managed" \
    --set meta.rdrs.externalLoadBalancer.class=lb-class \
    --set meta.rdrs.externalLoadBalancer.nodePort=31406 \
    "$@" > "$out" 2> "$out.err"
}

# service_field <rendered-file> <service-name> <field>: the first value of the
# field inside that Service document.
service_field() {
  awk -v name="$2" -v field="$3" '
    /^---/ {doc=""; svc=0; next}
    /^kind: Service$/ {svc=1}
    svc && $1 == "name:" && $2 == name {doc=name}
    doc == name && $1 == field":" {print $2; exit}
  ' "$1"
}

both() { # <svc type flag> for both Services: --set meta.<svc>.externalLoadBalancer.serviceType=<type>
  echo "--set meta.mysqld.externalLoadBalancer.serviceType=$1 --set meta.rdrs.externalLoadBalancer.serviceType=$1"
}

need() { # <output-file> <managed> [helm args...]: a render that must pass
  render "$@" || { echo "helm template failed:"; tail -5 "$1.err"; exit 1; }
}

MANAGED="$WORK_DIR/managed.yaml";           need "$MANAGED" true
UNMANAGED="$WORK_DIR/unmanaged.yaml";       need "$UNMANAGED" false
CIP_MANAGED="$WORK_DIR/cip-managed.yaml";   need "$CIP_MANAGED" true $(both ClusterIP)
CIP_UNMANAGED="$WORK_DIR/cip-unmanaged.yaml"; need "$CIP_UNMANAGED" false $(both ClusterIP)
NP_MANAGED="$WORK_DIR/np-managed.yaml";     need "$NP_MANAGED" true $(both NodePort)
LB_UNMANAGED="$WORK_DIR/lb-unmanaged.yaml"; need "$LB_UNMANAGED" false $(both LoadBalancer)

for pair in mysqld-external:31306 rdrs-external:31406; do
  svc="${pair%%:*}" port="${pair##*:}"

  echo "Part 1 - $svc default"
  assert "$svc is LoadBalancer when managed" '[ "$(service_field "$MANAGED" "$svc" type)" = "LoadBalancer" ]'
  assert "$svc keeps its class when managed" '[ "$(service_field "$MANAGED" "$svc" loadBalancerClass)" = "lb-class" ]'
  assert "$svc is NodePort when unmanaged" '[ "$(service_field "$UNMANAGED" "$svc" type)" = "NodePort" ]'
  assert "$svc pins nodePort $port when unmanaged" '[ "$(service_field "$UNMANAGED" "$svc" nodePort)" = "$port" ]'

  echo "Part 2 - $svc ClusterIP"
  for f in "$CIP_MANAGED" "$CIP_UNMANAGED"; do
    assert "$svc is ClusterIP ($(basename "$f"))" '[ "$(service_field "$f" "$svc" type)" = "ClusterIP" ]'
    assert "$svc has no class ($(basename "$f"))" '[ -z "$(service_field "$f" "$svc" loadBalancerClass)" ]'
    assert "$svc has no nodePort ($(basename "$f"))" '[ -z "$(service_field "$f" "$svc" nodePort)" ]'
  done

  echo "Part 3 - $svc overrides"
  assert "$svc NodePort over managed" '[ "$(service_field "$NP_MANAGED" "$svc" type)" = "NodePort" ]'
  assert "$svc NodePort over managed pins nodePort $port" '[ "$(service_field "$NP_MANAGED" "$svc" nodePort)" = "$port" ]'
  assert "$svc LoadBalancer over unmanaged" '[ "$(service_field "$LB_UNMANAGED" "$svc" type)" = "LoadBalancer" ]'
  assert "$svc LoadBalancer over unmanaged keeps its class" '[ "$(service_field "$LB_UNMANAGED" "$svc" loadBalancerClass)" = "lb-class" ]'
  assert "$svc LoadBalancer over unmanaged has no nodePort" '[ -z "$(service_field "$LB_UNMANAGED" "$svc" nodePort)" ]'
done

echo "Part 4 - refusals"
REJECTED="$WORK_DIR/rejected.yaml"
for pair in mysqld:rdrs rdrs:mysqld; do
  svc="${pair%%:*}" other="${pair##*:}"
  assert "rejects an unknown $svc serviceType" \
    '! render "$REJECTED" true --set meta.$svc.externalLoadBalancer.serviceType=ExternalName'
  # The other Service is off, so its own AWS target group does not stop the render first.
  assert "rejects $svc ClusterIP with unmanaged load balancers on AWS" \
    '! render "$REJECTED" false --set meta.$svc.externalLoadBalancer.serviceType=ClusterIP --set meta.$other.externalLoadBalancer.enabled=false --set global._hopsworks.cloudProvider=AWS && grep -q "cannot be used with unmanaged load balancers on AWS" "$REJECTED.err"'
done

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
