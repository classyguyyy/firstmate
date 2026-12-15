#!/usr/bin/env bash
# Evidence driver: drive the real bin/fm-wake-drain.sh CLI against disposable
# firstmate homes to prove the stale-row reconciliation contract from the user
# intent: a stale row is reconciled against its steering-inbox record at
# presentation time, a still-pending instruction is never annotated resolved,
# and a home path containing spaces does not change the verdict.
#
# Every fixture lives under a throwaway lab in $TMPDIR and is removed on exit.
# Nothing here writes to the operator's real home, fleet state, or checkout.
set -u

REPO=${REPO:?set REPO to the worktree under test}
OUT=${OUT:?set OUT to the evidence output directory}
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
NON_GIT="$LAB/non-git-root"   # keeps fm-guard's worktree-tangle banner inert
mkdir -p "$NON_GIT"
FAILS=0

cleanup() { rm -rf "$LAB"; }
trap cleanup EXIT

say() { printf '\n===== %s\n' "$*"; }
check() {  # <description> <command...>
  local desc=$1; shift
  if "$@"; then printf 'PASS  %s\n' "$desc"; else printf 'FAIL  %s\n' "$desc"; FAILS=$((FAILS + 1)); fi
}
check_not() {  # <description> <command...>
  local desc=$1; shift
  if "$@"; then printf 'FAIL  %s\n' "$desc"; FAILS=$((FAILS + 1)); else printf 'PASS  %s\n' "$desc"; fi
}

# queue_row <home> <kind> <key> <payload>: append through the production library.
queue_row() {
  FM_HOME="$1" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append "$2" "$3" "$4"' \
    _ "$REPO" "$2" "$3" "$4"
}

# drain <home> <outfile> <errfile>: run the real drain CLI as an end user would.
drain() {
  env -u FM_STATE_OVERRIDE -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS \
    FM_HOME="$1" FM_ROOT_OVERRIDE="$NON_GIT" "$REPO/bin/fm-wake-drain.sh" \
    > "$2" 2> "$3"
}

# ack_row <home> <errfile>: acknowledge through the boundary the drain printed.
ack_row() {
  local seq gen
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$2")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$2")
  [ -n "$seq" ] && [ -n "$gen" ] || return 1
  env -u FM_STATE_OVERRIDE FM_HOME="$1" FM_ROOT_OVERRIDE="$NON_GIT" \
    "$REPO/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen"
}

# ---------------------------------------------------------------------------
say "S1  a stale row naming a STILL PENDING record is presented unchanged"
home="$LAB/s1"; state="$home/state"; inbox="$state/t1.inbox"
mkdir -p "$inbox/handled"
printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$inbox/002.msg"
queue_row "$home" stale 'sess:fm-t1' \
  "stale: sess:fm-t1 (unread firstmate instruction: stuck-busy after 2 consecutive busy-deferred due doorbells; $inbox/002.msg stays unhandled and no doorbell was typed; inspect the worker)"
drain "$home" "$OUT/s1.out" "$OUT/s1.err"
cat "$OUT/s1.out"
check  "row is presented with its unhandled payload" grep -qF "$inbox/002.msg stays unhandled" "$OUT/s1.out"
check_not "no resolved annotation on a still-pending instruction" grep -qF 'resolved:' "$OUT/s1.out"
check "the record still exists in the inbox" test -e "$inbox/002.msg"

# ---------------------------------------------------------------------------
say "S2  a stale row whose record was ACKNOWLEDGED is annotated at presentation and stays acknowledgeable"
mv "$inbox/002.msg" "$inbox/handled/"
drain "$home" "$OUT/s2.out" "$OUT/s2.err"
cat "$OUT/s2.out"; cat "$OUT/s2.err"
check "row is annotated with the acknowledged verdict" \
  grep -qF '[resolved: 002.msg was acknowledged before this row was read]' "$OUT/s2.out"
check "the annotated row is NOT dropped from the durable queue" test -s "$state/.wake-queue"
ack_row "$home" "$OUT/s2.err"
check "acknowledging through the annotated row consumes it" test ! -s "$state/.wake-queue"

