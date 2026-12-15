#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.



cat <<'EOF' >/dev/null
This runs a test suite with the following steps:
1.  [Test: generate data] Setup cluster A, generate data, verify the default extent size of ts_1
2.  [Test: replicate from scratch] Setup cluster B, replicate A->B, verify data
3.  Shut down cluster A
4.  [Test: grow tablespace] Add two data files to B's ts_1 on upgrade without a data node restart, rerun it, verify an upgrade that outgrows the volumes is refused
5.  [Test: create backup] Create backup B from cluster B
6+7. [Test: restore backup + replicate from primary's backup] Setup cluster C with another extent size and B's data files, restore backup B, replicate B->C, verify data and that ts_1 has C's extent size and data files
8.  Shut down cluster B
9.  [Test: replicate from 3rd party backup] Setup cluster D, restore B, replicate C->D, verify data
10. [Test: in-place restore safeguard] Verify in-place restore rejected with existing restore jobs
11. [Test: in-place restore] In-place restore backup B on cluster D with two more data files, verify data restored, verify post-backup data gone and that ts_1 has the data files

Essentially: A->B->C->D, then in-place restore on D
EOF

set -e

# We use these both for namespace names and Helm instance names
CLUSTER_A_NAME=$1
CLUSTER_B_NAME=$2
CLUSTER_C_NAME=$3
CLUSTER_D_NAME=$4

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)

# Values files relating to object storage
source $SCRIPT_DIR/minio.env

namespaces=($CLUSTER_A_NAME $CLUSTER_B_NAME $CLUSTER_C_NAME $CLUSTER_D_NAME)
for namespace in ${namespaces[@]}; do
    kubectl delete namespace $namespace || true
    kubectl create namespace $namespace
done

CLUSTER_NUMBER_A=1
CLUSTER_NUMBER_B=2
CLUSTER_NUMBER_C=3
CLUSTER_NUMBER_D=4

# Using only 1 to avoid lack of CPUs
NUM_BINLOG_SERVERS=1
MAX_NUM_BINLOG_SERVERS=$((NUM_BINLOG_SERVERS + 1))
BINLOG_SERVER_STATEFUL_SET=mysqld-binlog-servers
BINLOG_SERVER_HEADLESS=headless-binlog-servers

MYSQL_SECRET_NAME="mysql-passwords"

getBinlogHostsString() {
    local namespace=$1
    local BINLOG_HOSTS=()
    for ((i = 0; i < NUM_BINLOG_SERVERS; i++)); do
        local BINLOG_SERVER_HOST="${BINLOG_SERVER_STATEFUL_SET}-$i.${BINLOG_SERVER_HEADLESS}.${namespace}.svc.cluster.local"
        BINLOG_HOSTS+=("$BINLOG_SERVER_HOST")
    done
    # Output the comma-separated list of hosts
    (
        IFS=,
        echo "${BINLOG_HOSTS[*]}"
    )
}

getBackupId() {
    local namespace=$1
    POD_NAME=$(kubectl get pods -n $namespace --selector=job-name=manual-backup -o jsonpath='{.items[?(@.status.phase=="Succeeded")].metadata.name}' | head -n 1)
    BACKUP_ID=$(kubectl logs $POD_NAME -n $namespace --container=upload-native-backups | grep -o "BACKUP-[0-9]\+" | head -n 1 | awk -F '-' '{print $2}')
    echo $BACKUP_ID
}

rootMysql() {
    kubectl exec -i -n "$1" statefulset/mysqlds -c mysqld -- sh -c \
        'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql --user=root --batch --skip-column-names'
}

