{{- define "rondb.rcloneRestoreRemoteName" -}}
restoreRemote
{{- end -}}

{{- define "rondb.rcloneBackupRemoteName" -}}
backupRemote
{{- end -}}

{{/*
Number of management servers, 1 or 2. Read with a default so that values
without the key, as helm upgrade --reuse-values renders them for a release
made before the key existed, keep the single management server.
*/}}
{{- define "rondb.numMgmds" -}}
{{- $.Values.clusterSize.numMgmds | default 1 | int -}}
{{- end -}}

{{/* Hostname of one management server pod: dict "root" $ "index" <ordinal>. */}}
{{- define "rondb.mgmdPodHostname" -}}
{{ printf "%s-%d.%s.%s.svc.cluster.local"
        .root.Values.meta.mgmd.statefulSetName
        (int .index)
        .root.Values.meta.mgmd.headlessClusterIp.name
        .root.Release.Namespace
}}
{{- end -}}

{{/* HostName of management server <index> in config.ini. */}}
{{- define "rondb.mgmdConfigHostname" -}}
{{- if include "rondb.isExternallyManaged" .root -}}
{{ include "rondb.mgmdHostname" .root }}
{{- else -}}
{{ include "rondb.mgmdPodHostname" . }}
{{- end -}}
{{- end -}}

{{/* Headless Service of the Ready management servers; exists with two of them. */}}
{{- define "rondb.mgmdReadyServiceName" -}}
{{ $.Values.meta.mgmd.headlessClusterIp.name }}-ready
{{- end -}}

{{/*
One name that reaches a management server. With two of them it is the Service
that resolves to the Ready ones only, so the scripts that wait for this name
and then connect to it keep working when either is down. The REST server
(rest_api.json) uses it too: rdrs2 accepts a single management server.
*/}}
{{- define "rondb.mgmdHostname" -}}
{{- if include "rondb.isExternallyManaged" . -}}
{{ printf "mgm.%s.svc.cluster.local"
        $.Release.Namespace
}}
{{- else if gt (include "rondb.numMgmds" . | int) 1 -}}
{{ printf "%s.%s.svc.cluster.local"
        (include "rondb.mgmdReadyServiceName" .)
        $.Release.Namespace
}}
{{- else -}}
{{ include "rondb.mgmdPodHostname" (dict "root" $ "index" 0) }}
{{- end -}}
{{- end -}}

{{/*
Connect string naming every management server, for the processes that keep it
(data nodes, MySQL servers): they try the next one when the first is down.
*/}}
{{- define "rondb.mgmdConnectString" -}}
{{- if include "rondb.isExternallyManaged" . -}}
{{ include "rondb.mgmdHostname" . }}:1186
{{- else -}}
{{- range $i := until (include "rondb.numMgmds" $ | int) -}}
{{- if $i }},{{ end }}{{ include "rondb.mgmdPodHostname" (dict "root" $ "index" $i) }}:1186
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "rondb.mysqldPodname" -}}
{{ printf "%s-0" $.Values.meta.mysqld.statefulSet.name }}
{{- end -}}

{{- define "rondb.mysqldServiceHostname" -}}
{{ printf "%s.%s.svc.cluster.local"
        $.Values.meta.mysqld.clusterIp.name
        $.Release.Namespace
}}
{{- end -}}

{{- define "rondb.rdrsServiceHostname" -}}
{{ printf "%s.%s.svc.cluster.local"
        $.Values.meta.rdrs.clusterIp.name
        $.Release.Namespace
}}
{{- end -}}

---

{{- define "rondb.restoreNativeBackupJobname" -}}
{{- if include "rondb.restoreFromBackup.backupId" . -}}
restore-native-backup-{{ include "rondb.restoreFromBackup.backupId" . }}
{{- else -}}
restore-native-backup
{{- end -}}
{{- end -}}

---

