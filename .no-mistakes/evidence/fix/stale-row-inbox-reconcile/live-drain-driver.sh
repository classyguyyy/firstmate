#!/usr/bin/env bash
# Live driver: drives bin/fm-wake-drain.sh (the product) against disposable
# state dirs, one scenario per function. Writes transcripts to $EVID.
set -u
WT=${WT:?}
EVID=${EVID:?}
ROOT=$(mktemp -d /tmp/fm-live-root.XXXXXX)   # non-git dir so the guard tangle check is inert
FAILS=0
CASES=0

ok()   { printf 'PASS: %s\n' "$*"; }
bad()  { printf 'FAIL: %s\n' "$*"; FAILS=$((FAILS + 1)); }
case_begin() { CASES=$((CASES + 1)); printf '\n########## CASE %s: %s\n' "$CASES" "$1"; }

# append_wake <state> <kind> <key> <payload> -- production append path
append_wake() {
  local state=$1 kind=$2 key=$3 payload=$4
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append "$2" "$3" "$4"' \
    _ "$WT/bin/fm-wake-lib.sh" "$kind" "$key" "$payload"
}

# drain <state> [extra args...] -- the real product, exactly as the primary runs it
drain() {
  local state=$1; shift
  FM_ROOT_OVERRIDE="$ROOT" FM_WEDGE_ALARM_EXEC=discard FM_STATE_OVERRIDE="$state" \
    bash "$WT/bin/fm-wake-drain.sh" "$@"
}

rec_of() {  # <state> <task> <seq>
  printf '%s/%s.inbox/%s.msg' "$1" "$2" "$3"
}

# ---------------------------------------------------------------- CASE 1
# A stale row whose record the lane acknowledged (moved to handled/) before the
# row was read is annotated resolved; a still-pending record is NOT.
case_pending_then_acknowledged() {
  local dir state rec out rc
  case_begin "stale row: pending record unannotated, then acknowledged -> resolved, row stays durable and acknowledgeable"
  dir=$(mktemp -d "$ROOT/c1.XXXXXX"); state="$dir/state"
  mkdir -p "$state/t1.inbox/handled"
  rec=$(rec_of "$state" t1 002)
  printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$rec"
  append_wake "$state" stale 'sess:fm-t1' \
    "stale: sess:fm-t1 (unread firstmate instruction: stuck-busy after 2 consecutive busy-deferred due doorbells; $rec stays unhandled and no doorbell was typed; inspect the worker)" \
    || bad "append failed"

  printf -- '--- drain #1 (record still pending) ---\n'
  out=$(drain "$state" 2>"$dir/d1.err"); rc=$?
  printf '%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain #1 exited $rc"
  grep -qF "$rec stays unhandled" <<<"$out" || bad "pending record's row was not presented"
  if grep -qF 'resolved:' <<<"$out"; then
    bad "STILL-PENDING instruction was annotated as resolved (the forbidden direction)"
  else
    ok "still-pending record presented with no resolved annotation"
  fi

  mv "$rec" "$state/t1.inbox/handled/"
  printf -- '--- drain #2 (record acknowledged into handled/) ---\n'
  out=$(drain "$state" 2>"$dir/d2.err"); rc=$?
  printf '%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain #2 exited $rc"
  grep -qF '[resolved: 002.msg was acknowledged before this row was read]' <<<"$out" \
    && ok "acknowledged record's frozen row annotated resolved" \
    || bad "acknowledged record's row was not annotated"
  [ -s "$state/.wake-queue" ] \
    && ok "annotated row left in the durable queue (not dropped by the read path)" \
    || bad "annotated row was dropped from the durable queue"

  local seq gen
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-]*$/\1/p' "$dir/d2.err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-]*\)$/\1/p' "$dir/d2.err")
  printf -- '--- printed acknowledgement boundary: --ack-through %s --recovery-generation %s ---\n' "${seq:-<none>}" "${gen:-<none>}"
  if [ -n "$seq" ] && [ -n "$gen" ]; then
    printf -- '--- drain #3 (ack through the annotated row) ---\n'
    drain "$state" --ack-through "$seq" --recovery-generation "$gen"; rc=$?
    printf '[rc=%s]\n' "$rc"
    [ "$rc" -eq 0 ] && ok "acknowledging the annotated row succeeded" || bad "ack failed rc=$rc"
    [ ! -s "$state/.wake-queue" ] && ok "annotated row consumed by its own boundary" \
      || bad "row survived acknowledgement through its boundary"
  else
    bad "annotated presentation omitted the acknowledgement boundary"
  fi
  printf -- "--- queue after ack: %s bytes ---\n" "$(wc -c < "$state/.wake-queue")"
}

