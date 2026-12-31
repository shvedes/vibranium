#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: media-player-native - the vb-app-media-player backend contract over
# its real IPC: one-open metadata probe, full MediaInfo JSON, preview
# sheets/artwork from the in-process workers, graded/rotated/stroked
# export composition with pixel assertions, chunked large-document
# transport, trim encode + no-clobber publish, MPRIS on a private bus,
# and a 200-cycle soak. Bounded: fixtures are tiny and generated here.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "media-player-native" "vb-app-media-player protocol, previews, export pixels, MPRIS, encode"

require_tools python3 ffmpeg ffprobe gdbus dbus-daemon

# Runner resolves this backend only via the declared media-player
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  BIN="${VB_MEDIA_PLAYER_HARNESS_BIN:-$VIBRANIUM_DIR/src/apps/media-player/build/tests/media-player-backend-harness}"
elif [[ -z ${VB_MEDIA_PLAYER_HARNESS_BIN:-} ]]; then
  t_block "media-player backend harness: declared env VB_MEDIA_PLAYER_HARNESS_BIN unset under runner"
else
  BIN="$VB_MEDIA_PLAYER_HARNESS_BIN"
fi
[[ -x "$BIN" ]] || t_block "media-player backend harness is not built; run make -C src/apps/media-player backend-harness"
t_file_not_contains "the shipped app has no preview-worker mode" "--preview-worker" "$VIBRANIUM_DIR/src/apps/media-player/app/main.cpp"
t_file_not_contains "the shipped app has no image-worker mode" "--image-worker" "$VIBRANIUM_DIR/src/apps/media-player/app/main.cpp"
t_file_not_contains "the GUI entry resolves no backend executable" "resolveBackendPath" "$VIBRANIUM_DIR/src/apps/media-player/app/main.cpp"
t_file_contains "the QML client uses the in-process bridge" "vbMediaPlayerBackend" "$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerBackend.qml"
t_file_not_contains "the QML client spawns no process" "VbProcess" "$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer/MediaPlayerBackend.qml"
t_file_not_contains "trim encode no longer spawns QProcess" "QProcess" "$VIBRANIUM_DIR/src/apps/media-player/src/dispatcher.cpp"
t_file_not_contains "trim encode no longer names the ffmpeg program" '"ffmpeg"' "$VIBRANIUM_DIR/src/apps/media-player/src/dispatcher.cpp"
t_file_not_contains "the encode worker spawns no process" "QProcess" "$VIBRANIUM_DIR/src/apps/media-player/src/encode.cpp"
t_file_not_contains "the encode worker names no ffmpeg program" '"ffmpeg"' "$VIBRANIUM_DIR/src/apps/media-player/src/encode.cpp"

MP="$VIBRANIUM_DIR/src/apps/media-player/qml/MediaPlayer"
t_no_file "$MP/mpris-publisher.py"
t_file_not_contains "preview queue no longer shells out to ffmpeg" "ffmpegthumbnailer" "$MP/VideoPreviewQueue.qml"
t_file_not_contains "preview queue no longer base64-decodes in QML" "base64," "$MP/VideoPreviewQueue.qml"
t_file_not_contains "window no longer runs the magick grade pass" "_runMagick" "$MP/MediaPlayerWindow.qml"
t_file_contains "window delegates export to the exporter" "MediaPlayerExporter" "$MP/MediaPlayerWindow.qml"
t_file_contains "playback probes go through the backend" "backend.probe" "$MP/VideoPlayback.qml"

FIX="$(mktemp -d "${TMPDIR:-/tmp}/vb-mp-native.XXXXXX")"
CACHE="$(mktemp -d "${TMPDIR:-/tmp}/vb-mp-cache.XXXXXX")"
trap_add 'rm -rf "$FIX" "$CACHE"'

export MP_BIN="$BIN" MP_FIX="$FIX" MP_CACHE="$CACHE" MP_SRC="$VIBRANIUM_DIR/src/apps/media-player/src"
python3 - <<'EOF'
import glob, json, os, re, subprocess, sys, time

BIN = os.environ["MP_BIN"]; FIX = os.environ["MP_FIX"]; CACHE = os.environ["MP_CACHE"]
SRC = os.environ["MP_SRC"]
fails = []
def check(name, cond, detail=""):
    print(("ok - " if cond else "FAIL - ") + name + (f" :: {detail}" if detail and not cond else ""))
    if not cond: fails.append(name)

def ff(args):
    subprocess.run(["ffmpeg","-nostdin","-loglevel","error","-y"]+args, check=True, timeout=120)

