#!/usr/bin/env python3
"""Media Player benchmark harness (Phase 0 baselines + phase acceptance).

Generates deterministic fixtures (or reuses a cache dir via MP_BENCH_DIR),
measures the *current* CLI pipelines exactly as VideoPreviewQueue.qml /
VideoPlayback.qml spell them, and — when a vb-media-player binary is given
(--backend PATH) — the same operations IPC-inclusively over JSON Lines.
Reports p50/p95/p99/max. Tree RSS is sampled from /proc every 5 ms.

Usage:
  media-player-bench.py [--backend native/apps/media-player/build/bin/vb-media-player]
                        [--quick]   # fewer reps, smaller fixtures
Env: MP_BENCH_DIR  fixture/cache dir (default /tmp/mp-bench)
"""
import argparse, json, os, signal, statistics, subprocess, sys, threading, time

def pct(xs, p):
    if not xs: return 0.0
    s = sorted(xs); k = min(len(s)-1, max(0, int(round(p/100*(len(s)-1)))))
    return s[k]

def report(name, ms, kib=None):
    line = (f"{name}: p50={pct(ms,50):.1f}ms p95={pct(ms,95):.1f}ms "
            f"p99={pct(ms,99):.1f}ms max={max(ms):.1f}ms n={len(ms)}")
    if kib: line += f" peakRSS~{int(statistics.median(kib))}MiB"
    print(line, flush=True)

def tree_pids(root):
    pp = {}
    for d in os.listdir("/proc"):
        if d.isdigit():
            try:
                rest = open(f"/proc/{d}/stat").read().rsplit(") ", 1)[1].split()
                pp[int(d)] = int(rest[1])
            except Exception: pass
    kids = {root}
    changed = True
    while changed:
        changed = False
        for pid, par in pp.items():
            if par in kids and pid not in kids: kids.add(pid); changed = True
    return kids

def rss_kb(pids):
    tot = 0
    for pid in pids:
        try:
            for line in open(f"/proc/{pid}/status"):
                if line.startswith("VmRSS:"): tot += int(line.split()[1]); break
        except Exception: pass
    return tot

def run_cli_once(cmd, timeout=60):
    t0 = time.perf_counter()
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         start_new_session=True)
    peak = 0; chunks = []
    def drain():
        while True:
            b = p.stdout.read(65536)
            if not b: break
            chunks.append(b)
    th = threading.Thread(target=drain, daemon=True); th.start()
    while p.poll() is None:
        r = rss_kb(tree_pids(p.pid))
        peak = max(peak, r)
        if time.perf_counter()-t0 > timeout:
            try: os.killpg(p.pid, signal.SIGKILL)
            except Exception: pass
            break
        time.sleep(0.005)
    try: p.wait(timeout=5)
    except Exception: pass
    th.join(timeout=2)
    return (time.perf_counter()-t0)*1000, peak//1024, len(b"".join(chunks))

def bench_cli(name, cmd, reps):
    ms, kib = [], []
    for _ in range(reps):
        d, r, _ = run_cli_once(cmd); ms.append(d); kib.append(r)
    report(name, ms, kib)

def ensure_fixtures(d, quick=False):
    os.makedirs(d, exist_ok=True)
    def have(f): return os.path.exists(os.path.join(d, f))
    def ff(args):
        subprocess.run(["ffmpeg","-nostdin","-loglevel","error","-y"]+args,
                       check=True, timeout=600)
    if not have("vid720.mp4"):
        ff(["-f","lavfi","-i","testsrc2=size=1280x720:rate=30:duration=12",
            "-c:v","libx264","-preset","ultrafast","-crf","23","-g","60",
            "-pix_fmt","yuv420p","-an",f"{d}/vid720.mp4"])
    if not quick and not have("vid1080gop250.mp4"):
        ff(["-f","lavfi","-i","testsrc2=size=1920x1080:rate=30:duration=30",
            "-c:v","libx264","-preset","ultrafast","-crf","23","-g","250",
            "-keyint_min","250","-pix_fmt","yuv420p","-an",f"{d}/vid1080gop250.mp4"])
    if not have("audio.mp3"):
        ff(["-f","lavfi","-i","sine=frequency=440:duration=8",
            "-f","lavfi","-i","color=c=0x3366cc:size=600x600:rate=1:duration=8",
            "-map","0:a","-map","1:v","-c:a","libmp3lame","-b:a","128k",
            "-c:v","mjpeg","-q:v","6","-id3v2_version","3",
            "-metadata","title=Bench Tone","-metadata","artist=Bench Artist",
            "-metadata","lyrics=[00:01.00]hello bench",
            "-disposition:v","attached_pic",f"{d}/audio.mp3"])
    if not have("img24.jpg"):
        subprocess.run(["magick","-size","6000x4000","plasma:fractal",
                        "-quality","88",f"{d}/img24.jpg"], check=True, timeout=300)

def wrap(script, *args):
    return ["nice","-n","10","timeout","--kill-after=1s","15s","bash","-o","pipefail",
            "-c",script,"x"]+list(args)