# ---------------------------------------------------------------- CASE 2
# Lane cleaned up: inbox directory gone entirely.
case_inbox_gone() {
  local dir state rec out rc
  case_begin "stale row: lane cleaned up (inbox dir gone) -> annotated, left durable"
  dir=$(mktemp -d "$ROOT/c2.XXXXXX"); state="$dir/state"
  mkdir -p "$state/gone.inbox"
  rec=$(rec_of "$state" gone 003); : > "$rec"
  append_wake "$state" stale 'sess:fm-gone' \
    "stale: sess:fm-gone (unread firstmate instruction: stuck-busy after 2 consecutive busy-deferred due doorbells; $rec stays unhandled and no doorbell was typed; inspect the worker)"
  rm -rf "$state/gone.inbox"
  out=$(drain "$state" 2>"$dir/d.err"); rc=$?
  printf '%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain exited $rc"
  grep -qF '[resolved: 003.msg and its inbox are gone - the lane was cleaned up]' <<<"$out" \
    && ok "cleaned-up lane's row annotated" || bad "cleaned-up lane's row not annotated"
  [ -s "$state/.wake-queue" ] && ok "row left durable" || bad "row was dropped"
}

# ---------------------------------------------------------------- CASE 3
# Record removed from an inbox that still exists (not under handled/).
case_record_vanished_inbox_remains() {
  local dir state rec out rc
  case_begin "stale row: record no longer pending while its inbox remains -> annotated"
  dir=$(mktemp -d "$ROOT/c3.XXXXXX"); state="$dir/state"
  mkdir -p "$state/t2.inbox"
  rec=$(rec_of "$state" t2 001); : > "$rec"
  append_wake "$state" stale 'sess:fm-t2' \
    "stale: sess:fm-t2 (unread firstmate instruction: $rec still unhandled after 2 doorbell delivery attempts with an idle pane; inspect the worker)"
  rm -f "$rec"
  out=$(drain "$state" 2>"$dir/d.err"); rc=$?
  printf '%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain exited $rc"
  grep -qF '[resolved: 001.msg is no longer pending in its inbox]' <<<"$out" \
    && ok "absent-record annotation emitted" || bad "absent-record annotation missing"
}

# ---------------------------------------------------------------- CASE 4
# Home path containing spaces, using the real inbox-directory-first busy shape.
case_spaced_home() {
  local dir state rec out rc
  case_begin "home path with a space (inbox-first busy shape): pending NOT annotated resolved, acknowledged IS"
  dir="$ROOT/spaced home dir"; state="$dir/state"
  mkdir -p "$state/t1.inbox/handled"
  rec=$(rec_of "$state" t1 002)
  printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$rec"
  append_wake "$state" stale 'sess:fm-t1' \
    "stale: sess:fm-t1 (steering-inbox busy bookkeeping unwritable: ${rec%/*}/.busy-state cannot be written while $rec stays unhandled; inspect the inbox directory)"

  out=$(drain "$state" 2>"$dir/d1.err"); rc=$?
  printf -- '--- drain #1 pending, state dir = %s ---\n%s\n[rc=%s]\n' "$state" "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain #1 exited $rc"
  if grep -qF 'resolved:' <<<"$out"; then
    bad "STILL-PENDING instruction in a spaced home was annotated as resolved (the forbidden direction)"
  else
    ok "spaced home, pending record: no resolved annotation"
  fi

  mv "$rec" "$state/t1.inbox/handled/"
  out=$(drain "$state" 2>"$dir/d2.err"); rc=$?
  printf -- '--- drain #2 acknowledged ---\n%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain #2 exited $rc"
  grep -qF '[resolved: 002.msg was acknowledged before this row was read]' <<<"$out" \
    && ok "spaced home, acknowledged record: annotated" || bad "spaced home, acknowledged record: NOT annotated"
}

