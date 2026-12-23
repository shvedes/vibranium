#!/usr/bin/env python3
"""Opt-in live acceptance for the anonymous InnerTube playback profile.

This is HANDOFF 's live procedure: a private PipeWire graph, one
live search, playback of the first result, sink-monitor capture and
control-path checks. It is never part of the default/offline suites:
it refuses to run unless VB_YT_LIVE_ACCEPT=1 is set in the environment
(the Makefile `live-acceptance` target enforces the same guard).

Everything runs in fresh private directories with a private D-Bus
session; PipeWire / WirePlumber / D-Bus / pw-cat are stopped only via
the Popen handles (or the printed D-Bus pid) created here. Exit codes:
0 = LIVE-ACCEPTANCE PASS, 1 = BACKEND-REGRESSION, 2 = refused,
3 = PROVIDER-COMPAT. Media URLs, visitor ids and signed URLs are never
printed; only whitelisted fields (capabilities, track id/title, typed
error codes, numeric audio statistics) reach the log.
"""
import array
import json
import math
import os
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import wave

EXIT_OK = 0
EXIT_BACKEND = 1
EXIT_REFUSED = 2
EXIT_PROVIDER = 3

SEARCH_QUERY = "lofi beats to relax"
SINK_NAME = "yt-live-sink"
CAPTURE_SECONDS = 6.0
SILENCE_PEAK_FLOOR = 1000
SILENCE_RMS_FLOOR = 100.0

_BAD_NEEDLE = "google" + "video"

PROVIDER_CODES = {
    "network-unavailable", "dns-failure", "tls-failure", "timeout",
    "rate-limited", "provider-unavailable", "provider-access-denied",
    "content-unavailable", "provider-request-rejected",
    "provider-response-incompatible", "response-too-large",
    "playback-unsupported", "age-restricted", "authentication-required",
    "provider-verification-required", "region-restricted",
    "content-confirmation-required", "provider-integration-unsupported",
    "unsupported-media-representation", "source-expired",
}

last_capabilities = {}


class BackendRegression(Exception):
    pass


class ProviderCompat(Exception):
    def __init__(self, code, context):
        super().__init__(f"{context}: {code}")
        self.code = code
        self.context = context


def sanitize(text):
    text = str(text).replace("\t", " ").replace("\n", " ").replace("\r", " ")
    return re.sub(_BAD_NEEDLE, "[media-host-redacted]", text, flags=re.IGNORECASE)


def log(line=""):
    out = sanitize(line)
    assert _BAD_NEEDLE not in out.lower()
    print(out, flush=True)


def caps_line(caps):
    if not caps:
        return "capabilities: <none recorded>"
    keys = ("providerMode", "account", "anonymousBrowse", "anonymousSearch",
            "anonymousPlayback", "playback", "seeking",
            "backgroundPlayback", "qualitySelection")
    parts = [f"capabilities:"]
    for key in keys:
        if key in caps:
            parts.append(f"{key}={caps[key]}")
    if caps.get("playbackReason"):
        parts.append(f"playbackReason={caps['playbackReason']}")
    return " ".join(parts)


def record_caps(caps):
    global last_capabilities
    if isinstance(caps, dict) and caps:
        last_capabilities = caps
    return last_capabilities


def classify_code(code, context):
    if code in PROVIDER_CODES:
        raise ProviderCompat(code, context)
    raise BackendRegression(f"{context}: typed errorCode={code or '<none>'} "
                            "(not a provider refusal)")


def track_id_of(snap):
    track = snap.get("track") if isinstance(snap, dict) else None
    if isinstance(track, dict):
        return track.get("id") or "<none>"
    return "<none>"


def stop_process(proc, timeout=5):
    if proc is None:
        return True
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=timeout)
    except Exception:
        # Teardown never raises; the poll below reports whether it is gone.
        pass
    try:
        return proc.poll() is not None
    except Exception:
        return True


