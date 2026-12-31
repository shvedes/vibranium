#!/bin/bash

# Test suite for the C++ template engine (vibranium theme render)
#
# Exercises the template engine: plain substitution, format suffixes
# (_strip/_upper/_lower/_0x/_rgb/_hsl/_hwb, per-channel scalars), pipe
# operations (alpha, lightness, RGB channel nudges, HSL/HWB manipulators),
# non-hex passthrough, and unresolvable-token preservation.

SELF="${0##*/}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -n ${VB_TEMPLATE_ENGINE_BIN:-} && -x $VB_TEMPLATE_ENGINE_BIN ]]; then
  VIBRANIUM_BIN="$VB_TEMPLATE_ENGINE_BIN"
elif [[ -n ${VB_TEST_ARTIFACT_VIBRANIUM:-} && -x "$VB_TEST_ARTIFACT_VIBRANIUM/bin/vibranium" ]]; then
  VIBRANIUM_BIN="$VB_TEST_ARTIFACT_VIBRANIUM/bin/vibranium"
elif [[ -x "$ROOT/src/services/vibranium/build/bin/vibranium" ]]; then
  VIBRANIUM_BIN="$ROOT/src/services/vibranium/build/bin/vibranium"
else
  echo "vibranium binary not found; build src/services/vibranium first" >&2
  exit 1
fi
TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/vb_test_tpl.XXXXXX")
trap 'rm -rf "$TMPDIR"' EXIT

PASS=0
FAIL=0
TOTAL=0

_g=$'\e[0;32m'
_r=$'\e[0;31m'
_y=$'\e[0;33m'
_c=$'\e[0;36m'
_z=$'\e[90m'
_R=$'\e[0m'

section() { printf "\n${_c}=== %s ===${_R}\n\n" "$1"; }

# Build a subs file and outmap, create templates, then run the C++ engine.
# Usage: _run \
# --subs key val key val... -- \
# --outmap tpl_name out_name tpl_name out_name... -- \
# --tpl name content name content...
_run() {
  local phase="" subs_file="$TMPDIR/subs" outmap_file="$TMPDIR/outmap"

  : >"$subs_file"
  : >"$outmap_file"

  local args=("$@")
  local i=0

  while [[ $i -lt ${#args[@]} ]]; do
    case "${args[$i]}" in
    --subs)
      phase="subs"; ((i++)); continue ;;
    --outmap)
      phase="outmap"; ((i++)); continue ;;
    --tpl)
      phase="tpl"; ((i++)); continue ;;
    --)
      ((i++)); continue ;;
    esac

    if [[ $phase == "subs" ]]; then
      local key="${args[$i]}" val="${args[$((i+1))]}"
      printf '%s\x01%s\n' "$key" "$val" >>"$subs_file"
      ((i+=2))
    elif [[ $phase == "outmap" ]]; then
      local name="${args[$i]}" out="${args[$((i+1))]}"
      printf '%s\x01%s\n' "$TMPDIR/tpl_$name" "$TMPDIR/out_$out" >>"$outmap_file"
      ((i+=2))
    elif [[ $phase == "tpl" ]]; then
      local name="${args[$i]}" content="${args[$((i+1))]}"
      printf '%s' "$content" >"$TMPDIR/tpl_$name"
      ((i+=2))
    fi
  done

  # Collect all template files
  local tpl_files=()
  for f in "$TMPDIR"/tpl_*; do
    [[ -f $f && $f != "$TMPDIR/subs" && $f != "$TMPDIR/outmap" ]] && tpl_files+=("$f")
  done

  "$VIBRANIUM_BIN" theme render "$subs_file" "$outmap_file" "${tpl_files[@]}" >/dev/null 2>/dev/null
}

_read_out() { cat "$TMPDIR/out_$1" 2>/dev/null; }

_clean() { rm -f "$TMPDIR"/tpl_* "$TMPDIR"/out_* "$TMPDIR"/subs "$TMPDIR"/outmap; }

log_case() {
  local label="$1" expected="$2" actual="$3"
  TOTAL=$((TOTAL + 1))
  if [[ $actual == "$expected" ]]; then
    PASS=$((PASS + 1))
    printf "  ${_z}[%02d]${_R} ${_g}PASS${_R}  %s\n" "$TOTAL" "$label"
  else
    FAIL=$((FAIL + 1))
    printf "  ${_z}[%02d]${_R} ${_r}FAIL${_R}  %s\n" "$TOTAL" "$label"
    printf "       ${_z}expect: ${_R}%s\n" "$expected"
    printf "       ${_z}got:    ${_R}%s\n" "$actual"
  fi
}

summary() {
  printf "\n%s\n" "$(printf '=%.0s' {1..55})"
  printf "  ${_g}%d passed${_R}  ${_r}%d failed${_R}  %d total\n" "$PASS" "$FAIL" "$TOTAL"
  printf "%s\n\n" "$(printf '=%.0s' {1..55})"
  ((FAIL == 0))
}

# =============================================================================
# 1. Basic substitution and format variants
# =============================================================================

section "basic - plain key, format suffixes"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
  -- \
  --outmap \
    basic basic \
    strip strip \
    upper upper \
    lower lower \
    zerox zerox \
    frgb frgb \
    fr fr \
    fg fg \
    fb fb \
    fh fh \
    fs fs \
    fl fl \
    fhsl fhsl \
    fhwb fhwb \
    fw fw \
  -- \
  --tpl \
    basic '{{ color4 }}' \
    strip '{{ color4_strip }}' \
    upper '{{ color4_upper }}' \
    lower '{{ color4_lower }}' \
    zerox '{{ color4_0x }}' \
    frgb '{{ color4_rgb }}' \
    fr '{{ color4_r }}' \
    fg '{{ color4_g }}' \
    fb '{{ color4_b }}' \
    fh '{{ color4_h }}' \
    fs '{{ color4_s }}' \
    fl '{{ color4_l }}' \
    fhsl '{{ color4_hsl }}' \
    fhwb '{{ color4_hwb }}' \
    fw '{{ color4_w }}'

log_case "plain hex key"         "#c94f6d"       "$(_read_out basic)"
log_case "strip suffix"          "c94f6d"        "$(_read_out strip)"
log_case "upper suffix"          "#C94F6D"       "$(_read_out upper)"
log_case "lower suffix"          "#c94f6d"       "$(_read_out lower)"
log_case "0x suffix"             "0xc94f6d"      "$(_read_out zerox)"
log_case "rgb format"            "201,79,109"    "$(_read_out frgb)"
log_case "r scalar"              "201"           "$(_read_out fr)"
log_case "g scalar"              "79"            "$(_read_out fg)"
log_case "b scalar"              "109"           "$(_read_out fb)"
log_case "h scalar"              "345"           "$(_read_out fh)"
log_case "s scalar"              "53"            "$(_read_out fs)"
log_case "l scalar"              "55"            "$(_read_out fl)"
log_case "hsl format"            "345,53,55"     "$(_read_out fhsl)"
log_case "hwb format"            "345,31%,21%"   "$(_read_out fhwb)"
log_case "w scalar"              "31"            "$(_read_out fw)"

# =============================================================================
# 2. Non-hex pass-through
# =============================================================================

section "non-hex - pass-through, upper, strip"

_clean

