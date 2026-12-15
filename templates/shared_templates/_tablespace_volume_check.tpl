{{- /*
Volume check for the disk data tablespace ts_1 (RONDB-1175), which
templates/tablespace-volume-check.yaml runs before an upgrade that lists
additional data files changes anything.
*/}}

{{- /* Bytes in a Kubernetes quantity, or nothing when it is not a whole
number of bytes with a binary or decimal suffix up to T. */}}
{{- define "rondb.tablespace.quantityBytes" -}}
{{- $quantity := toString . }}
{{- $pattern := "^(0|[1-9][0-9]{0,14})(Ki|Mi|Gi|Ti|k|M|G|T)?$" }}
{{- if regexMatch $pattern $quantity }}
{{- $factors := dict "" 1 "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 "Ti" 1099511627776 "k" 1000 "M" 1000000 "G" 1000000000 "T" 1000000000000 }}
{{- mul (regexReplaceAll $pattern $quantity "${1}" | int64) (get $factors (regexReplaceAll $pattern $quantity "${2}")) }}
{{- end }}
{{- end }}

{{- /* GiB the shared data node volume needs when it holds the data files: the
smallest ndbmtdGiB the install check of rondb.ndbmtd.storageSize accepts,
content + 3% of the volume + 2 GiB, so that a restore into a new cluster with
the grown size passes. The iteration reaches that fixed point within a few
rounds: each round adds 3% of the previous round's increase. */}}
{{- define "rondb.tablespace.sharedVolumeGiB" -}}
{{- $contentGiB := add (include "rondb.ndbmtd.nonDiskColumnGiB" . | int) (int .Values.resources.requests.storage.diskColumnGiB) }}
{{- $volumeGiB := add $contentGiB 2 }}
{{- range until 8 }}
{{- $volumeGiB = add $contentGiB (div (mul $volumeGiB 3) 100) 2 }}
{{- end }}
{{- $volumeGiB }}
{{- end }}

{{- /* What the size the check compares against is made of, in GiB, for the
refusal message. Every upgrade with a list runs the check, so a larger memory
or log size alone can be what no longer fits. */}}
{{- define "rondb.tablespace.volumeParts" -}}
{{- $storage := .Values.resources.requests.storage }}
{{- $diskColumnGiB := int $storage.diskColumnGiB }}
{{- if $storage.classes.diskColumns }}
{{- $needGiB := include "rondb.ndbmtd.diskColumnComputedGiB" . | int }}
{{- printf "ts_1 %d GiB (diskColumnGiB) and filesystem %d GiB" $diskColumnGiB (sub $needGiB $diskColumnGiB) }}
{{- else }}
{{- $contentGiB := add (include "rondb.ndbmtd.nonDiskColumnGiB" . | int) $diskColumnGiB }}
{{- $needGiB := include "rondb.tablespace.sharedVolumeGiB" . | int }}
{{- printf "local checkpoints %d GiB (limits.memory.ndbmtdsMiB), redo log %d GiB (redoLogGiB), undo logs %d GiB (2 x undoLogsGiB), logs %d GiB (logGiB), ts_1 %d GiB (diskColumnGiB) and filesystem %d GiB"
    (include "rondb.ndbmtd.lcpGiB" . | int) (int $storage.redoLogGiB) (mul (int $storage.undoLogsGiB) 2)
    (int $storage.logGiB) $diskColumnGiB (sub $needGiB $contentGiB) }}
{{- end }}
{{- end }}

{{- /* One "- <refusal>" line per data node PVC that is smaller than these
values need, nothing when the upgrade may go ahead. .pvc maps PVC names to
the objects lookup returned; a PVC that is not among them, or whose capacity
cannot be read, is not checked. */}}
{{- define "rondb.tablespace.volumeErrors" -}}
{{- $ := .root }}
{{- $pvcs := default (dict) .pvc }}
{{- $claim := "rondb-ndbmtd" }}
{{- $needGiB := include "rondb.tablespace.sharedVolumeGiB" $ | int }}
{{- if $.Values.resources.requests.storage.classes.diskColumns }}
{{- $claim = "rondb-ndbmtd-dc" }}
{{- $needGiB = include "rondb.ndbmtd.diskColumnComputedGiB" $ | int }}
{{- end }}
{{- range $g := until (int $.Values.clusterSize.numNodeGroups) }}
{{- range $r := until (int $.Values.clusterSize.activeDataReplicas) }}
{{- $name := printf "%s-node-group-%d-%d" $claim $g $r }}
{{- $capacity := dig "status" "capacity" "storage" "" (default (dict) (get $pvcs $name)) }}
{{- $capacityBytes := include "rondb.tablespace.quantityBytes" $capacity }}
{{- if and $capacityBytes (lt (int64 $capacityBytes) (mul $needGiB 1073741824)) }}
- PVC {{ $name }} holds {{ $capacity }}, less than the {{ $needGiB }} GiB these values need
{{- end }}
{{- end }}
{{- end }}
{{- end }}
