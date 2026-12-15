#!/bin/bash

# Copyright (c) 2024-2026 Hopsworks AB. All rights reserved.

# Tests for the post-upgrade Job that adds the listed data files to ts_1
# (templates/mysqlds/tablespace_data_files_hook.yaml,
# files/scripts/tablespace_data_files.sh; RONDB-1175). Needs helm, bash and
# python3; no cluster.
#
# Part 1 — rendering: when the Job exists and what its script gets.
# Part 2 — behavior: runs the rendered script against fake mysqld, mysqladmin
#   and mysql, for file 0 of 2 GiB and the list [1,1].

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

HOOK=templates/mysqlds/tablespace_data_files_hook.yaml
render() { # <output-file> [helm args...]
  local out="$1"; shift
  helm template t "$CHART" \
    --values "$CHART/values/minikube/small.yaml" \
    --set rondbConfig.InitialTablespaceSizeGiB=2 \
    "$@" > "$out" 2> "$out.err" \
    || { echo "helm template failed:"; tail -5 "$out.err"; exit 1; }
}
has_hook() { grep -q "name: rondb-tablespace-data-files" "$1"; }
# job_doc <rendered-file>: the Job's own manifest, so that another Job cannot
# satisfy an assertion.
job_doc() {
  python3 -I -c 'import sys; print("".join(d for d in open(sys.argv[1]).read().split("\n---\n") if "kind: Job" in d and "  name: rondb-tablespace-data-files\n" in d))' "$1"
}

echo "Part 1 - rendering"

render "$WORK_DIR/hook.yaml" --set mode=upgrade \
  --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
job_doc "$WORK_DIR/hook.yaml" > "$WORK_DIR/job.yaml"
assert "upgrade with a list: the Job is a post-upgrade hook, weight 5" \
  'grep -q "\"helm.sh/hook\": *post-upgrade" "$WORK_DIR/job.yaml" && grep -q "\"helm.sh/hook-weight\": *\"5\"" "$WORK_DIR/job.yaml"'
assert "a successful Job is deleted, a failed one kept for its log" \
  'grep -q "hook-delete-policy\": *before-hook-creation,hook-succeeded" "$WORK_DIR/job.yaml"'
assert "the Job's pod may reach RonDB as the setup Jobs do" \
  'grep -q "rondbService: setup-mysqld" "$WORK_DIR/job.yaml"'

render "$WORK_DIR/empty.yaml" --set mode=upgrade
assert "upgrade without a list: no Job" '! has_hook "$WORK_DIR/empty.yaml"'
render "$WORK_DIR/install.yaml" --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]'
assert "install: no Job, the initial start creates the files" '! has_hook "$WORK_DIR/install.yaml"'
render "$WORK_DIR/inplace.yaml" --set mode=upgrade \
  --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]' \
  --set restoreFromBackup.inPlace=true --set-string restoreFromBackup.backupId=1 \
  --set restoreFromBackup.forceDataClear=true --set restoreFromBackup.s3.bucketName=b
assert "in-place restore: no Job, its initial start creates the files" '! has_hook "$WORK_DIR/inplace.yaml"'
render "$WORK_DIR/external.yaml" --set mode=upgrade \
  --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]' \
  --set-json 'global={"_hopsworks":{"externalServices":{"rondb":{"external":true}}}}'
assert "external RonDB: no Job" '! has_hook "$WORK_DIR/external.yaml"'

# config_hashes <rendered-file>: "<name> <configIniHash>" per StatefulSet and
# Deployment.
config_hashes() {
  python3 -I -c '
import re, sys
for doc in open(sys.argv[1]).read().split("\n---\n"):
    kind = re.search(r"^kind: (StatefulSet|Deployment)$", doc, re.M)
    name = re.search(r"^  name: (\S+)$", doc, re.M)
    config_hash = re.search(r"^ +configIniHash: (\S+)$", doc, re.M)
    if kind and name and config_hash:
        print(name.group(1), config_hash.group(1))
' "$1" | sort
}
config_hashes "$WORK_DIR/empty.yaml" > "$WORK_DIR/hashes_empty"
config_hashes "$WORK_DIR/hook.yaml" > "$WORK_DIR/hashes_list"
render "$WORK_DIR/file0.yaml" --set mode=upgrade --set rondbConfig.InitialTablespaceSizeGiB=3
config_hashes "$WORK_DIR/file0.yaml" > "$WORK_DIR/hashes_file0"
assert "without a list every pod has MGMd's configIniHash of the whole file: an upgrade to this chart restarts none" \
  'grep -q "^mgmds " "$WORK_DIR/hashes_empty" && grep -q "^node-group-0 " "$WORK_DIR/hashes_empty" && grep -q "^mysqlds " "$WORK_DIR/hashes_empty" \
   && [ "$(cut -d" " -f2 "$WORK_DIR/hashes_empty" | sort -u | wc -l)" -eq 1 ]'