_run \
  --subs \
    font '"Fira Code"' \
  -- \
  --outmap \
    nh nh \
    nhu nhu \
    nhs nhs \
  -- \
  --tpl \
    nh '{{ font }}' \
    nhu '{{ font_upper }}' \
    nhs '{{ font_strip }}'

log_case "non-hex literal"   '"Fira Code"'  "$(_read_out nh)"
log_case "non-hex upper"     '"FIRA CODE"'  "$(_read_out nhu)"
log_case "non-hex strip"     '"Fira Code"'  "$(_read_out nhs)"

# =============================================================================
# 3. Pipe - alpha
# =============================================================================

section "pipe - alpha"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
  -- \
  --outmap \
    alpha alpha \
    alpha_rgb alpha_rgb \
  -- \
  --tpl \
    alpha '{{ color4|alpha=0.5 }}' \
    alpha_rgb '{{ color4_rgb|alpha=0.5 }}'

log_case "hex alpha 0.5"       "#c94f6d80"        "$(_read_out alpha)"
log_case "rgb alpha 0.5"       "201,79,109,0.5"   "$(_read_out alpha_rgb)"

# =============================================================================
# 4. Pipe - lightness (relative +/- and absolute)
# =============================================================================

section "pipe - lightness"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    hlm  hlm \
    hlp  hlp \
    hla  hla \
    rlm  rlm \
    rlp  rlp \
    rred rred \
    rgrn rgrn \
    rblu rblu \
    hlt  hlt \
    hdk  hdk \
    hst  hst \
    hds  hds \
    hhr  hhr \
    wwn  wwn \
    bbn  bbn \
    slp  slp \
  -- \
  --tpl \
    hlm  '{{ red|lightness=-0.05 }}' \
    hlp  '{{ red|lightness=+0.10 }}' \
    hla  '{{ red|lightness=0.80 }}' \
    rlm  '{{ red_rgb|lightness=-0.05 }}' \
    rlp  '{{ red_rgb|lightness=+0.10 }}' \
    rred '{{ red_rgb|red=+10 }}' \
    rgrn '{{ red_rgb|green=+20 }}' \
    rblu '{{ red_rgb|blue=+30 }}' \
    hlt  '{{ red_hsl|lighten=10 }}' \
    hdk  '{{ red_hsl|darken=10 }}' \
    hst  '{{ red_hsl|saturate=10 }}' \
    hds  '{{ red_hsl|desaturate=10 }}' \
    hhr  '{{ red_hsl|hue=60 }}' \
    wwn  '{{ red_hwb|whiten=10 }}' \
    bbn  '{{ red_hwb|blacken=10 }}' \
    slp  '{{ red_l|lightness=+0.10 }}'

log_case "hex lightness=-0.05"    "#e60000"        "$(_read_out hlm)"
log_case "hex lightness=+0.10"    "#ff3333"        "$(_read_out hlp)"
log_case "hex lightness=0.80"     "#ff9999"        "$(_read_out hla)"
log_case "rgb lightness=-0.05"    "230,0,0"        "$(_read_out rlm)"
log_case "rgb lightness=+0.10"    "255,51,51"      "$(_read_out rlp)"
log_case "rgb red=+10"            "255,0,0"        "$(_read_out rred)"
log_case "rgb green=+20"          "255,20,0"       "$(_read_out rgrn)"
log_case "rgb blue=+30"           "255,0,30"       "$(_read_out rblu)"
log_case "hsl lighten=10"         "0,100,60"       "$(_read_out hlt)"
log_case "hsl darken=10"          "0,100,40"       "$(_read_out hdk)"
log_case "hsl saturate=10"        "0,100,50"       "$(_read_out hst)"
log_case "hsl desaturate=10"      "0,90,50"        "$(_read_out hds)"
log_case "hsl hue=60"             "60,100,50"      "$(_read_out hhr)"
log_case "hwb whiten=10"          "0,10%,0%"       "$(_read_out wwn)"
log_case "hwb blacken=10"         "0,0%,10%"       "$(_read_out bbn)"
log_case "scalar l +0.10"         "60"             "$(_read_out slp)"

# =============================================================================
# 5. Unknown / unresolvable tokens
# =============================================================================

section "unknown tokens - left untouched"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
  -- \
  --outmap \
    uk  uk \
    ukp ukp \
    uks uks \
    bad bad \
  -- \
  --tpl \
    uk  '{{ nonexistent }}' \
    ukp '{{ nonexistent|lightness=0.5 }}' \
    uks '{{ color_unknown_rgb }}' \
    bad '{{ fontname_rgb }}'

log_case "unknown key"                "{{ nonexistent }}"              "$(_read_out uk)"
log_case "unknown key with pipe"      "{{ nonexistent|lightness=0.5 }}" "$(_read_out ukp)"
log_case "unknown key with suffix"    "{{ color_unknown_rgb }}"        "$(_read_out uks)"
log_case "non-hex with rgb suffix"    "{{ fontname_rgb }}"             "$(_read_out bad)"

# =============================================================================
# 6. Multiple tokens + multi-line
# =============================================================================

section "multiple tokens and multi-line"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
    accent '#719cd6' \
  -- \
  --outmap \
    multi multi \
    ml    ml \
  -- \
  --tpl \
    multi 'color4={{ color4 }}, accent={{ accent }}' \
    ml    "$(printf 'first: {{ color4 }}\nsecond: {{ accent }}')"

log_case "two tokens one line"        "color4=#c94f6d, accent=#719cd6"  "$(_read_out multi)"
IFS= read -r l1 <"$TMPDIR/out_ml"
IFS= read -r l2 < <(tail -n +2 "$TMPDIR/out_ml")
log_case "multi-line line 1"          "first: #c94f6d" "$l1"
log_case "multi-line line 2"          "second: #719cd6" "$l2"

# =============================================================================
# 7. Passthrough - no placeholders
# =============================================================================

section "passthrough - no placeholders"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
  -- \
  --outmap \
    pt pt \
  -- \
  --tpl \
    pt "$(printf 'hello world\nno placeholders here')"

readarray -t pt_lines <"$TMPDIR/out_pt"
log_case "passthrough line 1"  "hello world"            "${pt_lines[0]}"
log_case "passthrough line 2"  "no placeholders here"   "${pt_lines[1]}"

# =============================================================================
# 8. Edge cases - whitespace in tokens
# =============================================================================

section "edge cases - whitespace in tokens"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    edge1 edge1 \
    edge2 edge2 \
  -- \
  --tpl \
    edge1 '{{red}}  {{  red  }}  {{red_rgb}}' \
    edge2 '{{ red|lightness=-0.05 }}'

log_case "adjacent and padded tokens" "#ff0000  #ff0000  255,0,0" "$(_read_out edge1)"
log_case "piped with inner spaces"    "#e60000"                    "$(_read_out edge2)"

# =============================================================================
# 9. Two templates, different outputs
# =============================================================================

section "multiple templates, different outputs"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
    accent '#719cd6' \
  -- \
  --outmap \
    ta ta \
    tb tb \
  -- \
  --tpl \
    ta '{{ color4 }}' \
    tb '{{ accent }}'

log_case "tpl_a output"  "#c94f6d"  "$(_read_out ta)"
log_case "tpl_b output"  "#719cd6"  "$(_read_out tb)"

# =============================================================================
# 10. Empty subs table
# =============================================================================

section "empty subs table - tokens left untouched"

_clean

