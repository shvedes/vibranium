#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: bench/runtime-launch - runtime benchmark harness smoke test.
#
# Verifies the harness entry point, B-load sample shape/metadata (three pairs,
# private output file), media generation under a private home, Media Player
# content trace edges (image-ready) and the paired report tool.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "bench/runtime-launch" "runtime launch harness: B-load samples, metadata, content trace edge"

require_tools bash python3 ffmpeg dbus-daemon busctl timeout git

BENCH="$VIBRANIUM_DIR/tests/shell/fixtures/runtime-bench/bench.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-runtime-launch.XXXXXX")"
trap_add 'rm -rf "$TMP"'

t_section "prepared Media Player artifact"
MEDIA_BIN=""
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  MEDIA_BIN="${VB_MEDIA_PLAYER_APP_BIN:-}"
  if [[ -z "$MEDIA_BIN" || ! -x "$MEDIA_BIN" ]]; then
    ROOT="${VB_TEST_ARTIFACT_MEDIA_PLAYER:-}"
    [[ -n "$ROOT" && -x "$ROOT/bin/vb-app-media-player" ]] && MEDIA_BIN="$ROOT/bin/vb-app-media-player"
  fi
  if [[ -z "$MEDIA_BIN" || ! -x "$MEDIA_BIN" ]]; then
    t_block "media player app artifact unset under runner (VB_MEDIA_PLAYER_APP_BIN=$MEDIA_BIN)"
  fi
  t_ok "the media player artifact is prepared" "$MEDIA_BIN"
else
  MEDIA_BIN="$VIBRANIUM_DIR/src/apps/media-player/build/bin/vb-app-media-player"
  if [[ ! -x "$MEDIA_BIN" ]]; then
    t_block "media player binary not built at $MEDIA_BIN"
  fi
  t_ok "the media player binary exists" "$MEDIA_BIN"
fi
export VB_MEDIA_PLAYER_APP_BIN="$MEDIA_BIN"

t_section "prepared YT Music artifact"
YT_BIN=""
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  YT_BIN="${VB_YT_MUSIC_APP_BIN:-}"
  if [[ -z "$YT_BIN" || ! -x "$YT_BIN" ]]; then
    ROOT="${VB_TEST_ARTIFACT_YT_MUSIC:-}"
    [[ -n "$ROOT" && -x "$ROOT/bin/vb-app-yt-music" ]] && YT_BIN="$ROOT/bin/vb-app-yt-music"
  fi
  if [[ -z "$YT_BIN" || ! -x "$YT_BIN" ]]; then
    t_block "yt music app artifact unset under runner (VB_YT_MUSIC_APP_BIN=$YT_BIN)"
  fi
  t_ok "the yt music artifact is prepared" "$YT_BIN"
else
  YT_BIN="$VIBRANIUM_DIR/src/apps/yt-music/build/bin/vb-app-yt-music"
  if [[ ! -x "$YT_BIN" ]]; then
    t_block "yt music binary not built at $YT_BIN"
  fi
  t_ok "the yt music binary exists" "$YT_BIN"
fi
export VB_YT_MUSIC_APP_BIN="$YT_BIN"

t_section "B-load: 3 pairs, JSON shape and metadata"
OUT_DIR="$TMP/out"
mkdir -p "$OUT_DIR"
timeout 120 bash "$BENCH" B-load --variant A --pairs 3 --out "$OUT_DIR/" \
  > "$TMP/load.jsonl" 2> "$TMP/load.err"
rc=$?
t_eq "B-load exits 0" 0 "$rc"
t_eq "B-load prints three JSON lines" 3 "$(wc -l < "$TMP/load.jsonl" | tr -d ' ')"
t_ok "B-load writes the output file under the requested output directory" \
  "$(test -s "$OUT_DIR/B-load-A.jsonl" && echo yes || echo no)"
t_eq "B-load output file has three lines" 3 \
  "$(test -f "$OUT_DIR/B-load-A.jsonl" && wc -l < "$OUT_DIR/B-load-A.jsonl" | tr -d ' ' || echo 0)"

