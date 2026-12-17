#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.



# Tests for user-supplied MySQL users (mysql.users), in particular passwords
# read from customer-provided Secrets (mysql.users[].existingSecret) and the
# upgrade-time user-creation Job. Needs only helm and bash — no cluster.
#
# Part 1 — password sourcing: chart-generated users get a key in the
#   generated Secret; existingSecret users don't, and their env vars point
#   at the customer's Secret instead. ALTER USER (password convergence)
#   renders only for existingSecret users.
# Part 2 — ordinary upgrades use a dedicated Job when users are declared.
#   Its name changes with the user list or the pod template.
# Part 3 — on in-place restore, the setup Job waits for the native restore
#   and applies the configured users itself.
# Part 4 — validation: colliding/duplicate usernames and self-referencing
#   existingSecret fail the render.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

PASS=0; FAIL=0
assert() { # <description> <command>
  if eval "$2"; then PASS=$((PASS + 1)); echo "  ok: $1"
  else FAIL=$((FAIL + 1)); echo "  FAIL: $1"; echo "    check: $2"; fi
}
count() { grep -c "$1" "$2" || true; }

# Render from a copy without venv/.git: helm loads every file in the chart
# directory, and a local venv makes each render take minutes.
CHART="$WORK_DIR/chart"
rsync -a --exclude venv --exclude .git --exclude .claude --exclude .agents "$REPO_ROOT/" "$CHART/"

GENERATED_USER='{"username":"importantuser","host":"%","privileges":[{"database":"*","table":"*","privileges":["ALL"],"withGrantOption":true}]}'
EXTERNAL_USER='{"username":"reportinguser","host":"%","existingSecret":{"name":"my-app-passwords","key":"reporting-password"},"privileges":[{"database":"helmtest","table":"*","privileges":["SELECT"]}]}'

render() { # <output-file> [helm --set flags...]
  local out=$1; shift
  helm template t "$CHART" --values "$CHART/values/minikube/small.yaml" "$@" \
    > "$out" 2> "$out.err" || { echo "helm template failed:"; tail -5 "$out.err"; exit 1; }
}

# Succeeds only when the render fails AND the failure comes from the
# mysql.users validation (not some unrelated render error)
render_fails() { # <users-json>
  local users=$1 err
  if err=$(helm template t "$CHART" --values "$CHART/values/minikube/small.yaml" \
      --set-json "mysql.users=$users" 2>&1 > /dev/null); then
    return 1
  fi
  grep -q "mysql.users:" <<< "$err"
}

mysql_manifest() { # <render-file> <template-filename>
  awk -v source="# Source: rondb/templates/mysqlds/$2" '$0 == source, /^---$/' "$1"
}

users_job_name() {
  local file="$WORK_DIR/$1.yaml" name
  name=$(mysql_manifest "$file" setup_users_job.yaml | sed -n 's/^  name: //p')
  if [[ ! $name =~ ^setup-mysql-users-1-[a-f0-9]{8}$ ]]; then
    echo "Expected one users Job at revision 1 in $file, got: $name" >&2
    return 1
  fi
  echo "$name"
}

job_name_changed() {
  local name
  name=$(users_job_name "$1") || return 1
  [[ "$name" != "$NAME_BASE" ]]
}

echo "=== install: generated + existingSecret users ==="
render "$WORK_DIR/install.yaml" --set-json "mysql.users=[$GENERATED_USER,$EXTERNAL_USER]"
mysql_manifest "$WORK_DIR/install.yaml" secrets.yaml > "$WORK_DIR/secret.yaml"
assert "generated Secret has a key for the generated user" '[[ $(count "^  importantuser:" $WORK_DIR/secret.yaml) == 1 ]]'
assert "generated Secret has no key for the existingSecret user" '[[ $(count "reportinguser" $WORK_DIR/secret.yaml) == 0 ]]'
assert "generated user env reads from the generated Secret" 'grep -A4 "name: MYSQL_IMPORTANTUSER_PASSWORD" $WORK_DIR/install.yaml | grep -q "key: importantuser"'
assert "existingSecret user env reads from the customer Secret" 'grep -A4 "name: MYSQL_REPORTINGUSER_PASSWORD" $WORK_DIR/install.yaml | grep -q "name: my-app-passwords"'
assert "existingSecret user env reads the customer key" 'grep -A4 "name: MYSQL_REPORTINGUSER_PASSWORD" $WORK_DIR/install.yaml | grep -q "key: reporting-password"'
assert "both users are created in the setup script" '[[ $(count "CREATE USER IF NOT EXISTS" $WORK_DIR/install.yaml) -ge 2 ]]'
assert "ALTER USER only for the existingSecret user" '[[ $(count "ALTER USER .reportinguser" $WORK_DIR/install.yaml) -ge 1 && $(count "ALTER USER .importantuser" $WORK_DIR/install.yaml) == 0 ]]'
assert "passwords are SQL-escaped before CREATE USER (both users)" '[[ $(count "MY_PW//" $WORK_DIR/install.yaml) -ge 4 ]]'
# NDB_STORED_USER is a dynamic privilege: granting it per database.table
# fails with ERROR 3619; it must always be granted ON *.*
assert "NDB_STORED_USER only ever granted ON *.*" '[[ $(count "GRANT NDB_STORED_USER" $WORK_DIR/install.yaml) == $(count "GRANT NDB_STORED_USER ON \*\.\* TO" $WORK_DIR/install.yaml) ]]'
assert "NDB_STORED_USER granted to both users" '[[ $(count "GRANT NDB_STORED_USER ON \*\.\* TO .importantuser" $WORK_DIR/install.yaml) -ge 1 && $(count "GRANT NDB_STORED_USER ON \*\.\* TO .reportinguser" $WORK_DIR/install.yaml) -ge 1 ]]'
assert "no users Job on install" '[[ $(count "name: setup-mysql-users" $WORK_DIR/install.yaml) == 0 ]]'
assert "install setup Job present on install" '[[ $(count "name: setup-mysqld-dont-remove" $WORK_DIR/install.yaml) -ge 1 ]]'

