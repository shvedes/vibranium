#!/bin/bash
# Suite: layers - the import-direction contract in shell/README.md.
#
# The specification is shell/README.md, "Layers and import direction". Every
# assertion below restates one rule from it, and the rule is quoted in the
# section header that enforces it.
#
#   "boot ──────────────►  everything else
#    (boot is the only thing allowed to import all layers)"
#   "features ──────►  common, services, own layer"
#   "services  ──────►  common, own layer"
#   "common   ──────►  nothing but Qt/Quickshell + sibling common code"
#
#   common   must never "import any other layer, relative or versioned"
#   services must never "import features/"
#   features must never "import boot/, or features/bar <-> features/wallpaper"
#   boot     must never "be imported by anything else"
#
# The resolver finds every dependency edge in the tree, not only the ones that
# appear on an import line. Four kinds of edge are resolved, all in awk:
#
#   module  `import qs.x` / `import qs.x as A`  -> the module named by the
#                                                   qmldir whose module line
#                                                   is `module qs.x`
#   relqml  `import "path"` inside a .qml       -> a file relative to the source,
#                                                  or one of the five pinned
#                                                  generated provider-private
#                                                  directories; a single-file
#                                                  hook import is just a file
#   reljs   `.import "path"` inside a .js       -> a sibling file
#   member  `A.member`, A an alias              -> a member of that module, a
#                                                  type in a pinned relative
#                                                  directory, or a type reached
#                                                  through a single-file alias
#
# Qt and Quickshell imports are marked external: they name no qmldir in the
# tree, they belong to no layer, and they cannot violate a direction rule. All
# three other kinds resolve, and a violation is reported as
# `path:line -> target [kind detail]`.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "layers" "the four-layer import-direction contract from shell/README.md"
require_tools awk find sort

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-layers.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# --------------------------------------------------------------------------
# The resolver.
# --------------------------------------------------------------------------

# 1. The module table: every qmldir's `module` line, against its directory.
while IFS= read -r qmldir; do
  mod="$(awk '$1 == "module" { print $2; exit }' "$qmldir")"
  printf '%s\tshell/%s\n' "$mod" "$(rel_to_shell "$(dirname "$qmldir")")"
done < <(shell_qmldir_files) | LC_ALL=C sort -u >"$WORK/modules.tsv"

# 2. Every file in the tree, so a resolved path can be checked for existence.
find "$SHELL_DIR" -type f -printf '%P\n' | sed "s|^|shell/|" | LC_ALL=C sort >"$WORK/files.txt"