verifyReader() {
    local namespace=$1 username=$2 password=$3 row
    row=$(kubectl exec -i -n "$namespace" statefulset/mysqlds -c mysqld -- sh -c '
        IFS= read -r MYSQL_PWD || exit 1
        export MYSQL_PWD
        exec mysql --protocol=TCP --host=127.0.0.1 --user="$1" --batch --skip-column-names \
            -e "SELECT id FROM helmtest.t7 WHERE id = 1"
    ' sh "$username" <<< "$password")
    if [[ "$row" != 1 ]]; then
        echo "Expected $username to read row 1 in $namespace, got '$row'" >&2
        return 1
    fi
    echo "$username read row 1 in $namespace"
}

verifyExtentSize() {
    local namespace=$1 expectedBytes=$2 extentSize
    extentSize=$(rootMysql "$namespace" <<<"SELECT DISTINCT EXTENT_SIZE FROM INFORMATION_SCHEMA.FILES WHERE TABLESPACE_NAME = 'ts_1' AND FILE_TYPE = 'DATAFILE'")
    if [[ "$extentSize" != "$expectedBytes" ]]; then
        echo "Expected ts_1 extent size $expectedBytes in $namespace, got '$extentSize'" >&2
        return 1
    fi
    echo "ts_1 extent size in $namespace is $extentSize"
}

# verifyDataFiles <namespace> <GiB of each data file, from file 0>
# Waits up to 10 minutes for the listing: while the upgrade restarts the MySQL
# server or the only data node, the MySQL server lists no file or does not
# answer.
verifyDataFiles() {
    local namespace=$1 index=0 sizeGiB expected="" files deadline=$((SECONDS + 600))
    shift
    for sizeGiB in "$@"; do
        expected+="./ts_1_data_file_$index.dat:$((sizeGiB * 1073741824))"$'\n'
        index=$((index + 1))
    done
    while true; do
        files=$(rootMysql "$namespace" 2>&1 <<<"SELECT DISTINCT CONCAT(FILE_NAME, ':', TOTAL_EXTENTS * EXTENT_SIZE) FROM INFORMATION_SCHEMA.FILES WHERE ENGINE = 'ndbcluster' AND TABLESPACE_NAME = 'ts_1' AND FILE_TYPE = 'DATAFILE' ORDER BY 1") || true
        if [[ "$files"$'\n' == "$expected" ]]; then break; fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            printf 'Expected the ts_1 data files in %s to be:\n%sgot:\n%s\n' "$namespace" "$expected" "$files" >&2
            return 1
        fi
        sleep 5
    done
    echo "ts_1 data files in $namespace:" $files
}

# rondbPods <namespace> [<rondbService>]: name=uid of the pods of that service,
# by default of MGMd and the data nodes.
rondbPods() {
    kubectl get pods -n "$1" -l "rondbService in (${2:-mgmd,ndbmtd})" \
        -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}{"\n"}{end}' | sort
}

# expectRefusedUpgrade <namespace> <message> [helm args...]: the upgrade must
# fail with <message> and keep the MGMd and data node pods.
expectRefusedUpgrade() {
    local namespace=$1 message=$2 podsBefore out
    shift 2
    podsBefore=$(rondbPods "$namespace")
    if [[ -z "$podsBefore" ]]; then
        echo "ERROR: no MGMd or data node pods in $namespace before helm upgrade $*" >&2
        return 1
    fi
    if out=$(helm upgrade -i "$namespace" --namespace="$namespace" --reuse-values "$@" . 2>&1); then
        echo "$out"
        echo "ERROR: helm upgrade $* should have been refused" >&2
        return 1
    fi
    echo "$out"
    if ! grep -qF -- "$message" <<<"$out"; then
        echo "ERROR: the refusal of helm upgrade $* does not say: $message" >&2
        return 1
    fi
    if [[ "$(rondbPods "$namespace")" != "$podsBefore" ]]; then
        echo "ERROR: the refused helm upgrade $* replaced MGMd or data node pods" >&2
        return 1
    fi
    echo "Refused as expected: $message"
}

# Mostly to check that the replica applier doesn't trip up (the heartbeat will cause further replication)
testStability() {
    timeout 300 env K8S_NAMESPACE=$1 SLEEP_SECONDS=10 MIN_STABLE_MINUTES=1 bash -c .github/test_deploy_stability.sh || {
        echo "Cluster $1 did not stabilize"
        exit 1
    }
}

# This makes sense if the primary cluster will be killed
stopReplicaAppliers() {
    local namespace=$1
    helm upgrade -i $namespace \
        --namespace=$namespace \
        --reuse-values \
        --set-string "restoreFromBackup.backupId=" \
        --set "globalReplication.secondary.enabled=false" \
        .
}

deleteCluster() {
    local clusterName=$1
    helm delete $clusterName --namespace=$clusterName
    kubectl delete namespace $clusterName
}

#########################
# [Test: generate data] #
#########################