echo "=== upgrade: users Job renders, setup Job does not ==="
UPGRADE_FLAGS=(--set mode=upgrade --set-json "mysql.users=[$GENERATED_USER,$EXTERNAL_USER]")
render "$WORK_DIR/upgrade.yaml" "${UPGRADE_FLAGS[@]}"
assert "users Job renders on upgrade" '[[ $(count "name: setup-mysql-users-" $WORK_DIR/upgrade.yaml) == 1 ]]'
assert "install setup Job absent on upgrade" '[[ $(count "name: setup-mysqld-dont-remove" $WORK_DIR/upgrade.yaml) == 0 ]]'
mysql_manifest "$WORK_DIR/upgrade.yaml" setup_users_job.yaml > "$WORK_DIR/usersjob.yaml"
assert "users Job reads root password from generated Secret" 'grep -A4 "name: MYSQL_ROOT_PASSWORD" $WORK_DIR/usersjob.yaml | grep -q "key: root"'
assert "users Job reads existingSecret user from customer Secret" 'grep -A4 "name: MYSQL_REPORTINGUSER_PASSWORD" $WORK_DIR/usersjob.yaml | grep -q "name: my-app-passwords"'
assert "users Job creates users" '[[ $(count "CREATE USER IF NOT EXISTS" $WORK_DIR/usersjob.yaml) -ge 2 ]]'
assert "users Job SQL-escapes passwords" '[[ $(count "MY_PW//" $WORK_DIR/usersjob.yaml) -ge 4 ]]'
assert "users Job runs as wait-init-jobs-sa on upgrade" 'grep -q "serviceAccountName: wait-init-jobs-sa[[:space:]]*$" "$WORK_DIR/usersjob.yaml"'
assert "users Job has no restore wait on upgrade" '[[ $(count "name: wait-restore-backup" "$WORK_DIR/usersjob.yaml") == 0 ]]'

echo "=== upgrade: Argo CD renders at a fixed revision ==="
NAME_BASE=$(users_job_name upgrade)
JOB_FLAGS=("${UPGRADE_FLAGS[@]}" --show-only templates/mysqlds/setup_users_job.yaml)
render "$WORK_DIR/repeat.yaml" "${JOB_FLAGS[@]}"
assert "identical inputs keep the Job name" '[[ $(users_job_name repeat) == "$NAME_BASE" ]]'

render "$WORK_DIR/image.yaml" "${JOB_FLAGS[@]}" --set-string images.rondb.tag=26.02.16
assert "both containers use the overridden image" '[[ $(count "image: .*:26\.02\.16$" "$WORK_DIR/image.yaml") == 2 ]]'
assert "image change alone changes the Job name" 'job_name_changed image'

render "$WORK_DIR/wait.yaml" "${JOB_FLAGS[@]}" --set timeoutsMinutes.waitAllDatanodes=3
assert "wait init container receives the timeout in seconds" 'grep -A1 "name: WAIT_ALL_DATANODES_SECONDS" "$WORK_DIR/wait.yaml" | grep -q "value: \"180\""'
assert "init container change alone changes the Job name" 'job_name_changed wait'

render "$WORK_DIR/cpu.yaml" "${JOB_FLAGS[@]}" --set resources.limits.cpus.mysqlds=4
assert "users container receives the CPU limit" 'grep -A1 "limits:" "$WORK_DIR/cpu.yaml" | grep -q "cpu: 4$"'
assert "main container change alone changes the Job name" 'job_name_changed cpu'

render "$WORK_DIR/one-user.yaml" --set mode=upgrade --set-json "mysql.users=[$GENERATED_USER]"
assert "different user lists yield different Job names" 'job_name_changed one-user'

echo "=== upgrade: rotationId bump changes the Job name (Argo secret rotation) ==="
ROTATED_USER=${EXTERNAL_USER/'"key":"reporting-password"'/'"key":"reporting-password","rotationId":"r2"'}
render "$WORK_DIR/rot.yaml" --set mode=upgrade --set-json "mysql.users=[$GENERATED_USER,$ROTATED_USER]"
assert "rotationId alone yields a different Job name" 'job_name_changed rot'

