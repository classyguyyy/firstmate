#!/usr/bin/env bash
# Runs only the four new reconciliation tests from tests/fm-wake-queue.test.sh
# by extracting their function bodies into the suite's own harness.
set -u
ROOT=${ROOT:?}
export ROOT
. "$ROOT/tests/wake-helpers.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-reconcile-only)
awk '
  /^test_drain_(annotates_a_stale_row_whose_record_was_acknowledged|annotates_a_stale_row_whose_inbox_is_gone|reconciles_stale_rows_in_a_home_path_with_spaces|reconciles_stale_rows_naming_the_inbox_before_the_record)\(\) \{/ {p=1}
  p {print}
  p && /^\}$/ {p=0; print ""}
' "$ROOT/tests/fm-wake-queue.test.sh" > /tmp/fm-live-drive/extracted.sh
. /tmp/fm-live-drive/extracted.sh
test_drain_annotates_a_stale_row_whose_record_was_acknowledged
test_drain_annotates_a_stale_row_whose_inbox_is_gone
test_drain_reconciles_stale_rows_in_a_home_path_with_spaces
test_drain_reconciles_stale_rows_naming_the_inbox_before_the_record
echo "ALL FOUR NEW TESTS PASSED"
