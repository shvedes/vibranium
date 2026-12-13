#!/bin/bash
# Suite: File Manager regression behaviors that source assertions missed.
#
# The rubber-band probe drags a real selection rectangle through every view
# mode and both panes, and checks the authoritative keyed selection and the
# delegate highlight lookup rather than only the displayed paths.
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-regression" "File Manager rubber-band identity regression"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-rubber.XXXXXX")"
STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-rubber-state.XXXXXX")"
for i in $(seq -w 1 80); do printf 'x\n' > "$DIR/file-$i.txt"; done
export VB_FM_RUBBER_DIR="$DIR"
export VIBRANIUM_STATE="$STATE"
trap_add 'rm -rf "${DIR:-}" "${STATE:-}"; qp_teardown'

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-rubber-regression.qml" 30; then
  t_no "the rubber-band probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -30)")"
else
  t_eq "the rubber-band probe ran without throwing" "" "$(qp_get error)"
  qp_assert "a Details drag publishes the dragged identities" detailsDownIdentity true
  qp_assert "a Details drag highlights the same entries" detailsDownHighlighted 2
  qp_assert "a reversed Details drag publishes the same identities" detailsUpIdentity true
  qp_assert "a reversed Details drag highlights the same entries" detailsUpHighlighted 2
  qp_assert "a scrolled Details drag selects the visible identities" \
    detailsScrolledIdentity true
  qp_assert "a scrolled Details drag highlights the visible entries" \
    detailsScrolledHighlighted 2
  qp_assert "a List drag publishes its identities" listIdentity true
  qp_assert "a List drag highlights its entries" listHighlighted 2
  qp_assert "an Icons drag publishes its identities" iconsIdentity true
  qp_assert "an Icons drag highlights its entries" iconsHighlighted 2
  qp_assert "the split Details drag publishes its identities" splitDetailsIdentity true
  qp_assert "the split Details drag highlights its entries" splitDetailsHighlighted 2
  qp_assert "the split List drag publishes its identities" splitListIdentity true
  qp_assert "the split List drag highlights its entries" splitListHighlighted 2
  qp_assert "the split Icons drag publishes its identities" splitIconsIdentity true
  qp_assert "the split Icons drag highlights its entries" splitIconsHighlighted 2
  qp_assert "the regression probe completed" rubberDone true
fi

t_summary
