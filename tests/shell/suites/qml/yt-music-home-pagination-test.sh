#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "yt-music-home-pagination" "home pages append by continuation, chip switches retire stale pages, failures retry from the footer"
require_qs
require_tools python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-home.XXXXXX")"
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

if qp_run "$TESTS_SHELL_DIR/suites/qml/probes/yt-music-home-pagination.qml" 45; then
  qp_assert "probe did not error" probe.error ""
  qp_assert "page 1 delegates captured" home.p1Captured 2
  qp_assert "all plain pages append in order" home.plainTitles "Home shelf|Listen again|Quick picks|Forgotten favorites"
  qp_assert "existing delegates keep identity across appends" home.identityKept true
  qp_assert "scroll position survives appends" home.scrollYAfterAppend 50
  qp_assert "pagination stops at the empty continuation" home.plainContinuation ""
  qp_assert "plain page 1 relands for the chip test" chip.p1Relanded true
  qp_assert "chill page 1 lands after the switch" chip.sawChillOnly true
  qp_assert "the stale plain page never lands" chip.sawQuickAfterChill false
  qp_assert "sections survive the tap while fading" chip.sectionsKeptDuringFade true
  qp_assert "the skeleton fades in during the switch wait" chip.sawSkeletonDuringSwitch true
  qp_assert "the failed append raises the footer state" fail.footerFailed true
  qp_assert "sections are untouched by the failure" fail.sections "Chill shelf"
  qp_assert "the footer retry is visible" fail.retryVisible true
  qp_assert "retry appends the chill page" retry.titles "Chill shelf|Chill more"
  qp_assert "libraryChanged home reloads from page 1" reload.sawP1 true
  qp_assert "the reload repaginates to the full chill feed" reload.finalTitles "Chill shelf|Chill more"
else
  t_no "home pagination probe completed" "$(qp_out | tail -30)"
fi

t_summary
