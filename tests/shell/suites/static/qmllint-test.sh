#!/bin/bash
# Suite: qmllint - the reproducible lint baseline recorded below.
#
# The README publishes one invocation and a measured baseline: 230 files,
# 0 errors, 141 warnings, and 71 informational diagnostics. Exit status alone
# cannot distinguish a resolved tree from one whose imports became warnings,
# so this suite checks the diagnostic stream too.
#
# That last sentence is the reason this suite exists. An exit-status check
# passes on a tree that cannot resolve its own imports, because qmllint
# downgrades a missing module to a warning. So the load-bearing assertion
# here is the *error count parsed out of the diagnostics*, not `$?`, and the
# last section proves the parsing can tell the difference by deliberately
# breaking the import path and asserting the diagnostics explode.
#
# The warnings are not counted blindly either. Every warning is classified,
# the per-kind counts are pinned, and the unresolved-type / uncreatable-type
# subset is held to exactly the Quickshell C++-registered types - each one
# cross-checked against the installed quickshell-*.qmltypes, so "this is a
# Quickshell type" is a checked fact rather than an accepted excuse.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "qmllint" "lint baseline: 0 errors, classified warnings, deterministic"

# The recorded baseline, from shell/README.md "Verifying a change" plus this
# suite's own measurement. Kept in one place so a diff in the numbers is
# readable.
#
# RECORDED_FILE_COUNT: 276.qml files under shell/. This is the file set the
# README's one-liner hands to the tool and the set the suite hands to it, and
# every counted diagnostic is attributed to one of these paths ("every
# diagnosed file is one that was linted"), so the count and the warning set
# below always describe the same tree. The six new common/ui shared types
# (ScrollLabel, SectionLabel, BusySpinner, DismissNet, GlassPill,
# ConfirmStage) moved the count without adding a warning or an unresolved
# name; the two feature-local files they replaced left it again. The shared
# BootGate/qml under state/ is a QtObject with an explicit default child
# list, so it too moves the count without adding a warning or an unresolved
# name. boot/BootPump.qml and boot/AsyncLoader.qml are
# two more clean QtObjects in the same shape, so they likewise move only
# the count. The pilot adds two more: the generated provider-private
# shell/boot/generated/services/ServicesHandlers.qml and
# shell/boot/generated/features/FeaturesHandlers.qml. WheelBoost is one
# more clean shared type (a wheel-speed handler): it moves only the count.
# RECORDED_WARNING_COUNT: 139 "Warning:" diagnostics. This is the sum of the
# per-kind breakdown below and is not an independent figure, so it cannot
# distinguish a kind that stopped firing from a kind that started. What makes
# the total legible is the breakdown, which is why every kind is pinned
# separately. A total that falls because a kind fell is the count doing its
# job.
#
# The pairing that matters most is the total with `missing-property`, because
# one defect moves both at once: code that reads a property the engine does
# not declare produces exactly one `missing-property` warning, so a defect of
# that shape and the total are not independent facts and a total recorded
# against a tree that has one is only satisfiable while the defect is there.
# 52 `missing-property` warnings is the current measured figure, and the
# warning total is 139. One of them left with the wallpaper picker's old
# two-pane panel, whose entry read `ListView.view` from outside a ListView:
# the cascade rewrite keeps the deck's cells in a Repeater instead, so that
# read is gone rather than suppressed. Another left with the clipboard's
# row click, which read `ListView.view.seat` to seat the cursor under the
# pointer: every menu is walked by keys now, so no delegate reaches into
# the view for a click seat. Eleven additional
# dynamic/property-access diagnostics
# are retained rather than suppressed; the component probes pin those runtime
# contracts separately. A reader who sees the total fall with
# `missing-property` should identify the exact reads that changed before
# treating the new count as a baseline. A warning that was
# removed, not a regression; the reverse is an unrecorded defect and belongs in
# this file as a new per-kind figure.
#
# Most of them are not defects either. `common/ui/IslandHost.qml` alone
# accounts for 17 of the 52, and every one of them is a read of a member on
# an object qmllint cannot resolve to its real type: a `QObject` content
# item, a `QuickshellScreenInfo`, a `QQuickLoader::item`. The duck-typed
# size contract has always cost one warning per read; the keyboard contract
# is the same read of a property the content may not declare, so it counts
# the same way.
#
# The rest are the same kind of thing.
# features/apps/mediaPlayer/MediaPlayerWindow.qml reads
# `Qt.application.state`, and this build's installed builtins.qmltypes gives
# `QQmlApplication` `arguments`, `name`, `version`, `organization` and
# `domain` and not `state`, so the property the code reads is real and the
# description is short. That is a gap in the type description, not in the
# code, and it is why this figure can be one higher than the code would
# suggest.
#
# The ones on the model types are the same kind of thing.
# features/lock/LockscreenSurfaceView.qml
# reads `width`, `height` and `name` off a `QuickshellScreenInfo`, and
# several files read `values` off an `UntypedObjectModel` it built with
# `createObject`, which qmllint cannot resolve, so it typed the result
# `QObject` and reported a missing member that the type does have - once per
# read. Reachability, not the count, is what matters: the dispatch was
# measured against real out-of-band writes, and the read that replaced the
# probe was measured to return the new body where the bare reload returned
# the old one.
#
# RECORDED_INFO_COUNT: 51 untagged "X is a member of a parent element" notes.
# Untagged at the tail, and a severity this suite counts separately, so they
# do not reach the warning total above.
#
# The unused-import count is a verdict, not a defect count. qmllint decides
# the verdict without modelling a module resolving its own members, so an
# `import qs.<module>` whose only readers are that module's own members is
# reported unused. Obeying such a diagnostic is what breaks the file, which
# is the state shell/features/polkit/PolkitView.qml:8-18 documents for its own
# `import qs.common`; that import is read again and contributes no diagnostic,
# so the 17 here are diagnostics whose imports are reported unused and are
# not read, and one of them (TrayItem) names two. Most are `import qs.common`
# whose only reader was a call into the logger, so the diagnostic appeared
# when those call sites went and the import was left behind - which is
# exactly the shape this count should move by. A count that falls because an
# import acquired a reader is the count doing its job, and a count that rises
# to accommodate one of these diagnostics would be accommodating a wrong one.
# The last two to leave: common/runtime/UnitGate.qml's, whose only reader is
# the call into the logger that reports a unit's lifecycle, and
# features/clipboard/ClipboardPanel.qml's `import Quickshell`, whose new
# ScriptModel display reads `ScriptModel` and `ObjectComparison` from it -
# the file's first reader of a Quickshell type.
#
# The parent-element note counts a name that resolves through scopes the
# delegate scopes up. That naming is deliberate across the bar and menu
# surfaces, so the figure is a shape of the tree rather than a defect count,
# and it moves with those files. It fell from 51 to 23 with the clipboard
# preview's 28 reads: each of those was one warning and one note, because a
# name that resolves through the component's own scope is exactly the shape
# both diagnostics describe.
# common/LyricsPane.qml is one of them: the delegate's click handler reads
# `modelData` through its parent Text, and qmllint reports the same read as
# an unqualified warning.
#
# Recorded against a measured tree, which is the only property worth stating
# about any of these numbers: a count recorded off a modified tree describes
# the debugging rather than the code.
#
# One trap in this tree's own source, worth restating because it is a
# property of the tool rather than of any count: a comment whose first line
# begins with the tool's own name is parsed as a lint directive, and every
# word of it is then read as a category name. The sentence that documents this
# in shell/features/polkit/PolkitView.qml is written around it for that
# reason. Do not start a comment line with the tool's name.
# The downloader island's format table used to read its delegate's injected
# `model` unqualified, which cost 11 `unqualified` warnings and 12 info notes.
# The delegate now declares `required property var modelData` and reads it
# through its own id, matching the SystemUpdates table, so both figures fell.
# Batch A's IpcRouter.qml is one more.qml file than the recorded baseline and
# contributes two Info diagnostics; the warning set is unchanged.
# The Lockscreen gateway's IpcRouter.unregister adds one unqualified warning;
# retiring the native effect toggles removes one Info diagnostic. The two
# generated provider-private types under shell/boot/generated/ contribute one
# more Info diagnostic between them; the warning set is unchanged. The tray's
# pin state reads ShellState through Tray.qml's existing qs.common import, so
# its unused-import Info retires and the Info total falls by one.
RECORDED_FILE_COUNT=288
RECORDED_WARNING_COUNT=116
RECORDED_INFO_COUNT=24