# ---------------------------------------------------------------- CASE 5
# The three watcher reasons that name the inbox directory before the record.
case_inbox_before_record() {
  local dir state rec out rc count shape key=0
  case_begin "stale rows naming the inbox directory before the record (busy/ring/retry reasons) are reconciled"
  dir=$(mktemp -d "$ROOT/c5.XXXXXX"); state="$dir/state"
  mkdir -p "$state/t1.inbox/handled"
  rec=$(rec_of "$state" t1 002)
  printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$rec"
  while IFS= read -r shape; do
    key=$((key + 1))
    append_wake "$state" stale "sess:fm-first-$key" "stale: sess:fm-first-$key ($shape)"
  done <<EOF
steering-inbox busy bookkeeping unwritable: ${rec%/*}/.busy-state cannot be written while $rec stays unhandled; inspect the inbox directory
steering-inbox ladder bookkeeping unwritable: ${rec%/*}/.ring-state cannot be written while $rec stays unhandled; the doorbell cannot advance toward escalation - inspect the inbox directory
steering-inbox retry mark unremovable: ${rec%/*}/.retry-ring cannot be removed, so $rec would ring on every poll - inspect the inbox directory
EOF

  out=$(drain "$state" 2>"$dir/d1.err"); rc=$?
  printf -- '--- drain #1 pending (3 inbox-first rows) ---\n%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain #1 exited $rc"
  if grep -qF 'resolved:' <<<"$out"; then
    bad "STILL-PENDING record named after its inbox directory was annotated as resolved"
  else
    ok "inbox-first rows, pending record: no resolved annotation"
  fi

  mv "$rec" "$state/t1.inbox/handled/"
  out=$(drain "$state" 2>"$dir/d2.err"); rc=$?
  printf -- '--- drain #2 acknowledged ---\n%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain #2 exited $rc"
  count=$(grep -cF '[resolved: 002.msg was acknowledged before this row was read]' <<<"$out")
  printf -- '--- resolved annotations on 3 inbox-first rows: %s ---\n' "$count"
  [ "$count" -eq 3 ] && ok "all 3 inbox-first shapes reconciled" \
    || bad "inbox-first shapes reconciled $count of 3"
}

# ---------------------------------------------------------------- CASE 6
# Scope guard: only stale rows reconcile; a row naming no record is unchanged.
case_scope_guard() {
  local dir state rec out rc
  case_begin "adversarial scope: a non-stale (check) row naming an acknowledged record is NOT annotated, and a stale row naming no record is unchanged"
  dir=$(mktemp -d "$ROOT/c6.XXXXXX"); state="$dir/state"
  mkdir -p "$state/t1.inbox/handled"
  rec=$(rec_of "$state" t1 005)
  printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$rec"
  mv "$rec" "$state/t1.inbox/handled/"
  append_wake "$state" check 'sess:fm-check' \
    "check: sess:fm-check (steering-inbox audit: $rec already acknowledged; nothing to do)"
  append_wake "$state" stale 'sess:fm-norec' \
    "stale: sess:fm-norec (unread firstmate instruction: worker pane went idle with a steer pending; inspect the worker)"
  out=$(drain "$state" 2>"$dir/d.err"); rc=$?
  printf '%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain exited $rc"
  grep -qF 'check: sess:fm-check' <<<"$out" && ok "check row still presented" || bad "check row missing"
  grep -qF 'stale: sess:fm-norec' <<<"$out" && ok "recordless stale row still presented" || bad "recordless stale row missing"
  if grep -qF 'resolved:' <<<"$out"; then
    bad "a non-stale row (or a recordless stale row) was annotated - reconciliation escaped its stale scope"
  else
    ok "no annotation outside the stale-with-record scope"
  fi
}

# ---------------------------------------------------------------- CASE 7
# The annotation is presentation-only: it must not be written back into the
# durable queue, or a second drain would stack a second annotation.
case_annotation_is_presentation_only() {
  local dir state rec out rc count stored before
  case_begin "repeated drains: exactly one resolved annotation, stored row byte-identical to what the producer queued"
  dir=$(mktemp -d "$ROOT/c7.XXXXXX"); state="$dir/state"
  mkdir -p "$state/t1.inbox/handled"
  rec=$(rec_of "$state" t1 007)
  printf 'schema=fm-task-inbox.v1\n--\nbody\n' > "$rec"
  append_wake "$state" stale 'sess:fm-t7' \
    "stale: sess:fm-t7 (unread firstmate instruction: $rec stays unhandled and no doorbell was typed; inspect the worker)"
  before=$(cat "$state/.wake-queue")
  mv "$rec" "$state/t1.inbox/handled/"

  out=$(drain "$state" 2>"$dir/d1.err"); rc=$?
  printf -- '--- drain #1 ---\n%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain #1 exited $rc"
  count=$(grep -oF '[resolved:' <<<"$out" | wc -l)
  [ "$count" -eq 1 ] && ok "first presentation carries exactly one annotation" \
    || bad "first presentation carried $count annotations"

  out=$(drain "$state" 2>"$dir/d2.err"); rc=$?
  printf -- '--- drain #2 (same row re-presented) ---\n%s\n[rc=%s]\n' "$out" "$rc"
  [ "$rc" -eq 0 ] || bad "drain #2 exited $rc"
  count=$(grep -oF '[resolved:' <<<"$out" | wc -l)
  [ "$count" -eq 1 ] && ok "re-presentation still carries exactly one annotation (not stacked)" \
    || bad "annotation stacked across drains ($count)"

  stored=$(cat "$state/.wake-queue")
  [ "$stored" = "$before" ] && ok "durable queue row unchanged by presentation" \
    || bad "presentation rewrote the durable queue row"
  if grep -qF '[resolved:' "$state/.wake-queue"; then
    bad "annotation leaked into the durable queue"
  else
    ok "no annotation persisted in .wake-queue"
  fi
}

case_pending_then_acknowledged
case_inbox_gone
case_record_vanished_inbox_remains
case_spaced_home
case_inbox_before_record
case_scope_guard
case_annotation_is_presentation_only

printf '\n===== %s cases driven, %s failed assertions =====\n' "$CASES" "$FAILS"
rm -rf "$ROOT"
[ "$FAILS" -eq 0 ]