python3 - "$TMP/load.jsonl" "$MEDIA_BIN" <<'PY' > "$TMP/load-check.txt"
import json, sys
path, med = sys.argv[1], sys.argv[2]
lines = [l for l in open(path, encoding="utf-8") if l.strip()]
ok = True
required = {"schema", "id", "variant", "lane", "app", "binary", "git_tree",
            "git_dirty", "build_id", "compositor", "renderer", "screen_size",
            "page_cache", "pair", "wall_ms", "maxrss_kib", "exit_code"}
for i, line in enumerate(lines, 1):
    try:
        doc = json.loads(line)
    except Exception as exc:
        print(f"line {i}: invalid json: {exc}")
        ok = False
        continue
    missing = required - set(doc)
    if missing:
        print(f"line {i}: missing fields {sorted(missing)}")
        ok = False
    if doc.get("id") != "B-load" or doc.get("pair") != i or doc.get("variant") != "A":
        print(f"line {i}: wrong id/pair/variant")
        ok = False
    if not isinstance(doc.get("wall_ms"), (int, float)) or doc["wall_ms"] <= 0:
        print(f"line {i}: invalid wall_ms {doc.get('wall_ms')!r}")
        ok = False
    if not isinstance(doc.get("maxrss_kib"), int) or doc["maxrss_kib"] < 1024:
        print(f"line {i}: invalid maxrss_kib {doc.get('maxrss_kib')!r}")
        ok = False
    if doc.get("exit_code") != 0:
        print(f"line {i}: exit_code {doc.get('exit_code')!r}")
        ok = False
    if doc.get("binary") != med:
        print(f"line {i}: binary mismatch {doc.get('binary')!r}")
        ok = False
    if not doc.get("build_id") or not doc.get("git_tree"):
        print(f"line {i}: missing build/git metadata")
        ok = False
    if doc.get("compositor") != "none" or doc.get("renderer") != "offscreen":
        print(f"line {i}: unexpected offscreen metadata")
        ok = False
print("OK" if ok else "FAIL")
PY
t_eq "B-load samples have valid JSON shape and metadata" "OK" "$(cat "$TMP/load-check.txt")"

t_section "trace markers: Media Player content edge via B-open"
OUT_OPEN="$TMP/open-out"
timeout 180 bash "$BENCH" B-open --variant A --pairs 1 --app media-player --media png \
  --out "$OUT_OPEN/" > "$TMP/open.jsonl" 2> "$TMP/open.err"