# ---------------------------------------------------------------------------
say "S3  a stale row whose inbox directory is gone is annotated as a cleaned-up lane"
home="$LAB/s3"; state="$home/state"; inbox="$state/gone.inbox"
mkdir -p "$inbox"
: > "$inbox/003.msg"
queue_row "$home" stale 'sess:fm-gone' \
  "stale: sess:fm-gone (unread firstmate instruction: $inbox/003.msg stays unhandled after 2 doorbell delivery attempts with an idle pane; inspect the worker)"
rm -rf "$inbox"
drain "$home" "$OUT/s3.out" "$OUT/s3.err"
cat "$OUT/s3.out"
check "row is annotated as a cleaned-up lane" \
  grep -qF '[resolved: 003.msg and its inbox are gone - the lane was cleaned up]' "$OUT/s3.out"
check "the cleaned-up lane's row stays durable" test -s "$state/.wake-queue"

# ---------------------------------------------------------------------------
say "S4  a home directory path containing spaces: pending stays pending, acknowledged reconciles"
home="$LAB/my home dir"; state="$home/state"; inbox="$state/t1.inbox"
mkdir -p "$inbox/handled"
printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$inbox/002.msg"
queue_row "$home" stale 'sess:fm-t1' \
  "stale: sess:fm-t1 (unread firstmate instruction: $inbox/002.msg stays unhandled after 2 doorbell delivery attempts with an idle pane; inspect the worker)"
drain "$home" "$OUT/s4-pending.out" "$OUT/s4-pending.err"
cat "$OUT/s4-pending.out"
check      "spaced home: the still-pending record's row is presented" \
  grep -qF "$inbox/002.msg stays unhandled" "$OUT/s4-pending.out"
check_not  "spaced home: a still-pending instruction is never annotated resolved" \
  grep -qF 'resolved:' "$OUT/s4-pending.out"
mv "$inbox/002.msg" "$inbox/handled/"
drain "$home" "$OUT/s4-acked.out" "$OUT/s4-acked.err"
cat "$OUT/s4-acked.out"
check "spaced home: the acknowledged record's row is annotated resolved" \
  grep -qF '[resolved: 002.msg was acknowledged before this row was read]' "$OUT/s4-acked.out"

# Independent oracle for S4: the pre-fix drain (commit 7fea0b44^, whole-path
# regex) run on the identical spaced-home fixture must produce the forbidden
# verdict. This is the reported failure reproduced against the real CLI.
say "S4b oracle: the pre-fix drain on the same spaced-home fixture"
PRE="$LAB/prefix-bin"
cp -a "$REPO/bin" "$PRE"
(cd "$REPO" && git show 7fea0b44^:bin/fm-wake-drain.sh) > "$PRE/fm-wake-drain.sh"
chmod +x "$PRE/fm-wake-drain.sh"
home="$LAB/my home dir2"; state="$home/state"; inbox="$state/t1.inbox"
mkdir -p "$inbox/handled"
printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$inbox/002.msg"
queue_row "$home" stale 'sess:fm-t1' \
  "stale: sess:fm-t1 (unread firstmate instruction: $inbox/002.msg stays unhandled after 2 doorbell delivery attempts with an idle pane; inspect the worker)"
env -u FM_STATE_OVERRIDE FM_HOME="$home" FM_ROOT_OVERRIDE="$NON_GIT" \
  "$PRE/fm-wake-drain.sh" > "$OUT/s4b-prefix.out" 2> "$OUT/s4b-prefix.err"
cat "$OUT/s4b-prefix.out"
check "pre-fix drain wrongly reports the pending instruction as resolved" \
  grep -qF 'resolved:' "$OUT/s4b-prefix.out"

# ---------------------------------------------------------------------------
say "S5  rows that name the inbox directory before the record are reconciled too"
home="$LAB/s5"; state="$home/state"; inbox="$state/t1.inbox"
mkdir -p "$inbox/handled"
printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$inbox/002.msg"
key=0
while IFS= read -r shape; do
  key=$((key + 1))
  queue_row "$home" stale "sess:fm-first-$key" "stale: sess:fm-first-$key ($shape)"
done <<EOF
steering-inbox busy bookkeeping unwritable: $inbox/.busy-state cannot be written while $inbox/002.msg stays unhandled; inspect the inbox directory
steering-inbox ladder bookkeeping unwritable: $inbox/.ring-state cannot be written while $inbox/002.msg stays unhandled; the doorbell cannot advance toward escalation - inspect the inbox directory
steering-inbox retry mark unremovable: $inbox/.retry-ring cannot be removed, so $inbox/002.msg would ring on every poll - inspect the inbox directory
EOF
drain "$home" "$OUT/s5-pending.out" "$OUT/s5-pending.err"
cat "$OUT/s5-pending.out"
check_not "inbox-first rows: no resolved annotation while the record is pending" \
  grep -qF 'resolved:' "$OUT/s5-pending.out"
