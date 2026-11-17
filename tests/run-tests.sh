#!/usr/bin/env bash
# End-to-end tests for toolbox-distcc.
#
# Runs a hub plus two simulated slaves on localhost using tests/fake-socat.py,
# so it works on any machine (no toolbox, no socat, no second computer).
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/td-test.XXXXXX")
PASS=0
FAIL=0
PIDS=()

cleanup() {
    local p
    for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done
    pkill -f "fake-socat.py" 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

export TD_NO_TOOLBOX=1
export TD_SOCAT=$ROOT/tests/fake-socat.py
export TD_CONFIG_DIR=$TMP/config
export TD_PORT=47824
export TD_DISCOVER_PORT=47823
export TD_STATE=$TMP/master-state
export TD_HUB_DIR=$TMP/master-state/hub
export TD_HUB_PIDFILE=$TMP/master-state/hub.pid

mkdir -p "$TD_CONFIG_DIR"
openssl rand -hex 32 > "$TD_CONFIG_DIR/secret"
chmod +x "$ROOT/tests/fake-socat.py"
HOST=$(hostname | cut -d. -f1)

echo "== starting hub"
"$ROOT/master.sh" serve > "$TMP/hub.log" 2>&1 &
PIDS+=($!)
sleep 1

echo "== starting two slaves"
for n in 1 2; do
    TD_STATE=$TMP/slave$n-state \
    TD_PIDFILE=$TMP/slave$n-state/slave.pid \
    TD_WORKDIR=$TMP/slave$n-jobs \
    TD_SLOTS=$((n * 2)) \
    TD_MASTER=127.0.0.1 \
        "$ROOT/slave.sh" > "$TMP/slave$n.log" 2>&1 &
    PIDS+=($!)
done
sleep 2

echo "== status"
"$ROOT/master.sh" status > "$TMP/status.out" 2>&1
check "two slaves registered" '[ "$(grep -c "^$HOST" "$TMP/status.out")" -eq 2 ]'

echo "== run on all slaves"
"$ROOT/master.sh" run --wait 5 -- 'echo hello-{host} slots={slots} total={total_slots}' \
    > "$TMP/run.out" 2>&1
check "run exit code 0" '[ $? -eq 0 ]'
check "both slaves answered" '[ "$(grep -c "hello-" "$TMP/run.out")" -eq 2 ]'
check "slots expanded" 'grep -q "slots=2" "$TMP/run.out" && grep -q "slots=4" "$TMP/run.out"'
check "total slots expanded" 'grep -q "total=6" "$TMP/run.out"'

echo "== exit code propagation"
"$ROOT/master.sh" run --wait 5 -- 'echo about-to-fail; exit 7' > "$TMP/fail.out" 2>&1
check "master reports failure" '[ $? -ne 0 ]'
check "slave exit code visible" 'grep -q "exit=7" "$TMP/fail.out"'

echo "== sync + run in the mirrored tree"
mkdir -p "$TMP/work/sub"
echo "marker-content" > "$TMP/work/sub/marker.txt"
"$ROOT/master.sh" run --wait 5 --sync "$TMP/work" -- 'cat sub/marker.txt; pwd' \
    > "$TMP/sync.out" 2>&1
check "sync run exit 0" '[ $? -eq 0 ]'
check "file present on both slaves" '[ "$(grep -c "marker-content" "$TMP/sync.out")" -eq 2 ]'
check "ran inside the mirrored dir" 'grep -q "slave1-jobs" "$TMP/sync.out" && grep -q "slave2-jobs" "$TMP/sync.out"'

echo "== second sync is a no-op (hash match)"
"$ROOT/master.sh" run --wait 5 --sync "$TMP/work" -- 'echo again' > "$TMP/sync2.out" 2>&1
check "second sync ok" '[ $? -eq 0 ]'

echo "== wrong secret is rejected"
TD_STATE=$TMP/bad-state TD_PIDFILE=$TMP/bad-state/slave.pid \
TD_WORKDIR=$TMP/bad-jobs TD_MASTER=127.0.0.1 TD_SECRET=deadbeef \
    "$ROOT/slave.sh" > "$TMP/bad.log" 2>&1 &
PIDS+=($!)
sleep 2
check "bad slave rejected" 'grep -q "rejected" "$TMP/bad.log"'
"$ROOT/master.sh" status > "$TMP/status2.out" 2>&1
check "still only two slaves" '[ "$(grep -c "^$HOST" "$TMP/status2.out")" -eq 2 ]'

echo "== local execution"
"$ROOT/master.sh" run --wait 5 --local -- 'echo local-{host}' > "$TMP/local.out" 2>&1
check "local ran" 'grep -q "local-localhost" "$TMP/local.out"'

echo "== cpu cap"
TD_NO_TOOLBOX=1 TD_STATE=$TMP/cpu-state TD_PIDFILE=$TMP/cpu-state/slave.pid \
    "$ROOT/slave.sh" 50 --status > "$TMP/cpu.out" 2>&1
check "cpu percent parsed" 'grep -q "cpu=50%" "$TMP/cpu.out"'
EXPECT_SLOTS=$(( $(nproc) * 50 / 100 )); [ "$EXPECT_SLOTS" -lt 1 ] && EXPECT_SLOTS=1
check "slots follow the cap" "grep -q 'slots=$EXPECT_SLOTS ' '$TMP/cpu.out'"
"$ROOT/master.sh" 50 run --wait 5 --local -- 'echo cpu-limited-ok' > "$TMP/cpu2.out" 2>&1
check "cpu-limited job runs" 'grep -q "cpu-limited-ok" "$TMP/cpu2.out"'
check "bad cpu percent rejected" '! "$ROOT/slave.sh" 150 --status >/dev/null 2>&1'

echo "== automatic enrollment (no secret on the slave)"
TD_CONFIG_DIR=$TMP/enroll-config TD_STATE=$TMP/enroll-state \
TD_PIDFILE=$TMP/enroll-state/slave.pid TD_WORKDIR=$TMP/enroll-jobs \
TD_MASTER=127.0.0.1 "$ROOT/slave.sh" > "$TMP/enroll.log" 2>&1 &
PIDS+=($!)
sleep 2
check "slave enrolled itself" 'grep -q "saved the master secret" "$TMP/enroll.log"'
check "secret file written" '[ -s "$TMP/enroll-config/secret" ]'
"$ROOT/master.sh" status > "$TMP/status3.out" 2>&1
check "enrolled slave registered" '[ "$(grep -c "^$HOST" "$TMP/status3.out")" -eq 3 ]'

echo
printf 'passed: %d  failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