open_rc=$?
t_eq "B-open exits 0" 0 "$open_rc"
t_eq "B-open prints one JSON line" 1 "$(wc -l < "$TMP/open.jsonl" | tr -d ' ')"
python3 - "$TMP/open.jsonl" <<'PY' > "$TMP/open-check.txt"
import json, sys
lines = [l for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
if len(lines) != 1:
    print("bad line count")
    raise SystemExit(0)
doc = json.loads(lines[0])
edges = {e.get("edge") for e in doc.get("trace_edges", []) if isinstance(e, dict)}
need = {"entry", "engine-created", "name-owned", "root-loaded", "image-ready"}
missing = sorted(need - edges)
if missing:
    print("missing edges: " + ",".join(missing))
elif not any(str(e).startswith("ready(") for e in edges):
    print("missing ready(gen)")
elif not isinstance(doc.get("edge_ms"), (int, float)) or doc["edge_ms"] <= 0:
    print(f"invalid edge_ms {doc.get('edge_ms')!r}")
elif doc.get("edge") != "image-ready":
    print(f"invalid edge {doc.get('edge')!r}")
elif not isinstance(doc.get("pss_kib"), int) or doc["pss_kib"] <= 0:
    print(f"invalid pss_kib {doc.get('pss_kib')!r}")
elif not isinstance(doc.get("threads"), int) or doc["threads"] <= 0:
    print(f"invalid threads {doc.get('threads')!r}")
else:
    print("OK")
PY
t_eq "B-open emits entry/name/root/ready/image-ready and samples PSS" "OK" "$(cat "$TMP/open-check.txt")"

t_section "B-hover: first timeline preview trace edges"
OUT_HOVER="$TMP/hover-out"
timeout 180 bash "$BENCH" B-hover --variant A --pairs 1 --app media-player --media short \
  --out "$OUT_HOVER/" > "$TMP/hover.jsonl" 2> "$TMP/hover.err"
hover_rc=$?
t_eq "B-hover exits 0" 0 "$hover_rc"
t_eq "B-hover prints one JSON line" 1 "$(wc -l < "$TMP/hover.jsonl" | tr -d ' ')"
python3 - "$TMP/hover.jsonl" <<'PY' > "$TMP/hover-check.txt"
import json, sys
lines = [l for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
if len(lines) != 1:
    print("bad line count")
    raise SystemExit(0)
doc = json.loads(lines[0])
edges = {e.get("edge") for e in doc.get("trace_edges", []) if isinstance(e, dict)}
need = {"preview-requested", "preview-visible", "preview-exact"}
missing = sorted(need - edges)
if missing:
    print("missing edges: " + ",".join(missing))
elif doc.get("media") != "short":
    print(f"invalid media {doc.get('media')!r}")
elif not isinstance(doc.get("requested_to_visible_ms"), (int, float)):
    print(f"invalid requested_to_visible_ms {doc.get('requested_to_visible_ms')!r}")
elif not isinstance(doc.get("requested_to_exact_ms"), (int, float)):
    print(f"invalid requested_to_exact_ms {doc.get('requested_to_exact_ms')!r}")
elif doc.get("preview_requested_count", 0) < 1:
    print("missing preview requested count")
else:
    print("OK")
PY
t_eq "B-hover emits preview requested/visible/exact and wall times" "OK" "$(cat "$TMP/hover-check.txt")"

t_section "B-play: YT Music hidden playback sample"
OUT_PLAY="$TMP/play-out"
timeout 180 bash "$BENCH" B-play --variant A --pairs 1 --app yt-music \
  --out "$OUT_PLAY/" > "$TMP/play.jsonl" 2> "$TMP/play.err"
play_rc=$?
t_eq "B-play exits 0" 0 "$play_rc"
t_eq "B-play prints one JSON line" 1 "$(wc -l < "$TMP/play.jsonl" | tr -d ' ')"
python3 - "$TMP/play.jsonl" <<'PY' > "$TMP/play-check.txt"
import json, sys
lines = [l for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
if len(lines) != 1:
    print("bad line count")
    raise SystemExit(0)
doc = json.loads(lines[0])
if not isinstance(doc.get("pss_kib"), int) or doc["pss_kib"] <= 0:
    print(f"invalid pss_kib {doc.get('pss_kib')!r}")
elif not isinstance(doc.get("threads"), int) or doc["threads"] <= 0:
    print(f"invalid threads {doc.get('threads')!r}")
elif not isinstance(doc.get("decoder_count"), int) or doc["decoder_count"] < 1:
    print(f"invalid decoder_count {doc.get('decoder_count')!r}")
elif doc.get("state") != "playing":
    print(f"invalid state {doc.get('state')!r}")
elif doc.get("visible") is not False or doc.get("windows") != 0:
    print(f"window not hidden: visible={doc.get('visible')!r} windows={doc.get('windows')!r}")
elif not isinstance(doc.get("position_sec"), (int, float)) or doc["position_sec"] < 29:
    print(f"invalid position_sec {doc.get('position_sec')!r}")
else:
    print("OK")
PY
t_eq "B-play reports hidden playing PSS, threads and decoder" "OK" "$(cat "$TMP/play-check.txt")"

t_section "paired report tool"
timeout 30 bash "$BENCH" report --a "$TMP/load.jsonl" --b "$TMP/load.jsonl" \
  --metric wall_ms > "$TMP/report.json" 2> "$TMP/report.err"
report_rc=$?
t_eq "report exits 0 for matching pairs" 0 "$report_rc"
python3 - "$TMP/report.json" <<'PY' > "$TMP/report-check.txt"
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
ok = doc.get("pairs") == 3 and doc.get("metric") == "wall_ms"
pd = doc.get("paired_difference", {})
ok = ok and pd.get("median") == 0 and pd.get("min") == 0 and pd.get("max") == 0
ok = ok and pd.get("p95") is None
print("OK" if ok else "FAIL")
PY
t_eq "report computes medians and paired differences (p95 null under 20 pairs)" "OK" "$(cat "$TMP/report-check.txt")"

t_section "repository fixture cache stays clean"
t_ok "no media binaries committed in the fixture media directory" \
  "$(test -z "$(find "$VIBRANIUM_DIR/tests/shell/fixtures/runtime-bench/media" -type f ! -name '.gitkeep' 2>/dev/null)" && echo yes || echo no)"

t_summary