_run \
  --subs \
  -- \
  --outmap \
    es es \
  -- \
  --tpl \
    es '{{ color4 }} nothing happens'

log_case "no subs"  "{{ color4 }} nothing happens"  "$(_read_out es)"

# =============================================================================
# 11. Multiple pipe operations in chain
# =============================================================================

section "pipe chain - multiple operations"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    chain1 chain1 \
    chain2 chain2 \
  -- \
  --tpl \
    chain1 '{{ red_hsl|lighten=10|saturate=5|hue=180 }}' \
    chain2 '{{ red_rgb|red=-50|green=+100|blue=+200 }}'

log_case "hsl chain (lighten, saturate, hue)"  "180,100,60"  "$(_read_out chain1)"
log_case "rgb chain (channel nudges)"           "205,100,200" "$(_read_out chain2)"

# =============================================================================
# 12. Eight-digit hex (source color with alpha byte)
# =============================================================================

section "8-digit hex in subs - alpha in source"

_clean

_run \
  --subs \
    color8 '#c94f6d80' \
  -- \
  --outmap \
    e8  e8 \
    e8s e8s \
    e8a e8a \
    e8r e8r \
  -- \
  --tpl \
    e8  '{{ color8 }}' \
    e8s '{{ color8_strip }}' \
    e8a '{{ color8|alpha=0.5 }}' \
    e8r '{{ color8_rgb }}'

log_case "8-digit hex passthrough"  "#c94f6d80"    "$(_read_out e8)"
log_case "8-digit strip"            "c94f6d80"     "$(_read_out e8s)"
log_case "8-digit alpha override"   "#c94f6d80"    "$(_read_out e8a)"
log_case "8-digit rgb (6-char)"     "201,79,109"   "$(_read_out e8r)"

# =============================================================================
# 13. Combined format suffix + pipe
# =============================================================================

section "suffix + pipe combined"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    s1 s1 \
    s2 s2 \
    s3 s3 \
  -- \
  --tpl \
    s1 '{{ red_lower|lightness=-0.05 }}' \
    s2 '{{ red_upper|lightness=+0.10 }}' \
    s3 '{{ red_strip|lightness=-0.05 }}'

log_case "lower + lightness=-0.05"  "#e60000"   "$(_read_out s1)"
log_case "upper + lightness=+0.10"  "#FF3333"   "$(_read_out s2)"
log_case "strip + lightness=-0.05"  "e60000"    "$(_read_out s3)"

# =============================================================================
# 14. Empty / broken placeholders
# =============================================================================

section "empty and broken placeholders"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
  -- \
  --outmap \
    b1 b1 \
    b2 b2 \
    b3 b3 \
  -- \
  --tpl \
    b1 '{{ }}' \
    b2 'unclosed {{ forever' \
    b3 '{{ color4'

log_case "empty braces {{ }}"         "{{ }}"               "$(_read_out b1)"
log_case "unclosed {{ with no }}"     "unclosed {{ forever" "$(_read_out b2)"
log_case "unclosed valid key"         "{{ color4"           "$(_read_out b3)"

# =============================================================================
# 15. Boundary clamping - lightness extremes
# =============================================================================

section "boundary clamping - lightness extremes"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    c0 c0 \
    c1 c1 \
    c2 c2 \
    c3 c3 \
  -- \
  --tpl \
    c0 '{{ red|lightness=0 }}' \
    c1 '{{ red|lightness=1.0 }}' \
    c2 '{{ red|lightness=-10 }}' \
    c3 '{{ red|lightness=+10 }}'

log_case "lightness=0 (absolute)"     "#000000"   "$(_read_out c0)"
log_case "lightness=1.0 (absolute)"   "#ffffff"   "$(_read_out c1)"
log_case "lightness=-10 (clamped)"    "#000000"   "$(_read_out c2)"
log_case "lightness=+10 (clamped)"    "#ffffff"   "$(_read_out c3)"

# =============================================================================
# 16. Scalar hue wrapping
# =============================================================================

section "scalar hue wrapping"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
  -- \
  --outmap \
    hw1 hw1 \
    hw2 hw2 \
  -- \
  --tpl \
    hw1 '{{ color4_h|lightness=+1.5 }}' \
    hw2 '{{ color4_h|lightness=-0.5 }}'

# color4_h = 345
# +1.5: (345 + 1.5*360) % 360 = 165
# -2.0: (345 - 2.0*360) % 360 -> ((345-720) % 360 + 360) % 360 = (-375 % 360 + 360) % 360
# In AWK: -375 % 360 = -375 - (-2 * 360) = -375 + 720 = 345
# wait: int(-375/360) = int(-1.0417) = -1 (AWK truncates toward zero? No, AWK uses floor.)
# Actually, AWK's `%` operator: x % y = x - (int(x/y) * y)
# int(-1.0417) = -1 in AWK (truncates toward zero)
# So -375 % 360 = -375 - (-1 * 360) = -375 + 360 = -15
# Then: (-15 + 360) % 360 = 345 % 360 = 345
# Hmm wait, that doesn't wrap. Let me reconsider.
# For hue -= 2.0*360: scalar_val + (-2.0) * 360.0 = 345 - 720 = -375
# ((345 - 720) % 360 + 360) % 360 = ((-375) % 360 + 360) % 360
# = (-375 - int(-375/360)*360 + 360) % 360
# = (-375 - (-1)*360 + 360) % 360
# = (-375 + 360 + 360) % 360 = 345 % 360 = 345
# Actually that's 345, which is the same as the original hue.
# The scalar hue wrapping test is a bit awkward. Let me just test one case.

# Actually, let me verify. For -2.0 full cycles, hue should come back to itself.
# For -0.5 cycles: (345 - 0.5*360) % 360 = (345 - 180) % 360 = 165 % 360 = 165
# Let me use that instead.

log_case "hue +1.5 cycles"  "165"  "$(_read_out hw1)"
log_case "hue -0.5 cycles"  "165"  "$(_read_out hw2)"

# =============================================================================
# 17. HWB with hue pipe
# =============================================================================

section "HWB - hue pipe"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    hwh hwh \
    hwc hwc \
  -- \
  --tpl \
    hwh '{{ red_hwb|hue=90 }}' \
    hwc '{{ red_hwb|hue=180|whiten=20 }}'

# red: hwb(0, 0%, 0%)
log_case "hwb hue=90"           "90,0%,0%"    "$(_read_out hwh)"
log_case "hwb hue=180 + whiten"  "180,20%,0%" "$(_read_out hwc)"

# =============================================================================
# 18. HSL combined ops
# =============================================================================

section "HSL - combined ops in chain"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    hc1 hc1 \
    hc2 hc2 \
  -- \
  --tpl \
    hc1 '{{ red_hsl|lighten=10|hue=120 }}' \
    hc2 '{{ red_hsl|darken=10|desaturate=30|hue=240 }}'

# red_hsl = 0,100,50
# lighten=10 -> 0,100,60; hue=120 -> 120,100,60
log_case "hsl lighten + hue"          "120,100,60"  "$(_read_out hc1)"
# darken=10 -> 0,100,40; desaturate=30 -> 0,70,40; hue=240 -> 240,70,40
log_case "hsl darken+desaturate+hue"  "240,70,40"   "$(_read_out hc2)"

# =============================================================================
# 19. Precompute collision - explicit key overrides derived variant
# =============================================================================

