#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-panel-slide" "the queue panel slides by transform, reflows once per toggle, and drag-resizes by surface preview with one commit"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-panel.XXXXXX")"
export XDG_RUNTIME_DIR="$WORK/run"
export VIBRANIUM_YT_MUSIC_BACKEND=/bin/true
mkdir -p "$XDG_RUNTIME_DIR/vibranium"
SOCKET="$XDG_RUNTIME_DIR/vibranium/yt-music.sock"

python3 "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-fake-backend.py" "$SOCKET" &
FAKE_PID=$!
cleanup() {
  kill "$FAKE_PID" 2>/dev/null || true
  wait "$FAKE_PID" 2>/dev/null || true
  qp_teardown
  rm -rf "$WORK"
}
trap_add cleanup

for _ in $(seq 1 50); do
  [[ -S $SOCKET ]] && break
  sleep 0.1
done

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-panel-slide.qml" 45; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "the panel starts closed" slide.initialShown false
  qp_assert "the settled margin starts at the peek strip" slide.initialMargin 28
  qp_assert "the expanded rail has an input backdrop" slide.railBackdrop true
  qp_assert "the expanded panel has an input backdrop" slide.panelBackdrop true
  qp_assert "closed resting keeps the full content layout" slide.closedContentWidth 360
  qp_assert "closed resting parks all but the left strip off-window" slide.closedOffset 332
  qp_assert "peeked entries are inert" slide.closedPanelOpened false
  qp_assert "opened entries are live" slide.openPanelOpened true
  qp_assert "resting chevron is half-strength" slide.chevronRestOpacity 0.5
  qp_assert "resting panel is dimmed like the peek" slide.closedOpacity 0.35
  qp_assert "the hide strip is a thin left band" slide.hideStripWidth 24
  qp_assert "the hide tooltip anchors to the strip" slide.hideTipAnchored true
  qp_assert "the hide tooltip tracks the slid strip" slide.hideTipAnchoredPos true
  qp_assert "the enlarged artwork captures hover" slide.overlayBlocksHover true
  qp_assert "opening changes the page width exactly once" slide.openWidthChanges 1
  qp_assert "opening settles at the panel width" slide.openMargin 360
  qp_assert "opening target margin is the panel width" slide.openTargetMargin 360
  qp_assert "closing changes the page width exactly once" slide.closeWidthChanges 1
  qp_assert "closing settles back at the peek strip" slide.closeMargin 28
  qp_assert "closing lands the slide at zero" slide.closeSlide 0
  qp_assert "drag starts at the committed panel width" drag.startSurfaceWidth 360
  qp_assert "drag starts at the committed content width" drag.startContentWidth 360
  qp_assert "content width does not change during the drag" drag.contentDuring 0
  qp_assert "page width does not change during the drag" drag.pageDuring 0
  qp_assert "the surface follows the drag live" drag.surfaceWidthDuring 420
  qp_assert "content stays at the press width during the drag" drag.contentWidthDuring 360
  qp_assert "content reflows exactly once on release" drag.contentAfterRelease 1
  qp_assert "page reflows exactly once on release" drag.pageAfterRelease 1
  qp_assert "the dragged width commits" drag.finalPanelWidth 420
  qp_assert "the settled margin commits with it" drag.finalMargin 420
else
  t_no "panel slide probe completed" "$(qp_out | tail -30)"
fi

t_summary