class SockClient:
    """JSON-lines socket client (same shape as the static-suite driver)."""

    def __init__(self, path, timeout=10):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(timeout)
        deadline = time.time() + timeout
        while True:
            try:
                self.sock.connect(path)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if time.time() > deadline:
                    raise
                time.sleep(0.1)
        self.events = []
        self.replies = {}
        self.lock = threading.Lock()
        self.next_id = 100
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()
        self.hello = None
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self.lock:
                for e in self.events:
                    if e.get("event") == "ready":
                        self.hello = e
                        return
            time.sleep(0.02)
        raise BackendRegression("no socket handshake from backend")

    def _read(self):
        buf = b""
        try:
            while True:
                try:
                    chunk = self.sock.recv(65536)
                except socket.timeout:
                    continue
                if not chunk:
                    break
                buf += chunk
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    if not line.strip():
                        continue
                    try:
                        msg = json.loads(line)
                    except Exception:
                        continue
                    with self.lock:
                        self.events.append(msg)
                        if "id" in msg:
                            self.replies[msg["id"]] = msg
        except Exception:
            # A dead socket ends the reader; waiters fail on their own timeout.
            pass

    def send(self, cmd, **args):
        rid = self.next_id
        self.next_id += 1
        self.sock.sendall((json.dumps({"id": rid, "cmd": cmd, **args}) + "\n").encode())
        return rid

    def request(self, cmd, timeout=15, **args):
        return self.reply(self.send(cmd, **args), timeout, cmd)

    def reply(self, rid, timeout=15, cmd="reply"):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            with self.lock:
                if rid in self.replies:
                    return self.replies.pop(rid)
            time.sleep(0.02)
        raise TimeoutError(cmd)

    def fresh(self):
        r = self.request("snapshot", timeout=5)
        snap = (r.get("result") or {}).get("snapshot") or {}
        if not r.get("ok") or not snap:
            code = ((r.get("error") or {}).get("code") or "")
            raise BackendRegression(f"snapshot command failed code={code or '<none>'}")
        record_caps(snap.get("capabilities"))
        return snap

    def wait_for(self, pred, timeout, what):
        deadline = time.time() + timeout
        last = {}
        while time.time() < deadline:
            snap = self.fresh()
            last = snap
            if pred(snap):
                return snap
            code = snap.get("errorCode") or ""
            if snap.get("state") == "error":
                classify_code(code, what)
            time.sleep(0.2)
        raise BackendRegression(
            f"{what}: timed out after {timeout}s state={last.get('state')} "
            f"outputState={last.get('outputState')} track={track_id_of(last)}")

    def peer_pid(self):
        try:
            pid, uid, _ = struct.unpack(
                "3i", self.sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
            if pid > 1 and uid == os.getuid():
                return pid
        except Exception:
            # No usable peer credentials: the caller gets None.
            pass
        return None

    def close(self):
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            # The backend may already have closed its end.
            pass
        try:
            self.sock.close()
        except OSError:
            # Best effort: the descriptor is released either way.
            pass
        self.thread.join(timeout=1)


def check_tools_and_backend():
    backend_env = os.environ.get("VB_YT_MUSIC_BACKEND", "").strip()
    script_dir = os.path.dirname(os.path.abspath(__file__))
    default_backend = os.path.join(os.path.dirname(script_dir),
                                   "build", "bin", "vb-app-yt-music")
    backend = os.path.expanduser(backend_env) if backend_env else default_backend
    if not os.path.isabs(backend):
        backend = os.path.abspath(backend)
    needed = ["pipewire", "wireplumber", "pw-cli", "pw-dump",
              "pw-metadata", "pw-cat", "dbus-daemon"]
    missing = [n for n in needed if not shutil.which(n)]
    if missing:
        raise BackendRegression("missing tools: " + ",".join(missing))
    if not (os.path.isfile(backend) and os.access(backend, os.X_OK)):
        raise BackendRegression(f"backend not found/executable: {backend}")
    return backend


def find_sink(env):
    try:
        out = subprocess.check_output(["pw-dump"], env=env, timeout=15, text=True)
        nodes = json.loads(out)
    except Exception as ex:
        raise BackendRegression(f"pw-dump failed: {type(ex).__name__}")
    devices = [n for n in nodes if n.get("type") == "PipeWire:Interface:Device"]
    if devices:
        raise BackendRegression(
            f"private graph exposes {len(devices)} hardware device(s); refusing")
    for node in nodes:
        if node.get("type") != "PipeWire:Interface:Node":
            continue
        props = (node.get("info") or {}).get("props") or {}
        if props.get("node.name") == SINK_NAME:
            serial = props.get("object.serial")
            node_id = node.get("id")
            target = serial if serial is not None else node_id
            if target is None:
                continue
            return target, node_id
    raise BackendRegression("virtual sink not found in private graph")


def analyze_capture(path):
    samples = array.array("h")
    try:
        with wave.open(path, "rb") as wf:
            channels = wf.getnchannels()
            rate = wf.getframerate()
            width = wf.getsampwidth()
            raw = wf.readframes(wf.getnframes())
        if width != 2:
            raise BackendRegression(f"capture sample width={width} (expected s16)")
        samples.frombytes(raw)
    except (wave.Error, EOFError):
        with open(path, "rb") as fh:
            samples.frombytes(fh.read())
        channels, rate = 2, 48000
    if sys.byteorder == "big" and samples:
        samples.byteswap()
    if not samples or not rate or not channels:
        raise BackendRegression("capture is empty")
    frames = len(samples) // channels
    duration = frames / rate
    peak = 0
    total = 0
    for value in samples:
        av = -value if value < 0 else value
        if av > peak:
            peak = av
        total += value * value
    rms = math.sqrt(total / len(samples))
    mono = []
    for i in range(0, frames * channels, channels):
        mono.append(sum(samples[i:i + channels]) / channels)
    crossings = 0
    prev_sign = 0
    for value in mono:
        sign = 1 if value > 0 else (-1 if value < 0 else 0)
        if sign:
            if prev_sign and sign != prev_sign:
                crossings += 1
            prev_sign = sign
    freq = crossings / (2.0 * duration) if duration > 0 else 0.0
    return {"duration": duration, "peak": peak, "rms": rms, "freq": freq,
            "rate": rate, "channels": channels}


def main(argv):
    if os.environ.get("VB_YT_LIVE_ACCEPT") != "1":
        msg = ("refusing: VB_YT_LIVE_ACCEPT=1 is not set "
               "(live network + private PipeWire graph; never in default suites)")
        print(msg, file=sys.stderr, flush=True)
        print(msg, flush=True)
        return EXIT_REFUSED
    unknown = [a for a in argv[1:] if a != "--keep"]
    if unknown:
        log("usage: VB_YT_LIVE_ACCEPT=1 python3 tests/live_acceptance.py [--keep]")
        return EXIT_REFUSED
    keep = os.environ.get("VB_YT_LIVE_KEEP") == "1" or "--keep" in argv

    root = ""
    procs = []
    pwcat_proc = None
    client = None
    backend_pid = None
    shutdown_done = False

    def cleanup():
        nonlocal pwcat_proc, shutdown_done
        ok = True
        if client is not None and not shutdown_done:
            try:
                client.request("shutdown", timeout=5)
                shutdown_done = True
            except Exception as ex:
                log(f"cleanup: socket shutdown failed ({type(ex).__name__})")
                ok = False
        if client is not None:
            try:
                client.close()
            except Exception:
                # Keep going so the processes below are still stopped.
                pass
        if pwcat_proc is not None:
            if not stop_process(pwcat_proc):
                ok = False
            pwcat_proc = None
        if backend_pid:
            deadline = time.time() + 3
            while time.time() < deadline:
                try:
                    os.kill(backend_pid, 0)
                except ProcessLookupError:
                    break
                except PermissionError:
                    break
                time.sleep(0.1)
            else:
                # Only the peercred-verified pid of our private socket.
                try:
                    os.kill(backend_pid, signal.SIGTERM)
                    time.sleep(0.5)
                except OSError:
                    # It exited between the last check and the signal.
                    pass
        for proc in reversed(procs):
            if not stop_process(proc):
                ok = False
        if root:
            if keep:
                log(f"keeping private root: {root}")
            else:
                shutil.rmtree(root, ignore_errors=True)
        return ok

    try:
        backend = check_tools_and_backend()
        root = tempfile.mkdtemp(prefix="vb-yt-live-")
        runtime = os.path.join(root, "runtime")
        home = os.path.join(root, "home")
        state_dir = os.path.join(root, "state")
        cache_dir = os.path.join(root, "cache")
        wp_state = os.path.join(root, "wpstate")
        tmp_dir = os.path.join(root, "tmp")
        for path in (runtime, home, state_dir, cache_dir, wp_state, tmp_dir):
            os.makedirs(path, mode=0o700, exist_ok=True)
        os.chmod(root, 0o700)

        bus_addr = f"unix:path={os.path.join(runtime, 'bus.sock')}"
        env = {k: os.environ[k] for k in ("PATH", "LANG", "LC_ALL") if k in os.environ}
        env.setdefault("PATH", os.defpath)
        env.update({
            "HOME": home,
            "XDG_RUNTIME_DIR": runtime,
            "PIPEWIRE_RUNTIME_DIR": runtime,
            "PULSE_RUNTIME_PATH": runtime,
            "TMPDIR": tmp_dir,
            "XDG_CONFIG_HOME": os.path.join(home, ".config"),
            "XDG_CACHE_HOME": os.path.join(home, ".cache"),
            "XDG_STATE_HOME": os.path.join(home, ".local", "state"),
            "XDG_DATA_HOME": os.path.join(home, ".local", "share"),
            "PIPEWIRE_REMOTE": "pipewire-0",
            "PULSE_SERVER": f"unix:{runtime}/no-pulse",
            "DBUS_SESSION_BUS_ADDRESS": bus_addr,
            "VB_YT_MUSIC_PROVIDER": "innertube",
            "VB_YT_MUSIC_AUDIO": "pipewire",
            "VB_YT_MUSIC_NO_TRAY": "1",
        })
        # Allowlist env: no fixture dir/base, no player-client override
        # can leak in from the outer environment and fake a live pass.
        log(f"backend={backend}")
        log(f"private-root={root}")
        log("provider=innertube audio=pipewire (live InnerTube path only)")

        wp_config_dir = os.path.join(home, ".config", "wireplumber",
                                     "wireplumber.conf.d")
        os.makedirs(wp_config_dir, exist_ok=True)
        with open(os.path.join(wp_config_dir, "90-private-graph.conf"),
                  "w", encoding="utf-8") as conf:
            conf.write("""wireplumber.profiles = {
  main = {
    hardware.audio = disabled
    hardware.bluetooth = disabled
    hardware.video-capture = disabled
    monitor.alsa = disabled
    monitor.alsa-midi = disabled
    monitor.bluez = disabled
    monitor.v4l2 = disabled
    monitor.libcamera = disabled
  }
}
""")

        dbus_proc = subprocess.Popen(
            ["dbus-daemon", "--session", "--nofork",
             f"--address={bus_addr}", "--print-pid"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, bufsize=1)
        procs.append(dbus_proc)
        ready, _, _ = select.select([dbus_proc.stdout], [], [], 5)
        if not ready:
            raise BackendRegression("dbus-daemon did not print its pid")
        line = dbus_proc.stdout.readline().strip()
        try:
            dbus_pid = int(line.split()[0])
        except Exception:
            raise BackendRegression("dbus-daemon --print-pid gave no pid")
        log(f"dbus pid (from --print-pid)={dbus_pid}")
        deadline = time.time() + 5
        while time.time() < deadline and not os.path.exists(os.path.join(runtime, "bus.sock")):
            time.sleep(0.05)
        if not os.path.exists(os.path.join(runtime, "bus.sock")):
            raise BackendRegression("private D-Bus socket did not appear")

        pw_proc = subprocess.Popen(["pipewire"], env=env,
                                   stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL)
        procs.append(pw_proc)
        wp_proc = subprocess.Popen(
            ["wireplumber"], env={**env, "WP_STATE_DIR": wp_state},
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        procs.append(wp_proc)
        time.sleep(2.5)
        for name, proc in (("dbus", dbus_proc), ("pipewire", pw_proc),
                           ("wireplumber", wp_proc)):
            if proc.poll() is not None:
                raise BackendRegression(f"private graph process {name} exited rc={proc.poll()}")

        sink_arg = ('{ factory.name="support.null-audio-sink" '
                    f'node.name={SINK_NAME} media.class=Audio/Sink '
                    'object.linger=true audio.position=[ FL FR ] }')
        r = subprocess.run(["pw-cli", "create-node", "adapter", sink_arg],
                           env=env, capture_output=True, text=True, timeout=15)
        if r.returncode != 0:
            raise BackendRegression(f"pw-cli sink creation failed rc={r.returncode}")
        time.sleep(1.0)
        subprocess.run(["pw-metadata", "0", "default.audio.sink", SINK_NAME],
                       env=env, capture_output=True, timeout=10)
        subprocess.run(["pw-metadata", "0", "default.configured.audio.sink", SINK_NAME],
                       env=env, capture_output=True, timeout=10)
        time.sleep(1.0)
        sink_target, sink_node_id = find_sink(env)
        log(f"virtual sink pinned before backend start sink-node-id={sink_target} "
            f"(pw-dump id={sink_node_id})")

        r = subprocess.run([backend, "--daemonize", "--state-dir", state_dir,
                            "--cache-dir", cache_dir],
                           env=env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=20)
        if r.returncode != 0:
            raise BackendRegression(f"backend --daemonize launcher rc={r.returncode}")
        sock_path = os.path.join(runtime, "vibranium", "yt-music.sock")
        deadline = time.time() + 8
        while time.time() < deadline and not os.path.exists(sock_path):
            time.sleep(0.05)
        if not os.path.exists(sock_path):
            raise BackendRegression("backend socket did not appear")
        client = SockClient(sock_path)
        backend_pid = client.peer_pid()
        log(f"backend connected peerPid={backend_pid}")
        r = client.request("clientAttached", timeout=5)
        if not r.get("ok"):
            raise BackendRegression("clientAttached refused")

        diag_reply = client.request("diagnostics", timeout=10)
        diag = ((diag_reply.get("result") or {}).get("diagnostics")
                or diag_reply.get("result") or {})
        caps = record_caps(diag.get("capabilities")
                           or (client.hello.get("snapshot") or {}).get("capabilities"))
        log(caps_line(caps))
        if caps.get("providerMode") != "innertube":
            raise BackendRegression(
                f"providerMode={caps.get('providerMode')} (expected innertube; "
                "refusing to report fixture playback as live)")
        if caps.get("anonymousPlayback") is not True:
            raise BackendRegression(
                f"anonymousPlayback={caps.get('anonymousPlayback')} (expected True)")

        search = client.request("browse", kind="search", query=SEARCH_QUERY, timeout=45)
        if not search.get("ok"):
            code = ((search.get("error") or {}).get("code") or "")
            classify_code(code, f"search {SEARCH_QUERY!r}")
        page = search.get("result") or {}
        items = []
        for section in page.get("sections") or []:
            for item in section.get("items") or []:
                items.append(item)
        tracks = [it for it in items
                  if isinstance(it, dict) and it.get("id") and it.get("title")
                  and (it.get("kind") in (None, "track"))
                  and it.get("playable") is not False]
        if not tracks:
            raise ProviderCompat("no-tracks-in-search-response",
                                 f"search {SEARCH_QUERY!r} returned no playable track")
        top = tracks[0]
        log(f"search top id={top.get('id')} title={str(top.get('title'))[:120]}")

        r = client.request("setVolume", value=0.8, timeout=5)
        if not r.get("ok"):
            raise BackendRegression("setVolume refused")

        r = client.request("playTracks", tracks=[top], startIndex=0, timeout=15)
        if not r.get("ok"):
            code = ((r.get("error") or {}).get("code") or "")
            classify_code(code, "play first search track")

        def is_playing(snap, track_id):
            return (snap.get("state") == "playing"
                    and snap.get("outputState") == "ok"
                    and snap.get("audioBackend") == "pipewire"
                    and track_id_of(snap) == track_id)

        snap = client.wait_for(
            lambda s: is_playing(s, top.get("id")), 45,
            "play first search track")
        log(f"playing track={track_id_of(snap)} state=playing outputState=ok")

        snap_before = client.fresh()
        pos_before = snap_before.get("positionSec", 0) or 0
        capture_path = os.path.join(root, "capture.wav")
        pwcat_proc = subprocess.Popen(
            ["pw-cat", "--record", "--target", str(sink_target),
             "--rate", "48000", "--channels", "2", "--format", "s16",
             "-P", "{ stream.capture.sink = true }", capture_path],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        capture_start = time.monotonic()
        poll_deadline = time.monotonic() + 3
        seen_recorder = False
        while time.monotonic() < poll_deadline and not seen_recorder:
            if pwcat_proc.poll() is not None:
                raise BackendRegression(f"pw-cat exited early rc={pwcat_proc.poll()}")
            try:
                out = subprocess.check_output(["pw-dump"], env=env, timeout=5, text=True)
                for node in json.loads(out):
                    props = (node.get("info") or {}).get("props") or {}
                    if "pw-cat" in str(props.get("application.name", "")):
                        seen_recorder = True
                        break
            except Exception:
                # A failed or partial dump is retried until poll_deadline.
                pass
            if not seen_recorder:
                time.sleep(0.05)
        log(f"pw-cat recorder seen={seen_recorder}")
        remaining = CAPTURE_SECONDS - (time.monotonic() - capture_start)
        if remaining > 0:
            time.sleep(remaining)
        if pwcat_proc.poll() is not None and pwcat_proc.returncode not in (0, None):
            raise BackendRegression(f"pw-cat exited rc={pwcat_proc.returncode}")
        if pwcat_proc.poll() is None:
            pwcat_proc.send_signal(signal.SIGINT)
            try:
                pwcat_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pwcat_proc.terminate()
                pwcat_proc.wait(timeout=5)
        pwcat_proc = None
        snap_after = client.fresh()
        pos_after = snap_after.get("positionSec", 0) or 0
        stats = analyze_capture(capture_path)
        log(f"capture duration={stats['duration']:.2f}s rate={stats['rate']} "
            f"channels={stats['channels']} peak={stats['peak']} rms={stats['rms']:.1f} "
            f"dominantHzByZeroCrossings={stats['freq']:.1f}")
        if 300 <= stats["freq"] <= 500:
            log("dominant frequency in 300-500Hz reference band")
        else:
            log("dominant frequency outside 300-500Hz reference band; "
                "track-dependent, reported without hard-failing exact pitch")
        if stats["duration"] <= 2.0:
            raise BackendRegression(f"capture duration={stats['duration']:.2f}s (expected >2s)")
        if stats["peak"] <= SILENCE_PEAK_FLOOR or stats["rms"] <= SILENCE_RMS_FLOOR:
            raise BackendRegression(
                f"capture near silence peak={stats['peak']} rms={stats['rms']:.1f}")
        advanced = pos_after - pos_before
        log(f"position during capture {pos_before:.2f}->{pos_after:.2f} advanced={advanced:.2f}s")
        if advanced <= 3.0:
            raise BackendRegression(f"position advanced only {advanced:.2f}s during capture")

        client.request("pause", timeout=5)
        client.wait_for(lambda s: s.get("state") == "paused", 10, "pause")
        p1 = client.fresh().get("positionSec", 0) or 0
        time.sleep(1.2)
        p2 = client.fresh().get("positionSec", 0) or 0
        log(f"pause freeze {p1:.2f}->{p2:.2f}")
        if abs(p2 - p1) > 0.15:
            raise BackendRegression(f"pause did not freeze position {p1}->{p2}")

        duration_sec = client.fresh().get("durationSec", 0) or 0
        seek_target = p2 + 2.0
        if duration_sec and seek_target >= duration_sec - 1.0:
            raise BackendRegression(
                f"track too short for +2s seek test duration={duration_sec} pos={p2}")
        r = client.request("seek", positionSec=seek_target, timeout=10)
        if not r.get("ok"):
            code = ((r.get("error") or {}).get("code") or "")
            raise BackendRegression(f"seek +2s refused code={code or '<none>'}")
        client.request("play", timeout=5)
        snap_seek = client.wait_for(
            lambda s: s.get("state") == "playing" and s.get("outputState") == "ok"
            and (s.get("positionSec", 0) or 0) > p2 + 1.5,
            15, "seek +2s advances")
        log(f"seek advanced preSeekPos={p2:.2f} target={seek_target:.2f} "
            f"nowPos={snap_seek.get('positionSec')}")

        snap_pre = client.fresh()
        prev_entry = snap_pre.get("entryId")
        prev_queue_len = snap_pre.get("queueLength", 0) or 0
        candidate = top
        for item in tracks[1:]:
            if item.get("id") != top.get("id"):
                candidate = item
                break
        r = client.request("queueAppend", track=candidate, timeout=10)
        if not r.get("ok"):
            code = ((r.get("error") or {}).get("code") or "")
            raise BackendRegression(f"queueAppend refused code={code or '<none>'}")
        snap_appended = client.fresh()
        log(f"queueAppend candidate={candidate.get('id')} "
            f"queueLength {prev_queue_len}->{snap_appended.get('queueLength')}")
        if (snap_appended.get("queueLength", 0) or 0) != prev_queue_len + 1:
            raise BackendRegression("queueAppend did not grow the queue by one")
        r = client.request("next", timeout=10)
        if not r.get("ok"):
            code = ((r.get("error") or {}).get("code") or "")
            raise BackendRegression(f"next refused code={code or '<none>'}")
        snap_next = client.wait_for(
            lambda s: s.get("state") == "playing" and s.get("outputState") == "ok"
            and s.get("entryId") != prev_entry
            and track_id_of(s) == candidate.get("id"),
            45, "next/queue advance")
        log(f"next advanced entryId {prev_entry}->{snap_next.get('entryId')} "
            f"track={track_id_of(snap_next)}")

        r = client.request("clientDetached", timeout=5)
        if not r.get("ok"):
            raise BackendRegression("clientDetached refused")
        time.sleep(0.5)
        snap_detached = client.fresh()
        log(f"after clientDetached state={snap_detached.get('state')} "
            f"track={track_id_of(snap_detached)}")
        if snap_detached.get("state") != "playing":
            raise BackendRegression(
                f"playback not playing after detach state={snap_detached.get('state')}")

        r = client.request("shutdown", timeout=10)
        if not r.get("ok"):
            raise BackendRegression("shutdown command refused")
        shutdown_done = True
        client.close()
        client = None
        if backend_pid:
            deadline = time.time() + 5
            alive = True
            while time.time() < deadline:
                try:
                    os.kill(backend_pid, 0)
                except ProcessLookupError:
                    alive = False
                    break
                except PermissionError:
                    alive = False
                    break
                time.sleep(0.1)
            if alive:
                raise BackendRegression("backend still alive after clean shutdown")
            log("clean shutdown confirmed (backend exited)")
        log(f"LIVE-ACCEPTANCE PASS topTrack={top.get('id')} "
            f"title={str(top.get('title'))[:120]} providerMode=innertube")
        exit_code = EXIT_OK
    except ProviderCompat as ex:
        log(f"PROVIDER-COMPAT: {ex.context} typedErrorCode={ex.code} (script exit 3)")
        log(caps_line(last_capabilities))
        exit_code = EXIT_PROVIDER
    except BackendRegression as ex:
        log(f"BACKEND-REGRESSION: {ex} (script exit 1)")
        exit_code = EXIT_BACKEND
    except Exception as ex:
        log(f"BACKEND-REGRESSION: unexpected {type(ex).__name__}: "
            f"{str(ex)[:300]} (script exit 1)")
        exit_code = EXIT_BACKEND

    cleanup_ok = True
    try:
        cleanup_ok = cleanup()
    except Exception as ex:
        log(f"cleanup: unexpected {type(ex).__name__}: {str(ex)[:200]}")
        cleanup_ok = False
    if exit_code == EXIT_OK and not cleanup_ok:
        log("BACKEND-REGRESSION: cleanup failed (script exit 1)")
        exit_code = EXIT_BACKEND
    return exit_code


if __name__ == "__main__":
    sys.exit(main(sys.argv))