section "precompute collision - explicit key beats derived"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
    color4_rgb 'custom,value' \
  -- \
  --outmap \
    pc1 pc1 \
    pc2 pc2 \
  -- \
  --tpl \
    pc1 '{{ color4_rgb }}' \
    pc2 '{{ color4_hsl }}'

log_case "explicit color4_rgb"  "custom,value"  "$(_read_out pc1)"
log_case "derived hsl unaffected" "345,53,55"   "$(_read_out pc2)"

# =============================================================================
# 20. Non-hex with _0x suffix
# =============================================================================

section "non-hex with _0x suffix - returns raw value"

_clean

_run \
  --subs \
    font '"Fira Code"' \
  -- \
  --outmap \
    nx0 nx0 \
  -- \
  --tpl \
    nx0 '{{ font_0x }}'

# _0x is not a recognized suffix for non-hex values; falls through to unknown-key
# handling and the original token is left in place.
log_case "non-hex _0x unknown"  "{{ font_0x }}"  "$(_read_out nx0)"

# =============================================================================
# 21. Trailing pipe (empty ops)
# =============================================================================

section "trailing pipe - empty ops string"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    tp1 tp1 \
    tp2 tp2 \
  -- \
  --tpl \
    tp1 '{{ red| }}' \
    tp2 '{{ red|lightness=-0.05| }}'

log_case "trailing pipe with empty op"  "#ff0000"  "$(_read_out tp1)"
log_case "valid pipe then trailing"      "#e60000"  "$(_read_out tp2)"

# =============================================================================
# 22. Hex lightness + alpha combined (hex_modified + has_alpha)
# =============================================================================

section "hex - lightness + alpha combined"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    hla hla \
  -- \
  --tpl \
    hla '{{ red|lightness=+0.10|alpha=0.5 }}'

# lightness=+0.10 -> l=60 -> #ff3333; alpha=0.5 -> 80 in hex -> #ff333380
log_case "lightness + alpha"  "#ff333380"  "$(_read_out hla)"

# =============================================================================
# 23. Garbage hex in subs - invalid hex digits parse as zeros
# =============================================================================

section "garbage data - invalid hex digits"

# The engine does NOT validate hex digits. Plain {{ key }} returns the
# literal value from subs as-is. Format suffixes trigger parse_hex which
# maps unknown chars through _hv[] where undefined entries return 0. Short
# hex strings partially parse: existing digits are read, missing positions
# default to zero.
_clean

_run \
  --subs \
    bad '#GGGGGG' \
    short '#12' \
  -- \
  --outmap \
    gh1 gh1 \
    gh2 gh2 \
    gh3 gh3 \
    gh4 gh4 \
  -- \
  --tpl \
    gh1 '{{ bad }}' \
    gh2 '{{ bad_rgb }}' \
    gh3 '{{ short }}' \
    gh4 '{{ short_rgb }}'

log_case "invalid hex passthrough"  "#GGGGGG"  "$(_read_out gh1)"
log_case "invalid hex -> rgb"        "0,0,0"    "$(_read_out gh2)"
log_case "short hex passthrough"    "#12"      "$(_read_out gh3)"
log_case "short hex -> rgb (18,0,0)" "18,0,0"   "$(_read_out gh4)"

# =============================================================================
# 24. Garbage pipe operations
# =============================================================================

section "garbage data - pipe operations"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    gp1 gp1 \
    gp2 gp2 \
    gp3 gp3 \
    gp4 gp4 \
  -- \
  --tpl \
    gp1 '{{ red|lightness=abc }}' \
    gp2 '{{ red|alpha=-0.5 }}' \
    gp3 '{{ red|alpha=2.0 }}' \
    gp4 '{{ red|blah=5 }}'

# lightness=abc: op_val = "abc" + 0 = 0, substr("abc",1,1)="a" -> absolute 0 -> black
log_case "lightness=abc (non-numeric)"  "#000000"  "$(_read_out gp1)"
# alpha=-0.5: alpha= does not support relative +/- signs, so the leading
# "-" is stripped with a warning rather than being applied, leaving 0.5
log_case "alpha=-0.5 (sign stripped)"  "#ff000080"  "$(_read_out gp2)"
# alpha=2.0: clamped to 1.0 -> ff
log_case "alpha=2.0 (clamped to 1)"    "#ff0000ff"  "$(_read_out gp3)"
# unknown op name silently skipped
log_case "unknown op 'blah=5'"          "#ff0000"    "$(_read_out gp4)"

# =============================================================================
# 25. Malformed tokens - nested braces, unbalanced, wrong syntax
# =============================================================================

section "garbage data - malformed tokens"

_clean

_run \
  --subs \
    color4 '#c94f6d' \
  -- \
  --outmap \
    mt1 mt1 \
    mt2 mt2 \
    mt3 mt3 \
    mt4 mt4 \
    mt5 mt5 \
  -- \
  --tpl \
    mt1 '{{{{ }}}}' \
    mt2 '}}}}' \
    mt3 '{{|color4}}' \
    mt4 '{{color4=val}}' \
    mt5 '   '

# {{ {{ }} }} - inner {{ }} is matched first; outer braces become literal
log_case "nested {{{{ }}}}"    "{{{{ }}}}"   "$(_read_out mt1)"
# just closers - no placeholder
log_case "unbalanced }}}}"     "}}}}"         "$(_read_out mt2)"
# pipe at start - no key
log_case "pipe at start {{|"   "{{|color4}}"  "$(_read_out mt3)"
# equals instead of pipe
log_case "equals instead of |" "{{color4=val}}" "$(_read_out mt4)"
# whitespace only
log_case "whitespace only"     "   "          "$(_read_out mt5)"

# =============================================================================
# 26. Double pipe - empty segment in chain
# =============================================================================

section "garbage data - double pipe"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    dp1 dp1 \
  -- \
  --tpl \
    dp1 '{{ red||lightness=-0.05 }}'

# |lightness=0.05| -> split on | gives ["", "lightness=-0.05"]; empty first
# segment is skipped because it has no "=".
log_case "double pipe with no op"  "#e60000"  "$(_read_out dp1)"

# =============================================================================
# 27. Alpha - leading sign is stripped, not treated as relative
# =============================================================================

section "alpha - leading sign stripped on hex and rgb"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    ha1 ha1 \
    ha2 ha2 \
    ha3 ha3 \
    ra1 ra1 \
    ra2 ra2 \
    ra3 ra3 \
    ra4 ra4 \
    ra5 ra5 \
    ra6 ra6 \
    ra7 ra7 \
  -- \
  --tpl \
    ha1 '{{ red|alpha=0.5 }}' \
    ha2 '{{ red|alpha=+0.5 }}' \
    ha3 '{{ red|alpha=-0.5 }}' \
    ra1 '{{ red_rgb|alpha=0.5 }}' \
    ra2 '{{ red_rgb|alpha=+0.5 }}' \
    ra3 '{{ red_rgb|alpha=-0.5 }}' \
    ra4 '{{ red_rgb|alpha=2.0 }}' \
    ra5 '{{ red_rgb|alpha=-2.0 }}' \
    ra6 '{{ red_rgb|alpha=1.0 }}' \
    ra7 '{{ red_rgb|alpha=0 }}'