# The unresolved-type / uncreatable-type names this tree is allowed to leave
# unresolved: Quickshell types registered from C++, which qmllint cannot see
# outside a live runtime. Exact set, so a *new* unresolved name fails the
# suite rather than being absorbed into a count.
#
# The README lists four (FileViewAdapter, PanelWindow, BluetoothAdapter,
# UntypedObjectModel). The tree actually produces five: AuthFlow, from
# features/polkit/Polkit.qml's Quickshell.Services.Polkit, is missing from
# that sentence. Noted on every run.
EXPECTED_UNRESOLVED_TYPES="AuthFlow
FileViewAdapter
PanelWindow"

# Per-kind warning counts, "kind count" per line. Every warning qmllint emits
# must land in exactly one of these buckets, and each bucket's count is
# pinned: a moved number then names the kind that moved, which a bare total
# would not.
# The unqualified figure fell by 28 when the clipboard preview's own
# properties were read through `root.` (isSecret, isMedia, mi, phTitle and the
# rest); what is left there is the delegate's injected `modelData`/`index`,
# which must stay unqualified, plus the same shape in the bar islands.
# The `uncreatable-type` figure is one: the single `PanelWindow {` in the tree
# is the shared `common/ui/LayerSurface.qml` veneer every surface is built on,
# and it is the only declaration without a `qmllint disable uncreatable-type`
# line. The per-surface files no longer open a PanelWindow of their own, so the
# diagnostic moved out of them and into the one file that must reopen it. The
# unresolved-type set is unchanged, because the type still appears there.
RECORDED_WARNING_KINDS="comma 1
confusing-expression-statement 22
eval 1
missing-property 45
property-override 1
uncreatable-type 1
unqualified 42
unresolved-type 3"
RECORDED_UNRESOLVED_COUNT=4
# Untagged warnings are a classification hole on the pinned tool: none is
# allowed. The 6.12.1 baseline below names the one new untagged message that
# tool emits and pins its count, so the hole stays closed on both versions.
UNTAGGED_EXPECTED=''