POSTER='(command -v ffmpegthumbnailer >/dev/null && ffmpegthumbnailer -i "$1" -o - -c jpeg -s 192 -t 10% -q 6 || ffmpeg -nostdin -loglevel error -filter_threads 1 -threads 2 -i "$1" -map 0:v:0 -frames:v 1 -vf scale=192:192:force_original_aspect_ratio=decrease -c:v mjpeg -threads 1 -q:v 5 -f image2pipe -) | base64 -w0'
STRIP = ('ffmpeg -nostdin -loglevel error -filter_threads 1 -threads 4 -an -sn -dn -ss "$2" -t "$3" -i "$1" '
         '-map 0:V:0 -vf "fps=1,scale=112:64:force_original_aspect_ratio=decrease,'
         'pad=112:64:(ow-iw)/2:(oh-ih)/2,tpad=stop_mode=clone:stop=4,tile=4x1" '
         '-frames:v 1 -c:v mjpeg -threads 1 -q:v 8 -f image2pipe - | base64 -w0')

class Backend:
    def __init__(self, binary):
        env = dict(os.environ); env.setdefault("QT_QPA_PLATFORM", "offscreen")
        self.p = subprocess.Popen([binary, "--control"], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  text=True, bufsize=1, env=env, start_new_session=True)
        self.next_id = 1
        self.ready_line = self.p.stdout.readline()
    def close(self):
        try:
            self.request("shutdown", {})
        except Exception: pass
        try: self.p.stdin.close()
        except Exception: pass
        try: self.p.wait(timeout=10)
        except Exception:
            try: os.killpg(self.p.pid, signal.SIGKILL)
            except Exception: pass
    def request(self, cmd, args=None, timeout_ms=60000):
        rid = self.next_id; self.next_id += 1
        msg = {"id": rid, "cmd": cmd, "interactive": True}
        if args: msg.update(args)
        t0 = time.perf_counter()
        self.p.stdin.write(json.dumps(msg)+"\n"); self.p.stdin.flush()
        deadline = t0 + timeout_ms/1000
        events = []
        while time.perf_counter() < deadline:
            line = self.p.stdout.readline()
            if not line: break
            m = json.loads(line)
            if m.get("id") == rid:
                return (time.perf_counter()-t0)*1000, m, events
            events.append(m)
        raise TimeoutError(cmd)

def bench_backend(name, backend, cmd, args, reps, fluid=None):
    ms = []
    for i in range(reps):
        a = dict(args) if not callable(args) else args(i)
        dt, reply, _ = backend.request(cmd, a)
        ms.append(dt)
        if not reply.get("ok"):
            print(f"{name}: ERROR {reply.get('error')}"); return
    report(name, ms)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--backend", default="")
    ap.add_argument("--quick", action="store_true")
    args = ap.parse_args()
    d = os.environ.get("MP_BENCH_DIR", "/tmp/mp-bench")
    ensure_fixtures(d, args.quick)
    reps = 3 if args.quick else 7
    v720, v1080, aud, img = (f"{d}/vid720.mp4", f"{d}/vid1080gop250.mp4",
                             f"{d}/audio.mp3", f"{d}/img24.jpg")
    # --- current CLI baselines (the operations being replaced) ---
    bench_cli("cli-poster-720p", wrap(POSTER, v720), reps)
    bench_cli("cli-strip-720p@4s", wrap(STRIP, v720, "4", "4"), reps)
    if not args.quick:
        bench_cli("cli-strip-1080gop250@16s", wrap(STRIP, v1080, "16", "4"), 5)
    bench_cli("cli-ffprobe-fps", ["timeout","8s","ffprobe","-v","error","-select_streams","v:0",
                "-show_entries","stream=avg_frame_rate","-of","default=nw=1:nk=1",v720], reps)
    bench_cli("cli-mediainfo-full", ["setsid","timeout","15s","mediainfo","--Full",
                "--Output=JSON","--",v720], reps)
    bench_cli("cli-artwork-ffmpeg", ["ffmpeg","-nostdin","-loglevel","error","-y","-i",aud,
                "-map","0:v:0","-frames:v","1","-vf","scale=768:768:force_original_aspect_ratio=decrease",
                "-c:v","mjpeg","-q:v","4","-an","-sn","-dn",f"{d}/art.jpg"], reps)
    # --- backend, IPC-inclusive, when given ---
    if args.backend:
        b = Backend(args.backend)
        try:
            print("backend ready:", b.ready_line.strip()[:160], flush=True)
            bench_backend("be-probe-720p", b, "probe", {"path": v720}, reps)
            bench_backend("be-probe-audio", b, "probe", {"path": aud}, reps)
            bench_backend("be-probeFull-720p", b, "probeFull", {"path": v720}, 5)
            bench_backend("be-artwork", b, "artwork", {"path": aud}, reps)
            bench_backend("be-poster-720p", b, "previewStill", {"path": v720, "tMs": -1}, reps)
            bench_backend("be-strip-720p@4s", b, "previewStrip", {"path": v720, "startMs": 4000}, reps)
            bench_backend("be-overview-720p", b, "previewOverview", {"path": v720, "durationMs": 12000}, 5)
            if not args.quick:
                bench_backend("be-strip-1080gop250@16s", b, "previewStrip",
                              {"path": v1080, "startMs": 16000}, 5)
                bench_backend("be-strip-hover-seq", b, "previewStrip",
                              lambda i: {"path": v1080, "startMs": (i % 6) * 1000}, 0) if False else None
            # hover pattern: advancing starts exercise single-context reuse
            ms = []
            for i in range(8):
                dt, r, _ = b.request("previewStrip", {"path": v720, "startMs": i*1000})
                ms.append(dt)
            report("be-strip-hover-advance-720p", ms)
        finally:
            b.close()
    print("BENCH-DONE")

if __name__ == "__main__":
    main()