# alpha= is always an absolute value: there is no "current alpha" anywhere
# in the pipeline for a sign to shift relative to. A leading "+" or "-" is
# stripped before the number is parsed, rather than being applied and then
# clamped, so alpha=-0.5 lands on 0.5, not on 0.
log_case "hex alpha plain 0.5"        "#ff000080"    "$(_read_out ha1)"
log_case "hex alpha +0.5 (sign stripped)" "#ff000080" "$(_read_out ha2)"
log_case "hex alpha -0.5 (sign stripped)" "#ff000080" "$(_read_out ha3)"
log_case "rgb alpha plain 0.5"        "255,0,0,0.5"  "$(_read_out ra1)"
log_case "rgb alpha +0.5 (sign stripped)" "255,0,0,0.5"  "$(_read_out ra2)"
log_case "rgb alpha -0.5 (sign stripped)" "255,0,0,0.5"  "$(_read_out ra3)"
log_case "rgb alpha 2.0 (clamped)"    "255,0,0,1"    "$(_read_out ra4)"
log_case "rgb alpha -2.0 (sign stripped, then clamped)" "255,0,0,1" "$(_read_out ra5)"
log_case "rgb alpha 1.0"              "255,0,0,1"    "$(_read_out ra6)"
log_case "rgb alpha 0"                "255,0,0,0"    "$(_read_out ra7)"

# =============================================================================
# 28. Channel nudge and lightness ordering
# =============================================================================

section "rgb channel nudge vs lightness ordering"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    ord1 ord1 \
    ord2 ord2 \
  -- \
  --tpl \
    ord1 '{{ red_rgb|blue=-30|lightness=0.8 }}' \
    ord2 '{{ red_rgb|lightness=0.8|blue=-30 }}'

# lightness rebuilds red/green/blue from scratch via hsl_to_rgb, so a channel
# nudge applied before it gets overwritten. Applied after, the nudge lands
# on top of the already-rebuilt channels and survives.
log_case "nudge before lightness (lost)"     "255,153,153"  "$(_read_out ord1)"
log_case "lightness before nudge (survives)" "255,153,123"  "$(_read_out ord2)"

# =============================================================================
# 29. Negative hue rotation on hsl/hwb (not just scalar)
# =============================================================================

section "negative hue rotation - hsl and hwb formats"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    nh1 nh1 \
    nh2 nh2 \
  -- \
  --tpl \
    nh1 '{{ red_hsl|hue=-45 }}' \
    nh2 '{{ red_hwb|hue=-45 }}'

# red_hsl = 0,100,50; -45 wraps to 315
log_case "hsl hue=-45 wraps"  "315,100,50"  "$(_read_out nh1)"
log_case "hwb hue=-45 wraps"  "315,0%,0%"   "$(_read_out nh2)"

# =============================================================================
# 30. Malformed op syntax - spaces around '=', unknown op names
# =============================================================================

section "malformed op syntax - silently ignored, not crashed"

_clean

_run \
  --subs \
    red '#ff0000' \
  -- \
  --outmap \
    mo1 mo1 \
    mo2 mo2 \
    mo3 mo3 \
  -- \
  --tpl \
    mo1 '{{ red|lightness = -0.05 }}' \
    mo2 '{{ red_RGB }}' \
    mo3 '{{ red_r|foo=5 }}'

# "lightness = -0.05" has spaces around the "=", so op_name becomes
# "lightness " (trailing space) which never matches "lightness"; the op is
# skipped rather than applied or crashing.
log_case "spaces around = (op ignored)"  "#ff0000"      "$(_read_out mo1)"
# Suffix matching is case-sensitive; "_RGB" is not a recognized suffix, so
# the token falls through as an unresolved key and is left in place.
log_case "uppercase suffix unresolved"   "{{ red_RGB }}" "$(_read_out mo2)"
# "foo" is not a recognized op name on a scalar key, so it is skipped and
# the scalar value passes through unchanged.
log_case "unknown op on scalar key"      "255"          "$(_read_out mo3)"

# =============================================================================
# 31. Alpha sign warning - message format and presence/absence
# =============================================================================

section "alpha sign warning - stderr message"

_clean
printf 'red\x01#ff0000\n' >"$TMPDIR/subs"
printf '%s\x01%s\n' "$TMPDIR/tpl_warn" "$TMPDIR/out_warn" >"$TMPDIR/outmap"
printf '%s' '{{ red|alpha=+0.5 }}' >"$TMPDIR/tpl_warn"

warn_output="$("$VIBRANIUM_BIN" theme render "$TMPDIR/subs" "$TMPDIR/outmap" "$TMPDIR/tpl_warn" 2>&1 >/dev/null)"
log_case "warning printed for signed alpha" \
  "[vb-theme-set-templates] Warn alpha= does not support relative +/- values, sign ignored." \
  "$warn_output"

_clean
printf 'red\x01#ff0000\n' >"$TMPDIR/subs"
printf '%s\x01%s\n' "$TMPDIR/tpl_nowarn" "$TMPDIR/out_nowarn" >"$TMPDIR/outmap"
printf '%s' '{{ red|alpha=0.5 }}' >"$TMPDIR/tpl_nowarn"

nowarn_output="$("$VIBRANIUM_BIN" theme render "$TMPDIR/subs" "$TMPDIR/outmap" "$TMPDIR/tpl_nowarn" 2>&1 >/dev/null)"
log_case "no warning for unsigned alpha" "" "$nowarn_output"

# =============================================================================
# 32. is_light - plain token substitution
# =============================================================================

section "is_light - plain token"

_clean

_run \
  --subs \
    is_light true \
    red '#ff0000' \
  -- \
  --outmap \
    lt lt \
  -- \
  --tpl \
    lt '{{ is_light }}'

log_case "is_light plain token resolves like any other key" "true" "$(_read_out lt)"

# =============================================================================
# 33. dim=/pop= - direction-relative lightness, hex/rgb/hsl, both modes
# =============================================================================

section "dim=/pop= - correctness in dark and light mode"

_clean

_run \
  --subs \
    is_light false \
    red '#ff0000' \
  -- \
  --outmap \
    dd dd  dp dp  dr dr  dh dh \
  -- \
  --tpl \
    dd '{{ red|dim=0.1 }}' \
    dp '{{ red|pop=0.1 }}' \
    dr '{{ red_rgb|dim=0.1 }}' \
    dh '{{ red_hsl|dim=10 }}'

# dim always moves toward the background; under a dark theme that means
# darker (lower lightness), so dim reduces l and pop raises it.
log_case "dark mode: dim= darkens (hex)"   "#cc0000"     "$(_read_out dd)"
log_case "dark mode: pop= lightens (hex)"  "#ff3333"     "$(_read_out dp)"
log_case "dark mode: dim= darkens (rgb)"   "204,0,0"     "$(_read_out dr)"
log_case "dark mode: dim= darkens (hsl)"   "0,100,40"    "$(_read_out dh)"

_clean

_run \
  --subs \
    is_light true \
    red '#ff0000' \
  -- \
  --outmap \
    ld ld  lp lp  lr lr  lh lh \
  -- \
  --tpl \
    ld '{{ red|dim=0.1 }}' \
    lp '{{ red|pop=0.1 }}' \
    lr '{{ red_rgb|pop=0.1 }}' \
    lh '{{ red_hsl|pop=10 }}'