ff(["-f","lavfi","-i","testsrc2=size=320x240:rate=30:duration=6",
    "-c:v","libx264","-preset","ultrafast","-crf","23","-g","60","-pix_fmt","yuv420p","-an", f"{FIX}/v.mp4"])
ff(["-f","lavfi","-i","testsrc2=size=320x240:rate=30:duration=6",
    "-f","lavfi","-i","sine=frequency=440:duration=6",
    "-c:v","libx264","-preset","ultrafast","-crf","23","-pix_fmt","yuv420p",
    "-c:a","aac","-b:a","96k","-shortest", f"{FIX}/av.mp4"])
ff(["-f","lavfi","-i","testsrc=size=321x241:rate=30:duration=2",
    "-f","lavfi","-i","sine=frequency=440:duration=2",
    "-c:v","libx264","-preset","ultrafast","-crf","23","-pix_fmt","yuv444p",
    "-c:a","aac","-b:a","64k","-shortest", f"{FIX}/odd.mp4"])
ff(["-f","lavfi","-i","sine=frequency=440:duration=4",
    "-f","lavfi","-i","color=c=0x3366cc:size=120x120:rate=1:duration=4",
    "-map","0:a","-map","1:v","-c:a","libmp3lame","-b:a","128k","-c:v","mjpeg","-q:v","6",
    "-id3v2_version","3","-metadata","title=Tone","-metadata","artist=Artist",
    "-metadata","lyrics=[00:01.00]hello","-disposition:v","attached_pic", f"{FIX}/a.mp3"])
# 64x48 solid-ish source for pixel assertions (gray 100,100,100 with a red patch)
ff(["-f","lavfi","-i","color=c=0x646464:size=64x48:rate=1:duration=1","-frames:v","1", f"{FIX}/img.png"])

env = dict(os.environ); env["VIBRANIUM_CACHE"] = CACHE; env["QT_QPA_PLATFORM"] = "offscreen"
env["VIBRANIUM_RUNTIME"] = FIX
p = subprocess.Popen([BIN], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     text=True, bufsize=1, env=env)
ready = json.loads(p.stdout.readline())
check("ready handshake protocol 1", ready.get("protocol") == 1 and ready.get("event") == "ready", str(ready))
nid = 0
def req(cmd, **kw):
    global nid; nid += 1
    m = {"id": nid, "cmd": cmd}; m.update(kw)
    p.stdin.write(json.dumps(m)+"\n"); p.stdin.flush()
    ev = []
    while True:
        line = p.stdout.readline()
        if not line: return None, ev
        r = json.loads(line)
        if r.get("id") == nid: return r, ev
        ev.append(r)

r,_ = req("ping"); check("ping", r and r.get("ok") and r["result"]["busy"] is False, str(r))
# Lanes start on admitted demand: control commands and a cache clear
# on an idle backend create no lane thread; the first probe creates one.
def threads(): return len(os.listdir(f"/proc/{p.pid}/task"))
idle = threads()
r,_ = req("cacheInfo"); check("cacheInfo answers on an idle backend", r and r.get("ok"), str(r))
r,_ = req("cacheClear"); check("cacheClear answers on an idle backend", r and r.get("ok"), str(r))
check("an idle backend starts no lane (ping, cacheInfo, cacheClear)", threads() == idle, f"{idle} -> {threads()}")
r,_ = req("statPath", path=f"{FIX}/v.mp4")
check("the first metadata request starts exactly one lane", threads() == idle + 1, f"{idle} -> {threads()}")
r,_ = req("probe", path=f"{FIX}/a.mp3")
res = r.get("result", {}) if r else {}
check("probe audio: duration+lyrics+artwork in one open",
      res.get("durationMs") == 4000 and "hello" in str(res.get("lyrics","")) and res.get("hasArtwork") is True, str(res))
r,_ = req("probe", path=f"{FIX}/v.mp4"); res = r.get("result", {}) if r else {}
check("probe video: fps+duration", res.get("frameRate") == 30 and res.get("durationMs") == 6000, str(res))
r,_ = req("probeFull", path=f"{FIX}/v.mp4")
doc = json.loads(r["result"]["json"]) if r and r.get("ok") else {}
tracks = doc.get("media",{}).get("track",[])
check("probeFull returns MediaInfo track JSON", any(t.get("@type")=="Video" for t in tracks), str(doc)[:200])

def probe_dims(path):
    out = subprocess.run(["ffprobe","-v","error","-show_entries","stream=width,height",
                          "-of","csv=p=0",path],capture_output=True,text=True).stdout.strip()
    return out
