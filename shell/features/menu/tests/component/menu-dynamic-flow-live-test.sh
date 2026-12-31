#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: menu-dynamic-flow-live - nested flow contract on a republished page.
#
# A service owns a dynamic page and republishes the whole page by id on every
# state change. Nested flow stages live on the pristine page row, so an
# operation that passes a reduced row copy to a Menu flow verb stalls the
# wizard. This suite drives the real panel through that boundary: it injects
# a dynamic page, types into the nested editor, republishes with the same, a
# changed and a removed uid, and reads the flow record and the panel probe
# back. A source-level section pins the rowSource contract: a live shell can
# keep a flow descriptor in its row copy, so the behavioral assertions alone
# cannot distinguish a healed call site from an unhealed one on every build.
#
# Skipped when the shell service is not up: a live suite never starts its own
# qs process, and a skipped suite is never counted as a pass. ENTRY_SRC may
# point the source section at another copy of Entry.qml (used to check HEAD).

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "menu-dynamic-flow-live" "nested staged flow across dynamic page republish, uid change and delete"

# One resident shell is shared by every live menu suite.
MENU_LIVE_LOCK="${TMPDIR:-/tmp}/vb-menu-live.lock"
exec 9>"$MENU_LIVE_LOCK"
flock -w 600 9 || t_block "could not acquire the menu live lock"

if ! command -v qs >/dev/null 2>&1; then
  t_block "qs is not on PATH"
fi
if [[ $(systemctl --user is-active vibranium-shell 2>/dev/null) != active ]]; then
  t_block "vibranium-shell.service is not active"
fi

p() { qs -p "$VIBRANIUM_DIR/shell" ipc call menu "$@"; }

cleanup() {
  p close >/dev/null 2>&1
}
trap_add cleanup
PAGE_ID="flow-contract"
GROUP_UID="$PAGE_ID#flow-group"
FLOW_ID="flow-row"
FLOW_UID="$PAGE_ID#flow-group/$FLOW_ID"
NEXT_ID="flow-row-v2"
NEXT_UID="$PAGE_ID#flow-group/$NEXT_ID"
SIBLING_UID="$PAGE_ID#flow-group/sibling-row"

# The source guard reads a file, not the running shell. ENTRY_SRC lets the
# same assertions run against another revision without touching the tree.
ENTRY_SRC="${ENTRY_SRC:-$VIBRANIUM_DIR/shell/features/menu/Entry.qml}"
if [[ ! -f $ENTRY_SRC ]]; then
  t_block "Entry.qml not found: $ENTRY_SRC"
fi
ENTRY_DATA=$(<"$ENTRY_SRC")

# One function's body, brace-balanced, so a pattern is pinned to the
# operation that owns it rather than to anywhere in the file.
fn_body() {
  python3 - "$ENTRY_SRC" "$1" <<'PY'
import sys

src = open(sys.argv[1]).read()
needle = "function " + sys.argv[2] + "("
start = src.find(needle)
if start < 0:
    sys.exit(0)
brace = src.find("{", start)
depth = 0
for i in range(brace, len(src)):
    if src[i] == "{":
        depth += 1
    elif src[i] == "}":
        depth -= 1
        if depth == 0:
            print(src[start:i + 1])
            break
PY
}

t_section "rowSource source contract"
t_contains "rowSource heals flow rows from the pristine page row" \
  'readonly property var rowSource: row.isFlow ? row.flowSrc : itm' "$ENTRY_DATA"

body=$(fn_body activate)
t_contains "activation passes the healed source" 'Menu.rowActivate(row.rowSource' "$body"

body=$(fn_body collapse)
t_contains "collapse closes through rowSource" 'Menu.rowClose(row.rowSource' "$body"
t_not_contains "collapse does not inline the old heal expression" \
  'Menu.rowClose(row.isFlow ? row.flowSrc : itm' "$body"

body=$(fn_body advanceFlow)
t_contains "advanceFlow derives its source from rowSource" 'const src = row.rowSource' "$body"
t_not_contains "advanceFlow does not read the bare flowSrc" 'const src = row.flowSrc' "$body"

body=$(fn_body backFlow)
t_contains "backFlow passes the healed source" 'item: row.rowSource' "$body"
t_not_contains "backFlow does not pass the mirror" 'item: itm' "$body"

body=$(fn_body commitEditor)
t_contains "commitEditor derives its source from rowSource" 'const src = row.rowSource' "$body"
t_not_contains "commitEditor does not commit the mirror" 'Menu.rowCommitEdit(itm' "$body"

body=$(fn_body commitFlow)
t_contains "commitFlow commits the healed source" 'item: row.rowSource' "$body"
t_not_contains "commitFlow drops the old flowSrc guard" '!row.flowSrc' "$body"
t_not_contains "commitFlow does not pass flowSrc directly" 'item: row.flowSrc' "$body"