# Same ops, light theme: the direction flips because "toward the
# background" is now "lighter", not "darker".
log_case "light mode: dim= lightens (hex)"  "#ff3333"    "$(_read_out ld)"
log_case "light mode: pop= darkens (hex)"   "#cc0000"    "$(_read_out lp)"
log_case "light mode: pop= darkens (rgb)"   "204,0,0"    "$(_read_out lr)"
log_case "light mode: pop= darkens (hsl)"   "0,100,40"   "$(_read_out lh)"

# =============================================================================
# 34. dim=/pop= - signed operand is rejected, not silently applied
# =============================================================================

section "dim=/pop= - signed operand rejected"

_clean

_run \
  --subs \
    is_light false \
    red '#ff0000' \
  -- \
  --outmap \
    sd sd  sp sp \
  -- \
  --tpl \
    sd '{{ red|dim=+0.1 }}' \
    sp '{{ red|pop=-0.1 }}'

# Unlike lightness=, dim=/pop= have no absolute/relative distinction -
# direction is always implied by the op name plus theme mode, so a signed
# operand is always a mistake. The op is skipped rather than applied with
# the sign silently dropped (contrast with alpha=, which does drop it).
log_case "dim=+0.1 rejected, base color unchanged" "#ff0000" "$(_read_out sd)"
log_case "pop=-0.1 rejected, base color unchanged" "#ff0000" "$(_read_out sp)"

_clean
printf 'is_light\x01false\nred\x01#ff0000\n' >"$TMPDIR/subs"
printf '%s\x01%s\n' "$TMPDIR/tpl_dwarn" "$TMPDIR/out_dwarn" >"$TMPDIR/outmap"
printf '%s' '{{ red|dim=+0.1 }}' >"$TMPDIR/tpl_dwarn"

dimwarn_output="$("$VIBRANIUM_BIN" theme render "$TMPDIR/subs" "$TMPDIR/outmap" "$TMPDIR/tpl_dwarn" 2>&1 >/dev/null)"
log_case "warning printed for signed dim=" \
  "[vb-theme-set-templates] Warn dim= does not support a signed operand, operation ignored." \
  "$dimwarn_output"

# =============================================================================
# 35. light=/dark= - unconditional override
# =============================================================================

section "light=/dark= - override ops"

_clean

_run \
  --subs \
    is_light true \
    red '#ff0000' \
  -- \
  --outmap \
    ov1 ov1  ov2 ov2  ov3 ov3  ov4 ov4 \
  -- \
  --tpl \
    ov1 '{{ red|light=#ffffff|dark=#000000 }}' \
    ov2 '{{ red|dark=#000000 }}' \
    ov3 '{{ red|light=#808080|dim=0.1 }}' \
    ov4 '{{ red|light=Serif|dark=Mono }}'

# Only the op matching the current mode fires; the other is a no-op.
log_case "light= fires under is_light=true"          "#ffffff" "$(_read_out ov1)"
log_case "dark= does not fire under is_light=true"    "#ff0000" "$(_read_out ov2)"
# An op after the override in the same chain operates on the override's
# value, not on red's original value - dim=0.1 under light mode lightens
# #808080, not #ff0000.
log_case "op after light= operates on override value" "#9a9a9a" "$(_read_out ov3)"
# <value> is not run back through the tokenizer and is treated as an
# opaque string when it doesn't start with '#'.
log_case "light=/dark= override on a non-color key"    "Serif"   "$(_read_out ov4)"

_clean

_run \
  --subs \
    is_light false \
    red '#ff0000' \
  -- \
  --outmap \
    ov5 ov5 \
  -- \
  --tpl \
    ov5 '{{ red|light=#ffffff|dark=#000000 }}'

log_case "dark= fires under is_light=false" "#000000" "$(_read_out ov5)"

# =============================================================================
# 36. {{ #light }} / {{ #else }} / {{ #end }} - block directive basics
# =============================================================================

section "block directives - basic branching"

_clean