assert "a list changes MGMd's configIniHash: MGMd restarts to serve it to a later initial start" \
  '[ "$(grep "^mgmds " "$WORK_DIR/hashes_list")" != "$(grep "^mgmds " "$WORK_DIR/hashes_empty")" ]'
assert "a list keeps the configIniHash of every other pod: no data node or MySQLd restarts" \
  'diff <(grep -v "^mgmds " "$WORK_DIR/hashes_empty") <(grep -v "^mgmds " "$WORK_DIR/hashes_list")'
assert "another size of file 0 changes the configIniHash of every pod" \
  '! grep -qxFf "$WORK_DIR/hashes_empty" "$WORK_DIR/hashes_file0"'

# extract_script <rendered-file>: the add-data-files container's script.
extract_script() {
  awk '
    /^      - name: add-data-files/ {inc=1; next}
    inc && /^        - \|/ {inscript=1; next}
    inscript && (/^          / || /^ *$/) {print substr($0, 11); next}
    inscript {exit}
  ' "$1"
}
extract_script "$WORK_DIR/hook.yaml" > "$WORK_DIR/hook.sh"
assert "script extracted and valid bash" 'bash -n "$WORK_DIR/hook.sh"'
assert "script gets the rendered InitialTablespace value" \
  'grep -qx "DIRECTIVE='"'"'name=ts_1;extent_size=1M;ts_1_data_file_0.dat:2G;ts_1_data_file_1.dat:1G;ts_1_data_file_2.dat:1G'"'"'" "$WORK_DIR/hook.sh"'
assert "script waits timeoutsMinutes.tablespaceDataFiles (120 min)" 'grep -qx "WAIT_SECONDS=7200" "$WORK_DIR/hook.sh"'
render "$WORK_DIR/hook_absent.yaml" --set mode=upgrade \
  --set-json 'rondbConfig.InitialTablespaceAdditionalDataFilesGiB=[1,1]' --set timeoutsMinutes.tablespaceDataFiles=null
extract_script "$WORK_DIR/hook_absent.yaml" > "$WORK_DIR/hook_absent.sh"
assert "timeoutsMinutes.tablespaceDataFiles absent (--reuse-values from an older chart): 120 min" \
  'grep -qx "WAIT_SECONDS=7200" "$WORK_DIR/hook_absent.sh"'

echo "Part 2 - behavior against fake MySQL tools"

DATA="$WORK_DIR/data"
FAKE="$WORK_DIR/fake"
mkdir -p "$WORK_DIR/bin" "$DATA/mysql"
: > "$DATA/my-raw.cnf"
# Paths under the data dir, and a short wait limit for the timeout cases.
sed -e "s#/srv/hops/mysql-cluster#$DATA#g" -e "s/^WAIT_SECONDS=.*/WAIT_SECONDS=\${TEST_WAIT_SECONDS:-60}/" \
  "$WORK_DIR/hook.sh" > "$WORK_DIR/run.sh"

REAL_SLEEP=$(command -v sleep)
printf '#!/bin/bash\nexec %s 0.02\n' "$REAL_SLEEP" > "$WORK_DIR/bin/sleep"
printf '#!/bin/bash\nexit 0\n' > "$WORK_DIR/bin/mysqld"
printf '#!/bin/bash\nexit 0\n' > "$WORK_DIR/bin/mysqladmin"
# sed -i edits my.cnf for the real mysqld only; GNU and BSD sed differ there.
printf '#!/bin/bash\n[ "$1" = -i ] && exit 0\nexec %s "$@"\n' "$(command -v sed)" > "$WORK_DIR/bin/sed"