helm upgrade -i $CLUSTER_A_NAME \
    --namespace=$CLUSTER_A_NAME . \
    --values values/minikube/mini.yaml \
    --values values/end_to_end_tls.yaml \
    --set "clusterSize.minNumRdrs=0" \
    --set "priorityClass=$CLUSTER_A_NAME" \
    --set "mysql.credentialsSecretName=$MYSQL_SECRET_NAME" \
    --set "mysql.supplyOwnSecret=false" \
    --set "globalReplication.clusterNumber=$CLUSTER_NUMBER_A" \
    --set "globalReplication.primary.enabled=true" \
    --set "globalReplication.primary.numBinlogServers=$NUM_BINLOG_SERVERS" \
    --set "globalReplication.primary.maxNumBinlogServers=$MAX_NUM_BINLOG_SERVERS" \
    --set "meta.binlogServers.statefulSet.name=$BINLOG_SERVER_STATEFUL_SET" \
    --set "meta.binlogServers.headlessClusterIp.name=$BINLOG_SERVER_HEADLESS"

helm test -n $CLUSTER_A_NAME $CLUSTER_A_NAME --logs --filter name=generate-data
verifyExtentSize "$CLUSTER_A_NAME" 1048576

# Copy Secret into every namespace
for namespace in ${namespaces[@]}; do
    kubectl get secret $MYSQL_SECRET_NAME --namespace=$CLUSTER_A_NAME -o yaml |
        sed '/namespace/d; /creationTimestamp/d; /resourceVersion/d; /uid/d' |
        kubectl apply --namespace=$namespace -f -

    kubectl -n $namespace annotate secret $MYSQL_SECRET_NAME "meta.helm.sh/release-name=$namespace" "meta.helm.sh/release-namespace=$namespace" --overwrite
    kubectl -n $namespace label secret $MYSQL_SECRET_NAME "app.kubernetes.io/managed-by=Helm"
done

##################################
# [Test: replicate from scratch] #
##################################

BINLOG_HOSTS_A=$(getBinlogHostsString $CLUSTER_A_NAME)

kubectl create secret generic $BUCKET_SECRET_NAME \
    --namespace=$CLUSTER_B_NAME \
    --from-literal "key_id=${MINIO_ACCESS_KEY}" \
    --from-literal "access_key=${MINIO_SECRET_KEY}"

# This will first be a secondary but then turn into a primary, hence we're
# already activating the binlog servers.

helm upgrade -i $CLUSTER_B_NAME \
    --namespace=$CLUSTER_B_NAME . \
    --values values/minikube/mini.yaml \
    --values values/end_to_end_tls.yaml \
    --values $backups_values_file \
    --set "clusterSize.minNumRdrs=0" \
    --set "backups.enabled=true" \
    --set "backups.schedule=@weekly" \
    --set "priorityClass=$CLUSTER_B_NAME" \
    --set "mysql.credentialsSecretName=$MYSQL_SECRET_NAME" \
    --set "mysql.supplyOwnSecret=true" \
    --set "globalReplication.clusterNumber=$CLUSTER_NUMBER_B" \
    --set "globalReplication.primary.enabled=true" \
    --set "globalReplication.primary.numBinlogServers=$NUM_BINLOG_SERVERS" \
    --set "globalReplication.primary.maxNumBinlogServers=$MAX_NUM_BINLOG_SERVERS" \
    --set "meta.binlogServers.statefulSet.name=$BINLOG_SERVER_STATEFUL_SET" \
    --set "meta.binlogServers.headlessClusterIp.name=$BINLOG_SERVER_HEADLESS" \
    --set "globalReplication.secondary.enabled=true" \
    --set "globalReplication.secondary.replicateFrom.clusterNumber=$CLUSTER_NUMBER_A" \
    --set "globalReplication.secondary.replicateFrom.binlogServerHosts={$BINLOG_HOSTS_A}"

# Make sure replica appliers are up
testStability $CLUSTER_B_NAME

# Check that data has been created correctly
helm test -n $CLUSTER_B_NAME $CLUSTER_B_NAME --logs --filter name=verify-data

stopReplicaAppliers $CLUSTER_B_NAME
deleteCluster $CLUSTER_A_NAME

###########################
# [Test: grow tablespace] #
###########################