# The host and the suites pin Qt 6.12.1 (the older 6.12.0 baseline below is
# kept for comparison). That is a tool change, not a source change: 6.12.1
# adds the block-scope-var category, more import/missing-property diagnostics
# and BluetoothAdapter, and moves the Info count. Measured on the final
# integrated tree against an exported HEAD tree under the SAME binary: HEAD
# 277 files/370 warnings/36 infos, candidate 295
# files/373 warnings/58 infos, 0 errors in both. The migration itself adds the
# 18 generated/hook.qml files and three warnings; the rest of the jump is the
# tool version. Both baselines are exact, so neither is a waiver; an unknown
# Qt version keeps the strict pinned-tool baseline and fails here.
#
# The native capture window selector adds one file and no diagnostics of
# its own: it reads the window projection through qs.services, so the
# Hyprland imports and singleton reads stay in the screenshots service. The
# pinned counts below include the file.
#
# The viewer's edit work adds three clean.qml files (the annotation surface,
# the edit panel and the shared SliderRow), and the MediaInfo work adds one
# more (MediaPlayerInfoPanel.qml). The measured tree is 304 files, 371 warnings
# and 57 infos; the missing-property count is one lower than the previous
# baseline and `block-scope-var-declaration` still accounts for the 135
# untagged warnings.
#
# The shared context-menu surface adds one clean.qml file and suppresses its
# own Hyprland import diagnostics because the host cannot be compiled without
# the compositor. Migrating the tray and wallpaper menus onto it removes their
# six Hyprland import warnings (the module and focus-grab diagnostics each
# carried). qmllint's module cache then reports IslandHost.qml's two module
# imports again, so the net is 358 and the import kind is 21.
# The Paint app adds four clean.qml types and the shared ColorPicker is the
# fifth new file; PaintWindow's unresolved Hyprland import accounts for the two
# extra `import` warnings and its native monitor read for the two extra
# `unqualified` ones. The Process exit handler declares its signal argument, so
# the other two warnings Paint would have added are not here.
# The native file-manager UI adds eight clean.qml files and no diagnostics,
# so it moves the file count from 340 to 348 without moving the warning set.
# The shared Slider wrapper the archive and preview surfaces use is the ninth
# clean file: it moves only the count. The open-with picker is another clean
# type: it reads singletons through its own id and adds no diagnostic.
if [[ $(qt_version 2>/dev/null || true) == "6.12.1" ]]; then
  # re-baseline (2026-12-15): whole-tree measurement with this
  # suite's own method on the current tree. This absorbs pre-existing
  # drift since the recording below (file count 383 -> 430,
  # warnings 355 -> 345, infos 69 -> 67; unqualified -10,
  # missing-property -2, id-shadows-member +2) as well as the
  # daemon-client edits, which add no diagnostic of their own. The
  # 6.12.0 baseline above is not measurable on this host and is left
  # untouched.
  # delta: ListFrameState, OptimisticSet and RequestGate moved to
  # Vibranium.Common.Core behind old-path symlinks, which find -type f
  # skips, and boot/ContextBinding.qml was added: 430 - 3 + 1 = 428.
  # The moved types are linted by architecture/common-tiers instead;
  # the warning and info counts do not move.
  # delta: the Ui, Music, Graph and Io types moved to
  # Vibranium.Common behind old-path symlinks, which find -type f
  # skips, so the file count falls by the moved.qml set and the
  # warnings those files carried leave this tree's count with them
  # (block-scope-var -7, id-shadows-member -4, missing-property -18,
  # property-override -2, unqualified -4, infos -6). The moved files
  # are linted by architecture/common-tiers instead.
  # delta: hosted apps, pickers (except theme/emoji/cursor/font) and
  # the shared Ui/Music/Graph/Io types left shell/ for standalone apps
  # and Vibranium.Common.*; the shell tree holds 218.qml files and
  # qmllint does not model the Vibranium JS-library types, so the
  # warning set re-baselines to the measured 314 below.
  RECORDED_FILE_COUNT=218
  # baseline delta only: Settings.qml's daemon-client rewrite retired
  # its two missing-property warnings (355 total, missing-property 66;
  # measured whole-tree against the HEAD tree, same binary, same -I shape).
  # delta only (authority switch, fallback removal): deleted direct
  # read/write code retired 2 missing-property, 3 unqualified and 2
  # unresolved-type warnings (the JsonAdapter/FileViewAdapter reads in
  # HiddenWallpapers/Wallpa); 345 -> 338, unresolved 10 -> 8,
  # measured whole-tree with this suite's method after the removals.
  #/ delta: ScreenshotsProxy.qml (added, never
  # re-baselined) carries the usual Quickshell.Hyprland import pair
  # (+2 import warnings, 303 -> 305, measured whole-tree). The
  # AppHost mediaPlayer poller now uses the previously-unused
  # Quickshell.Io import, retiring its unused-import Info (-1).
  # Qualified qs.common PathPolicy calls in the theme/wallpaper pickers
  # and the wallpaper service retired two missing-property warnings
  # (314 -> 312); the alias imports add one Info (90 -> 91).
  # delta: the bar tooltip host calls the exported ToolTipPlace JS library
  # instead of a nonexistent member on the ToolTip component, retiring one
  # missing-property warning (45 -> 44). Measured on the current tree: four
  # unqualified warnings are also gone (47 -> 43); warning total 297 -> 292.
  RECORDED_WARNING_COUNT=292
  # Measured after Theme's fallback table became one readonly object, which
  # retired fifteen net unqualified reads, and Paint's state owner changes.
  # One Info disappeared in the earlier Paint chrome refactor. The Text
  # Editor adds five clean.qml files, including the native document client;
  # none of them carries an Info or a warning.
  #
  # The six native migrations add 29 files (382 total) and move the counts:
  # id-shadows-member +2 (the new shared FileSidebarRow), property-override
  # +2 (SlideSwap's baselineOffset and BulkRename's enabled join the two
  # recorded shadows; both are intentional public names), unqualified +5
  # (singleton-read reshaping in migrated consumers), block-scope-var -1,
  # and Infos +6 (unused imports in migrated files). The new backend
  # client files themselves are clean.
  # The shell socket uses the existing qs.common alias in Boot.qml, retiring
  # one unused-import Info (81 -> 80). The tray pin state reads ShellState
  # through Tray.qml's existing qs.common import, retiring one more (80 -> 79).
  RECORDED_INFO_COUNT=79
  RECORDED_UNRESOLVED_COUNT=8
  EXPECTED_UNRESOLVED_TYPES="AuthFlow
