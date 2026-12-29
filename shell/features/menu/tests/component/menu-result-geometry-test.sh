#!/bin/bash
# Sample consecutive frames in the resident panel across result landing and folds.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"

t_init "menu-result-geometry" "card and scroll geometry through a result landing and folds"

exec 9>"${TMPDIR:-/tmp}/vb-menu-live.lock"
flock -w 600 9 || t_block "could not acquire the menu live lock"
command -v qs >/dev/null || t_block "qs is not on PATH"
[[ $(systemctl --user is-active vibranium-shell 2>/dev/null) == active ]] ||
  t_block "vibranium-shell.service is not active"

p() { qs -p "$VIBRANIUM_DIR/shell" ipc call menu "$@"; }
work=$(mktemp -d "${TMPDIR:-/tmp}/vb-menu-result-geometry.XXXXXX")
cleanup() {
  p debugDeep off >/dev/null 2>&1
  p close >/dev/null 2>&1
  rm -rf "$work"
}
trap_add cleanup
collect() {
  local offset=0 take=5 chunk
  while :; do
    chunk=$(p probeDeep "$offset" "$take" 2>/dev/null)
    if ! python3 -c 'import json, sys; json.load(sys.stdin)' <<<"$chunk" >/dev/null 2>&1; then
      ((take > 1)) || return 1
      take=$((take / 2))
      continue
    fi
    [[ $chunk == '[]' ]] && return
    printf '%s\n' "$chunk"
    offset=$((offset + take))
  done
}

sample() {
  local name=$1
  shift
  p debugDeep on >/dev/null
  sleep 0.08
  p "$@" >/dev/null
  sleep 0.65
  p debugDeep off >/dev/null
  collect >"$work/$name"
}

open_search() {
  p close >/dev/null
  p openFile "$VIBRANIUM_DIR/shell/common/settings/catalog.jsonc#main" >/dev/null
  sleep 0.6
  p debugType "$1" >/dev/null
  sleep 0.5
}

open_search "country flag"
sample landing debugActivatePanel
sample nested debugKey escape
sample parent debugKey escape

open_search "time format"
p debugActivatePanel >/dev/null
sleep 0.65
sample dropdown_open debugActivatePanel
sample dropdown_close debugKey escape

python3 - "$work" >"$work/checks" <<'PY'
import json
import pathlib
import sys

work = pathlib.Path(sys.argv[1])

def read(name):
    return [frame for line in (work / name).read_text().splitlines()
            for frame in json.loads(line)]

def check(label, ok, detail=""):
    print(f"{ok}\t{label}\t{detail}")

def height(frame):
    return frame["card"]["h"]

def animated(label, frames, direction, max_step):
    heights = [height(frame) for frame in frames]
    deltas = [direction * (b - a) for a, b in zip(heights, heights[1:])]
    check(label, bool(deltas) and direction * (heights[-1] - heights[0]) > 20
          and sum(step > 1 for step in deltas) >= 3
          and max(deltas) < max_step and min(deltas) >= -1,
          f"heights={heights}")

landing = read("landing")
nested = read("nested")
parent = read("parent")
opened = read("dropdown_open")
closed = read("dropdown_close")
check("the sampler captured all five transitions", all((landing, nested, parent, opened, closed)))
if not all((landing, nested, parent, opened, closed)):
    sys.exit()

animated("group result grows continuously from the search card", landing, 1, 90)
check("the result seats the matching nested child",
      landing[-1]["base"]["innerLabel"] == "Show country flag"
      and landing[-1]["base"]["childExpanded"])
check("the nested fold preserves the landed scroll offset",
      not nested[-1]["base"]["childExpanded"]
      and nested[0]["scroll"]["contentY"] > 0
      and all(abs(frame["scroll"]["contentY"] - nested[0]["scroll"]["contentY"]) < 1
              for frame in nested))
animated("the parent folds continuously to the restored page height", parent, -1, 80)
check("the fold lands on the page resting fit",
      not parent[-1]["base"]["expanded"]
      and abs(parent[-1]["card"]["rendered"] - landing[-1]["card"]["committed"]) < 1)
check("the parent fold holds the landed seat while it fits",
      all(abs(frame["scroll"]["contentY"] - parent[0]["scroll"]["contentY"]) < 1
          for frame in parent
          if frame["scroll"]["maxY"] >= parent[0]["scroll"]["contentY"] + 1))
check("the top-level dropdown opens and folds",
      opened[-1]["base"]["dropdownOpen"] and not closed[-1]["base"]["dropdownOpen"]
      and any(0 < frame["base"]["rowExpandSlotH"] < opened[-1]["base"]["rowExpandSlotH"]
              for frame in closed))
check("card and viewport use the same height in every sampled frame",
      all(abs(frame["card"]["rendered"] - frame["scroll"]["h"]) < 1
          for frame in landing + nested + parent + opened + closed))
PY

while IFS=$'\t' read -r ok label detail; do
  t_eq "$label ${detail:+($detail)}" True "$ok"
done <"$work/checks"