# B's ts_1 has file 0 of diskColumnGiB (2 GiB). Raising diskColumnGiB to 4
# leaves room for two more 1 GiB files on the 30 GiB data node volume. The
# list restarts MGMd, which serves it to a later initial start, and no data
# node. Helm waits for the post-upgrade hook.
growTablespace() {
    helm upgrade -i $CLUSTER_B_NAME \
        --namespace=$CLUSTER_B_NAME . \
        --reuse-values \
        --timeout 15m \
        --set "rondbConfig.InitialTablespaceSizeGiB=2" \
        --set "resources.requests.storage.diskColumnGiB=4" \
        --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
}
dataNodePodsBefore=$(rondbPods "$CLUSTER_B_NAME" ndbmtd)
mgmdPodsBefore=$(rondbPods "$CLUSTER_B_NAME" mgmd)
growTablespace
kubectl rollout status statefulset/mysqlds -n "$CLUSTER_B_NAME" --timeout=5m
verifyDataFiles "$CLUSTER_B_NAME" 2 1 1
if [[ -z "$dataNodePodsBefore" || "$(rondbPods "$CLUSTER_B_NAME" ndbmtd)" != "$dataNodePodsBefore" ]]; then
    echo "ERROR: growing ts_1 replaced data node pods" >&2
    exit 1
fi
if [[ "$(rondbPods "$CLUSTER_B_NAME" mgmd)" == "$mgmdPodsBefore" ]]; then
    echo "ERROR: growing ts_1 did not restart MGMd with the new data file list" >&2
    exit 1
fi

# Nothing is missing, so the hook adds nothing
growTablespace
kubectl rollout status statefulset/mysqlds -n "$CLUSTER_B_NAME" --timeout=5m
verifyDataFiles "$CLUSTER_B_NAME" 2 1 1

# 20 GiB besides the disk columns, plus the 3% and 2 GiB filesystem margin
expectRefusedUpgrade "$CLUSTER_B_NAME" \
    "PVC rondb-ndbmtd-node-group-0-0 holds 30Gi, less than the 31 GiB these values need" \
    --set "resources.requests.storage.diskColumnGiB=9"

#########################
# [Test: create backup] #
#########################

# B's upgrades also restart its MySQL pod.
kubectl rollout status statefulset/mysqlds -n "$CLUSTER_B_NAME" --timeout=5m
BACKUP_READER_PASSWORD=$(openssl rand -hex 24)
rootMysql "$CLUSTER_B_NAME" <<SQL
CREATE USER 'backup_reader'@'%' IDENTIFIED BY '$BACKUP_READER_PASSWORD';
GRANT NDB_STORED_USER ON *.* TO 'backup_reader'@'%';
GRANT SELECT ON helmtest.t7 TO 'backup_reader'@'%';
SQL
verifyReader "$CLUSTER_B_NAME" backup_reader "$BACKUP_READER_PASSWORD"

kubectl delete job -n $CLUSTER_B_NAME manual-backup || true
kubectl create job -n $CLUSTER_B_NAME --from=cronjob/create-rondb-backup manual-backup
bash .github/wait_job.sh $CLUSTER_B_NAME manual-backup 180
BACKUP_B_ID=$(getBackupId $CLUSTER_B_NAME)
echo "BACKUP_B_ID is ${BACKUP_B_ID}"

##########################
# [Test: restore backup] #
###########################################
# [Test: replicate from primary's backup] #
###########################################

# Restore backup and set up replication from primary in a single install.
# This avoids a separate helm upgrade to clear backupId, which would change
# binlog server pod specs (removing restore init containers + changing SA),
# triggering a rolling restart that writes LOST_EVENTS to the binlog.
# The wait-restore-backup init containers ensure restore completes before
# binlog servers and replica appliers start.

kubectl create secret generic $BUCKET_SECRET_NAME \
    --namespace=$CLUSTER_C_NAME \
    --from-literal "key_id=${MINIO_ACCESS_KEY}" \
    --from-literal "access_key=${MINIO_SECRET_KEY}"

BINLOG_HOSTS_B=$(getBinlogHostsString $CLUSTER_B_NAME)

