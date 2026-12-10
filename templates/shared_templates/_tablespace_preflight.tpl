{{- /*
Upgrade checks for the disk data tablespace ts_1 (RONDB-1175), run before the
upgrade changes anything. topology-immutability.yaml runs them at render time
with lookup. Without lookup (Argo CD) they do not run; the post-upgrade Job then
refuses a resized or unlisted file, and RonDB a file that does not fit.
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

{{- /* The claim template of a node-group StatefulSet that holds the data files. */}}
{{- define "rondb.tablespace.dataFileClaimTemplate" -}}
{{- $name := "rondb-ndbmtd" }}
{{- range $template := .spec.volumeClaimTemplates }}
{{- if eq $template.metadata.name "rondb-ndbmtd-dc" }}
{{- $name = "rondb-ndbmtd-dc" }}
{{- end }}
{{- end }}
{{- $name }}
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

{{- /* One "- <refusal>" line per refused check, nothing when the upgrade may
go ahead. .cluster holds what lookup returned: "sts" and "pvc" map names to
objects, "configMap" is mgmd-configs; a missing or unreadable object is
absent or empty. */}}
{{- define "rondb.tablespace.preflightErrors" -}}
{{- $ := .root }}
{{- $stsObjects := default (dict) .cluster.sts }}
{{- $pvcObjects := default (dict) .cluster.pvc }}
{{- $list := list }}
{{- range $size := $.Values.rondbConfig.InitialTablespaceAdditionalDataFilesGiB }}
{{- $list = append $list (int $size) }}
{{- end }}
{{- $errors := list }}
{{- if $list }}
{{- $requiredGiB := dict "rondb-ndbmtd-dc" (include "rondb.ndbmtd.diskColumnComputedGiB" $ | int) "rondb-ndbmtd" (include "rondb.tablespace.sharedVolumeGiB" $ | int) }}
{{- range $g := until (int $.Values.clusterSize.numNodeGroups) }}
{{- $stsName := printf "node-group-%d" $g }}
{{- $sts := get $stsObjects $stsName }}
{{- /* A node group without a StatefulSet gets its volumes from these values. */}}
{{- if $sts }}
{{- $template := include "rondb.tablespace.dataFileClaimTemplate" $sts }}
{{- $needGiB := get $requiredGiB $template }}
{{- $request := "" }}
{{- range $t := $sts.spec.volumeClaimTemplates }}
{{- if eq $t.metadata.name $template }}
{{- $request = dig "spec" "resources" "requests" "storage" "" $t }}
{{- end }}
{{- end }}
{{- $requestBytes := include "rondb.tablespace.quantityBytes" $request }}
{{- if not $request }}
{{- $errors = append $errors (printf "StatefulSet %s has no volume claim template %s with a storage request" $stsName $template) }}
{{- else if not $requestBytes }}
{{- $errors = append $errors (printf "StatefulSet %s: volume claim template %s requests an unreadable size \"%s\"" $stsName $template $request) }}
{{- else if lt (int64 $requestBytes) (mul $needGiB 1073741824) }}
{{- $errors = append $errors (printf "StatefulSet %s: volume claim template %s requests %s, less than the %d GiB these values need" $stsName $template $request $needGiB) }}
{{- end }}
{{- $liveReplicas := int (dig "spec" "replicas" 0 $sts) }}
{{- range $r := until (int $.Values.clusterSize.activeDataReplicas) }}
{{- $pvcName := printf "%s-%s-%d" $template $stsName $r }}
{{- $pvc := get $pvcObjects $pvcName }}
{{- if $pvc }}
{{- $capacity := dig "status" "capacity" "storage" "" $pvc }}
{{- $capacityBytes := include "rondb.tablespace.quantityBytes" $capacity }}
{{- if not $capacity }}
{{- $errors = append $errors (printf "PVC %s reports no status.capacity.storage" $pvcName) }}
{{- else if not $capacityBytes }}
{{- $errors = append $errors (printf "PVC %s reports an unreadable capacity \"%s\"" $pvcName $capacity) }}
{{- else if lt (int64 $capacityBytes) (mul $needGiB 1073741824) }}
{{- $errors = append $errors (printf "PVC %s holds %s, less than the %d GiB these values need" $pvcName $capacity $needGiB) }}
{{- end }}
{{- /* A replica the StatefulSet has not created yet gets its claim from the
template checked above. */}}
{{- else if lt $r $liveReplicas }}
{{- $errors = append $errors (printf "PVC %s: not found, or not readable by this Helm user" $pvcName) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- $published := include "rondb.tablespace.publishedDataFilesGiB" .cluster.configMap }}
{{- if hasPrefix "ERROR:" $published }}
{{- $errors = append $errors (trimPrefix "ERROR: " $published) }}
{{- else }}
{{- $publishedList := splitList " " $published | compact }}
{{- $prefix := list }}
{{- range $i, $size := $list }}
{{- if lt $i (len $publishedList) }}
{{- $prefix = append $prefix (toString $size) }}
{{- end }}
{{- end }}
{{- if ne (join " " $prefix) (join " " $publishedList) }}
{{- $errors = append $errors (printf "rondbConfig.InitialTablespaceAdditionalDataFilesGiB is [%s] but must start with [%s], the files published in ConfigMap mgmd-configs: RonDB cannot remove or resize a data file" (join " " $list) (join " " $publishedList)) }}
{{- end }}
{{- end }}
{{- range $e := $errors }}
- {{ $e }}
{{- end }}
{{- end }}

{{- /* The additional data file sizes (GiB, space separated) of the
InitialTablespace directive in the mgmd-configs ConfigMap given, or
"ERROR: <reason>". The directive's file 0 is not returned. */}}
{{- define "rondb.tablespace.publishedDataFilesGiB" -}}
{{- $configIni := dig "data" "config.ini" "" (default (dict) .) }}
{{- $line := regexFind "(?m)^InitialTablespace=.*$" $configIni | trim }}
{{- $parts := splitList ";" (trimPrefix "InitialTablespace=" $line) }}
{{- $sizes := list }}
{{- $parsed := and $line (eq (first $parts) "name=ts_1") }}
{{- range $part := rest $parts }}
{{- if regexMatch "^extent_size=" $part }}
{{- else if regexMatch (printf "^ts_1_data_file_%d\\.dat:[0-9]+G$" (len $sizes)) $part }}
{{- $sizes = append $sizes (regexReplaceAll "^.*:([0-9]+)G$" $part "${1}") }}
{{- else }}
{{- $parsed = false }}
{{- end }}
{{- end }}
{{- if not . }}
{{- print "ERROR: ConfigMap mgmd-configs: not found, or not readable by this Helm user" }}
{{- else if not $configIni }}
{{- print "ERROR: ConfigMap mgmd-configs has no config.ini" }}
{{- else if not $line }}
{{- print "ERROR: ConfigMap mgmd-configs has no InitialTablespace directive" }}
{{- else if or (not $parsed) (not $sizes) }}
{{- printf "ERROR: ConfigMap mgmd-configs: cannot parse the InitialTablespace directive \"%s\"" $line }}
{{- else }}
{{- join " " (rest $sizes) }}
{{- end }}
{{- end }}