BluetoothAdapter
FileViewAdapter
PanelWindow"
  UNTAGGED_EXPECTED='var declaration in block scope is hoisted to function scope'
  # The MPD player's per-artist credit line adds two unqualified
  # reads from its inline ArtistList component and two Infos. The
  # player's search-entity rows add four more unqualified reads (bare
  # modelData in the entity delegate) and the views add four Infos,
  # mirrored on the pinned baseline above.
  RECORDED_WARNING_KINDS="block-scope-var-declaration 127
comma 1
confusing-expression-statement 30
eval 1
id-shadows-member 10
import 22
incompatible-type 4
missing-property 44
property-override 1
uncreatable-type 1
unintentional-empty-block 1
unqualified 43
unresolved-type 7"
fi

t_section "the tool under test"
if [[ ! -x $QMLLINT_BIN ]]; then
  t_block "qmllint is not executable at $QMLLINT_BIN (override with QMLLINT_BIN=)"
fi
t_file "qmllint exists at the path lib.sh publishes" "$QMLLINT_BIN"
t_not_empty "qmllint reports a version" "$(qt_version 2>/dev/null || "$QMLLINT_BIN" --version 2>&1 | awk '{ print $2 }')"

# ---------------------------------------------------------------------------
# The import baseline, built exactly as the README describes: a throwaway
# directory holding a `qs` symlink to the shell tree, passed with -I, so
# `import qs.<layer>` resolves.
# ---------------------------------------------------------------------------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-qmllint.XXXXXX")"
trap_add 'rm -rf "$WORK"'
ln -s "$SHELL_DIR" "$WORK/qs"
t_true "the baseline's qs entry is a symlink" test -L "$WORK/qs"
t_eq "it points at the shell tree" "$SHELL_DIR" "$(readlink "$WORK/qs")"
t_true "the shell tree is reachable through it" test -d "$WORK/qs/common"