helm upgrade -i $CLUSTER_C_NAME \
    --namespace=$CLUSTER_C_NAME . \
    --values values/minikube/mini.yaml \
    --values values/end_to_end_tls.yaml \
    --values $restore_values_file \
    --set "clusterSize.minNumRdrs=0" \
    --set-string "restoreFromBackup.backupId=$BACKUP_B_ID" \
    --set "rondbConfig.InitialTablespaceExtentSizeMiB=2" \
    --set "rondbConfig.InitialTablespaceSizeGiB=2" \
    --set "resources.requests.storage.diskColumnGiB=4" \
    --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]' \
    --set "priorityClass=$CLUSTER_C_NAME" \
    --set "mysql.credentialsSecretName=$MYSQL_SECRET_NAME" \
    --set "mysql.supplyOwnSecret=true" \
    --set "globalReplication.clusterNumber=$CLUSTER_NUMBER_C" \
    --set "globalReplication.primary.enabled=true" \
    --set "globalReplication.primary.numBinlogServers=$NUM_BINLOG_SERVERS" \
    --set "globalReplication.primary.maxNumBinlogServers=$MAX_NUM_BINLOG_SERVERS" \
    --set "meta.binlogServers.statefulSet.name=$BINLOG_SERVER_STATEFUL_SET" \
    --set "meta.binlogServers.headlessClusterIp.name=$BINLOG_SERVER_HEADLESS" \
    --set "globalReplication.secondary.enabled=true" \
    --set "globalReplication.secondary.replicateFrom.clusterNumber=$CLUSTER_NUMBER_B" \
    --set "globalReplication.secondary.replicateFrom.binlogServerHosts={$BINLOG_HOSTS_B}"

testStability $CLUSTER_C_NAME
helm test -n $CLUSTER_C_NAME $CLUSTER_C_NAME --logs --filter name=verify-data
# The restore takes no disk objects from the backup, so ts_1 follows C's values
verifyExtentSize "$CLUSTER_C_NAME" 2097152
verifyDataFiles "$CLUSTER_C_NAME" 2 1 1

# Scale down replica appliers directly to avoid helm upgrade, which would
# trigger the backupId validation check (backupId is still set).
kubectl scale statefulset mysqld-replica-appliers -n $CLUSTER_C_NAME --replicas=0
deleteCluster $CLUSTER_B_NAME

###########################################
# [Test: replicate from 3rd party backup] #
###########################################

# The epoch from the backup is unrelated to the cluster we are replicating from

BINLOG_HOSTS_C=$(getBinlogHostsString $CLUSTER_C_NAME)

kubectl create secret generic $BUCKET_SECRET_NAME \
    --namespace=$CLUSTER_D_NAME \
    --from-literal "key_id=${MINIO_ACCESS_KEY}" \
    --from-literal "access_key=${MINIO_SECRET_KEY}"

helm upgrade -i $CLUSTER_D_NAME \
    --namespace=$CLUSTER_D_NAME . \
    --values values/minikube/mini.yaml \
    --values values/end_to_end_tls.yaml \
    --values $restore_values_file \
    --set "clusterSize.minNumRdrs=0" \
    --set-string "restoreFromBackup.backupId=$BACKUP_B_ID" \
    --set "priorityClass=$CLUSTER_D_NAME" \
    --set "mysql.credentialsSecretName=$MYSQL_SECRET_NAME" \
    --set "mysql.supplyOwnSecret=true" \
    --set "globalReplication.clusterNumber=$CLUSTER_NUMBER_D" \
    --set "globalReplication.secondary.enabled=true" \
    --set "globalReplication.secondary.replicateFrom.clusterNumber=$CLUSTER_NUMBER_C" \
    --set "globalReplication.secondary.replicateFrom.binlogServerHosts={$BINLOG_HOSTS_C}"

helm test -n $CLUSTER_D_NAME $CLUSTER_D_NAME --logs --filter name=verify-data

testStability $CLUSTER_D_NAME

######################################
# [Test: in-place restore safeguard] #
#   [Test: in-place restore backup]  #
######################################

# Run this at the end to avoid interfering with the other tests.
# We use Cluster D which already has the backup restored.

# Get root password from secret
MYSQL_ROOT_PASSWORD=$(kubectl get secret $MYSQL_SECRET_NAME -n $CLUSTER_D_NAME -o jsonpath='{.data.root}' | base64 -d)

# Add post-backup data (should NOT exist after restore)
MYSQLD_POD=$(kubectl get pods -n $CLUSTER_D_NAME -l rondbService=mysqld -o jsonpath='{.items[0].metadata.name}')
kubectl exec -n $CLUSTER_D_NAME $MYSQLD_POD -- mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "INSERT INTO helmtest.t7 VALUES(9999, 9999, NOW(), 'post-backup-data');"

# Verify post-backup data exists
kubectl exec -n $CLUSTER_D_NAME $MYSQLD_POD -- mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SELECT * FROM helmtest.t7 WHERE id=9999;" | grep -q "post-backup-data"
echo "Post-backup data verified present before in-place restore"