# The fake mysql answers the script's queries from files in $FAKE:
#   inventory    "<FILE_NAME>\t<bytes>" lines, as INFORMATION_SCHEMA.FILES
#   login_fails  failed logins before root gets in ("always": never)
#   alter_711, alter_157, alter_temporary
#                ALTERs refused with that error before one succeeds, as while
#                a data node restarts or is down
#   alter_error  an ALTER refused with this NDB error
#   alter_lost   1: the first ALTER adds the file but reports a lost connection
#   inventory_down, inventory_null
#                the first N inventory reads fail as in a cluster outage, or
#                return NULL sizes
#   inventory_empty, inventory_empty_added
#                the first N inventory reads, or the first N after an ALTER,
#                list no file, as RonDB 26.02.16 does while no data node answers
cat > "$WORK_DIR/fake_mysql.py" <<'FAKE'
import os, re, sys
fake = os.environ["FAKE"]
def read(name, default=""):
    try:
        return open(os.path.join(fake, name)).read()
    except FileNotFoundError:
        return default
def write(name, text):
    open(os.path.join(fake, name), "w").write(text)
def take(name):
    """True while the counter file holds a positive number; counts it down."""
    left = int(read(name, "0"))
    if left > 0:
        write(name, str(left - 1))
    return left > 0
sql = sys.argv[sys.argv.index("-e") + 1] if "-e" in sys.argv else sys.stdin.read()
if sql == "SELECT 1":
    fails = read("login_fails", "0").strip()
    if fails == "always" or int(fails) > 0:
        if fails != "always":
            write("login_fails", str(int(fails) - 1))
        sys.stderr.write("ERROR 1045 (28000): Access denied for user 'root'@'localhost'\n")
        sys.exit(1)
    print(1)
elif "INFORMATION_SCHEMA.FILES" in sql:
    if take("inventory_down"):
        sys.stderr.write("ERROR 1296 (HY000) at line 1: Got error 4009 'Cluster Failure' from NDBCLUSTER\n")
        sys.exit(1)
    if take("inventory_empty") or (read("alters.log") and take("inventory_empty_added")):
        sys.exit(0)
    if take("inventory_null"):
        for line in read("inventory").splitlines():
            print(line.split("\t")[0] + "\tNULL")
    else:
        sys.stdout.write(read("inventory"))
elif sql.startswith("ALTER TABLESPACE"):
    # As the real client with --force and the statements on stdin: the error
    # on stderr, SHOW WARNINGS on stdout, exit status 0 (that of SHOW WARNINGS).
    name, gib = re.search(r"ADD DATAFILE '([^']+)' INITIAL_SIZE (\d+)G", sql).groups()
    with open(os.path.join(fake, "alters.log"), "a") as f:
        f.write(f"{name} {gib}\n")
    if take("alter_711"):
        sys.stderr.write("ERROR 1205 (HY000) at line 1: Lock wait timeout exceeded; try restarting transaction\n")
        print("Warning\t1296\tGot error 711 'System busy with node restart, schema operations not allowed' from NDB")
        print("Error\t1205\tLock wait timeout exceeded; try restarting transaction")
        sys.exit(0)
    if take("alter_157"):
        sys.stderr.write("ERROR 1030 (HY000) at line 1: Got error 157 - 'Could not connect to storage engine' from storage engine\n")
        print("Warning\t1296\tGot error 4009 'No data node(s) available, check Cluster state' from NDB")
        print("Warning\t1296\tCould not acquire global schema lock")
        print("Error\t1030\tGot error 157 - 'Could not connect to storage engine' from storage engine")
        sys.exit(0)
    if take("alter_temporary"):
        sys.stderr.write("ERROR 1533 (HY000) at line 1: Failed to alter: CREATE DATAFILE FAILED\n")
        print("Warning\t1297\tGot temporary error 286 'Node failure caused abort of transaction' from NDB")
        print("Error\t1533\tFailed to alter: CREATE DATAFILE FAILED")
        sys.exit(0)
    if read("alter_error"):
        sys.stderr.write("ERROR 1533 (HY000) at line 1: Failed to alter: CREATE DATAFILE FAILED\n")
        print(f"Warning\t1296\tGot error {read('alter_error').strip()} from NDB")
        print("Error\t1533\tFailed to alter: CREATE DATAFILE FAILED")
        sys.exit(0)
    write("inventory", read("inventory") + f"./{name}\t{int(gib) * 1073741824}\n")
    if read("alter_lost") == "1":
        write("alter_lost", "0")
        sys.stderr.write("ERROR 2013 (HY000) at line 1: Lost connection to MySQL server during query\n")
        sys.exit(1)
else:
    sys.stderr.write(f"fake mysql: unexpected SQL: {sql}\n")
    sys.exit(2)