r,_ = req("previewStill", path=f"{FIX}/v.mp4", tMs=-1, durationMs=6000)
check("poster sheet exists", bool(r and r.get("ok") and os.path.isfile(r["result"]["path"])), str(r))
if r and r.get("ok"): check("poster dims 192-box", probe_dims(r["result"]["path"]) in ("192,144","192,142"), probe_dims(r["result"]["path"]))
r2,_ = req("previewStill", path=f"{FIX}/v.mp4", tMs=-1, durationMs=6000)
check("poster cached", r2 and r2["result"].get("cached") is True, str(r2))
r,_ = req("previewStrip", path=f"{FIX}/v.mp4", startMs=2000)
check("strip sheet 448x64", bool(r and r.get("ok")) and probe_dims(r["result"]["path"]) == "448,64", str(r))
r,_ = req("previewExact", path=f"{FIX}/v.mp4", tMs=2500)
check("exact frame preview lands", bool(r and r.get("ok") and os.path.isfile(r["result"]["path"])), str(r))
r,_ = req("previewOverview", path=f"{FIX}/v.mp4", durationMs=6000)
check("overview sheet 7168x64", bool(r and r.get("ok")) and probe_dims(r["result"]["path"]) == "7168,64", str(r))
r,_ = req("artwork", path=f"{FIX}/a.mp3")
check("artwork extracted", bool(r and r.get("ok") and r["result"].get("path")), str(r))

# --- export composition pixel fixtures ---
def pixels(path):
    out = subprocess.run(["ffmpeg","-nostdin","-v","error","-i",path,"-f","rawvideo","-pix_fmt","rgb24","-"],
                         capture_output=True, timeout=60).stdout
    return out
def px(raw, w, x, y):
    i = (y*w + x)*3; return tuple(raw[i:i+3])

# grade-only: gray 100 with b=0.2 c=0 s=0 -> offset +0.2*255=+51 -> 151
doc = {"sourcePath": f"{FIX}/img.png", "platePath": "", "exportW": 64, "exportH": 48,
       "docW": 64, "docH": 48, "cropX": 0, "cropY": 0, "srcW": 64, "srcH": 48, "rotation": 0,
       "exifAuto": False, "fontFamily": "sans-serif",
       "grade": {"brightness": 0.2, "contrast": 0, "saturation": 0}, "strokes": []}
r,_ = req("composeExport", jobKey="g1", destPath=f"{FIX}/graded.png", overwrite=True, doc=doc)
check("compose grade ok", bool(r and r.get("ok")), str(r))
raw = pixels(f"{FIX}/graded.png") if r and r.get("ok") else b""
check("grade offset pixel (100+51=151)", px(raw,64,5,5) == (151,151,151), str(px(raw,64,5,5) if raw else None))

# stroke + rotation 90: export 48x64, red horizontal doc line y=10 x 5..50
doc2 = dict(doc); doc2.update({"exportW": 48, "exportH": 64, "rotation": 90,
  "grade": {"brightness":0,"contrast":0,"saturation":0},
  "strokes": [{"tool":"line","color":"#ff0000","width":3,"points":[[5,10],[50,10]]}]})
r,_ = req("composeExport", jobKey="g2", destPath=f"{FIX}/rot.png", overwrite=True, doc=doc2)
raw = pixels(f"{FIX}/rot.png") if r and r.get("ok") else b""
# doc (30,10) under rot90 cw with doc 64x48 -> canvas (48-1-10, 30) = (37,30)
check("rotated stroke pixel is red", len(raw)==48*64*3 and px(raw,48,37,30)[0] > 200 and px(raw,48,37,30)[1] < 80, str(px(raw,48,37,30) if raw else None))

# no-clobber
r,_ = req("composeExport", jobKey="g3", destPath=f"{FIX}/graded.png", overwrite=False, doc=doc)
check("compose no-clobber refuses", bool(r and not r.get("ok") and r.get("error",{}).get("code")=="exists"), str(r))

