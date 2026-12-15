#!/usr/bin/env bash
# Evidence driver: prove the new regression tests actually reject the pre-fix
# behavior (an independent oracle: the pre-fix source from git history), and
# that the unprivileged-drain probe classifies an unreachable fixture as
# unavailable (skip) instead of a guard failure.
#
# Runs against throwaway copies under $TMPDIR; the worktree is only read.
set -u

REPO=${REPO:?set REPO to the worktree under test}
OUT=${OUT:?set OUT to the evidence output directory}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-regress.XXXXXX")
FAILS=0
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

# run_one <label> <drain-source-commit|HEAD> <test-name>
run_one() {
  local label=$1 drain_src=$2 test=$3 start
  if [ "$drain_src" != HEAD ]; then
    (cd "$REPO" && git show "$drain_src:bin/fm-wake-drain.sh") > "$WORK/mutant/bin/fm-wake-drain.sh"
    chmod +x "$WORK/mutant/bin/fm-wake-drain.sh"
  else
    cp "$WORK/mutant/bin/fm-wake-drain.sh.head" "$WORK/mutant/bin/fm-wake-drain.sh"
  fi
  start=$(grep -n "^test_[a-z_0-9]*$" "$WORK/mutant/tests/fm-wake-queue.test.sh" | head -1 | cut -d: -f1)
  { sed -n "1,$((start - 1))p" "$WORK/mutant/tests/fm-wake-queue.test.sh"; echo "$test"; } \
    > "$WORK/mutant/tests/.one.test.sh"
  printf '\n===== %s  (drain=%s, test=%s)\n' "$label" "$drain_src" "$test"
  if bash "$WORK/mutant/tests/.one.test.sh"; then
    printf 'RESULT: passed\n'
  else
    printf 'RESULT: failed\n'
  fi
}

mkdir -p "$WORK/mutant"
tar -c -C "$REPO" --exclude=.git . | tar -x -C "$WORK/mutant"
cp "$WORK/mutant/bin/fm-wake-drain.sh" "$WORK/mutant/bin/fm-wake-drain.sh.head"

echo "### Part 1: each new regression test must FAIL on the pre-fix drain"
run_one "spaces guard rejects the whole-path-regex drain" 7fea0b44^ \
  test_drain_reconciles_stale_rows_in_a_home_path_with_spaces
run_one "inbox-first reconciliation rejects the first-mention-only drain" 988897f0^ \
  test_drain_reconciles_stale_rows_naming_the_inbox_before_the_record
run_one "search-permission guard rejects the pre-guard drain" 91c4836a \
  test_drain_leaves_a_stale_row_unresolved_when_its_inbox_is_unsearchable
run_one "control: the same tests pass on the change under test" HEAD \
  test_drain_reconciles_stale_rows_in_a_home_path_with_spaces

echo
echo "### Part 2: an unprivileged drain whose fixture is unreachable is a skip, not a failure"
PRIV=$(mktemp -d "${TMPDIR:-/tmp}/fm-private.XXXXXX")
chmod 700 "$PRIV"
printf 'private temp root %s mode %s; uid 65534 traversal: ' "$PRIV" "$(stat -c %a "$PRIV")"
if setpriv --reuid=65534 --regid=65534 --clear-groups test -x "$PRIV"; then
  echo "allowed (unexpected)"
else
  echo "denied (expected)"
fi

echo
echo "--- with the change under test (probe checks traversal):"
start=$(grep -n "^test_[a-z_0-9]*$" "$WORK/mutant/tests/fm-wake-queue.test.sh" | head -1 | cut -d: -f1)
{ sed -n "1,$((start - 1))p" "$WORK/mutant/tests/fm-wake-queue.test.sh"; \
  echo test_drain_leaves_a_stale_row_unresolved_when_its_inbox_is_unsearchable; } \
  > "$WORK/mutant/tests/.one.test.sh"
cp "$WORK/mutant/bin/fm-wake-drain.sh.head" "$WORK/mutant/bin/fm-wake-drain.sh"
TMPDIR="$PRIV" bash "$WORK/mutant/tests/.one.test.sh" 2>&1 || true

echo
echo "--- with the pre-fix probe (4e1f3a86's suite helper):"
(cd "$REPO" && git show 4e1f3a86:tests/fm-wake-queue.test.sh) > "$WORK/mutant/tests/fm-wake-queue.test.sh"
start=$(grep -n "^test_[a-z_0-9]*$" "$WORK/mutant/tests/fm-wake-queue.test.sh" | head -1 | cut -d: -f1)
{ sed -n "1,$((start - 1))p" "$WORK/mutant/tests/fm-wake-queue.test.sh"; \
  echo test_drain_leaves_a_stale_row_unresolved_when_its_inbox_is_unsearchable; } \
  > "$WORK/mutant/tests/.one.test.sh"
cp "$WORK/mutant/bin/fm-wake-drain.sh.head" "$WORK/mutant/bin/fm-wake-drain.sh"
TMPDIR="$PRIV" bash "$WORK/mutant/tests/.one.test.sh" 2>&1 || true
rm -rf "$PRIV"