{{- define "rondb.dataDir" -}}
/srv/hops/mysql-cluster
{{- end -}}

###########################
# Ndbmtd data directories #
###########################

{{- define "rondb.ndbmtd.volumeSymlinkPrefix" -}}
/default_storage
{{- end -}}

{{- define "rondb.ndbmtd.volumeSymlink" -}}
{{ include "rondb.dataDir" $ }}{{ include "rondb.ndbmtd.volumeSymlinkPrefix" $ }}
{{- end -}}

########

{{- define "rondb.ndbmtd.dataDir" -}}
{{ include "rondb.dataDir" $ }}/log
{{- end -}}

{{- define "rondb.ndbmtd.fileSystemPath" -}}
{{ include "rondb.dataDir" $ }}/ndb_data
{{- end -}}

{{- define "rondb.ndbmtd.fileSystemPathDataFiles" -}}
{{ include "rondb.dataDir" $ }}/ndb_data_files
{{- end -}}

{{- define "rondb.ndbmtd.fileSystemPathUndoFiles" -}}
{{ include "rondb.dataDir" $ }}/ndb_undo_files
{{- end -}}

{{- define "rondb.ndbmtd.backupDataDir" -}}
{{ include "rondb.dataDir" $ }}/ndb/backups
{{- end -}}

##################
# Service Labels #
##################

{{- define "rondb.labels.rondbService.mgmd" -}}
mgmd
{{- end -}}

{{- define "rondb.labels.rondbService.ndbmtd" -}}
ndbmtd
{{- end -}}

{{- define "rondb.labels.rondbService.setup-mysqld" -}}
setup-mysqld
{{- end -}}

{{- define "rondb.labels.rondbService.mysqld" -}}
mysqld
{{- end -}}

{{- define "rondb.labels.rondbService.binlog-servers" -}}
binlog-server
{{- end -}}

{{- define "rondb.labels.rondbService.replica-appliers" -}}
replica-applier
{{- end -}}

{{- define "rondb.labels.rondbService.ddl-mysqld" -}}
ddl-mysqld
{{- end -}}

{{- define "rondb.labels.rondbService.mysqld-exporter" -}}
mysqld-exporter
{{- end -}}

{{- define "rondb.labels.rondbService.rdrs" -}}
rdrs
{{- end -}}

{{- define "rondb.labels.rondbService.benchmark" -}}
benchmark
{{- end -}}

{{- define "rondb.labels.rondbService.create-backup" -}}
create-backup
{{- end -}}

{{- define "rondb.labels.rondbService.restore-backup" -}}
restore-backup
{{- end -}}

{{- define "rondb.labels.rondbService.all" -}}
- {{ include "rondb.labels.rondbService.mgmd" $ }}
- {{ include "rondb.labels.rondbService.ndbmtd" $ }}
- {{ include "rondb.labels.rondbService.setup-mysqld" $ }}
- {{ include "rondb.labels.rondbService.mysqld" $ }}
- {{ include "rondb.labels.rondbService.binlog-servers" $ }}
- {{ include "rondb.labels.rondbService.replica-appliers" $ }}
{{- if $.Values.meta.ddlMySQLd.enabled }}
- {{ include "rondb.labels.rondbService.ddl-mysqld" $ }}
{{- end }}
- {{ include "rondb.labels.rondbService.mysqld-exporter" $ }}
- {{ include "rondb.labels.rondbService.rdrs" $ }}
- {{ include "rondb.labels.rondbService.benchmark" $ }}
- {{ include "rondb.labels.rondbService.create-backup" $ }}
- {{ include "rondb.labels.rondbService.restore-backup" $ }}
{{- end -}}

#######
# TLS #
#######

{{- define "rondb.certManager.issuer" -}}
rondb-cert-issuer
{{- end -}}

{{- define "rondb.tls.rdrs.ingress.secretName" -}}
rdrs-ingress-tls
{{- end -}}