# Scale down replica appliers directly to avoid helm upgrade, which would
# delete the restore jobs (they're conditional on backupId being set).
# The restore jobs must remain for the safeguard test below.
kubectl scale statefulset mysqld-replica-appliers -n $CLUSTER_D_NAME --replicas=0

# Test safeguard: Try in-place restore WITHOUT deleting old jobs first
# The pre-upgrade hook should detect the completed restore job and fail
echo "Testing safeguard: attempting in-place restore with existing restore job..."
if helm upgrade -i $CLUSTER_D_NAME \
    --namespace=$CLUSTER_D_NAME . \
    --reuse-values \
    --values $restore_values_file \
    --set-string "restoreFromBackup.backupId=$BACKUP_B_ID" \
    --set "restoreFromBackup.inPlace=true" \
    --set "restoreFromBackup.forceDataClear=true" 2>&1; then
    echo "ERROR: Safeguard failed! Helm upgrade should have failed but succeeded."
    exit 1
fi
echo "Safeguard test PASSED: in-place restore was correctly rejected"

# Now delete the restore jobs to allow a fresh in-place restore
echo "Deleting restore jobs to allow in-place restore..."
kubectl delete job "setup-mysqld-dont-remove-$BACKUP_B_ID" -n $CLUSTER_D_NAME --ignore-not-found=true
kubectl delete job "restore-native-backup-$BACKUP_B_ID" -n $CLUSTER_D_NAME --ignore-not-found=true

# D already restored B's backup once. Remove the account so only this restore can bring it back.
backup_reader_count=$(rootMysql "$CLUSTER_D_NAME" <<'SQL'
DROP USER 'backup_reader'@'%';
SELECT COUNT(*) FROM mysql.user WHERE User = 'backup_reader' AND Host = '%';
SQL
)
if [[ "$backup_reader_count" != 0 ]]; then
    echo "backup_reader still exists before the in-place restore" >&2
    exit 1
fi

CONFIGURED_READER_PASSWORD=$(openssl rand -hex 24)
printf '%s' "$CONFIGURED_READER_PASSWORD" | kubectl create secret generic lifecycle-reader \
    --namespace="$CLUSTER_D_NAME" --from-file=password=/dev/stdin

# Run in-place restore. It also lists two more data files for D's ts_1: no
# Job adds files on a restore, its initial start creates them.
helm upgrade -i $CLUSTER_D_NAME \
    --namespace=$CLUSTER_D_NAME . \
    --reuse-values \
    --values $restore_values_file \
    --set-string "restoreFromBackup.backupId=$BACKUP_B_ID" \
    --set "restoreFromBackup.inPlace=true" \
    --set "restoreFromBackup.forceDataClear=true" \
    --set "rondbConfig.InitialTablespaceSizeGiB=2" \
    --set "resources.requests.storage.diskColumnGiB=4" \
    --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]' \
    --set-json 'mysql.users=[{
        "username": "configured_reader", "host": "%",
        "existingSecret": {"name": "lifecycle-reader", "key": "password"},
        "privileges": [{"database": "helmtest", "table": "*", "privileges": ["SELECT"]}]
    }]'

testStability $CLUSTER_D_NAME
helm test -n $CLUSTER_D_NAME $CLUSTER_D_NAME --logs --filter name=verify-data
verifyDataFiles "$CLUSTER_D_NAME" 2 1 1
verifyReader "$CLUSTER_D_NAME" backup_reader "$BACKUP_READER_PASSWORD"
verifyReader "$CLUSTER_D_NAME" configured_reader "$CONFIGURED_READER_PASSWORD"

# Verify post-backup data is GONE
MYSQLD_POD=$(kubectl get pods -n $CLUSTER_D_NAME -l rondbService=mysqld -o jsonpath='{.items[0].metadata.name}')
if kubectl exec -n $CLUSTER_D_NAME $MYSQLD_POD -- mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SELECT * FROM helmtest.t7 WHERE id=9999;" 2>/dev/null | grep -q "post-backup-data"; then
    echo "ERROR: Post-backup data still exists after in-place restore!"
    exit 1
fi
echo "In-place restore test PASSED"

deleteCluster $CLUSTER_C_NAME
deleteCluster $CLUSTER_D_NAME

# Sanity check; delete all namespaces again
for namespace in ${namespaces[@]}; do
    kubectl delete namespace $namespace || true
done