body=$(fn_body optionSeed)
t_contains "optionSeed reads flow values from rowSource" 'Menu.flowValuesOf(row.rowSource)' "$body"
t_not_contains "optionSeed does not read flow values from the mirror" \
  'Menu.flowValuesOf(row.itm)' "$body"

body=$(fn_body flowSeedNumber)
t_contains "flowSeedNumber reads flow values from rowSource" 'Menu.flowValuesOf(row.rowSource)' "$body"
t_not_contains "flowSeedNumber does not read flow values from the mirror" \
  'Menu.flowValuesOf(itm)' "$body"

# Build one raw page spec. `mode` is base, next (the flow row has a new uid)
# or removed (the flow row is gone); `seat` names the landing row.
make_spec() {
  local mode=$1 id=${2:-$FLOW_ID}
  python3 - "$mode" "$id" "$PAGE_ID" <<'PY'
import json
import sys

mode, flow_id, page = sys.argv[1:]
flow = [
    {"kind": "text", "label": "Name", "sub": "name stage", "required": True},
    {"kind": "select", "label": "Mode", "sub": "mode stage",
     "options": [{"label": "Generate", "value": "generate"},
                 {"label": "Enter secret", "value": "enter"}]},
    {"kind": "text", "label": "Secret", "sub": "secret stage",
     "skipUnless": "enter"},
]
sibling = {"id": "sibling-row", "type": "action", "label": "Sibling",
           "sub": "hit-sub", "command": "true"}
kids = []
if mode != "removed":
    kids.append({"id": flow_id, "type": "select", "label": "Staged setup",
                 "sub": "wrong-sub", "flow": flow})
kids.append(sibling)
page_rows = [{"id": "flow-group", "type": "group", "label": "Flow group",
              "children": kids}]
seat = (page + "#flow-group" if mode == "removed"
        else page + "#flow-group/" + flow_id)
print(json.dumps({"items": page_rows, "seat": seat}))
PY
}

probe_field() {
  p probe | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null
}

flow_field() {
  p debugFlow "$1" | python3 -c "import json,sys; d=json.load(sys.stdin); print($2)" 2>/dev/null
}

inject() {
  p debugDynamicPage "$1" >/dev/null 2>&1
  sleep 0.5
}

# Land on a nested row by uid, then activate it. The uid walk opens the group
# and seats its child, so the second verb acts on that child.
open_row() {
  p debugSeatUid "$1" >/dev/null 2>&1
  sleep 0.35
  p debugActivatePanel >/dev/null 2>&1
  sleep 0.45
}

# --- 1. the flow advances after a whole-page republish ---------------------

t_section "nested flow commit after republish"
base=$(make_spec base "$FLOW_ID")
p close >/dev/null 2>&1
inject "$base"
open_row "$FLOW_UID"
t_eq "the nested flow row is seated" "$FLOW_UID" \
  "$(probe_field 'd["childUid"]')"
t_eq "the wizard opens on its first stage" "0" \
  "$(probe_field 'd["childFlowIdx"]')"

# The name is typed into the live editor, then the owner republishes the page
# by id with the same uid. Seating again must find the same staged row.
p debugEditorText "typed-name" >/dev/null 2>&1
inject "$base"
p debugSeatUid "$FLOW_UID" >/dev/null 2>&1
sleep 0.4
t_eq "the republished row keeps its uid" "$FLOW_UID" \
  "$(probe_field 'd["childUid"]')"
t_eq "the republished row still shows the first stage" "0" \
  "$(probe_field 'd["childFlowIdx"]')"

p debugEditorText "typed-name" >/dev/null 2>&1
p debugKey returnKey >/dev/null 2>&1
sleep 0.6
t_eq "Enter advances the name stage after republish" "1" \
  "$(probe_field 'd["childFlowIdx"]')"
t_eq "the advanced stage is in the flow record" "1" \
  "$(flow_field "$FLOW_UID" 'd["index"]')"

# Generate skips the secret stage and commits. The name must already be in
# the value map by the time the choice is made; the commit then resets the
# one-shot flow record.
p debugKey returnKey >/dev/null 2>&1
sleep 0.6
t_eq "the skipped flow reset after commit" "0" \
  "$(flow_field "$FLOW_UID" 'd["index"]')"
t_eq "the skipped flow has no stale values" '{}' \
  "$(flow_field "$FLOW_UID" 'json.dumps(d["values"], sort_keys=True, separators=(",",":"))')"

# --- 1b. a skipUnless stage is kept when its guard matches ----------------