# 3. The raw edges. One awk program buffers a whole source file before
#    emitting anything, because a bare member reference can be read through an
#    alias that an earlier line declared.
cat >"$WORK/scan.awk" <<'AWK'
BEGIN { FS = "\t" }
FNR == 1 {
  if (seen) flush()
  seen = 1
  p = index(FILENAME, root)
  file = (p == 1) ? "shell/" substr(FILENAME, length(root) + 1) : FILENAME
  delete body
  delete alias
  n = 0
}
{
  n++
  body[n] = $0
  line = $0
  if (line ~ /^[ \t]*\.import[ \t]+"/) {
    full = line; sub(/^[ \t]*\.import[ \t]+"/, "", full)
    s = full; sub(/".*$/, "", s)
    print file "\t" n "\treljs\t" s
    al = ""
    if (full ~ /^[^"]*"[ \t]+as[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]*$/) {
      al = full; sub(/^[^"]*"[ \t]+as[ \t]+/, "", al); sub(/[ \t]*$/, "", al)
    }
    if (al != "" && !(al in alias)) alias[al] = "@rel:" s
  }
  if (line ~ /^[ \t]*import[ \t]+"/) {
    full = line; sub(/^[ \t]*import[ \t]+"/, "", full)
    s = full; sub(/".*$/, "", s)
    print file "\t" n "\trelqml\t" s
    al = ""
    if (full ~ /^[^"]*"[ \t]+as[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]*$/) {
      al = full; sub(/^[^"]*"[ \t]+as[ \t]+/, "", al); sub(/[ \t]*$/, "", al)
    }
    if (al != "" && !(al in alias)) alias[al] = "@rel:" s
  }
  if (line ~ /^[ \t]*import[ \t]+[A-Za-z_][A-Za-z0-9_.]*/) {
    s = line; sub(/^[ \t]*import[ \t]+/, "", s)
    mod = s; al = ""
    if (s ~ /[ \t]+as[ \t]+[A-Za-z_][A-Za-z0-9_]*$/) {
      al = s; sub(/^.*[ \t]+as[ \t]+/, "", al)
      sub(/[ \t]+as[ \t]+[A-Za-z_][A-Za-z0-9_]*$/, "", mod)
    }
    print file "\t" n "\tmodule\t" mod
    if (al != "" && !(al in alias)) alias[al] = mod
  }
}
function flush(   i, re, ln, a, rest, p, len, m) {
  for (a in alias) {
    print file "\t" a "\t" alias[a] > aliasfile
    re = "(^|[^A-Za-z0-9_.\"])" a "\\.[A-Za-z_][A-Za-z0-9_]*"
    for (i = 1; i <= n; i++) {
      ln = body[i]
      if (ln ~ "^[ \t]*(import|\\.import)") continue
      rest = ln
      while (match(rest, re)) {
        p = RSTART; len = RLENGTH
        m = substr(rest, p, len)
        rest = substr(rest, p + len)
        if (p > 1) m = substr(m, 2)
        print file "\t" i "\tmember\t" a "\t" substr(m, length(a) + 2)
      }
    }
  }
}
END { if (seen) flush(); close(aliasfile) }
AWK

# 4. The join. Every edge is given the layer it comes from and the layer it
#    reaches, so a direction rule is one comparison.
cat >"$WORK/join.awk" <<'AWK'
BEGIN {
  FS = "\t"
  while ((getline ln < modfile) > 0) { split(ln, a, "\t"); moddir[a[1]] = a[2] }
  while ((getline ln < alfile) > 0) { split(ln, a, "\t"); aliasmod[a[1] SUBSEP a[2]] = a[3] }
  while ((getline ln < exfile) > 0) exists[ln] = 1
  # The only relative directory imports admitted anywhere in the tree. Each
  # entry names the source, the exact import text and the one QML file that
  # directory must contain. There is no fallback for any other directory: a
  # relative import is either a real file/single-file hook or one of these
  # five pinned pairs.
  pin["shell/boot/Boot.qml" SUBSEP "generated/floor"] = "FloorHandlers.qml"
  pin["shell/boot/Boot.qml" SUBSEP "generated/bar"] = "BarHandlers.qml"
  pin["shell/boot/Boot.qml" SUBSEP "generated/demand"] = "DemandHandlers.qml"
  pin["shell/boot/BootServices.qml" SUBSEP "generated/services"] = "ServicesHandlers.qml"
  pin["shell/boot/BootLate.qml" SUBSEP "generated/features"] = "FeaturesHandlers.qml"
}
function norm(p,   sp, parts, stack, top, i, out) {
  sp = split(p, parts, "/")
  delete stack; top = 0
  for (i = 1; i <= sp; i++) {
    if (parts[i] == "" || parts[i] == ".") continue
    if (parts[i] == "..") { if (top > 0) top--; continue }
    stack[++top] = parts[i]
  }
  out = ""
  for (i = 1; i <= top; i++) out = (out == "" ? stack[i] : out "/" stack[i])
  return out
}
function layer(p) {
  if (p ~ /^shell\/boot(\/|$)/) return "boot"
  if (p ~ /^shell\/common(\/|$)/) return "common"
  if (p ~ /^shell\/services(\/|$)/) return "services"
  if (p ~ /^shell\/features(\/|$)/) return "features"
  if (p ~ /^shell\/[^/]+$/) return "composition"
  return "stray"
}
function sublayer(p) {
  if (p ~ /^shell\/features\/bar(\/|$)/) return "bar"
  if (p ~ /^shell\/features\/wallpaper(\/|$)/) return "wallpaper"
  return "-"
}
{
  split($0, e, "\t")
  src = e[1]; ln = e[2]; kind = e[3]; d4 = e[4]; d5 = e[5]
  target = "-"; tkind = "?"
  if (kind == "module") {
    if (d4 in moddir) { target = moddir[d4]; tkind = "module" }
    else if (d4 ~ /^Qt[.A-Z]/ || d4 ~ /^Quickshell([.]|$)/) tkind = "external"
    else tkind = "unknown-module"
  } else if (kind == "reljs" || kind == "relqml") {
    base = src; sub(/\/[^\/]*$/, "", base)
    target = norm(base "/" d4)
    if (target in exists) tkind = "file"
    else if (target "/qmldir" in exists) tkind = "dir"
    else if ((src SUBSEP d4) in pin && (target "/" pin[src SUBSEP d4]) in exists) tkind = "dir"
    else tkind = "missing"
  } else if (kind == "member") {
    am = aliasmod[src SUBSEP e[4]]
    if (am == "") tkind = "noalias"
    else if (am ~ /^@rel:/) {
      base = src; sub(/\/[^\/]*$/, "", base)
      reldir = norm(base "/" substr(am, 6))
      if (reldir in exists) { target = reldir; tkind = "relfile" }
      else if ((src SUBSEP substr(am, 6)) in pin &&
               e[5] ".qml" == pin[src SUBSEP substr(am, 6)] &&
               (reldir "/" e[5] ".qml") in exists) {
        target = reldir "/" e[5] ".qml"
        tkind = "reldir"
      } else tkind = "missing"
    }
    else if (am in moddir) { target = moddir[am]; tkind = "module" }
    else if (am ~ /^Qt[.A-Z]/ || am ~ /^Quickshell([.]|$)/) tkind = "external"
    else tkind = "unknown-module"
  }
  printf "%s\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", \
    src, ln, kind, (kind == "member" ? d4 "." d5 : d4), target, tkind, \
    layer(target), sublayer(target), layer(src), sublayer(src)
}
AWK

mapfile -t SOURCES < <(
  { find "$SHELL_DIR" -name '*.qml' -type f; find "$SHELL_DIR" -name '*.js' -type f; } |
    LC_ALL=C sort
)
awk -v root="$SHELL_DIR/" -v aliasfile="$WORK/aliases.tsv" \
  -f "$WORK/scan.awk" "${SOURCES[@]}" >"$WORK/edges.tsv"
awk -F'\t' -v modfile="$WORK/modules.tsv" -v alfile="$WORK/aliases.tsv" \
  -v exfile="$WORK/files.txt" -f "$WORK/join.awk" "$WORK/edges.tsv" \
  >"$WORK/resolved.tsv"

# 5. Relative-import closure. Module imports are excluded here: the generated
#    handler types are private to their provider through a quoted directory
#    import that is pinned above, so this asks what a boot file can reach
#    *relatively*. A pinned directory target expands to the files under it; a
#    single-file hook import is one file. One row per (source, reached file).
cat >"$WORK/closure.awk" <<'AWK'
BEGIN {
  FS = "\t"
  while ((getline p < exfile) > 0) {
    n = split(p, parts, "/")
    dir = ""
    for (i = 1; i < n; i++) {
      dir = (i == 1 ? parts[i] : dir "/" parts[i])
      children[dir] = children[dir] p "\n"
    }
  }
  close(exfile)
}
function target_of(kind, how, target,   list, n, parts, i, out) {
  if (kind == "relqml" || kind == "reljs") {
    if (how == "dir") return children[target]
    return target "\n"
  }
  if (kind == "member" && (how == "relfile" || how == "reldir")) {
    if (how == "reldir") return children[target]
    return target "\n"
  }
  return ""
}
{
  list = target_of($3, $6, $5)
  if (list == "") next
  n = split(list, parts, "\n")
  for (i = 1; i <= n; i++) {
    if (parts[i] != "") adj[$1] = adj[$1] parts[i] "\n"
  }
}
function walk(start,   queue, seen, head, tail, cur, list, n, parts, i) {
  head = 1; tail = 1; queue[1] = start; seen[start] = 1
  while (head <= tail) {
    cur = queue[head++]
    if (cur != start && cur ~ /^shell\/boot\/generated\/(floor|services|features|bar|demand)\//) print start "\t" cur
    list = adj[cur]
    n = split(list, parts, "\n")
    for (i = 1; i <= n; i++) {
      if (parts[i] != "" && !(parts[i] in seen)) {
        seen[parts[i]] = 1
        queue[++tail] = parts[i]
      }
    }
  }
}
END {
  n = split(sources, src, " ")
  for (i = 1; i <= n; i++) walk(src[i])
}
AWK
awk -F'\t' -v exfile="$WORK/files.txt" \
  -v sources="shell/boot/Boot.qml shell/boot/AsyncLoader.qml shell/boot/BootPump.qml shell/boot/BootTrace.js shell/boot/Units.adapter.js shell/boot/BootServices.qml shell/boot/BootLate.qml shell/boot/generated/floor/FloorHandlers.qml shell/boot/generated/services/ServicesHandlers.qml shell/boot/generated/features/FeaturesHandlers.qml shell/boot/generated/bar/BarHandlers.qml shell/boot/generated/demand/DemandHandlers.qml" \
  -f "$WORK/closure.awk" "$WORK/resolved.tsv" \
  | LC_ALL=C sort -u >"$WORK/closure.tsv"

# Fields of resolved.tsv:
#   1 source  2 line  3 kind  4 detail  5 target
#   6 how it resolved  7 target layer  8 target sub-layer
#   9 source layer  10 source sub-layer

# offenders <awk-expr> - one `path:line -> target [kind detail]` per edge the
# expression selects, so a failure names the line that broke the rule.
offenders() {
  awk -F'\t' "$1" "$WORK/resolved.tsv" |
    awk -F'\t' '{ printf "%s:%s -> %s [%s %s]\n", $1, $2, $5, $3, $4 }'
}

# rule <label> <awk-expr> - the expression must select no edge at all.
rule() {
  local label="$1" expr="$2" n
  n="$(offenders "$expr" | wc -l | tr -d ' ')"
  t_eq "$label" "0" "$n"
  if ((n > 0)); then
    t_note "offenders for \"$label\":"$'\n'"$(offenders "$expr")"
  fi
}

# layer_files <layer> - the .qml and .js files a layer owns, which is what the
# README's "Files" column counts.
layer_files() {
  case "$1" in
    composition) find "$SHELL_DIR" -maxdepth 1 -type f \( -name '*.qml' -o -name '*.js' \) ;;
    *) find "$SHELL_DIR/$1" -type f \( -name '*.qml' -o -name '*.js' \) ;;
  esac | wc -l | tr -d ' '
}

# strays - every .qml and .js in the tree that belongs to no layer at all.
strays() {
  printf '%s\n' "${SOURCES[@]}" | sed "s|^$SHELL_DIR/|shell/|" | awk '
    /^shell\/(boot|common|features|services)\// { next }
    $0 == "shell/shell.qml" { next }
    { print }'
}

EDGES="$(wc -l <"$WORK/resolved.tsv" | tr -d ' ')"

# --------------------------------------------------------------------------
t_section "the four layers exist, and the README's file counts still hold"
# The table: composition 1, boot 13 (the four published files plus the Phase 0
# recorder, Phase 1 pump, Phase 2 loader, Phase 3 catalog/adapter, and all five
# generator-owned handler types under boot/generated/), plus two boot-owned
# authored hook modules beside their declarations. features 190, services 31,
# common 186: the migration added three, one and seven authored hook modules;
# the shared image helpers (three JS libraries) and SliderRow add four more.
# beside their owners. layer_files counts .qml and .js, so declarations do not
# move these numbers; hook modules do, and each count is pinned with its reason.
# Batch E added MenuIpc.js and batch C added BarIpc.js under features/.
# Batch B added MixerTabs.js (features), AudioIpc.js (services) and
# AudioNodeKind.js (common); Batch A added the three shared IPC files to
# common/. A count that rises because a file arrived is the count doing its
# job.
# common/ gained ScrollLabel, SectionLabel, BusySpinner, DismissNet, GlassPill
# and ConfirmStage (plus KeyHint.js and PickerChipKeys.js) when the shared UI
# primitives were promoted out of the feature qmldirs, and features/ lost the
# two local ScrollLabel/SectionLabel exports they replaced.
# common/ gained SortHeader (the clickable column header) and TableSort (the
# header-click convention and natural compare) when the tables became
# sortable, then IconWarmer (the decoded-raster warmer) for the menu's
# first-frame icon paint, then BootGate (the shared boot-milestone gate).
# features/ lost TrayMenuRow and common/ gained ContextMenu when the tray menu
# moved onto the shared context menu the three menus now use; features/ then
# gained MenuIndex and MenuSpawnProbe when the menu's index and spawn-probe
# rules moved out of Menu.qml and MenuPanel. common/ gained MoonPhaseLib and
# SunLib, features/ gained MoonDisc, when the clock's calendar island grew a
# sky pane.
# layer_files counts .qml and .js together, which is the set the README's "Files"
# column counts and the set the resolver below reads, so a count here says the
# direction rules are being applied to the tree the README describes. A count that
# rises because a file arrived is the count doing its job.
for layer in boot common features services; do
  t_true "the $layer/ layer directory exists" test -d "$SHELL_DIR/$layer"
done
t_true "the composition root shell.qml exists" test -f "$SHELL_DIR/shell.qml"
# features/ gained AppHostUnitHooks, NotificationsUnitHooks and PassUnitHooks.
# The equalizer adds EqualizerModel.js, EqualizerBand.qml and EqualizerTab.qml;
# the viewer's MediaInfo panel and parser, the notification bar module and its
# island, and the shared BarSlots facts bring the non-hook count to 205, and the
# three hook modules bring the total to 208. InternalNotification.qml publishes
# the in-process sender's object, taking the non-hook count to 206 and the total
# to 209. Canvas adds eight QML files and two JavaScript libraries.
t_count "features/ holds 215 non-hook files plus three authored hook modules" "218" "$(layer_files features)"
# services/ gained Login1Sleep.js when grace began closing on the logind
# sleep boundary rather than on the wall clock alone, then ScreenshotsUnitHooks.
t_count "services/ holds 30 baseline files plus one authored hook module" "31" "$(layer_files services)"
# common/ gained seven authored hook modules beside their owner declarations,
# plus the tooltip library's placement engine and declarative request.
t_count "common/ holds 185 baseline files plus seven authored hook modules" "192" "$(layer_files common)"
# The two boot-owned hook modules are counted separately from the pinned 13 so
# an extra generated file and an extra authored hook cannot hide each other.
t_count "boot/ holds the 4 published files, Phase 0-3 records, and all five generated handler types" "13" \
  "$(( $(layer_files boot) - $(find "$SHELL_DIR/boot" -name '*UnitHooks.qml' -type f | wc -l | tr -d ' ') ))"
t_count "boot/ holds two authored hook modules beside the bar and annotation declarations" "2" \
  "$(find "$SHELL_DIR/boot" -name '*UnitHooks.qml' -type f | wc -l | tr -d ' ')"
t_true "the Phase 0 boot recorder exists" test -f "$SHELL_DIR/boot/BootTrace.js"
t_eq "the Phase 0 boot recorder is a .pragma library" ".pragma library" \
  "$(head -1 "$SHELL_DIR/boot/BootTrace.js")"
t_true "the Phase 1 pump exists and is registered in qs.boot" \
  bash -c 'test -f "$1/boot/BootPump.qml" && grep -q "^BootPump .* BootPump.qml$" "$1/boot/qmldir"' \
  bash "$SHELL_DIR"
t_true "the Phase 2 loader exists and is registered in qs.boot" \
  bash -c 'test -f "$1/boot/AsyncLoader.qml" && grep -q "^AsyncLoader .* AsyncLoader.qml$" "$1/boot/qmldir"' \
  bash "$SHELL_DIR"
t_count "the composition root is the single file the README publishes" "1" "$(layer_files composition)"

t_section "every module sits inside one of the four layers, and every file inside one"
# The rule needs a closed set of layers. A .qml or .js that declares a module
# outside all four, or a file that belongs to no layer at all, would make every
# comparison below meaningless.
t_eq "every .qml and .js in the tree is in boot/ common/ features/ services/ or is shell.qml" \
  "0" "$(strays | wc -l | tr -d ' ')"
if [[ -n $(strays) ]]; then
  t_note "files in no layer:"$'\n'"$(strays)"
fi
rule "no resolved edge lands on a file that is in no layer" \
  '$6 != "external" && $7 == "stray"'
rule "no resolved edge leaves a file that is in no layer" \
  '$9 == "stray"'

# --------------------------------------------------------------------------
t_section "the resolver resolves every edge, not only the import lines"
t_not_empty "the tree has dependency edges to resolve" "$EDGES"
t_eq "no versioned import names a module no qmldir declares" \
  "0" "$(awk -F'\t' '$3 == "module" && $6 == "unknown-module"' "$WORK/resolved.tsv" | wc -l | tr -d ' ')"
t_eq "no relative import points at a file that is not there" \
  "0" "$(awk -F'\t' '($3 == "reljs" || $3 == "relqml") && $6 == "missing"' "$WORK/resolved.tsv" | wc -l | tr -d ' ')"
t_eq "no bare member reference reads through an alias that was never declared" \
  "0" "$(awk -F'\t' '$3 == "member" && $6 == "noalias"' "$WORK/resolved.tsv" | wc -l | tr -d ' ')"
t_note "$EDGES edges resolved: $(awk -F'\t' '{ print $3 "/" $6 }' "$WORK/resolved.tsv" | LC_ALL=C sort | uniq -c | awk '{ printf "%s=%s ", $2, $1 }')"

# --------------------------------------------------------------------------
t_section "common/ is the neutral layer: nothing but Qt/Quickshell and siblings"
# "common  ──►  nothing but Qt/Quickshell + sibling common code"
# must never: "import any other layer, relative or versioned"
rule "no common/ file imports qs.boot" '$9 == "common" && $7 == "boot"'
rule "no common/ file imports a qs.features module" '$9 == "common" && $7 == "features"'
rule "no common/ file imports a qs.services module" '$9 == "common" && $7 == "services"'
rule "no common/ file reaches outside common/ by relative path" \
  '$9 == "common" && ($3 == "reljs" || $3 == "relqml") && $7 != "common"'
# The rule above would also pass on a resolver that sees nothing, so the
# positive case is asserted too: common/ does read its own siblings.
t_true "common/ does read sibling common code, so the rule above is not vacuous" \
  test "$(awk -F'\t' '$9 == "common" && $7 == "common"' "$WORK/resolved.tsv" | wc -l)" -gt 0

# --------------------------------------------------------------------------
t_section "services/ never imports features/: the handoff count is zero"
# "services/ -> features/ is forbidden, because a service that calls into a
# feature has inverted the lifetime."
HANDOFFS="$(awk -F'\t' '$9 == "services" && $7 == "features"' "$WORK/resolved.tsv" | wc -l | tr -d ' ')"
t_note "handoffs=$HANDOFFS (services/ -> features/, every edge kind)"
t_eq "handoffs: no resolved services/ -> features/ edge" "0" "$HANDOFFS"
rule "no services/ file imports a qs.features module" \
  '$9 == "services" && $3 == "module" && $7 == "features"'
rule "no services/ file reads a member of a features module" \
  '$9 == "services" && $3 == "member" && $7 == "features"'
rule "no services/ file reaches into features/ by relative path" \
  '$9 == "services" && ($3 == "reljs" || $3 == "relqml") && $7 == "features"'
# The mirror direction is real and legal, so the resolver is proved able to see
# the edge it is being forbidden from seeing in the other direction.
t_note "features/ -> services/ is real and legal: $(awk -F'\t' '$9 == "features" && $7 == "services" { print $1 }' "$WORK/resolved.tsv" | LC_ALL=C sort -u | wc -l | tr -d ' ') files do it"

# --------------------------------------------------------------------------
t_section "features/bar and features/wallpaper never import each other"
# "features/bar and features/wallpaper are mutually forbidden. They are both
# always-on per-output surfaces, and a cycle between them makes the startup
# order undecidable. They communicate through common/ instead."
rule "no features/bar file reaches features/wallpaper" \
  '$10 == "bar" && $8 == "wallpaper"'
rule "no features/wallpaper file reaches features/bar" \
  '$10 == "wallpaper" && $8 == "bar"'
rule "the forbidden pair is absent as a versioned import, a relative import and a member read" \
  '($10 == "bar" || $10 == "wallpaper") && ($8 == "bar" || $8 == "wallpaper") && $10 != $8'
# The handshake the two surfaces use instead: each reaches into common/ for
# what it needs from the other.
t_match "BarView.qml reads DesktopActions out of common/" \
  '\bDesktopActions\b' "$(cat "$SHELL_DIR/features/bar/BarView.qml")"
t_match "WallpaperView.qml reads DesktopLayoutState out of common/" \
  '\bDesktopLayoutState\b' "$(cat "$SHELL_DIR/features/wallpaper/WallpaperView.qml")"

# --------------------------------------------------------------------------
t_section "the bar demands its gated services itself and never names the catalog"
# features/bar/README.md, quoted. This section's rule is the feature's own
# rather than the one in shell/README.md the rest of this file restates:
#   "Bar.qml must carry an executable UnitGate.ensure and must not reference
#    qs.boot or BootRegistry"
# A feature that wants a gated service demands it itself; it never reaches into
# the catalog. The gate half is one call site, so the name alone is not it: the
# pattern wants the open paren and an argument, which a comment, a bare mention
# and a zero-argument call all fail. The reference half is a text scan rather
# than a direction rule, because `import qs.boot` already resolves to a boot
# edge that the features-wide rule above fails, while a bare `BootRegistry` read
# resolves to no edge at all - there is no import line for the resolver to find -
# so only a scan reaches it. The scan reads .qml and .js, the set the resolver
# reads too, so the README naming the forbidden names cannot fail its own gate.
t_match "Bar.qml carries an executable UnitGate.ensure call" \
  '\bUnitGate\.ensure\([^)]' "$(cat "$SHELL_DIR/features/bar/BarRuntime.qml")"
BAR_CATALOG_REFS="$(grep -rn --include='*.qml' --include='*.js' -E '\b(qs\.boot|BootRegistry)\b' \
  "$SHELL_DIR/features/bar" | wc -l | tr -d ' ')"
t_note "features/bar names qs.boot or BootRegistry on $BAR_CATALOG_REFS line(s)"
t_eq "no features/bar file names qs.boot or BootRegistry" "0" "$BAR_CATALOG_REFS"
t_true "boot/ and shell.qml do name both, so the scan above is not vacuous" \
  test "$(grep -rl --include='*.qml' --include='*.js' -E '\b(qs\.boot|BootRegistry)\b' \
  "$SHELL_DIR/boot" "$SHELL_DIR/shell.qml" | wc -l)" -gt 0

# --------------------------------------------------------------------------
t_section "only boot/ (and shell.qml) may import every layer"
# "boot is the only thing allowed to import all layers" / "Only boot/ may
# import every layer. Boot is the composition root."
rule "no common/ file imports boot" '$9 == "common" && $7 == "boot"'
rule "no features/ file imports boot" '$9 == "features" && $7 == "boot"'
rule "no services/ file imports boot" '$9 == "services" && $7 == "boot"'
for layer in common features services; do
  t_true "boot/ really does reach $layer/, so the rule above is not vacuous" \
    test "$(awk -F'\t' -v l="$layer" '$9 == "boot" && $7 == l' "$WORK/resolved.tsv" | wc -l)" -gt 0
done

# --------------------------------------------------------------------------
t_section "boot is the composition root: it is never anyone's dependency"
# must never: "be imported by anything else"
rule "the only edge into the boot layer is boot/ reading its own module" \
  '$7 == "boot" && $9 != "boot" && $9 != "composition"'
t_eq "shell.qml, the composition root, is the one non-boot importer" \
  "1" "$(awk -F'\t' '$7 == "boot" && $9 != "boot"' "$WORK/resolved.tsv" | wc -l | tr -d ' ')"
t_eq "and it is shell.qml that reads it" \
  "shell/shell.qml" "$(awk -F'\t' '$7 == "boot" && $9 != "boot" { print $1 }' "$WORK/resolved.tsv" | LC_ALL=C sort -u)"
# A self-read inside boot/ is intra-module, not a dependency: boot/qmldir
# declares the module's types and Boot.qml imports qs.boot, so the sibling
# declarations are visible there. What must not exist is a boot edge onto a
# *different* module.
rule "no boot/ file imports a boot module other than its own" \
  '$9 == "boot" && $7 == "boot" && $3 == "module" && $4 != "qs.boot"'
t_note "boot/ reads its own module $(awk -F'\t' '$9 == "boot" && $7 == "boot" { printf "%s:%s (%s)\n", $1, $2, $4 }' "$WORK/resolved.tsv" | tr '\n' ' ')"

# --------------------------------------------------------------------------
t_section "the five generated handler types are private to their own provider"
# Every generated directory has no qmldir: its owner imports that one directory
# by an exact quoted path and reads the one type pinned here. The import edge
# and the alias member edge both live in resolved.tsv, so these rules read the
# same table as every other layer rule. closure.tsv is relative reach only; a
# versioned qs.boot import stays outside it, because the privacy boundary is
# the quoted directory import.
declare -A OWNER_DIR OWNER_TYPE OWNER_SOURCE
OWNER_DIR[boot]=floor OWNER_DIR[services]=services OWNER_DIR[features]=features
OWNER_DIR[bar]=bar OWNER_DIR[demand]=demand
OWNER_TYPE[boot]=FloorHandlers OWNER_TYPE[services]=ServicesHandlers
OWNER_TYPE[features]=FeaturesHandlers OWNER_TYPE[bar]=BarHandlers
OWNER_TYPE[demand]=DemandHandlers
OWNER_SOURCE[boot]=shell/boot/Boot.qml
OWNER_SOURCE[services]=shell/boot/BootServices.qml
OWNER_SOURCE[features]=shell/boot/BootLate.qml
OWNER_SOURCE[bar]=shell/boot/Boot.qml
OWNER_SOURCE[demand]=shell/boot/Boot.qml

edge_exists() {
  awk -F'\t' -v s="$1" -v k="$2" -v d="$3" -v t="$4" \
    '$1 == s && $3 == k && $4 == d && $5 == t { found = 1 } END { exit !found }' \
    "$WORK/resolved.tsv"
}
modules_of() {
  awk -F'\t' -v s="$1" '$1 == s && $3 == "module" && \
    $4 !~ /^Qt[.A-Z]/ && $4 !~ /^Quickshell([.]|$)/ { print $4 }' \
    "$WORK/resolved.tsv" | LC_ALL=C sort -u
}
for provider in boot services features bar demand; do
  dir="shell/boot/generated/${OWNER_DIR[$provider]}"
  type="${OWNER_TYPE[$provider]}.qml"
  src="${OWNER_SOURCE[$provider]}"
  t_true "the generated $provider type exists at its pinned path" \
    test -f "$SHELL_DIR/${dir#shell/}/$type"
  t_true "$src imports ${dir#shell/}" \
    edge_exists "$src" relqml "generated/${OWNER_DIR[$provider]}" "$dir"
  # The alias spelling is an implementation detail; what matters is that the
  # provider reads the pinned type out of its own directory.
  t_true "$src reads the pinned $provider type out of that directory" \
    awk -F'\t' -v s="$src" -v t="$dir/$type" \
      '$1 == s && $3 == "member" && $5 == t { found = 1 } END { exit !found }' \
      "$WORK/resolved.tsv"
  t_eq "the generated $provider type adds no module its provider does not import" \
    "" "$(comm -23 <(modules_of "$dir/$type") <(modules_of "$src"))"
done
t_true "the generated services type resolves through qs.services" \
  edge_exists "shell/boot/generated/services/ServicesHandlers.qml" module "qs.services" "shell/services"
t_true "the generated features type resolves through qs.features.launcher" \
  edge_exists "shell/boot/generated/features/FeaturesHandlers.qml" module "qs.features.launcher" "shell/features/launcher"
t_true "a generated handler reads a declared member of the qs.services module" \
  awk -F'\t' '$1 == "shell/boot/generated/services/ServicesHandlers.qml" && \
    $3 == "member" && $7 == "services" { found = 1 } END { exit !found }' \
    "$WORK/resolved.tsv"

# Authored hook modules are imported from generated types by QUOTED SINGLE-FILE
# paths, never by a directory or an undeclared qs module. Every such import
# must resolve to a real file; the pinned table in join.awk is still the only
# way a relative directory is admitted.
t_note "generated single-file hook imports: $(awk -F'\t' '$1 ~ /^shell\/boot\/generated\// && \
  $3 == "relqml" && $6 == "file" { print $1 ":" $2 " -> " $4 }' "$WORK/resolved.tsv" | wc -l | tr -d ' ')"
t_eq "every generated relative import resolves to a file or a pinned directory" "" \
  "$(awk -F'\t' '$1 ~ /^shell\/boot\/generated\// && ($3 == "relqml" || $3 == "member") && \
     $6 != "file" && $6 != "relfile" && $6 != "dir" && $6 != "reldir" && \
     $6 != "module" && $6 != "external" \
     { print $1 ":" $2 " -> " $4 }' "$WORK/resolved.tsv")"
t_eq "no generated type imports an unpinned relative directory" "" \
  "$(awk -F'\t' '$1 ~ /^shell\/boot\/generated\// && $3 == "relqml" && $6 == "dir" && \
     $4 !~ /^generated\/(floor|services|features|bar|demand)$/ { print $1 ":" $2 " -> " $4 }' \
     "$WORK/resolved.tsv")"

# Transitive relative reach: Boot owns floor/bar/demand, each late half owns
# one provider. No boot file may reach a directory it does not own.
for src in shell/boot/AsyncLoader.qml shell/boot/BootPump.qml shell/boot/BootTrace.js \
  shell/boot/Units.adapter.js; do
  t_eq "$src reaches no generated directory" "0" \
    "$(awk -F'\t' -v s="$src" '$1 == s' "$WORK/closure.tsv" | wc -l | tr -d ' ')"
done
for provider in floor services features bar demand; do
  owner=""
  for candidate in boot services features bar demand; do
    [[ ${OWNER_DIR[$candidate]} == "$provider" ]] && owner="${OWNER_SOURCE[$candidate]}"
  done
  t_eq "only $owner reaches generated/$provider" "$owner" \
    "$(awk -F'\t' -v d="shell/boot/generated/$provider/" \
       '$2 ~ "^" d { print $1 }' "$WORK/closure.tsv" | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//')"
done
t_true "the closure sees the five pinned owner/type edges, so the rules are not vacuous" \
  test "$(awk -F'\t' '($1 == "shell/boot/Boot.qml" && ($2 == "shell/boot/generated/floor/FloorHandlers.qml" || \
    $2 == "shell/boot/generated/bar/BarHandlers.qml" || $2 == "shell/boot/generated/demand/DemandHandlers.qml")) || \
    ($1 == "shell/boot/BootServices.qml" && $2 == "shell/boot/generated/services/ServicesHandlers.qml") || \
    ($1 == "shell/boot/BootLate.qml" && $2 == "shell/boot/generated/features/FeaturesHandlers.qml")' \
    "$WORK/closure.tsv" | wc -l | tr -d ' ')" -eq 5

# The eager boot path must not pull the heavy bar module or the annotation
# controller in at compile time: both remain URL/demand-loaded.
for src in shell/boot/Boot.qml shell/boot/generated/floor/FloorHandlers.qml \
  shell/boot/generated/bar/BarHandlers.qml shell/boot/generated/demand/DemandHandlers.qml; do
  t_eq "$src imports neither the heavy bar module nor an annotation module" "0" \
    "$(awk -F'\t' -v s="$src" '$1 == s && $3 == "module" && \
       ($4 == "qs.features.bar" || $4 ~ /annotation/i) { n++ } END { print n+0 }' \
       "$WORK/resolved.tsv")"
done
t_contains "the bar runtime is still reached by URL, not by a compile-time import" \
  'Qt.resolvedUrl("../features/bar/BarRuntime.qml")' "$(cat "$SHELL_DIR/boot/Boot.qml")"
t_contains "the annotation controller is still demand-activated" \
  'annotationLoader.active = true' "$(cat "$SHELL_DIR/boot/Boot.qml")"

# --------------------------------------------------------------------------
t_section "the whole table in one derived fact: the set of cross-layer edges"
# boot -> common/features/services, features -> common/services,
# services -> common, composition -> boot. Nothing else, in either direction.
t_eq "the resolved cross-layer edge set is exactly the contract" \
  "boot -> common
boot -> features
boot -> services
composition -> boot
features -> common
features -> services
services -> common" \
  "$(awk -F'\t' '$6 != "external" && $9 != $7 { print $9 " -> " $7 }' "$WORK/resolved.tsv" | LC_ALL=C sort -u)"

# --------------------------------------------------------------------------
t_section "every .js under common/ that is a QML library keeps its layer"
# A .js that is not .pragma library is an ordinary script and cannot be
# .imported, so a common/ library reaching out is a dependency no import line
# records. The escape is checked, and the role is checked too: common/ is the
# layer other layers actually share code through, so "nothing leaves it" is a
# statement about a live boundary rather than an empty one.
rule "no common/ .js .imports a file outside common/" \
  '$9 == "common" && $3 == "reljs" && $7 != "common"'
t_true "common/ has .js libraries that do .import their siblings" \
  test "$(awk -F'\t' '$9 == "common" && $3 == "reljs" && $7 == "common"' "$WORK/resolved.tsv" | wc -l)" -gt 0
SHARED_JS="$(awk -F'\t' '$7 == "common" && $9 != "common" && $5 ~ /\.js$/' "$WORK/resolved.tsv" | wc -l | tr -d ' ')"
t_true "common/ is the shared library layer: other layers reach its .js files" \
  test "$SHARED_JS" -gt 0
t_note "$SHARED_JS cross-layer edges land on a .js under common/; all of them resolve to a real file"

t_summary