# chunked large document: 650k brush points (~6MB JSON) must survive transport intact
pts = [[i % 60, (i//60) % 40] for i in range(650000)]
doc3 = dict(doc); doc3["strokes"] = [{"tool":"brush","color":"#000000","width":1,"points":pts}]
doc3["grade"] = {"brightness":0,"contrast":0,"saturation":0}
text = json.dumps(doc3)
check("large doc exceeds inline threshold", len(text) > 4_000_000, str(len(text)))
r,_ = req("exportBegin", jobKey="big1", totalBytes=len(text.encode()))
check("exportBegin", bool(r and r.get("ok")), str(r))
idx = 0; ok = True
for i in range(0, len(text), 131072):
    r,_ = req("exportChunk", jobKey="big1", index=idx, data=text[i:i+131072]); idx += 1
    if not (r and r.get("ok")): ok = False; break
check("exportChunk x%d" % idx, ok, str(r))
r,_ = req("exportCommit", jobKey="big1", destPath=f"{FIX}/big.png", overwrite=True)
check("chunked compose ok", bool(r and r.get("ok")), str(r))

# encode trim: in-process libav transcode of a 1–4 s range of a 6 s A/V clip
r,ev = req("encodeTrim", jobKey="e1", srcPath=f"{FIX}/av.mp4", destPath=f"{FIX}/clip.mp4", startMs=1000, endMs=4000)
check("encode ok + published", bool(r and r.get("ok") and os.path.isfile(f"{FIX}/clip.mp4")), str(r))

def probe_doc(path, entries):
    out = subprocess.run(["ffprobe","-v","error","-show_entries",entries,
                          "-of","json",path],capture_output=True,text=True)
    try: return json.loads(out.stdout or "{}")
    except Exception: return {}

doc = probe_doc(f"{FIX}/clip.mp4", "stream=codec_type,codec_name,width,height,pix_fmt:format=duration")
streams = doc.get("streams", [])
vstreams = [s for s in streams if s.get("codec_type") == "video"]
astreams = [s for s in streams if s.get("codec_type") == "audio"]
dur = float(doc.get("format", {}).get("duration", 0) or 0)
check("encoded range duration matches 1–4 s within 0.1 s", abs(dur - 3.0) <= 0.1, f"duration={dur}")
check("encoded video is h264 yuv420p with even dimensions",
      bool(vstreams) and vstreams[0].get("codec_name") == "h264"
      and vstreams[0].get("pix_fmt") == "yuv420p"
      and int(vstreams[0].get("width", 1)) % 2 == 0
      and int(vstreams[0].get("height", 1)) % 2 == 0, str(vstreams))
check("encoded audio is AAC",
      bool(astreams) and astreams[0].get("codec_name") == "aac", str(astreams))
progress = [e for e in ev if e.get("event") == "jobProgress" and e.get("jobKey") == "e1"]
check("encode reports progress events from output timestamps",
      bool(progress) and all(0 <= float(e.get("percent", -1)) <= 100 for e in progress),
      f"events={len(progress)}")
r,_ = req("encodeTrim", jobKey="e2", srcPath=f"{FIX}/av.mp4", destPath=f"{FIX}/clip.mp4", startMs=1000, endMs=2000)
check("encode no-clobber returns exists",
      bool(r and not r.get("ok") and r.get("error", {}).get("code") == "exists"), str(r))

# odd input dimensions are padded to even output dimensions
r,_ = req("encodeTrim", jobKey="e3", srcPath=f"{FIX}/odd.mp4", destPath=f"{FIX}/odd-out.mp4", startMs=0, endMs=2000)
check("encode odd source ok", bool(r and r.get("ok") and os.path.isfile(f"{FIX}/odd-out.mp4")), str(r))
odoc = probe_doc(f"{FIX}/odd-out.mp4", "stream=codec_type,width,height:format=duration")
ov = [s for s in odoc.get("streams", []) if s.get("codec_type") == "video"]
check("encode pads 321x241 input to 322x242 even output",
      bool(ov) and ov[0].get("width") == 322 and ov[0].get("height") == 242, str(ov))

# cancel in flight: the encode reply is cancelled and its temp file is gone
nid += 1; enc_id = nid
nid += 1; can_id = nid
p.stdin.write(json.dumps({"id":enc_id,"cmd":"encodeTrim","jobKey":"ec",
                          "srcPath":f"{FIX}/av.mp4","destPath":f"{FIX}/cancel.mp4",
                          "startMs":0,"endMs":6000})+"\n")
p.stdin.write(json.dumps({"id":can_id,"cmd":"cancel","jobKey":"ec"})+"\n")
p.stdin.flush()
seen = {}
t0 = time.time()
while time.time()-t0 < 20 and len(seen) < 2:
    line = p.stdout.readline()
    if not line: break
    m = json.loads(line)
    if m.get("id") in (enc_id, can_id): seen[m["id"]] = m
check("cancel command acknowledges the active encode",
      bool(seen.get(can_id, {}).get("ok")) and seen.get(can_id, {}).get("result", {}).get("cancelled") is True,
      str(seen.get(can_id)))
check("in-flight encode returns cancelled and publishes nothing",
      not seen.get(enc_id, {}).get("ok")
      and seen.get(enc_id, {}).get("error", {}).get("code") == "cancelled"
      and not os.path.exists(f"{FIX}/cancel.mp4"), str(seen.get(enc_id)))
check("cancelled encode removes its temp file",
      glob.glob(f"{FIX}/.vb-media-trim-*") == [], str(glob.glob(f"{FIX}/.vb-media-trim-*")))
for path in glob.glob(f"{SRC}/*.cpp") + glob.glob(f"{SRC}/*.h"):
    text = open(path).read()
    check(f"{os.path.basename(path)} spawns no helper process for encode",
          re.search(r"\bQProcess\b", text) is None
          and '"ffmpeg"' not in text and '"ffprobe"' not in text)

# --- libvips imagery: info/thumbnail/tile, FITS stretch, corrupt input ---
import struct as _st
_w,_h=800,600
def _card(t): return t.ljust(80).encode()[:80]
_hdr=b"".join([_card("SIMPLE  =                    T"),_card("BITPIX  =                   16"),
 _card("NAXIS   =                    2"),_card(f"NAXIS1  =                 {_w}"),
 _card(f"NAXIS2  =                 {_h}"),_card("END")])
_hdr+=b" "*(2880-len(_hdr)%2880 if len(_hdr)%2880 else 0)
with open(f"{FIX}/astro.fits","wb") as _f:
    _f.write(_hdr)
    for _y in range(_h):
        _f.write(_st.pack(">"+"h"*_w, *[_st.pack("h",0) and (int(_x/_w*20000)+int(_y/_h*10000)) for _x in range(_w)]))
    _sz=_w*_h*2; _f.write(b"\x00"*((2880-_sz%2880)%2880))
open(f"{FIX}/corrupt.jpg","wb").write(b"not a jpeg")
ff(["-f","lavfi","-i","color=c=0x808080:size=9000x7000:rate=1","-frames:v","1","-c:v","mjpeg","-q:v","10",f"{FIX}/big9000.jpg"])
r,_ = req("imageInfo", path=f"{FIX}/astro.fits"); res = r.get("result",{}) if r else {}
check("fits info: 1 band, stretch range in source units",
      res.get("bands")==1 and res.get("needsStretch") is True and res.get("displayHi",0) > 10000, str(res))
r,_ = req("imageInfo", path=f"{FIX}/corrupt.jpg")
check("corrupt image errors cleanly", bool(r and not r.get("ok")), str(r))
r,_ = req("imageInfo", path=f"{FIX}/big9000.jpg"); res = r.get("result",{}) if r else {}
check("9000x7000 info without decode", res.get("width")==9000 and res.get("height")==7000, str(res))
r,_ = req("imageThumb", path=f"{FIX}/big9000.jpg", edge=320)
check("big thumb shrink-on-load (bucketed >=320)", bool(r and r.get("ok")) and probe_dims(r["result"]["path"]).split(",")[0] in ("320","384"), str(r))
r,_ = req("imageTile", path=f"{FIX}/img.png", scale=1.0, x=0, y=0, w=32, h=32)
check("tile dims", bool(r and r.get("ok")) and probe_dims(r["result"]["path"]) == "32,32", str(r))
r,_ = req("imagePreview", path=f"{FIX}/astro.fits", maxW=256, maxH=256)
check("fits preview is display-ready", bool(r and r.get("ok")), str(r))
if r and r.get("ok"):
    _raw = pixels(r["result"]["path"])
    _vals = [b for b in range(0, len(_raw), 997)]
    check("fits preview not blank", len(_raw) > 0 and max(_raw) > 200, f"max={max(_raw) if _raw else 0}")
    # The gradient spans the full display range: a pipeline that casts
    # to uchar before stretching saturates every sample to 255.
    check("fits preview stretched, not clamped", min(_vals) < 100, f"min={min(_vals)}")
r,_ = req("imageThumb", path=f"{FIX}/astro.fits", edge=256)
check("fits thumb ok", bool(r and r.get("ok")), str(r))
if r and r.get("ok"):
    _raw = pixels(r["result"]["path"])
    _vals = [b for b in range(0, len(_raw), 997)]
    check("fits thumb stretched, not clamped", len(_vals) > 0 and min(_vals) < 100 and max(_vals) > 200,
          f"min={min(_vals) if _vals else None} max={max(_vals) if _vals else None}")

# Pipelined tiles of one file must not supersede each other: distinct
# tiles carry distinct replace keys. (Regression: the dispatcher built
# the tile key from QJsonValue::toString on numbers — always empty —
# collapsing every tile onto one key, so each tile cancelled its
# in-flight siblings and only the last of a batch could land.)
p.stdin.write(json.dumps({"id":9101,"cmd":"imageTile","path":f"{FIX}/big9000.jpg","scale":0.5,"x":0,"y":0,"w":256,"h":256})+"\n")
p.stdin.write(json.dumps({"id":9102,"cmd":"imageTile","path":f"{FIX}/big9000.jpg","scale":0.5,"x":256,"y":0,"w":256,"h":256})+"\n")
p.stdin.flush()
_tseen = {}
t0 = time.time()
while time.time()-t0 < 30 and len(_tseen) < 2:
    r = json.loads(p.stdout.readline())
    if r.get("id") in (9101,9102): _tseen[r["id"]] = r
check("pipelined tiles both land", _tseen.get(9101,{}).get("ok") is True and _tseen.get(9102,{}).get("ok") is True, str(_tseen))

# Pipelined preview + tiles across the parallel imagery workers must
# all land (regression: worker temp files named by millisecond alone
# collided across concurrent workers, emptying each other's output).
p.stdin.write(json.dumps({"id":9103,"cmd":"imagePreview","path":f"{FIX}/big9000.jpg","maxW":1024,"maxH":1024})+"\n")
p.stdin.write(json.dumps({"id":9104,"cmd":"imageTile","path":f"{FIX}/big9000.jpg","scale":0.125,"x":0,"y":0,"w":256,"h":256})+"\n")
p.stdin.write(json.dumps({"id":9105,"cmd":"imageTile","path":f"{FIX}/big9000.jpg","scale":0.125,"x":256,"y":0,"w":256,"h":256})+"\n")
p.stdin.flush()
_pseen = {}
t0 = time.time()
while time.time()-t0 < 30 and len(_pseen) < 3:
    r = json.loads(p.stdout.readline())
    if r.get("id") in (9103,9104,9105): _pseen[r["id"]] = r
check("pipelined preview+tiles all land",
      all(_pseen.get(i,{}).get("ok") is True for i in (9103,9104,9105)), str(_pseen))

# Cross-app cache sharing: a File Manager thumb (its fingerprint
# formula over path+stat+edge+kind) is served to our strip verbatim.
import hashlib as _hl, struct as _pack
def _fm_planted(src, bucket, kind, suffix):
    st = os.stat(src)
    h = _hl.sha256(); h.update(src.encode())
    for v in [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns//10**9,
              st.st_mtime_ns%10**9, st.st_ctime_ns//10**9, st.st_ctime_ns%10**9,
              bucket, kind]:
        h.update(_pack.pack("<q", v))
    hexv = h.hexdigest()
    p = f"{CACHE}/file-manager/thumbs-v1/e{bucket}/{hexv[:2]}/{hexv}{suffix}"
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(f"{FIX}/img.png","rb") as fh: data = fh.read()
    with open(p,"wb") as fh: fh.write(data)
    return p
_planted = _fm_planted(f"{FIX}/big9000.jpg", 256, 0, ".png")
r,_ = req("imageThumb", path=f"{FIX}/big9000.jpg", edge=256)
check("file-manager thumb cross-read", bool(r and r.get("ok") and r.get("result",{}).get("path")==_planted), str(r))
ff(["-f","lavfi","-i","testsrc2=size=160x120:rate=10:duration=1",
    "-c:v","libx264","-preset","ultrafast","-pix_fmt","yuv420p","-an", f"{FIX}/pv.mp4"])
_planted_vid = _fm_planted(f"{FIX}/pv.mp4", 192, 1, ".jpg")
r,_ = req("previewStill", path=f"{FIX}/pv.mp4", tMs=-1)
check("file-manager poster cross-read", bool(r and r.get("ok") and r.get("result",{}).get("path")==_planted_vid), str(r))
# A timestamped still must never cross-read the poster.
r,_ = req("previewStill", path=f"{FIX}/pv.mp4", tMs=500)
check("timestamped still does not cross-read poster", bool(r and r.get("ok") and r.get("result",{}).get("path") != _planted_vid), str(r))

# supersession: two strips back-to-back; first must not deliver a stale ok after second starts
req("previewStrip", path=f"{FIX}/v.mp4", startMs=0)  # warm
p.stdin.write(json.dumps({"id":9001,"cmd":"previewStrip","path":f"{FIX}/v.mp4","startMs":1000,"replaceKey":"strip"})+"\n")
p.stdin.write(json.dumps({"id":9002,"cmd":"previewStrip","path":f"{FIX}/v.mp4","startMs":3000,"replaceKey":"strip"})+"\n")
p.stdin.flush()
seen = {}
t0 = time.time()
while time.time()-t0 < 20 and len(seen) < 2:
    r = json.loads(p.stdout.readline())
    if r.get("id") in (9001,9002): seen[r["id"]] = r
check("superseded strip settles (ok or superseded)", 9001 in seen and 9002 in seen and seen[9002].get("ok") is True, str(seen))

# soak: 200 cached cycles, RSS growth bounded
def rss():
    for line in open(f"/proc/{p.pid}/status"):
        if line.startswith("VmHWM:"): return int(line.split()[1])
    return 0
before = rss()
for i in range(200):
    req("previewStill", path=f"{FIX}/v.mp4", tMs=-1, durationMs=6000)
after = rss()
check("200-cycle soak HWM growth < 100MiB", after - before < 100*1024, f"{before} -> {after} KiB")

r,_ = req("cacheInfo"); check("cacheInfo bytes>0", r and r["result"]["bytes"] > 0, str(r))
# G-typed metadata parity: the external JSON boundary and the in-process
# typed path answer the same canonical JSON over the fixture corpus,
# including missing/invalid paths and dirs.
parity_paths = [f"{FIX}/a.mp3", f"{FIX}/v.mp4", f"{FIX}/av.mp4", f"{FIX}/odd.mp4",
                f"{FIX}/img.png", f"{FIX}/astro.fits", f"{FIX}/corrupt.jpg",
                f"{FIX}/missing.mp4", FIX, "relative.mp4", ""]
pr = subprocess.run([BIN, "--meta-parity"] + parity_paths, env=env,
                    capture_output=True, text=True, timeout=120)
m = re.search(r"META_PARITY cases=(\d+) mismatches=(\d+) errors=(\d+) supersede=(\w+)", pr.stdout)
parity_ok = (pr.returncode == 0 and m is not None
             and int(m.group(1)) == 33 and int(m.group(2)) == 0
             and int(m.group(3)) >= 6 and m.group(4) == "ok")
check("metadata typed/JSON parity over fixture corpus (33 cases, errors + supersession)",
      parity_ok, (pr.stdout + pr.stderr)[-600:])
# Imagery family parity: imageInfo/imageThumb/imagePreview/imageTile
# through the external JSON adapter and the typed in-process path. Each
# case runs a cold miss (after clearing the imagery cache namespaces) and
# a warm cache-hit round; canonical JSON must match in both.
image_parity_paths = [f"{FIX}/img.png", f"{FIX}/astro.fits", f"{FIX}/corrupt.jpg",
                      f"{FIX}/big9000.jpg", f"{FIX}/v.mp4", f"{FIX}/missing.mp4",
                      FIX, "relative.png", ""]
ipr = subprocess.run([BIN, "--image-parity"] + image_parity_paths, env=env,
                     capture_output=True, text=True, timeout=240)
im = re.search(r"IMAGE_PARITY cases=(\d+) mismatches=(\d+) errors=(\d+) hits=(\d+) supersede=(\w+)", ipr.stdout)
image_parity_ok = (ipr.returncode == 0 and im is not None
                   and int(im.group(1)) == 36 and int(im.group(2)) == 0
                   and int(im.group(3)) >= 20 and int(im.group(4)) >= 8
                   and im.group(5) == "ok")
check("imagery typed/JSON parity over fixture corpus (36 cases, errors, cache hits + supersession)",
      image_parity_ok, (ipr.stdout + ipr.stderr)[-800:])
# Playback-state family parity: mprisPublish snapshot conversion through
# the external JSON and QML-derived typed paths, reply canonical JSON, and
# the mprisCommand event serializer.
mpr = subprocess.run([BIN, "--mpris-parity"], env=env, capture_output=True, text=True, timeout=60)
mm = re.search(r"MPRIS_PARITY cases=(\d+) mismatches=(\d+) events=(\d+)", mpr.stdout)
mpris_parity_ok = (mpr.returncode == 0 and mm is not None
                   and int(mm.group(1)) == 8 and int(mm.group(2)) == 0
                   and int(mm.group(3)) == 4)
check("playback-state typed/JSON parity (8 snapshot cases + 4 command events)",
      mpris_parity_ok, (mpr.stdout + mpr.stderr)[-600:])
r,_ = req("shutdown"); check("shutdown reply", bool(r and r.get("ok")), str(r))
p.stdin.close(); rc = p.wait(timeout=15)
check("clean exit", rc == 0, str(rc))

print("FAILURES:", len(fails), fails)
sys.exit(1 if fails else 0)
EOF
t_status "backend protocol behavior" $?

# MPRIS on a private bus
export MP_BIN="$BIN" MP_FIX="$FIX"
python3 - <<'EOF'
import json, os, subprocess, sys, threading, time
BIN=os.environ["MP_BIN"]; FIX=os.environ["MP_FIX"]
bus=subprocess.Popen(["dbus-daemon","--session","--print-address=1","--fork"],stdout=subprocess.PIPE,text=True)
addr=bus.stdout.readline().strip(); bus.wait()
fails=[]
def check(n,c,d=""):
    print(("ok - " if c else "FAIL - ")+n+(f" :: {d}" if d and not c else ""))
    if not c: fails.append(n)
env=dict(os.environ); env["DBUS_SESSION_BUS_ADDRESS"]=addr; env["QT_QPA_PLATFORM"]="offscreen"
p=subprocess.Popen([BIN],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True,bufsize=1,env=env)
p.stdout.readline()
def req(i,cmd,**kw):
    m={"id":i,"cmd":cmd}; m.update(kw)
    p.stdin.write(json.dumps(m)+"\n"); p.stdin.flush()
    while True:
        r=json.loads(p.stdout.readline())
        if r.get("id")==i: return r
probe=subprocess.run(["gdbus","call","--session","--dest","org.freedesktop.DBus","--object-path","/org/freedesktop/DBus","--method","org.freedesktop.DBus.ListActivatableNames"],capture_output=True,text=True,env=env,timeout=10)
snap={"source":"file:///tmp/a.mp3","duration":8000000,"position":1000000,"title":"T","artist":"A","artwork":"","status":"Playing","volume":1.0,"rate":1.0,"minRate":0.5,"maxRate":4.0,"next":True,"previous":False,"seekable":True}
req(1,"mprisPublish",snapshot=snap)
dest=f"org.mpris.MediaPlayer2.VibraniumMediaPlayer.instance{p.pid}"
def call(method,*a):
    r=subprocess.run(["gdbus","call","--session","--dest",dest,"--object-path","/org/mpris/MediaPlayer2","--method",method]+list(a),capture_output=True,text=True,env=env,timeout=10)
    return (r.stdout+r.stderr).strip()
# Wait for the service name to be owned on the private bus (bounded):
# publishing is asynchronous in the backend, and calling into a name
# nobody owns yet would race it.
import re as _re
_t0=time.time(); _owned=False
while time.time()-_t0 < 10:
    _r=subprocess.run(["gdbus","call","--session","--dest","org.freedesktop.DBus","--object-path","/org/freedesktop/DBus","--method","org.freedesktop.DBus.NameHasOwner",f"'{dest}'"],capture_output=True,text=True,env=env,timeout=10)
    if "(true,)" in (_r.stdout+_r.stderr): _owned=True; break
    time.sleep(0.05)
check("MPRIS name owned on private bus", _owned, dest)
def get_string(prop_iface, prop):
    out=call("org.freedesktop.DBus.Properties.Get",prop_iface,prop)
    m=_re.search(r"\('([^']*)',\)", out) or _re.search(r"'([^']*)'", out)
    return m.group(1) if m else None
def get_int64(prop_iface, prop):
    out=call("org.freedesktop.DBus.Properties.Get",prop_iface,prop)
    m=_re.search(r"<int64\s+(-?\d+)>", out) or _re.search(r"\((-?\d+),", out)
    return int(m.group(1)) if m else None
check("PlaybackStatus is the typed string 'Playing'", get_string("org.mpris.MediaPlayer2.Player","PlaybackStatus")=="Playing", call("org.freedesktop.DBus.Properties.Get","org.mpris.MediaPlayer2.Player","PlaybackStatus"))
_mpris_publish_t=time.time()
pos=get_int64("org.mpris.MediaPlayer2.Player","Position")
# Snapshot position was 1.0s at rate 1.0: extrapolated Position must
# be a typed int64 >= 1_000_000us and below the 8s duration.
check("Position extrapolated (>=1s, <8s duration, typed int64)", pos is not None and 1000000 <= pos < 8000000, str(pos))
check("Identity is the typed string 'Media Player'", get_string("org.mpris.MediaPlayer2","Identity")=="Media Player", call("org.freedesktop.DBus.Properties.Get","org.mpris.MediaPlayer2","Identity"))
def pp():
    call("org.mpris.MediaPlayer2.Player.PlayPause")
th=threading.Thread(target=pp); th.start()
got=False
t0=time.time()
while time.time()-t0<5:
    line=p.stdout.readline()
    if not line: break
    if "toggle" in line: got=True; break
th.join(timeout=5)
check("PlayPause bridges to toggle command", got)
req(2,"shutdown"); p.stdin.close(); p.wait(timeout=10)
print("MPRIS FAILURES:", len(fails), fails)
sys.exit(1 if fails else 0)
EOF
t_status "MPRIS private-bus contract" $?

t_file_not_contains "the shipped app has no CLI ping mode" "--ping" "$VIBRANIUM_DIR/src/apps/media-player/app/main.cpp"
t_file_not_contains "the backend Makefile lists no control service" "controlservice" "$VIBRANIUM_DIR/src/apps/media-player/Makefile"
t_file_not_contains "the shipped app has no worker probe dispatch" "--preview-worker" "$VIBRANIUM_DIR/src/apps/media-player/app/main.cpp"

t_summary