t_section "skipUnless sees the answer just given"
p debugResetFlow >/dev/null 2>&1
inject "$base"
open_row "$FLOW_UID"
p debugEditorText "second-name" >/dev/null 2>&1
sleep 0.2
p debugKey returnKey >/dev/null 2>&1
sleep 0.8
p debugKey down >/dev/null 2>&1
sleep 0.2
p debugKey returnKey >/dev/null 2>&1
sleep 0.8
t_eq "enter opens the guarded secret stage" "2" \
  "$(probe_field 'd["childFlowIdx"]')"
t_eq "the choice that guarded it is stored" "enter" \
  "$(flow_field "$FLOW_UID" 'd["values"].get("1")')"
t_eq "and the name from stage zero is still stored" "second-name" \
  "$(flow_field "$FLOW_UID" 'd["values"].get("0")')"
p debugEditorText "guarded-secret" >/dev/null 2>&1
sleep 0.2
t_eq "the guarded stage is still an open editor" "28" \
  "$(probe_field 'd["childEditorH"]')"
p debugKey returnKey >/dev/null 2>&1
sleep 1.0
t_eq "the full flow reset after commit" "0" \
  "$(flow_field "$FLOW_UID" 'd["index"]')"

# --- 2. a same-uid republish preserves stage and values --------------------

t_section "same uid keeps stage and values"
stage_before=$(flow_field "$FLOW_UID" 'd["index"]')
values_before=$(flow_field "$FLOW_UID" 'json.dumps(d["values"], sort_keys=True, separators=(",",":"))')
visited_before=$(flow_field "$FLOW_UID" 'json.dumps(d["visited"])')
inject "$base"
p debugSeatUid "$FLOW_UID" >/dev/null 2>&1
sleep 0.4
t_eq "the stage survives a same-uid republish" "$stage_before" \
  "$(flow_field "$FLOW_UID" 'd["index"]')"
t_eq "the stored values survive a same-uid republish" "$values_before" \
  "$(flow_field "$FLOW_UID" 'json.dumps(d["values"], sort_keys=True, separators=(",",":"))')"
t_eq "the visited stage chain survives" "$visited_before" \
  "$(flow_field "$FLOW_UID" 'json.dumps(d["visited"])')"
t_eq "the restored row still renders that stage" "$stage_before" \
  "$(probe_field 'd["childFlowIdx"]')"
t_eq "the restored row is the same nested child" "$FLOW_UID" \
  "$(probe_field 'd["childUid"]')"

# --- 3. a changed uid starts a fresh flow ---------------------------------

t_section "changed uid starts at stage zero"
next_spec=$(make_spec next "$NEXT_ID")
inject "$next_spec"
p debugSeatUid "$NEXT_UID" >/dev/null 2>&1
sleep 0.4
t_eq "the new uid is seated" "$NEXT_UID" \
  "$(probe_field 'd["childUid"]')"
t_eq "the new uid has no stale stage" "0" \
  "$(flow_field "$NEXT_UID" 'd["index"]')"
t_eq "the new uid has no stale values" '{}' \
  "$(flow_field "$NEXT_UID" 'json.dumps(d["values"], sort_keys=True, separators=(",",":"))')"
t_eq "the removed uid is no longer a page row" "False" \
  "$(flow_field "$FLOW_UID" 'str(d["listed"])')"

# --- 4. a deleted flow row leaves no flow behind ---------------------------

t_section "deleted flow row leaves no flow"
removed_spec=$(make_spec removed)
inject "$removed_spec"
p debugSeatUid "$SIBLING_UID" >/dev/null 2>&1
sleep 0.4
t_eq "the old uid is gone after delete" "False" \
  "$(flow_field "$FLOW_UID" 'str(d["listed"])')"
t_eq "the changed uid is gone after delete" "False" \
  "$(flow_field "$NEXT_UID" 'str(d["listed"])')"
t_eq "the nested child left on the page is the sibling" "Sibling" \
  "$(probe_field 'd["childLabel"]')"
t_eq "the page has no nested flow row" "-1" \
  "$(probe_field 'd["childFlowIdx"]')"

# --- 5. a nested result carries the hit's own sub line --------------------

t_section "nested result sub line belongs to the hit"
p debugBeginScoped >/dev/null 2>&1
sleep 0.25
p debugType Sibling >/dev/null 2>&1
sleep 0.7
t_eq "the filter yields one result" "1" "$(probe_field 'd["count"]')"
t_eq "the result is the nested hit" "Sibling" \
  "$(probe_field 'd["rowLabel"]')"
t_eq "its sub is the hit's, not the positional sibling's" "hit-sub" \
  "$(probe_field 'd["subText"]')"

p debugActivatePanel >/dev/null 2>&1
sleep 1.0
t_eq "the result lands on the owning group" "group" \
  "$(probe_field 'd["rowType"]')"
t_eq "the nested seat is the hit, not its sibling" "$SIBLING_UID" \
  "$(probe_field 'd["childUid"]')"

t_summary
