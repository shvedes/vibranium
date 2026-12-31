#!/bin/bash
# Suite: glide-gate - ordinary duration customization cannot bypass MotionPolicy.
#
# Glide and ColorAnim are the shared number/color tweens, and each carries
# the shell's one motion gate inside itself:
#
# duration: MotionPolicy.duration(root.ms)
#
# That binding only reaches a consumer if the consumer does not replace it.
# Writing `Glide { duration: Ui.slowMs }` silently assigns over the binding
# the primitive declared, so the site animates at the requested pace even
# when the user has turned motion off - and nothing at the call site says
# the gate is gone. The pace a consumer wants is `ms:` instead, which the
# primitive runs through MotionPolicy itself. Seventy sites spelled the old
# way before this suite existed; this suite is what keeps the count at zero
# outside the exemptions below rather than creeping back one override at a
# time.
#
# EXEMPTIONS. The scan asserts zero Glide/ColorAnim `duration:` overrides in
# shell/common/** and shell/features/** OUTSIDE this explicit list:
#
# common/ui/Glide.qml the primitive definition itself: its
# common/ui/ColorAnim.qml internal `duration:` binding IS the
# gate, not an override of it
# features/apps/ytMusic/SearchPage.qml
# one border Behavior: the Behavior
# itself carries enabled: MotionPolicy.enabled,
# so the ColorAnim duration inside it
# cannot run with motion off; the site
# moves to ms: with the app in
#
# The feature exemptions this suite was written with (mediaPlayer,
# fileManager) were deleted when those trees migrated to `ms:`; only a
# NEW override outside the primitives fails. The count inside the
# exemptions is reported as a note, never pinned.
#
# This is a SOURCE suite because the defect is syntactic: an override either
# replaces the binding in the source or it does not, and the scan can read
# that directly. A construction probe would only observe the symptom (a
# tween still moving with motion off) on whichever surface it happened to
# build, and would miss every other site.
#
# The scan is brace-aware awk, in the shape assets-test.sh uses for Icon
# blocks: brace depth is tracked so a `Glide {` on one line and its
# `duration:` three lines later are read as one block, and only a
# `duration:` at the Glide/ColorAnim block's own top level counts - one
# buried in a nested handler block is not a property assignment on the
# animation. Quoted strings and // and /* */ comments are stripped first,
# so braces and the word `duration:` inside prose do not count either.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "glide-gate" "a consumer duration override cannot replace the MotionPolicy gate Glide/ColorAnim carry"

GLIDE="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/Glide.qml"
COLORANIM="$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorAnim.qml"

t_section "the primitives carry the gate consumers must not replace"

t_file "the Glide primitive exists" "$GLIDE"
t_file "the ColorAnim primitive exists" "$COLORANIM"
GLIDE_SRC="$(<"$GLIDE")"
COLORANIM_SRC="$(<"$COLORANIM")"
# The positive control: if either primitive loses its internal binding, the
# zero-override assertion below becomes vacuous - there would be no gate
# left for an override to bypass, and `ms:` would pace an ungated tween.
# Pinning the spelling here is what makes the scan mean anything.
t_contains "Glide declares its pace-requested duration" "property int ms" "$GLIDE_SRC"
t_contains "Glide gates that pace through MotionPolicy" \
  "duration: MotionPolicy.duration(root.ms)" "$GLIDE_SRC"
t_contains "ColorAnim declares its pace-requested duration" "property int ms" "$COLORANIM_SRC"
t_contains "ColorAnim gates that pace through MotionPolicy" \
  "duration: MotionPolicy.duration(root.ms)" "$COLORANIM_SRC"

# ---------------------------------------------------------------------------
# The scanner, shared by the fixture control and the tree scan below.
# Reports every top-level `duration:` inside a Glide/ColorAnim block as
# "file:line:Type".
# ---------------------------------------------------------------------------
GLIDE_GATE_AWK=$(cat <<'AWK'
# Brace-aware scan for Glide/ColorAnim duration overrides.
#
# Depth is tracked from each block's own opening brace, so a multi-line
# block (`Glide {` here, `duration:` three lines later) reads as one block
# and a `duration:` belonging to a nested handler block is not mistaken
# for the animation's. Double-quoted strings are stripped first so a "//"
# or a brace inside a literal cannot open a comment or a block; /* */
# comments are then removed with state carried across lines (a "//"
# earlier on the line wins, so a "/*" mentioned in prose never opens one);
# single-quoted strings go last, once comments - and their apostrophes -
# are already gone.
FNR == 1 { depth = 0; glide_at = 0; glide_type = ""; pending = 0; pending_type = ""; in_block = 0 }
{
  s = $0
  gsub(/"([^"\\]|\\.)*"/, "\"\"", s)
  while (1) {
    if (in_block) {
      e = index(s, "*/")
      if (e == 0) { s = ""; break }
      s = substr(s, e + 2); in_block = 0
      continue
    }
    b = index(s, "/*"); lc = index(s, "//")
    if (lc > 0 && (b == 0 || lc < b)) { s = substr(s, 1, lc - 1); break }
    if (b == 0) break
    tail = substr(s, b + 2)
    e = index(tail, "*/")
    if (e == 0) { s = substr(s, 1, b - 1); in_block = 1; break }
    s = substr(s, 1, b - 1) substr(tail, e + 2)
  }
  gsub(/'([^'\\]|\\.)*'/, "''", s)
  rest = s
  while (match(rest, /(^|[^A-Za-z0-9_])(Glide|ColorAnim)[[:space:]]*\{|(^|[^A-Za-z0-9_])(Glide|ColorAnim)([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])duration[[:space:]]*:|[{}]/)) {
    tok = substr(rest, RSTART, RLENGTH)
    if (tok ~ /(Glide|ColorAnim)[[:space:]]*\{/) {
      depth++
      glide_at = depth
      glide_type = (tok ~ /ColorAnim/) ? "ColorAnim" : "Glide"
      pending = 0
    } else if (tok ~ /(Glide|ColorAnim)/) {
      pending = 1
      pending_type = (tok ~ /ColorAnim/) ? "ColorAnim" : "Glide"
    } else if (tok ~ /duration[[:space:]]*:$/) {
      pending = 0
      if (glide_at > 0 && depth == glide_at) printf "%s:%d:%s\n", FILENAME, FNR, glide_type
    } else if (tok == "{") {
      depth++
      if (pending) { glide_at = depth; glide_type = pending_type; pending = 0 }
    } else if (tok == "}") {
      pending = 0
      if (glide_at > 0 && depth == glide_at) glide_at = 0
      if (depth > 0) depth--
    }
    rest = substr(rest, RSTART + RLENGTH)
  }
}
AWK
)