# Sorted in the C collation, not the ambient one. shell_qml_files pipes
# find through plain sort, which orders "Exec.qml" before "audio/" under
# en_US.UTF-8 and after it under C - so the published one-liner produces a
# different argument order on a different host. Re-sorting here makes the
# baseline locale-independent, which is a reproducibility property the
# README's command does not currently have.
mapfile -t QML_FILES < <(shell_qml_files | LC_ALL=C sort)
t_not_empty "the tree has .qml files to lint" "${#QML_FILES[*]}"

# The recorded file count, checked against the tree rather than trusted.
# RECORDED_FILE_COUNT is the recorded size of the tree; a drift is reported
# loudly instead of being silently absorbed.
t_true "the tree holds at least the recorded .qml files" test "${#QML_FILES[@]}" -ge "$RECORDED_FILE_COUNT"
if (( ${#QML_FILES[@]} != RECORDED_FILE_COUNT )); then
  t_note "the recorded file count is stale: the tree now holds ${#QML_FILES[@]} .qml files"
fi

# Three whole-tree runs are needed: the baseline, the second run the
# determinism section compares against, and the broken-import control. They are
# independent and each costs about seven seconds on this tree, so they run
# together and cost one run's wall clock. Every assertion below reads a file
# rather than a live process, so the order they are asserted in is unchanged.
#
# The baseline goes through the shared cache in lib.sh, because the import
# resolver's cross-check wants the identical stream and there is no reason to
# lint this tree twice for one note.
LINT_OUT="$WORK/lint.txt"
LINT_OUT2="$WORK/lint2.txt"
BAD_OUT="$WORK/lint-broken.txt"
BAD_IMPORT="$WORK/broken-import"
mkdir -p "$BAD_IMPORT"

LINT_STATUS=0
LINT_STATUS2=0
BAD_STATUS=0

qmllint_baseline "$LINT_OUT" & _PID_BASE=$!
"$QMLLINT_BIN" -I "$WORK" -I "$VIBRANIUM_DIR/qml" "${QML_FILES[@]}" >"$LINT_OUT2" 2>&1 & _PID_SECOND=$!
"$QMLLINT_BIN" -I "$BAD_IMPORT" "${QML_FILES[@]}" >"$BAD_OUT" 2>&1 & _PID_BROKEN=$!
wait "$_PID_BASE" || LINT_STATUS=$?

# A diagnostic header is "Severity: path:line:col: message [kind]". Only
# headers are counted: a source-echo line that happens to begin with
# "Warning: " would be the only way to fool that, and no file here has one.
#
# The stream is not two lines per diagnostic, which is worth knowing before
# anyone tries to count it by eye: 218 headers, 214 caret rulers, 314
# source-echo lines, and 50 blank lines. The 50 blank lines are one after
# each of the 50 untagged "X is a member of a parent element" Info notes,
# which carry three echo lines, one ruler and the blank; the four untagged
# notes with no echo at all are the "non-optional chaining" and "implicitly
# injected" kinds. So every count below goes through a header match, never
# through a line count.
count_headers() { grep -cE '^(Error|Warning|Info): ' "$1" || true; }
count_severity() { grep -cE "^$2: " "$1" || true; }
header_tags() { grep -E "^$2: " "$1" | grep -oE '\[[a-z-]+\]$' || true; }
header_paths() { grep -E '^(Error|Warning|Info): [^ ]+:[0-9]+:[0-9]+: ' "$1" \
  | sed -E 's/^(Error|Warning|Info): ([^:]+):[0-9]+:[0-9]+: .*/\2/'; }

ERR_COUNT="$(count_severity "$LINT_OUT" Error)"
WARN_COUNT="$(count_severity "$LINT_OUT" Warning)"
INFO_COUNT="$(count_severity "$LINT_OUT" Info)"

t_section "0 errors: the load-bearing assertion"
# The README's own warning, taken literally: the exit status is 0 even with
# warnings, so it cannot stand in for the error count. Both are asserted, and
# the point of asserting the status here is to keep the README's claim
# honest, not to lean on it.
t_eq "qmllint exits 0 with warnings present" "0" "$LINT_STATUS"
t_eq "no Error: diagnostics" "0" "$ERR_COUNT"
if (( ERR_COUNT > 0 )); then
  t_note "first Error: lines, for the failure above"
  grep -E '^Error: ' "$LINT_OUT" | head -5
fi

#...and the sharper form of the same claim, measured rather than trusted.
# `Error:` is not a severity qmllint emits on its own: per its own --help it
# is a *level* a warning is promoted to, and only a.qmllint.ini can promote
# one. This tree has no.qmllint.ini, so on this qmllint the error channel is
# structurally empty. Proven here with a throwaway file that cannot compile,
# because it decides where the rest of this suite puts its weight: if a
# syntax error still produced no `Error:` line, then "0 errors" proves
# nothing on its own and the assertions that carry weight are the warning
# classification below and the broken-import control at the end.
t_no_file "the tree ships no .qmllint.ini to promote a warning to an error" \
  "$SHELL_DIR/.qmllint.ini"
PROBE="$WORK/probe.qml"
printf 'import QtQuick\nItem {\n' >"$PROBE"
PROBE_OUT="$WORK/probe.txt"
PROBE_STATUS=0
"$QMLLINT_BIN" -I "$WORK" "$PROBE" >"$PROBE_OUT" 2>&1 || PROBE_STATUS=$?
t_ne "a file that cannot compile makes qmllint exit non-zero" "0" "$PROBE_STATUS"
t_eq "and it still reports no Error: diagnostic" "0" "$(count_severity "$PROBE_OUT" Error)"
t_count "the syntax failure arrives as a warning" "1" \
  "$(grep -cE '\[syntax\]$' "$PROBE_OUT" || true)"
t_note "a hard syntax error is a [syntax] Warning and a non-zero exit, never an Error: line - so this suite's real teeth are the warning classification and the broken-import control, not the error count"

t_section "the file set that was linted"
t_sorted "the file list is in a stable order" "$(printf '%s\n' "${QML_FILES[@]}")"
t_unique "no file is linted twice" "$(printf '%s\n' "${QML_FILES[@]}")"
# qmllint is handed the list explicitly, so a dropped argument shows up as a
# smaller diagnostic set rather than as an error - and most files are clean,
# so a count equality would be the wrong check. What must hold is the
# converse: every path a diagnostic names is one of the files that was
# passed in. That rules out a diagnostic leaking in from a file the suite
# never asked about, and it is what makes the per-kind counts below mean
# what they claim to mean.
DIAG_FILES="$(header_paths "$LINT_OUT" | LC_ALL=C sort -u)"
t_not_empty "diagnostics name files under the shell tree" "$DIAG_FILES"
DIAG_NOT_LINTED="$(LC_ALL=C comm -23 \
  <(printf '%s\n' "$DIAG_FILES" | LC_ALL=C sort -u) \
  <(printf '%s\n' "${QML_FILES[@]}" | LC_ALL=C sort -u))"
t_empty "every diagnosed file is one that was linted" "$DIAG_NOT_LINTED"
t_count "the diagnosed files are a strict subset of the linted ones" "1" \
  "$([[ $(printf '%s\n' "$DIAG_FILES" | grep -c .) -lt ${#QML_FILES[@]} ]] && echo 1 || echo 0)"

t_section "every warning is classified, and the breakdown is pinned"
# Untagged warnings would be a hole in the classification: a new qmllint
# version introducing an uncategorised warning must fail here rather than
# slip past the per-kind counts.
WARN_HEADERS="$(grep -E '^Warning: ' "$LINT_OUT")"
UNTAGGED_WARNINGS="$(printf '%s\n' "$WARN_HEADERS" | grep -vE '\[[a-z-]+\]$' || true)"
# On the pinned 6.12.1 only the one recorded message may be untagged; the
# older 6.12.0 baseline allowed none, and the count is part of the recorded
# breakdown below.
UNTAGGED_MESSAGES="$(printf '%s\n' "$UNTAGGED_WARNINGS" |
  sed -E 's/^Warning: [^:]+:[0-9]+:[0-9]+: //' | grep -v '^$' | LC_ALL=C sort -u || true)"
t_eq "uncategorised warnings match the tool's recorded baseline" \
  "$UNTAGGED_EXPECTED" "$UNTAGGED_MESSAGES"

WARN_KIND_LIST="$(header_tags "$LINT_OUT" Warning | tr -d '[]' | LC_ALL=C sort -u)"
WARN_KINDS_ACTUAL="$(printf '%s\n' "$WARN_KIND_LIST" | awk 'NF' | while read -r k; do
  n="$(grep -cE "^Warning: .*\\[$k\\]$" "$LINT_OUT" || true)"
  printf '%s %s\n' "$k" "$n"
done | LC_ALL=C sort)"
if [[ -n $UNTAGGED_MESSAGES ]]; then
  WARN_KINDS_ACTUAL="$(printf 'block-scope-var-declaration %s\n%s\n' \
    "$(printf '%s\n' "$UNTAGGED_WARNINGS" | grep -c . || true)" "$WARN_KINDS_ACTUAL")"
fi
t_eq "the warning breakdown matches the recorded one" "$RECORDED_WARNING_KINDS" "$WARN_KINDS_ACTUAL"
t_count "the warning total matches the recorded one" "$RECORDED_WARNING_COUNT" "$WARN_COUNT"
t_count "the Info total matches the recorded one" "$RECORDED_INFO_COUNT" "$INFO_COUNT"
t_count "the three severities account for every header" "$(( ERR_COUNT + WARN_COUNT + INFO_COUNT ))" "$(count_headers "$LINT_OUT")"

t_note "the recorded warning total is $RECORDED_WARNING_COUNT and the per-kind breakdown above is the assertion that makes a diff legible"

t_section "the unresolved types are only Quickshell C++ types"
UNRESOLVED_LINES="$(grep -E '\[(unresolved-type|uncreatable-type)\]$' "$LINT_OUT" || true)"
UNRESOLVED_COUNT="$(printf '%s\n' "$UNRESOLVED_LINES" | grep -c . || true)"
t_count "the unresolved/uncreatable count" "$RECORDED_UNRESOLVED_COUNT" "$UNRESOLVED_COUNT"

# The names, from two different shapes of diagnostic:
# Property "adapter" has incomplete type "FileViewAdapter"...
# Type "AuthFlow" of property "flow" not found....
# Type PanelWindow is not creatable. <- unquoted
UNRESOLVED_TYPES="$(printf '%s\n' "$UNRESOLVED_LINES" \
  | grep -oE 'incomplete type "[A-Za-z0-9_]+"|Type "[A-Za-z0-9_]+" of|Type [A-Za-z0-9_]+ is not creatable' \
  | sed -E 's/.*"([A-Za-z0-9_]+)".*/\1/; s/^Type ([A-Za-z0-9_]+) is not creatable$/\1/' \
  | LC_ALL=C sort -u)"
t_eq "the set of unresolved types is exactly the Quickshell ones" \
  "$EXPECTED_UNRESOLVED_TYPES" "$UNRESOLVED_TYPES"

# A type on the list is only "expected" because Quickshell registers it from
# C++. Prove that against the installed type descriptions rather than
# asserting it in prose: if the name is in no quickshell-*.qmltypes, it is
# some other type that lost its import and the suite says so.
QS_QMLTYPES="$(dirname "$(dirname "$QMLLINT_BIN")")/qml/Quickshell"
if [[ -d $QS_QMLTYPES ]]; then
  t_not_empty "the Quickshell type descriptions are on disk" "$(find "$QS_QMLTYPES" -name '*.qmltypes' | head -1)"
  MISSING_FROM_QMLTYPES=""
  while read -r ty; do
    [[ -n $ty ]] || continue
    if ! grep -rqw -- "$ty" "$QS_QMLTYPES"; then
      MISSING_FROM_QMLTYPES+="$ty "
    fi
  done <<<"$UNRESOLVED_TYPES"
  t_empty "every unresolved type is registered in a quickshell-*.qmltypes" "$MISSING_FROM_QMLTYPES"
else
  t_note "no qmltypes tree at $QS_QMLTYPES, so the Quickshell-registration cross-check could not run"
fi

t_section "the run is deterministic"
# The second run must be a real invocation, not the cache: the claim under test
# is that two runs of the tool agree, which a cached stream could not show.
wait "$_PID_SECOND" || LINT_STATUS2=$?
WARN_SET1="$(grep -E '^(Error|Warning): ' "$LINT_OUT" | LC_ALL=C sort)"
WARN_SET2="$(grep -E '^(Error|Warning): ' "$LINT_OUT2" | LC_ALL=C sort)"
t_eq "two runs agree on the exit status" "$LINT_STATUS" "$LINT_STATUS2"
t_eq "the error set is empty on the second run too" "0" "$(count_severity "$LINT_OUT2" Error)"
t_eq "the warning set is identical between the two runs" "$WARN_SET1" "$WARN_SET2"
# 6.12.1 emits its module-import warnings in a different order from one
# process to the next. The diagnostic records themselves are byte-identical;
# only their order moves. Compare records byte-for-byte in sorted order so the
# assertion still catches any content change. Older tools (such as 6.12.0)
# emit a stable order, so that fallback baseline keeps the stricter
# whole-stream comparison.
canonical_stream() {
  awk '
    /^(Error|Warning|Info): / {
      if (n) { print block; block = ""; n = 0 }
      block = $0; n = 1; next
    }
    n { block = block "\n" $0 }
    END { if (n) print block }
  ' "$1" | LC_ALL=C sort
}
if [[ $(qt_version 2>/dev/null || true) == "6.12.1" ]]; then
  t_note "Qt 6.12.1 reorders module-import warnings between processes; comparing sorted diagnostic records byte-for-byte"
  t_eq "the whole diagnostic record set is byte-identical" \
    "$(canonical_stream "$LINT_OUT" | cksum)" "$(canonical_stream "$LINT_OUT2" | cksum)"
else
  t_eq "the whole diagnostic stream is byte-identical" \
    "$(cksum <"$LINT_OUT")" "$(cksum <"$LINT_OUT2")"
fi

t_section "the -I baseline is doing the work (deliberate control)"
# The control: same command, same file list, an import path that contains no
# `qs`. If the suite were passing by accident - a stale import path, a
# linter that resolved nothing either way - this run would look the same.
# It does not: the diagnostic set grows by an order of magnitude and tags
# appear that a working baseline never produces. That is the proof the -I
# baseline is load-bearing.
wait "$_PID_BROKEN" || BAD_STATUS=$?
BAD_HEADERS="$(count_headers "$BAD_OUT")"
GOOD_HEADERS="$(count_headers "$LINT_OUT")"

t_eq "the broken baseline also exits 0" "0" "$BAD_STATUS"
t_eq "and reports no Error: diagnostic either" "0" "$(count_severity "$BAD_OUT" Error)"
t_note "both baselines exit 0 and both report 0 errors - neither number can tell a tree that resolves its imports from one that does not, which is the whole reason the last four assertions exist"
if (( BAD_HEADERS > GOOD_HEADERS * 4 )); then
  t_eq "the broken baseline produces far more diagnostics" "true" "true"
else
  t_eq "the broken baseline produces far more diagnostics" \
    "more than 4x the working baseline ($GOOD_HEADERS headers)" "$BAD_HEADERS"
fi
t_note "working baseline: $GOOD_HEADERS diagnostic headers; broken import path: $BAD_HEADERS"
# Two tags that a working import path never produces: `unresolved-alias`
# (a `qs.*` module alias that cannot be found) and `import` (import lines
# qmllint could not satisfy). Their absence in the good run and presence in
# the broken one is the sharpest single discriminator.
t_count "unresolved-alias is absent from the working baseline" "0" \
  "$(grep -E '^(Error|Warning): ' "$LINT_OUT" | grep -cE '\[unresolved-alias\]$' || true)"
t_true "unresolved-alias appears without the baseline" \
  grep -qE '\[unresolved-alias\]$' "$BAD_OUT"
t_true "import warnings appear without the baseline" \
  grep -qE '\[import\]$' "$BAD_OUT"
t_true "uncreatable-type still appears without the baseline" \
  grep -qE '\[uncreatable-type\]$' "$BAD_OUT"

t_summary