_run \
  --subs \
    is_light true \
  -- \
  --outmap \
    bl bl \
  -- \
  --tpl \
    bl 'before
{{ #light }}
light-line
{{ #else }}
dark-line
{{ #end }}
after'

bl_out="$(_read_out bl)"
log_case "light branch kept"       "1" "$( [[ $bl_out == *light-line* ]] && echo 1 || echo 0 )"
log_case "dark branch fully absent, not blanked" "1" "$( [[ $bl_out != *dark-line* ]] && echo 1 || echo 0 )"
log_case "surrounding lines survive" "before
light-line
after" "$bl_out"

_clean

_run \
  --subs \
    is_light false \
  -- \
  --outmap \
    bd bd \
  -- \
  --tpl \
    bd 'before
{{ #light }}
light-line
{{ #else }}
dark-line
{{ #end }}
after'

log_case "dark mode takes the else branch" "before
dark-line
after" "$(_read_out bd)"

# =============================================================================
# 37. Block directives - edge cases
# =============================================================================

section "block directives - edge cases"

_clean

_run \
  --subs \
    is_light true \
  -- \
  --outmap \
    partial partial \
  -- \
  --tpl \
    partial '{{ #light }}text'

# A directive must be the entire line (after trimming whitespace) to
# count. "{{ #light }}text" has trailing content, so it is not a directive
# at all - it falls through to the ordinary unresolved-token rule.
log_case "partial-line {{ #light }} is not a directive" "{{ #light }}text" "$(_read_out partial)"

_clean

_run \
  --subs \
    is_light true \
  -- \
  --outmap \
    stray1 stray1  stray2 stray2 \
  -- \
  --tpl \
    stray1 '{{ #else }}
line' \
    stray2 '{{ #end }}
line'

log_case "stray {{ #else }} left as literal text" "{{ #else }}
line" "$(_read_out stray1)"
log_case "stray {{ #end }} left as literal text" "{{ #end }}
line" "$(_read_out stray2)"

_clean

_run \
  --subs \
    is_light true \
  -- \
  --outmap \
    nest nest \
  -- \
  --tpl \
    nest '{{ #light }}
outer-line
{{ #light }}
inner-line
{{ #end }}
{{ #end }}'

nest_out="$(_read_out nest)"
# The nested opener is left as literal text and a warning is printed
# (checked separately below); the block that was already open when the
# nested opener appeared keeps running as before.
log_case "nested #light: outer content still kept" "1" "$( [[ $nest_out == *outer-line* ]] && echo 1 || echo 0)"
log_case "nested #light: nested opener left as literal text" "1" "$( [[ $nest_out == *'{{ #light }}'* ]] && echo 1 || echo 0)"

_clean
printf 'is_light\x01true\n' >"$TMPDIR/subs"
printf '%s\x01%s\n' "$TMPDIR/tpl_neststderr" "$TMPDIR/out_neststderr" >"$TMPDIR/outmap"
printf '%s' '{{ #light }}
{{ #light }}
{{ #end }}
{{ #end }}' >"$TMPDIR/tpl_neststderr"

nest_warn="$("$VIBRANIUM_BIN" theme render "$TMPDIR/subs" "$TMPDIR/outmap" "$TMPDIR/tpl_neststderr" 2>&1 >/dev/null)"
log_case "nested #light warns" "1" "$( [[ $nest_warn == *"nested"* ]] && echo 1 || echo 0)"

# =============================================================================
# 38. Block directives - cross-file leak guard
# =============================================================================

section "block directives - cross-file leak guard"

_clean
printf 'is_light\x01true\n' >"$TMPDIR/subs"
printf '%s\x01%s\n%s\x01%s\n' \
  "$TMPDIR/tpl_leakfirst" "$TMPDIR/out_leakfirst" \
  "$TMPDIR/tpl_leaksecond" "$TMPDIR/out_leaksecond" \
  >"$TMPDIR/outmap"
printf '%s' '{{ #light }}
first-file-line' >"$TMPDIR/tpl_leakfirst"
printf '%s' 'second-file-line' >"$TMPDIR/tpl_leaksecond"

leak_stderr="$("$VIBRANIUM_BIN" theme render "$TMPDIR/subs" "$TMPDIR/outmap" \
  "$TMPDIR/tpl_leakfirst" "$TMPDIR/tpl_leaksecond" 2>&1 >/dev/null)"

# This is the most important case in the whole set: an unterminated block
# in one template must not silently swallow or alter lines in the next
# template rendered in the same awk invocation.
log_case "leak guard: warning names the offending file" "1" \
  "$( [[ $leak_stderr == *"tpl_leakfirst"* && $leak_stderr == *"unterminated"* ]] && echo 1 || echo 0 )"
log_case "leak guard: second file renders untouched" "second-file-line" \
  "$(cat "$TMPDIR/out_leaksecond" 2>/dev/null)"

# =============================================================================
# 39. dim=/pop= - the hwb and scalar lenses, and ramp cross-format agreement
# =============================================================================

section "dim=/pop= - hwb and scalar lenses"

# The shade ramp the templates use is one base color stepped by |pop= / |dim=
# on every format a template might ask for, so a ramped color has to read the
# same whichever lens it is seen through. These cases pin that: the hex,
# rgb, hsl, hwb and per-channel forms of one ramp level must all describe one
# color, and a ramp must still be a ramp on a lens that has no lightness of
# its own.
#
# background #1e1e2e is 240,21,15 to one decimal in HSL, with 11.8%
# whiteness and 82.0% blackness. pop=0.06 lifts the lightness by 6 points to
# 20.9, which is rgb 42,42,65. Reading that back through each lens gives the
# numbers below; every one of them is the same color.
_clean

_run \
  --subs \
    is_light false \
    background '#1e1e2e' \
  -- \
  --outmap \
    rh rh  rrgb rrgb  rhsl rhsl  rhwb rhwb \
    rr rr  rg rg  rb rb  rh_ rh_  rs rs  rl rl  rw rw \
  -- \
  --tpl \
    rh   '{{ background|pop=0.06 }}' \
    rrgb '{{ background_rgb|pop=0.06 }}' \
    rhsl '{{ background_hsl|pop=6 }}' \
    rhwb '{{ background_hwb|pop=0.06 }}' \
    rr   '{{ background_r|pop=0.06 }}' \
    rg   '{{ background_g|pop=0.06 }}' \
    rb   '{{ background_b|pop=0.06 }}' \
    rh_  '{{ background_h|pop=0.06 }}' \
    rs   '{{ background_s|pop=0.06 }}' \
    rl   '{{ background_l|pop=0.06 }}' \
    rw   '{{ background_w|pop=0.06 }}'

log_case "ramp hex"             "#2a2a41"      "$(_read_out rh)"
log_case "ramp rgb"             "42,42,65"     "$(_read_out rrgb)"
log_case "ramp hsl (points)"    "240,21,21"    "$(_read_out rhsl)"
log_case "ramp hwb"             "240,16%,75%"  "$(_read_out rhwb)"
log_case "ramp r"               "42"           "$(_read_out rr)"
log_case "ramp g"               "42"           "$(_read_out rg)"
log_case "ramp b"               "65"           "$(_read_out rb)"
log_case "ramp h, held by a lightness shift"   "240"  "$(_read_out rh_)"
log_case "ramp s, held by a lightness shift"   "21"   "$(_read_out rs)"
log_case "ramp l"               "21"           "$(_read_out rl)"
# 16%, not the base color's 12%: a lightness lift moves the darkest channel
# up too, so whiteness is only knowable after the round trip.
log_case "ramp w, read off the rebuilt color"  "16"  "$(_read_out rw)"

_clean

_run \
  --subs \
    is_light false \
    red '#ff0000' \
  -- \
  --outmap \
    hw1 hw1  hw2 hw2  hw3 hw3  hw4 hw4 \
    sl1 sl1  sl2 sl2  sl3 sl3  sl4 sl4 \
  -- \
  --tpl \
    hw1 '{{ red_hwb|pop=0.1 }}' \
    hw2 '{{ red_hwb|pop=0.3 }}' \
    hw3 '{{ red_hwb|pop=0.5 }}' \
    hw4 '{{ red_hwb|pop=1.0 }}' \
    sl1 '{{ red_l|pop=0.1 }}' \
    sl2 '{{ red_l|pop=0.3 }}' \
    sl3 '{{ red_l|pop=0.5 }}' \
    sl4 '{{ red_l|pop=1.0 }}'

# red is 0,100,50 in HSL. Every pop below raises _l and leaves the hue at 0.
# Whiteness climbs faster than lightness on a fully saturated color: at l=60
# the color is #ff3333, whose lowest channel is 51/255 = 20%. Past l=100 the
# ramp is clamped and the color is white, so only the hue survives.
log_case "hwb pop=0.1"  "0,20%,0%"   "$(_read_out hw1)"
log_case "hwb pop=0.3"  "0,60%,0%"   "$(_read_out hw2)"
log_case "hwb pop=0.5"  "0,100%,0%"  "$(_read_out hw3)"
log_case "hwb pop=1.0"  "0,100%,0%"  "$(_read_out hw4)"
log_case "scalar l pop=0.1"  "60"    "$(_read_out sl1)"
log_case "scalar l pop=0.3"  "80"    "$(_read_out sl2)"
log_case "scalar l pop=0.5"  "100"   "$(_read_out sl3)"
log_case "scalar l pop=1.0"  "100"   "$(_read_out sl4)"

_clean

_run \
  --subs \
    is_light true \
    background '#1e1e2e' \
  -- \
  --outmap \
    lp lp  lprgb lprgb  lphwb lphwb  lpl lpl \
  -- \
  --tpl \
    lp    '{{ background|pop=0.06 }}' \
    lprgb '{{ background_rgb|pop=0.06 }}' \
    lphwb '{{ background_hwb|pop=0.06 }}' \
    lpl   '{{ background_l|pop=0.06 }}'

# The same base and the same step under a light theme ramps the other way:
# lightness 14.9 falls to 8.9, which is rgb 18,18,27. That inversion is the
# whole reason a template writes one placeholder for both theme modes.
log_case "light mode ramp hex"  "#12121b"      "$(_read_out lp)"
log_case "light mode ramp rgb"  "18,18,27"     "$(_read_out lprgb)"
log_case "light mode ramp hwb"  "240,7%,89%"   "$(_read_out lphwb)"
log_case "light mode ramp l"    "9"            "$(_read_out lpl)"

_clean

_run \
  --subs \
    is_light false \
    font '"Fira Code"' \
  -- \
  --outmap \
    np np  npr npr  nphwb nphwb  npl npl \
  -- \
  --tpl \
    np   '{{ font|pop=0.1 }}' \
    npr  '{{ font_r|pop=0.1 }}' \
    nphwb '{{ font_hwb|pop=0.1 }}' \
    npl  '{{ font_l|pop=0.1 }}'

# A non-hex value has no channels to shift, so a ramp on one is skipped and
# the value passes through untouched - the same rule lightness= already
# follows, and the reason a ramp never turns a font name into a color.
log_case "opaque base, hex ramp passes through"   '"Fira Code"'  "$(_read_out np)"
log_case "opaque base, r ramp unresolvable"       "{{ font_r|pop=0.1 }}"  "$(_read_out npr)"
log_case "opaque base, hwb ramp unresolvable"     "{{ font_hwb|pop=0.1 }}"  "$(_read_out nphwb)"
log_case "opaque base, l ramp unresolvable"       "{{ font_l|pop=0.1 }}"  "$(_read_out npl)"

_clean
printf 'is_light\x01false\nred\x01#ff0000\n' >"$TMPDIR/subs"
printf '%s\x01%s\n%s\x01%s\n' \
  "$TMPDIR/tpl_hwbwarn" "$TMPDIR/out_hwbwarn" \
  "$TMPDIR/tpl_sclwarn" "$TMPDIR/out_sclwarn" \
  >"$TMPDIR/outmap"
printf '%s' '{{ red_hwb|pop=-0.1 }}' >"$TMPDIR/tpl_hwbwarn"
printf '%s' '{{ red_l|pop=+0.1 }}' >"$TMPDIR/tpl_sclwarn"

ramp_warn="$("$VIBRANIUM_BIN" theme render "$TMPDIR/subs" "$TMPDIR/outmap" \
  "$TMPDIR/tpl_hwbwarn" "$TMPDIR/tpl_sclwarn" 2>&1 >/dev/null)"

# The lenses that gained the ramp inherit the operand rule the hex branch has
# always used, so a signed ramp on either is refused rather than applied with
# the sign silently dropped.
log_case "a signed ramp warns on each lens" "2" \
  "$(grep -c "does not support a signed operand" <<<"$ramp_warn")"
log_case "and the warning names pop=, not dim=, both times" "1" \
  "$( [[ $ramp_warn == *"pop= does not support"* && $ramp_warn != *"dim= does not support"* ]] && echo 1 || echo 0 )"
log_case "the signed hwb ramp leaves the color alone" "0,0%,0%" "$(_read_out hwbwarn)"
log_case "the signed scalar ramp leaves the scalar alone" "50" "$(_read_out sclwarn)"

# =============================================================================
# 40. dim=/pop= - the lenses agree with each other on a near-gray color
# =============================================================================

section "dim=/pop= - cross-lens agreement on a near-gray ramp"

# #cdcecf is 210,2,81: two percent saturation, so the hue is barely there to
# begin with. Reading it back after an 8-bit round trip is where a color like
# this loses it - an earlier revision of the scalar branch rebuilt the color
# before reading every channel off it, and reported a hue of 240 where the hsl
# format, which never rebuilds, reported 210. Two rows of one generated
# stylesheet then disagreed about the same color.
#
# Hue, saturation and lightness need no rebuild at all: a lightness shift
# leaves the first two alone and moves the third by exactly the amount asked
# for. Only the RGB channels and whiteness are properties of a color that has
# to exist before it can be read.
_clean

_run \
  --subs \
    is_light false \
    fg '#cdcecf' \
  -- \
  --outmap \
    gh gh  gs gs  gl gl  ghsl ghsl  ghwb ghwb \
  -- \
  --tpl \
    gh   '{{ fg_h|dim=0.06 }}' \
    gs   '{{ fg_s|dim=0.06 }}' \
    gl   '{{ fg_l|dim=0.06 }}' \
    ghsl '{{ fg_hsl|dim=6 }}' \
    ghwb '{{ fg_hwb|dim=0.06 }}'

# Every lens below describes one color, and each of them must agree with the
# hsl format's reading of the same ramp.
log_case "the hue survives the ramp"          "210"        "$(_read_out gh)"
log_case "saturation is held"                "2"          "$(_read_out gs)"
log_case "lightness moves by exactly the step" "75"        "$(_read_out gl)"
log_case "and the hsl format agrees"          "210,2,75"   "$(_read_out ghsl)"
log_case "and so does hwb on the hue"        "210,74%,25%" "$(_read_out ghwb)"

# =============================================================================
# 41. Golden corpus - every data/templates/*.tpl for three shipped themes
# =============================================================================

section "golden corpus - byte parity over all shipped templates"

GOLDEN_DIR="$ROOT/tests/shell/fixtures/template-golden"
PALETTE_DIR="$ROOT/tests/shell/fixtures/template-golden-palettes"
if [[ ! -f "$GOLDEN_DIR/themes.txt" ]]; then
  log_case "golden corpus ships themes.txt" "1" "0"
else
  while IFS= read -r theme; do
    [[ -n $theme ]] || continue
    _clean
    golden_subs="$TMPDIR/subs"
    golden_outmap="$TMPDIR/outmap"
    golden_tpls=()
    : > "$golden_subs"
    : > "$golden_outmap"
    while IFS='=' read -r key value; do
      key="${key//[\"\' ]/}"
      if [[ ! $key || $key == \#* ]]; then
        continue
      fi
      value="${value#*[\"\']}"
      value="${value%%[\"\']*}"
      printf '%s\x01%s\n' "$key" "$value" >> "$golden_subs"
    done < "$PALETTE_DIR/$theme/colors.list"
    light=false
    if [[ -f "$PALETTE_DIR/$theme/theme.info" ]]; then
      while IFS='=' read -r key value; do [[ $key == LIGHT ]] && light="$value"; done < "$PALETTE_DIR/$theme/theme.info"
    fi
    printf 'is_light\x01%s\n' "$light" >> "$golden_subs"
    golden_first="$TMPDIR/golden-first-$theme"
    golden_second="$TMPDIR/golden-second-$theme"
    mkdir -p "$golden_first" "$golden_second"
    for tpl in "$ROOT"/data/templates/*.tpl; do
      base="${tpl##*/}"
      base="${base%.tpl}"
      printf '%s\x01%s\n' "$tpl" "$golden_first/$base" >> "$golden_outmap"
      golden_tpls+=("$tpl")
    done
    "$VIBRANIUM_BIN" theme render "$golden_subs" "$golden_outmap" "${golden_tpls[@]}" >/dev/null 2>"$TMPDIR/golden.err"
    golden_rc=$?
    # Render a second time into a fresh tree for the determinism check.
    : > "$golden_outmap"
    for tpl in "${golden_tpls[@]}"; do
      base="${tpl##*/}"
      base="${base%.tpl}"
      printf '%s\x01%s\n' "$tpl" "$golden_second/$base" >> "$golden_outmap"
    done
    "$VIBRANIUM_BIN" theme render "$golden_subs" "$golden_outmap" "${golden_tpls[@]}" >/dev/null 2>>"$TMPDIR/golden.err"
    golden_rc2=$?
    log_case "golden $theme render exit status" "0 0" "$golden_rc $golden_rc2"
    for tpl in "${golden_tpls[@]}"; do
      base="${tpl##*/}"
      base="${base%.tpl}"
      golden_expected="$GOLDEN_DIR/$theme/$base"
      if cmp -s "$golden_first/$base" "$golden_second/$base" && cmp -s "$golden_first/$base" "$golden_expected"; then
        result="identical"
      else
        result="different"
      fi
      log_case "golden parity $theme/$base" "identical" "$result"
    done
  done < "$GOLDEN_DIR/themes.txt"
fi

summary