# ---------------------------------------------------------------------------
# Scanner control: a fixture the tree cannot silently stop resembling.
# ---------------------------------------------------------------------------
t_section "the scanner catches overrides, single-line and multi-line alike"

FIXTURE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-glide-gate.XXXXXX")"
trap_add 'rm -rf "$FIXTURE_DIR"'
FIXTURE="$FIXTURE_DIR/cases.qml"
cat >"$FIXTURE" <<'QML'
Item {
  // Glide { duration: Ui.slowMs }
  Behavior on opacity { Glide { duration: Ui.fastMs } }
  Behavior on width {
    Glide {
      duration: Ui.slowMs
    }
  }
  Behavior on color {
    ColorAnim {
      duration: Ui.normalMs
      easing.type: Easing.OutCubic
    }
  }
  Behavior on height { Glide { ms: Ui.slowMs } }
  Behavior on x {
    Glide {
      ms: Ui.slowMs
      onStarted: { var d = 1 }
    }
  }
  Text { text: "Glide { duration: Ui.slowMs }" }
  /* Glide { duration: Ui.slowMs } */
  Behavior on y { Glide { objectName: "close } brace in string"; duration: Ui.fastMs } }
}
QML
FIXTURE_HITS="$(awk "$GLIDE_GATE_AWK" "$FIXTURE")"
t_contains "a single-line Glide override is caught" "$FIXTURE:3:Glide" "$FIXTURE_HITS"
t_contains "a multi-line Glide override is caught" "$FIXTURE:6:Glide" "$FIXTURE_HITS"
t_contains "a multi-line ColorAnim override is caught" "$FIXTURE:11:ColorAnim" "$FIXTURE_HITS"
# Line 24 carries a "}" inside a string literal before its real duration:;
# a scanner that counted braces inside strings would lose the block there.
t_contains "an override after a brace inside a string is caught" "$FIXTURE:24:Glide" "$FIXTURE_HITS"
# Exactly those four: the `ms:` sites (lines 15, 17-20), the line and block
# comments (2, 23) and the string literal (22) must none of them count.
t_eq "and nothing else in the fixture counts" "4" \
  "$(printf '%s\n' "$FIXTURE_HITS" | grep -c .)"

# ---------------------------------------------------------------------------
# The tree scan.
# ---------------------------------------------------------------------------
t_section "no consumer overrides duration on Glide/ColorAnim outside the exemptions"

mapfile -t QML_FILES < <(find "$SHELL_DIR/common" "$SHELL_DIR/features" -name '*.qml' -type f | LC_ALL=C sort)
# A scan that quietly matched no files would pass the zero assertion
# vacuously; the control above proves the scanner, this proves it ran.
t_true "the scan covered the common and features trees" test "${#QML_FILES[@]}" -gt 0

HITS="$(awk "$GLIDE_GATE_AWK" "${QML_FILES[@]}")"
VIOLATIONS=""
EXEMPTED=0
while IFS= read -r hit; do
  [[ -n $hit ]] || continue
  case $hit in
    "$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/Glide.qml:"* | \
    "$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common/Ui/ColorAnim.qml:"* | \
    "$VIBRANIUM_DIR/src/apps/yt-music/qml/YtMusic/SearchPage.qml:"*)
      EXEMPTED=$((EXEMPTED + 1))
      ;;
    *)
      VIOLATIONS+="$hit"$'\n'
      ;;
  esac
done <<<"$HITS"
VIOLATIONS="${VIOLATIONS%$'\n'}"
t_eq "zero Glide/ColorAnim duration overrides outside the exemptions" "" "$VIOLATIONS"
# Reported, not pinned: the fenced trees shrink this to zero when their
# migration lands, and pinning today's count would make that a failure.
t_note "$EXEMPTED Glide/ColorAnim duration override(s) sit inside the exemptions (the primitives and the documented sites above)"

t_summary
