#!/bin/bash
# Suite: mpd-queue-panel - the shared kit QueuePanel under an
# MPD-shaped adapter (the surface MpdPlayerController implements).
#
# The MPD Player's right panel hosts the same QueuePanel as YT Music:
# hide strip closes through closeQueuePanel, rows highlight the
# current entry by entryId, drag reorder maps model slots to global
# queue positions, Clear routes to clearQueue, Load more gates on
# queueHasMore, and the empty state shows. The append section
# measures delegate creation for array replacement versus the
# append-only ListModel growth the MPD controller now uses.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "mpd-queue-panel" "Shared QueuePanel under the MPD controller adapter surface"
require_qs
trap_add qp_teardown
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/mpd-queue-panel.qml" 30; then
  t_no "the probe reached ##DONE##" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

t_section "queue panel rendering and current entry"
qp_assert "panel loads the queue on completion" queue.loadCalled true
qp_assert "three rows render" queue.rows 3
qp_assert "count title renders" queue.title true
qp_assert "only the current entry is marked" queue.currentFlags "false|true|false"

t_section "hide strip, menu and reorder"
qp_assert "hide strip found" queue.hideStripFound true
qp_assert "hide strip closes via closeQueuePanel" queue.hideCloses true
qp_assert "right-click reaches the host menu" queue.menuRecorded true
qp_assert "menu item carries the queue entry id" queue.menuEntryId e0
qp_assert "drag maps slot to global queue position" queue.moveCall "move:e0:102:2"

t_section "clear and load more"
qp_assert "clear button found" queue.clearFound true
qp_assert "clear routes to clearQueue" queue.clearCalled true
qp_assert "kept-current queue renders one row" queue.afterClearRows 1
qp_assert "title follows the kept queue" queue.afterClearTitle true
qp_assert "load more shows while hasMore" queue.moreFound true
qp_assert "load more routes to loadMoreQueue" queue.moreCalled true

t_section "empty state"
qp_assert "empty state shows at zero entries" queue.emptyShown true

t_section "append growth: delegate creation"
qp_assert "array replacement recreates visible delegates" append.arrayRecreated true
qp_assert "ListModel append creates no offscreen delegates" append.listDelta "0"

t_summary