FAKE
printf '#!/bin/bash\nexec python3 -I %q "$@"\n' "$WORK_DIR/fake_mysql.py" > "$WORK_DIR/bin/mysql"
chmod +x "$WORK_DIR"/bin/*

G=1073741824
# run_case <inventory lines> [file=content ...]: runs the script with a fresh
# $FAKE; exit status in RC, output in $WORK_DIR/out.log.
run_case() {
  rm -rf "$FAKE"; mkdir -p "$FAKE"
  printf '%b' "$1" > "$FAKE/inventory"; shift
  : > "$FAKE/alters.log"
  local kv
  for kv in "$@"; do printf '%s' "${kv#*=}" > "$FAKE/${kv%%=*}"; done
  RC=0
  env PATH="$WORK_DIR/bin:$PATH" FAKE="$FAKE" RONDB_DATA_DIR="$DATA" MYSQL_ROOT_PASSWORD=secret \
      TEST_WAIT_SECONDS="${TEST_WAIT_SECONDS:-60}" \
      bash "$WORK_DIR/run.sh" > "$WORK_DIR/out.log" 2>&1 || RC=$?
}
alters() { tr '\n' ' ' < "$FAKE/alters.log" | sed 's/ $//'; }
output_has() { grep -qF -- "$1" "$WORK_DIR/out.log"; }

FILE0="./ts_1_data_file_0.dat\t$((2 * G))\n"
FILE1="./ts_1_data_file_1.dat\t$G\n"
FILE2="./ts_1_data_file_2.dat\t$G\n"

run_case "$FILE0$FILE1$FILE2"
assert "every listed file exists: nothing added, success" \
  '[ "$RC" -eq 0 ] && [ -z "$(alters)" ] && output_has "nothing to add"'

run_case "$FILE0"
assert "two files missing: both added in order" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1 ts_1_data_file_2.dat 1" ] && output_has "Added ts_1_data_file_2.dat"'

run_case "$FILE0$FILE1"
assert "a rerun after one file: adds only the rest" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_2.dat 1" ]'

run_case "./ts_1_data_file_0.dat\t$((3 * G))\n"
assert "file 0 larger than the values say: refused with its real size, nothing added" \
  '[ "$RC" -eq 1 ] && [ -z "$(alters)" ] && output_has "holds 3 GiB" && output_has "set rondbConfig.InitialTablespaceSizeGiB to 3"'

run_case "$FILE0./ts_1_data_file_1.dat\t$((2 * G))\n"
assert "a listed file of another size in whole GiB: refused with the entry to set, nothing added" \
  '[ "$RC" -eq 1 ] && [ -z "$(alters)" ] && output_has "cannot be resized" \
   && output_has "set entry 1 of rondbConfig.InitialTablespaceAdditionalDataFilesGiB to 2"'

WAY_OUT="empty rondbConfig.InitialTablespaceAdditionalDataFilesGiB instead, then upgrades succeed again and ts_1 keeps every file"
run_case "$FILE0$FILE1./ts_1_data_file_2.dat\t$((G + 1048576))\n"
assert "a listed file whose size is not whole GiB: refused with the DROP DATAFILE statement and the way out, nothing added" \
  '[ "$RC" -eq 1 ] && [ -z "$(alters)" ] && output_has "ts_1_data_file_2.dat holds $((G + 1048576)) bytes, not a whole number of GiB" \
   && output_has "ALTER TABLESPACE ts_1 DROP DATAFILE '"'"'ts_1_data_file_2.dat'"'"'" && output_has "$WAY_OUT" \
   && output_has "a restore into a new cluster whose ts_1_data_file_0.dat is at least as large as all the files together"'

run_case "$FILE0$FILE2"
assert "a later file without an earlier one: the earlier one added" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1" ]'

run_case "$FILE0./extra.dat\t$G\n"
assert "a file the list does not name: refused with the DROP DATAFILE statement and the way out, nothing added" \
  '[ "$RC" -eq 1 ] && [ -z "$(alters)" ] && output_has "ts_1 has extra.dat" \
   && output_has "ALTER TABLESPACE ts_1 DROP DATAFILE '"'"'extra.dat'"'"'" && output_has "$WAY_OUT"'

run_case "$FILE0$FILE1$FILE2./ts_1_data_file_3.dat\t$G\n"
assert "a file beyond the list with the chart's naming: refused" \
  '[ "$RC" -eq 1 ] && output_has "ts_1 has ts_1_data_file_3.dat"'

run_case "$FILE0./other/ts_1_data_file_1.dat\t$G\n"
assert "a listed file name in another directory: refused as a file the list does not name" \
  '[ "$RC" -eq 1 ] && [ -z "$(alters)" ] && output_has "ts_1 has other/ts_1_data_file_1.dat"'

run_case "$FILE1"
assert "ts_1 without file 0: refused" \
  '[ "$RC" -eq 1 ] && [ -z "$(alters)" ] && output_has "ts_1 has no ts_1_data_file_0.dat"'

run_case "$FILE0" inventory_empty=2
assert "inventory lists no file while no data node answers: retried, then files added" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1 ts_1_data_file_2.dat 1" ] && output_has "retrying: ts_1 lists no data file"'

run_case "$FILE0" inventory_empty_added=2
assert "inventory lists no file after an add: retried, the add not repeated or failed" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1 ts_1_data_file_2.dat 1" ] && output_has "retrying: ts_1 lists no data file"'

TEST_WAIT_SECONDS=2 run_case ""
assert "inventory lists no file until the deadline: fails, nothing added" \
  '[ "$RC" -eq 1 ] && [ -z "$(alters)" ] && output_has "cannot read the ts_1 data files: ts_1 lists no data file"'

run_case "$FILE0" alter_711=2
assert "ALTER refused during a node restart (711): retried, then added" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1 ts_1_data_file_1.dat 1 ts_1_data_file_1.dat 1 ts_1_data_file_2.dat 1" ]'

run_case "$FILE0" alter_157=2
assert "ALTER while no data node answers (157): retried, then added" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1 ts_1_data_file_1.dat 1 ts_1_data_file_1.dat 1 ts_1_data_file_2.dat 1" ] && output_has "A data node is restarting (error 157)"'

run_case "$FILE0" alter_temporary=1
assert "ALTER refused with an NDB temporary error: retried, then added" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1 ts_1_data_file_1.dat 1 ts_1_data_file_2.dat 1" ]'

TEST_WAIT_SECONDS=2 run_case "$FILE0" alter_157=100000
assert "ALTER refused until the deadline: fails with the NDB error, nothing added" \
  '[ "$RC" -eq 1 ] && output_has "adding ts_1_data_file_1.dat failed" && output_has "error 157" && ! output_has "Added"'

run_case "$FILE0" "alter_error=1515 'Out of DiskPageBufferMemory'"
assert "ALTER refused for another reason: fails with the NDB error and the verified files" \
  '[ "$RC" -eq 1 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1" ] && output_has "Out of DiskPageBufferMemory" && output_has "ts_1_data_file_0.dat: $((2 * G)) bytes"'

run_case "$FILE0" "alter_error=1509 'File system error, check if path,permissions etc'"
assert "ALTER refused with a file system error (1509): points at the data node logs" \
  '[ "$RC" -eq 1 ] && output_has "error 1509" && output_has "its log names the cause"'

run_case "$FILE0" alter_lost=1
assert "ALTER outcome unknown (lost connection) but the file exists: counted as added" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1 ts_1_data_file_2.dat 1" ]'

run_case "$FILE0" inventory_down=2
assert "inventory read during a cluster outage: retried, then files added" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_1.dat 1 ts_1_data_file_2.dat 1" ] && output_has "Cluster Failure"'

run_case "$FILE0$FILE1" inventory_null=1
assert "inventory with NULL sizes: retried, not taken for a wrong size" \
  '[ "$RC" -eq 0 ] && [ "$(alters)" = "ts_1_data_file_2.dat 1" ] && output_has "has no size (NULL)"'

TEST_WAIT_SECONDS=2 run_case "$FILE0" inventory_down=100000
assert "inventory unreadable until the deadline: fails with the MySQL error, nothing added" \
  '[ "$RC" -eq 1 ] && [ -z "$(alters)" ] && output_has "cannot read the ts_1 data files: ERROR 1296"'

run_case "$FILE0" login_fails=3
assert "root logs in after a few attempts: files added" '[ "$RC" -eq 0 ] && [ -n "$(alters)" ]'

TEST_WAIT_SECONDS=2 run_case "$FILE0" login_fails=always
assert "root never logs in: fails pointing at the MySQLd log, nothing added" \
  '[ "$RC" -eq 1 ] && [ -z "$(alters)" ] && output_has "root could not log in"'

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
