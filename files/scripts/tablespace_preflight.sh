# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Upgrade checks for the disk data tablespace ts_1 (RONDB-1175), run by the
# topology guard Job when the chart cannot use lookup. Same checks and
# messages as rondb.tablespace.preflightErrors; keep the two in step.
#
# Environment: NS; NUM_NODE_GROUPS and ACTIVE_DATA_REPLICAS; DATA_FILES_GIB,
# the additional data file sizes, space separated; REQUIRED_DC_GIB and
# REQUIRED_SHARED_GIB, the GiB a dedicated or shared data node volume needs
# when it holds the data files.

REFUSALS=()

# quantity_bytes <quantity>: bytes, or nothing when it is not a whole number
# of bytes with a binary or decimal suffix up to T.
quantity_bytes() {
  local pattern='^(0|[1-9][0-9]{0,14})(Ki|Mi|Gi|Ti|k|M|G|T)?$' factor
  [[ $1 =~ $pattern ]] || return 0
  case "${BASH_REMATCH[2]}" in
    "") factor=1 ;;
    Ki) factor=1024 ;;
    Mi) factor=1048576 ;;
    Gi) factor=1073741824 ;;
    Ti) factor=1099511627776 ;;
    k) factor=1000 ;;
    M) factor=1000000 ;;
    G) factor=1000000000 ;;
    T) factor=1000000000000 ;;
  esac
  echo $(( BASH_REMATCH[1] * factor ))
}

# kget <kind> <name> <jsonpath>: sets OUT to the field, or to kubectl's error.
# Returns 0, 2 when the object does not exist, or 1.
kget() {
  local rc=0
  OUT=$(kubectl -n "$NS" get "$1" "$2" -o "jsonpath=$3" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then return 0; fi
  if [[ $OUT == *"(NotFound)"* ]]; then return 2; fi
  return 1
}

read -ra DATA_FILES <<< "$DATA_FILES_GIB"

if [ "${#DATA_FILES[@]}" -gt 0 ]; then
  for ((g = 0; g < NUM_NODE_GROUPS; g++)); do
    sts="node-group-$g"
    rc=0
    kget statefulset "$sts" '{.spec.replicas}{"\n"}{range .spec.volumeClaimTemplates[*]}{.metadata.name}={.spec.resources.requests.storage}{"\n"}{end}' || rc=$?
    # A node group without a StatefulSet gets its volumes from these values.
    if [ "$rc" -eq 2 ]; then continue; fi
    if [ "$rc" -ne 0 ]; then
      REFUSALS+=("StatefulSet $sts cannot be read: $OUT")
      continue
    fi
    live_replicas=""
    template="rondb-ndbmtd"
    request=""
    shared_request=""
    while IFS= read -r line; do
      if [ -z "$live_replicas" ]; then live_replicas="${line:-0}"; continue; fi
      case "$line" in
        rondb-ndbmtd-dc=*) template="rondb-ndbmtd-dc"; request="${line#*=}" ;;
        rondb-ndbmtd=*) shared_request="${line#*=}" ;;
      esac
    done <<< "$OUT"
    if [ "$template" = "rondb-ndbmtd-dc" ]; then
      need_gib="$REQUIRED_DC_GIB"
    else
      need_gib="$REQUIRED_SHARED_GIB"
      request="$shared_request"
    fi
    need_bytes=$(( need_gib * 1073741824 ))
    request_bytes=$(quantity_bytes "$request")
    if [ -z "$request" ]; then
      REFUSALS+=("StatefulSet $sts has no volume claim template $template with a storage request")
    elif [ -z "$request_bytes" ]; then
      REFUSALS+=("StatefulSet $sts: volume claim template $template requests an unreadable size \"$request\"")
    elif [ "$request_bytes" -lt "$need_bytes" ]; then
      REFUSALS+=("StatefulSet $sts: volume claim template $template requests $request, less than the $need_gib GiB these values need")
    fi
    for ((r = 0; r < ACTIVE_DATA_REPLICAS; r++)); do
      pvc="$template-$sts-$r"
      rc=0
      kget persistentvolumeclaim "$pvc" '{.status.capacity.storage}' || rc=$?
      if [ "$rc" -eq 0 ]; then
        capacity="$OUT"
        capacity_bytes=$(quantity_bytes "$capacity")
        if [ -z "$capacity" ]; then
          REFUSALS+=("PVC $pvc reports no status.capacity.storage")
        elif [ -z "$capacity_bytes" ]; then
          REFUSALS+=("PVC $pvc reports an unreadable capacity \"$capacity\"")
        elif [ "$capacity_bytes" -lt "$need_bytes" ]; then
          REFUSALS+=("PVC $pvc holds $capacity, less than the $need_gib GiB these values need")
        fi
      # A replica the StatefulSet has not created yet gets its claim from the
      # template checked above.
      elif [ "$rc" -eq 1 ]; then
        REFUSALS+=("PVC $pvc cannot be read: $OUT")
      elif [ "$r" -lt "$live_replicas" ]; then
        REFUSALS+=("PVC $pvc: not found")
      fi
    done
  done
fi

# The published directive: entries after file 0 must lead DATA_FILES.
rc=0
kget configmap mgmd-configs '{.data.config\.ini}' || rc=$?
config_ini="$OUT"
directive=""
if [ "$rc" -eq 0 ]; then
  while IFS= read -r line; do
    if [[ $line == InitialTablespace=* ]]; then directive="${line%"${line##*[![:space:]]}"}"; break; fi
  done <<< "$config_ini"
fi
published=()
parsed=true
sizes=()
if [ -n "$directive" ]; then
  IFS=';' read -ra parts <<< "${directive#InitialTablespace=}"
  [ "${parts[0]:-}" = "name=ts_1" ] || parsed=false
  for part in "${parts[@]:1}"; do
    if [[ $part == extent_size=* ]]; then continue; fi
    if [[ $part =~ ^ts_1_data_file_${#sizes[@]}\.dat:([0-9]+)G$ ]]; then
      sizes+=("${BASH_REMATCH[1]}")
    else
      parsed=false
    fi
  done
fi
if [ "$rc" -eq 2 ]; then
  REFUSALS+=("ConfigMap mgmd-configs: not found")
elif [ "$rc" -ne 0 ]; then
  REFUSALS+=("ConfigMap mgmd-configs cannot be read: $config_ini")
elif [ -z "$config_ini" ]; then
  REFUSALS+=("ConfigMap mgmd-configs has no config.ini")
elif [ -z "$directive" ]; then
  REFUSALS+=("ConfigMap mgmd-configs has no InitialTablespace directive")
elif [ "$parsed" != true ] || [ "${#sizes[@]}" -eq 0 ]; then
  REFUSALS+=("ConfigMap mgmd-configs: cannot parse the InitialTablespace directive \"$directive\"")
else
  published=("${sizes[@]:1}")
  if [ "${DATA_FILES[*]:0:${#published[@]}}" != "${published[*]}" ]; then
    REFUSALS+=("rondbConfig.InitialTablespaceAdditionalDataFilesGiB is [${DATA_FILES[*]}] but must start with [${published[*]}], the files published in ConfigMap mgmd-configs: RonDB cannot remove or resize a data file")
  fi
fi

if [ "${#REFUSALS[@]}" -gt 0 ]; then
  {
    echo "ERROR: the upgrade is refused before any change:"
    printf -- '- %s\n' "${REFUSALS[@]}"
    echo "See \"Growing the disk data tablespace\" in the rondb-helm README."
  } >&2
  exit 1
fi
echo "Tablespace checks passed"