mv "$inbox/002.msg" "$inbox/handled/"
drain "$home" "$OUT/s5-acked.out" "$OUT/s5-acked.err"
cat "$OUT/s5-acked.out"
check "inbox-first rows: all three shapes reconcile once acknowledged" \
  test "$(grep -cF '[resolved: 002.msg was acknowledged before this row was read]' "$OUT/s5-acked.out")" -eq 3

# ---------------------------------------------------------------------------
say "S6  adversarial: an inbox that lost search permission is not evidence of removal"
# Search permission only constrains an unprivileged process, so this scenario
# runs the real drain as uid 65534 (nobody) against a world-readable copy of bin/.
home="$LAB/s6"; state="$home/state"; inbox="$state/t1.inbox"
mkdir -p "$inbox/handled"
printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$inbox/002.msg"
queue_row "$home" stale 'sess:fm-t1' \
  "stale: sess:fm-t1 (unread firstmate instruction: $inbox/002.msg stays unhandled after 2 doorbell delivery attempts with an idle pane; inspect the worker)"
UNPRIV_BIN="$LAB/unpriv-bin"
cp -a "$REPO/bin" "$UNPRIV_BIN"
chmod -R a+rX "$UNPRIV_BIN"
mkdir -p "$home/unpriv-home"
chmod a+x "$LAB" "$home"; chmod -R a+rwX "$state"; chmod a+rwx "$home/unpriv-home"
if command -v setpriv >/dev/null 2>&1 \
  && setpriv --reuid=65534 --regid=65534 --clear-groups id -u >/dev/null 2>&1; then
  run_unpriv() {
    setpriv --reuid=65534 --regid=65534 --clear-groups \
      env -u FM_STATE_OVERRIDE HOME="$home/unpriv-home" FM_HOME="$home" \
      FM_ROOT_OVERRIDE="$NON_GIT" "$UNPRIV_BIN/fm-wake-drain.sh" > "$1" 2> "$2"
  }
  chmod 000 "$inbox"
  run_unpriv "$OUT/s6-unsearchable.out" "$OUT/s6-unsearchable.err"
  rc=$?
  chmod 755 "$inbox"
  cat "$OUT/s6-unsearchable.out"; cat "$OUT/s6-unsearchable.err"
  check "unprivileged drain exits cleanly on an unsearchable inbox" test "$rc" -eq 0
  check "the row is still presented" grep -qF "$inbox/002.msg stays unhandled" "$OUT/s6-unsearchable.out"
  check_not "a failed directory search is NOT reported as a confirmed removal" \
    grep -qF 'resolved:' "$OUT/s6-unsearchable.out"
  check "the still-pending record survives" test -e "$inbox/002.msg"
  mv "$inbox/002.msg" "$inbox/handled/"
  run_unpriv "$OUT/s6-recovered.out" "$OUT/s6-recovered.err"
  cat "$OUT/s6-recovered.out"
  check "the same row reconciles once the inbox is searchable again" \
    grep -qF '[resolved: 002.msg was acknowledged before this row was read]' "$OUT/s6-recovered.out"
else
  printf 'SKIP  no unprivileged identity available on this host\n'
fi

# ---------------------------------------------------------------------------
say "S7  rows naming no inbox record are presented unchanged"
home="$LAB/s7"; state="$home/state"
mkdir -p "$state"
queue_row "$home" signal 'task.status' 'signal: task fm-t9 moved to working'
drain "$home" "$OUT/s7.out" "$OUT/s7.err"
cat "$OUT/s7.out"
check "a non-stale row is presented verbatim with no reconciliation" \
  grep -qxF "signal: task fm-t9 moved to working" <(awk -F '\t' '{print $5}' "$OUT/s7.out")
check_not "a non-stale row carries no resolved annotation" grep -qF 'resolved:' "$OUT/s7.out"

printf '\n===== FAILURES: %s\n' "$FAILS"
[ "$FAILS" -eq 0 ]