echo "=== upgrade: no users -> no users Job ==="
render "$WORK_DIR/upgrade-nousers.yaml" --set mode=upgrade
assert "no users Job without mysql.users" '[[ $(count "name: setup-mysql-users" $WORK_DIR/upgrade-nousers.yaml) == 0 ]]'

echo "=== in-place restore: the setup Job applies mysql.users ==="
RESTORE_FLAGS=(--set-string restoreFromBackup.backupId=123
  --set restoreFromBackup.inPlace=true --set restoreFromBackup.forceDataClear=true
  --set restoreFromBackup.s3.bucketName=b --set restoreFromBackup.s3.endpoint=http://minio:9000
  --set restoreFromBackup.s3.provider=Minio --set restoreFromBackup.s3.region=r
  --set restoreFromBackup.s3.keyCredentialsSecret.name=c --set restoreFromBackup.s3.keyCredentialsSecret.key=k
  --set restoreFromBackup.s3.secretCredentialsSecret.name=c --set restoreFromBackup.s3.secretCredentialsSecret.key=s)
render "$WORK_DIR/restore.yaml" --set mode=upgrade --set-json "mysql.users=[$GENERATED_USER]" "${RESTORE_FLAGS[@]}"
mysql_manifest "$WORK_DIR/restore.yaml" setup_job.yaml > "$WORK_DIR/restore-setup.yaml"
mysql_manifest "$WORK_DIR/restore.yaml" setup_users_job.yaml > "$WORK_DIR/restore-users.yaml"
assert "no users Job on in-place restore" '[[ $(count "^kind: Job$" "$WORK_DIR/restore-users.yaml") == 0 ]]'
assert "one setup Job on in-place restore" '[[ $(count "^kind: Job$" "$WORK_DIR/restore-setup.yaml") == 1 ]]'
assert "setup Job name includes the backup ID" 'grep -q "^  name: setup-mysqld-dont-remove-123$" "$WORK_DIR/restore-setup.yaml"'
assert "setup Job creates the configured user" 'grep -q "CREATE USER IF NOT EXISTS .importantuser" "$WORK_DIR/restore-setup.yaml"'
assert "setup Job waits for the native restore" 'grep -q "name: wait-restore-backup$" "$WORK_DIR/restore-setup.yaml"'
assert "setup Job waits on the restore Job by name" 'grep -q "job/restore-native-backup-123" "$WORK_DIR/restore-setup.yaml"'
assert "setup Job runs as the restore-watcher SA" 'grep -q "serviceAccountName: restore-backup-watcher-sa[[:space:]]*$" "$WORK_DIR/restore-setup.yaml"'
assert "restore-watcher Role may read the restore Job" 'awk "/name: restore-backup-watcher$/,/^---/" $WORK_DIR/restore.yaml | grep -q "resourceNames: \[restore-native-backup-123\]"'

echo "=== validation failures ==="
assert "username 'root' is rejected" 'render_fails "[{\"username\":\"root\",\"host\":\"%\",\"privileges\":[{\"database\":\"*\",\"table\":\"*\",\"privileges\":[\"ALL\"]}]}]"'
assert "cluster user collision is rejected" 'render_fails "[{\"username\":\"helm\",\"host\":\"%\",\"privileges\":[{\"database\":\"*\",\"table\":\"*\",\"privileges\":[\"ALL\"]}]}]"'
assert "duplicate usernames are rejected" 'render_fails "[$GENERATED_USER,$GENERATED_USER]"'
assert "env var collision with built-in env is rejected (username cluster)" 'render_fails "[{\"username\":\"cluster\",\"host\":\"%\",\"privileges\":[{\"database\":\"*\",\"table\":\"*\",\"privileges\":[\"ALL\"]}]}]"'
assert "env var collision between users is rejected (my-user vs my_user)" 'render_fails "[{\"username\":\"my-user\",\"host\":\"%\",\"privileges\":[{\"database\":\"*\",\"table\":\"*\",\"privileges\":[\"ALL\"]}]},{\"username\":\"my_user\",\"host\":\"%\",\"privileges\":[{\"database\":\"*\",\"table\":\"*\",\"privileges\":[\"ALL\"]}]}]"'
assert "username producing an invalid env var name is rejected" 'render_fails "[{\"username\":\"a.b\",\"host\":\"%\",\"privileges\":[{\"database\":\"*\",\"table\":\"*\",\"privileges\":[\"ALL\"]}]}]"'
assert "quote in username is rejected" 'render_fails "[{\"username\":\"it'\''s\",\"host\":\"%\",\"privileges\":[{\"database\":\"*\",\"table\":\"*\",\"privileges\":[\"ALL\"]}]}]"'
assert "existingSecret pointing at credentialsSecretName is rejected" 'render_fails "[{\"username\":\"b\",\"host\":\"%\",\"existingSecret\":{\"name\":\"mysql-passwords\",\"key\":\"b\"},\"privileges\":[{\"database\":\"*\",\"table\":\"*\",\"privileges\":[\"ALL\"]}]}]"'

echo
echo "passed: $PASS, failed: $FAIL"
[[ $FAIL == 0 ]]
