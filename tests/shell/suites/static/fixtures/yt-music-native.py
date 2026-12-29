#!/usr/bin/env python3
"""yt-music-native driver: drives the prepared vb-app-yt-music artifact
over its socket/stdio transports in private dirs. Sections:
lifecycle (daemonize/single-instance/shell-death/reconnect/stale
socket/quit), playback (explicit null sinks only — never the live
session), output-unavailable (pipewire mode with no server),
provider HTTP fixture (local InnerTube-shaped server + continuation),
slow socket client, corrupt DB. The real-PipeWire section runs only
when VB_YT_TEST_PIPEWIRE=1 with private daemons; otherwise it is
reported as skipped through the TSV 'SKIP' rows the harness reads.
Output rows: STATUS<TAB>section<TAB>label<TAB>detail to stdout.
"""
import atexit
import copy
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

BIN = os.environ.get("VB_YT_MUSIC_BACKEND", "")
ROOT = os.environ.get("YT_MUSIC_TEST_ROOT", "")

failures = []
owned_processes = []
owned_daemons = {}


def stop_process(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


@atexit.register
def cleanup_owned():
    for proc in reversed(owned_processes):
        stop_process(proc)
    for fd in owned_daemons.values():
        try:
            signal.pidfd_send_signal(fd, signal.SIGTERM)
        except ProcessLookupError:
            pass
        finally:
            os.close(fd)


def emit(status, section, label, detail=""):
    detail = str(detail).replace("\t", " ").replace("\n", " ")[:300]
    print(f"{status}\t{section}\t{label}\t{detail}", flush=True)
    if status == "FAIL":
        failures.append(label)


def check(section, label, cond, detail=""):
    emit("PASS" if cond else "FAIL", section, label, detail)
    return cond


class PseudoSocket:
    def __init__(self, client):
        self.client = client

    def sendall(self, data):
        self.client._send_bytes(data)

    def settimeout(self, timeout):
        pass

    def setsockopt(self, *args):
        pass

    def getsockopt(self, level, option, size=0):
        if level == socket.SOL_SOCKET and option == socket.SO_PEERCRED:
            b = self.client.backend
            return struct.pack("3i", b.pid, os.getuid(), os.getgid())
        return b"\0" * size

    def shutdown(self, how):
        pass

    def close(self):
        self.client.close()


class Backend:
    def __init__(self, runtime, audio="null", extra=None, state=None, cache=None, env=None):
        self.runtime = runtime
        self.extra = extra
        state = state or os.path.join(runtime, "state")
        cache = cache or os.path.join(runtime, "cache")
        cmd = [BIN, "--state-dir", state, "--cache-dir", cache]
        self.proc = subprocess.Popen(
            cmd, env=env or env_for(runtime, audio, extra), stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.pid = self.proc.pid
        self.lock = threading.RLock()
        self.write_lock = threading.Lock()
        self.clients = []
        self.wire = {}
        self.next_client = 0
        self.hello = None
        self.last_snapshot = None
        self.ready_event = threading.Event()
        self.alive = True
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self):
        buf = b""
        try:
            while True:
                chunk = os.read(self.proc.stdout.fileno(), 65536)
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
                    self._dispatch(msg)
        except Exception:
            pass
        finally:
            self.alive = False

    def hello_for_client(self):
        hello = copy.deepcopy(self.hello)
        if hello is not None and self.last_snapshot is not None:
            hello["snapshot"] = copy.deepcopy(self.last_snapshot)
        return hello

    def _dispatch(self, msg):
        with self.lock:
            if msg.get("event") == "ready" and self.hello is None:
                self.hello = copy.deepcopy(msg)
                self.last_snapshot = copy.deepcopy(msg.get("snapshot"))
                self.ready_event.set()
                for client in list(self.clients):
                    client._receive(self.hello_for_client())
                return
            if msg.get("event") == "changed" and "snapshot" in msg:
                self.last_snapshot = copy.deepcopy(msg["snapshot"])
            if "id" in msg:
                entry = self.wire.pop(msg.get("id"), None)
                if entry is not None:
                    client, orig_id = entry
                    msg["id"] = orig_id
                    client._receive(msg)
                return
            for client in list(self.clients):
                client._receive(msg)

    def write(self, wire_frame):
        with self.write_lock:
            if not self.alive or self.proc.poll() is not None:
                raise BrokenPipeError("backend exited")
            try:
                self.proc.stdin.write(wire_frame)
                self.proc.stdin.flush()
            except (BrokenPipeError, OSError) as exc:
                self.alive = False
                raise exc

    def add_client(self, timeout=10):
        with self.lock:
            client = SockClient._create(self)
            self.clients.append(client)
            if self.hello is not None:
                client._receive(self.hello_for_client())
            return client

    def wait_ready(self, timeout=20):
        return self.ready_event.wait(timeout) and self.alive

    def detach_client(self, client):
        with self.lock:
            if client in self.clients:
                self.clients.remove(client)
            self.wire = {k: v for k, v in self.wire.items() if v[0] is not client}

    def stop(self):
        try:
            self.proc.stdin.close()
        except Exception:
            pass
        stop_process(self.proc)


class SockClient:
    def __init__(self, path, timeout=10):
        runtime = os.path.dirname(os.path.dirname(path))
        backend = instances.get(runtime)
        if backend is None or not backend.alive or backend.proc.poll() is not None:
            raise FileNotFoundError(path)
        created = self._create(backend)
        self.__dict__.update(created.__dict__)
        with backend.lock:
            backend.clients.append(self)
            if backend.hello is not None:
                self._receive(backend.hello_for_client())
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.hello is not None:
                return
            if not backend.alive:
                raise TimeoutError("no backend handshake")
            time.sleep(0.01)
        raise TimeoutError("no backend handshake")

    @classmethod
    def _create(cls, backend):
        self = cls.__new__(cls)
        self.backend = backend
        with backend.lock:
            backend.next_client += 1
            self.number = backend.next_client
        self.events = []
        self.replies = {}
        self.lock = threading.Lock()
        self.next_id = 100
        self.hello = None
        self.closed = False
        self.sock = PseudoSocket(self)
        return self

    def _receive(self, msg):
        with self.lock:
            if self.hello is None and msg.get("event") == "ready":
                self.hello = msg
            self.events.append(msg)
            if "id" in msg:
                self.replies[msg["id"]] = msg

    def _wire_frame(self, frame):
        rid = frame.get("id")
        wire_id = f"v{self.number}:{rid}"
        if "id" in frame:
            self.backend.wire[wire_id] = (self, rid)
        out = dict(frame)
        if "id" in out:
            out["id"] = wire_id
        return json.dumps(out).encode() + b"\n"

    def _send_bytes(self, data):
        frames = []
        for line in data.split(b"\n"):
            if not line.strip():
                continue
            try:
                frame = json.loads(line)
            except Exception:
                continue
            if isinstance(frame, dict):
                frames.append(self._wire_frame(frame))
        if frames:
            self.backend.write(b"".join(frames))

    def send(self, cmd, **args):
        rid = self.next_id
        self.next_id += 1
        frame = {"id": rid, "cmd": cmd, **args}
        self.backend.write(self._wire_frame(frame))
        return rid

    def request(self, cmd, timeout=15, **args):
        return self.reply(self.send(cmd, **args), timeout, cmd)

    def reply(self, rid, timeout=15, cmd="reply"):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            with self.lock:
                if rid in self.replies:
                    return self.replies.pop(rid)
            if not self.backend.alive:
                break
            time.sleep(0.02)
        raise TimeoutError(cmd)

    def snapshot(self):
        with self.lock:
            for e in reversed(self.events):
                if e.get("event") == "changed":
                    return e.get("snapshot", {})
        if self.hello:
            return self.hello.get("snapshot", {})
        return {}

    def wait_state(self, pred, timeout=15):
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self.lock:
                for e in self.events:
                    if e.get("event") == "changed" and pred(e.get("snapshot", {})):
                        return e["snapshot"]
            time.sleep(0.03)
        return None

    def close(self):
        if self.closed:
            return
        self.closed = True
        try:
            self.backend.detach_client(self)
        except Exception:
            pass


def env_for(runtime, audio="null-fast", extra=None):
    e = {key: os.environ[key] for key in ("PATH", "LANG", "LC_ALL") if key in os.environ}
    home = os.path.join(ROOT, "home")
    e.update({
        "XDG_RUNTIME_DIR": runtime,
        "HOME": home,
        "XDG_CONFIG_HOME": os.path.join(home, ".config"),
        "XDG_CACHE_HOME": os.path.join(home, ".cache"),
        "XDG_STATE_HOME": os.path.join(home, ".local", "state"),
        "XDG_DATA_HOME": os.path.join(home, ".local", "share"),
        # Settings live in $VIBRANIUM_STATE/shell.jsonc: one per runtime, so
        # sections never share settings through the common test home.
        "VIBRANIUM_STATE": os.path.join(runtime, "vbstate"),
        "PIPEWIRE_RUNTIME_DIR": runtime,
        "PIPEWIRE_REMOTE": "pipewire-0",
        "PULSE_RUNTIME_PATH": runtime,
        "PULSE_SERVER": f"unix:{runtime}/no-pulse",
        "VB_YT_MUSIC_AUDIO": audio,
        "VB_YT_MUSIC_NETWORK": "online",
        "VB_YT_MUSIC_NO_TRAY": "1",
        "VB_YT_MUSIC_PROVIDER": "fixture",
        "VB_YT_MUSIC_FIXTURE_MEDIA_DIR": os.path.join(ROOT, "media"),
        # Whole-track cache off by default: most sections measure network
        # behaviour request by request; section_track_cache turns it on.
        "VB_YT_MUSIC_TRACK_CACHE_MIB": "0",
        "DBUS_SESSION_BUS_ADDRESS": f"unix:path={runtime}/no-session-bus",
        "DBUS_SYSTEM_BUS_ADDRESS": f"unix:path={runtime}/no-system-bus",
    })
    if extra:
        e.update(extra)
    return e


def sock_path(runtime):
    return os.path.join(runtime, "vibranium", "yt-music.sock")


instances = {}


def daemonize(runtime, audio="null", extra=None, detached=False):
    os.makedirs(runtime, exist_ok=True)
    existing = instances.get(runtime)
    if existing is not None and existing.alive and existing.proc.poll() is None:
        return 0
    backend = Backend(runtime, audio, extra)
    instances[runtime] = backend
    owned_processes.append(backend.proc)
    return 0 if backend.wait_ready(20) else 1


def own_daemon(client):
    return client.backend.pid


def stop_all_backends():
    for backend in list(instances.values()):
        try:
            backend.stop()
        except Exception:
            pass


def gen_media():
    media = os.path.join(ROOT, "media")
    os.makedirs(media, exist_ok=True)
    if not shutil.which("ffmpeg"):
        return False
    jobs = [
        (["-f", "lavfi", "-i", "sine=frequency=440:duration=6", "-c:a", "aac", "-b:a", "128k"], "fixture-tone-1.m4a"),
        (["-f", "lavfi", "-i", "sine=frequency=660:duration=6", "-c:a", "libopus", "-b:a", "128k"], "fixture-tone-2.webm"),
    ]
    for args, name in jobs:
        out = os.path.join(media, name)
        if os.path.exists(out):
            continue
        r = subprocess.run(["ffmpeg", "-y", "-v", "error", *args, out],
                           capture_output=True, timeout=60)
        if r.returncode != 0:
            return False
    return True


def section_lifecycle():
    S = "lifecycle"
    runtime = os.path.join(ROOT, "run1")
    os.makedirs(runtime, exist_ok=True)
    rc = daemonize(runtime)
    check(S, "protocol harness starts", rc == 0, f"rc={rc}")
    check(S, "no backend socket is created", not os.path.exists(sock_path(runtime)))
    c = SockClient(sock_path(runtime))
    owned_pid = own_daemon(c)
    check(S, "handshake carries snapshot", c.hello is not None and "snapshot" in c.hello)
    r = c.request("browse", kind="home")
    check(S, "browse home", r.get("ok") is True)
    tracks = r["result"]["sections"][0]["items"]
    t1 = next(t for t in tracks if t["id"] == "fixture-tone-1")
    t2 = next(t for t in tracks if t["id"] == "fixture-tone-2")
    c.request("playTracks", tracks=[t1, t2], startIndex=0)
    snap = c.wait_state(lambda s: s.get("state") == "playing", timeout=15)
    check(S, "fixture AAC playing (explicit paced null)", snap is not None, str(c.snapshot())[:200])
    # The process owns the service: dropping the client state keeps the
    # same backend process alive, and a new client sees the same state.
    c.close()
    time.sleep(0.3)
    c2 = SockClient(sock_path(runtime))
    snap = c2.snapshot()
    check(S, "service survives client disconnect", own_daemon(c2) == owned_pid)
    check(S, "playback state retained across reconnect",
          snap.get("state") in ("playing", "buffering", "paused", "ended"),
          str(snap.get("state")))
    # Seek + EOS advance to the Opus track, then explicit quit.
    c2.request("seek", positionSec=5.0)
    snap = c2.wait_state(lambda s: s.get("track", {}).get("id") == "fixture-tone-2"
                         and s.get("state") == "playing", timeout=20)
    check(S, "seek to EOS advances to Opus/WebM track", snap is not None, str(c2.snapshot())[:200])
    r = c2.request("shutdown")
    check(S, "explicit quit ok", r.get("ok") is True)
    c2.close()
    proc = owned_processes[-1]
    try:
        proc.wait(timeout=8)
        exited = True
    except subprocess.TimeoutExpired:
        exited = False
    check(S, "service exited after quit", exited and proc.returncode == 0, f"rc={proc.returncode}")
    # A fresh launch starts cleanly in the same dirs.
    rc3 = daemonize(runtime)
    ok = False
    try:
        c3 = SockClient(sock_path(runtime), timeout=5)
        ok = c3.hello is not None
        c3.request("shutdown")
        c3.close()
    except Exception:
        ok = False
    check(S, "fresh harness launch starts cleanly", rc3 == 0 and ok)


def section_output_unavailable():
    S = "output"
    runtime = os.path.join(ROOT, "run3")
    os.makedirs(runtime, exist_ok=True)
    # pipewire mode with an empty runtime dir per-process: the PW
    # runtime dir is XDG_RUNTIME_DIR, which has no pipewire socket.
    rc = daemonize(runtime, audio="pipewire")
    if rc != 0:
        emit("SKIP", S, "daemonize for output section", f"rc={rc}")
        return
    try:
        c = SockClient(sock_path(runtime))
        c.request("playUrl", url="file://" + os.path.join(ROOT, "media", "fixture-tone-1.m4a"),
                  title="Tone", artist="Fixture")
        snap = c.wait_state(lambda s: s.get("outputState") == "unavailable", timeout=12)
        check(S, "pipewire unavailable is explicit, not silent null",
              snap is not None and snap.get("outputState") == "unavailable"
              and snap.get("audioBackend") == "pipewire", str(c.snapshot())[:300])
        p1 = c.snapshot().get("positionSec", 0)
        time.sleep(1.2)
        p2 = c.snapshot().get("positionSec", 0)
        check(S, "position does not falsely advance without output",
              abs(p2 - p1) < 0.05, f"{p1}->{p2}")
        r = c.request("diagnostics")
        cats = r.get("result", {}).get("diagnostics", {}).get("categories", {})
        check(S, "diagnostics report pipewire unavailable",
              cats.get("pipewire") == "unavailable", str(cats))
        c.request("shutdown")
        c.close()
    except Exception as ex:
        emit("FAIL", S, "output section exception", repr(ex))


def capture_pipewire_tails(client, runtime, env):
    import array
    import itertools
    import math
    import wave

    section = "pipewire"
    if not shutil.which("pw-record"):
        emit("SKIP", section, "monitor capture", "pw-record unavailable")
        return

    fixture_media = os.path.join(ROOT, "media")
    tones = ((440, 880), (660, 990))
    for i, frequencies in enumerate(tones):
        samples = array.array("h")
        for hz, duration in zip(frequencies, (0.38, 0.30)):
            samples.extend(round(16000 * math.sin(2 * math.pi * hz * j / 48000))
                           for j in range(round(48000 * duration)))
        with wave.open(os.path.join(fixture_media, f"capture-{i}.wav"), "wb") as file:
            file.setparams((1, 2, 48000, 0, "NONE", "not compressed"))
            file.writeframes(samples.tobytes())
        subprocess.run(["ffmpeg", "-y", "-v", "error", "-i",
                        os.path.join(fixture_media, f"capture-{i}.wav"),
                        "-c:a", "aac", "-b:a", "128k",
                        os.path.join(fixture_media, f"capture-{i}.m4a")],
                       env=env, check=True, timeout=15)

    stride = 480
    bins = {hz: [(math.cos(2 * math.pi * hz * i / 48000),
                  math.sin(2 * math.pi * hz * i / 48000)) for i in range(stride)]
            for hz in itertools.chain.from_iterable(tones)}

    def detect(samples):
        if max(map(abs, samples)) < 50:
            return 0
        return max(bins, key=lambda hz: sum(x * c for x, (c, _) in zip(samples, bins[hz])) ** 2
                   + sum(x * s for x, (_, s) in zip(samples, bins[hz])) ** 2)

    for mode, track_indices, expected in (("off", (0, 1), [440, 880, 660, 990]),
                                          ("one", (0,), [440, 880] * 5)):
        path = os.path.join(runtime, f"capture-{mode}.wav")
        client.request("setRepeat", mode=mode)
        recorder = subprocess.Popen(
            ["pw-record", "--target", "yt-test-sink", "-P", "{ stream.capture.sink = true }",
             "--rate", "48000", "--channels", "2", "--format", "s16", path],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                nodes = json.loads(subprocess.check_output(["pw-dump"], env=env, timeout=5))
                if any(n.get("info", {}).get("state") == "running"
                       and "pw-record" in n.get("info", {}).get("props", {}).get("application.name", "")
                       for n in nodes):
                    break
                time.sleep(0.03)
            else:
                raise TimeoutError("private monitor recorder did not start")
            seq = [{"id": f"capture-{i}", "title": f"Capture {i}", "durationSec": 0.68}
                   for i in track_indices]
            started = client.request("playTracks", tracks=seq).get("ok")
            if mode == "off":
                deadline = time.monotonic() + 8
                while time.monotonic() < deadline and client.snapshot().get("state") != "ended":
                    time.sleep(0.03)
                started = started and client.snapshot().get("state") == "ended"
                # Leave room for the monitor's own capture latency.
                time.sleep(0.2)
            else:
                time.sleep(6)
            client.request("stop")
            recorder.send_signal(signal.SIGINT)
            recorder.wait(timeout=5)
        finally:
            stop_process(recorder)
        with wave.open(path, "rb") as file:
            assert file.getframerate() == 48000 and file.getsampwidth() == 2
            samples = array.array("h", file.readframes(file.getnframes()))[::file.getnchannels()]
        labels = (detect(samples[i:i + stride]) for i in range(0, len(samples) - stride + 1, stride))
        audible = [(hz, len(list(group)) * 10) for hz, group in itertools.groupby(labels)]
        audible = [(hz, ms) for hz, ms in audible if hz and ms >= 80]
        measured = audible[:len(expected)]
        check(section, f"monitor {mode}: complete tails in source order",
              started and [hz for hz, _ in measured] == expected
              and all(270 <= ms <= 420 for _, ms in measured)
              and (mode != "off" or len(audible) == len(expected)), audible)
    client.request("setRepeat", mode="off")


def section_pipewire():
    import re

    S = "pipewire"
    if os.environ.get("VB_YT_TEST_PIPEWIRE") != "1":
        emit("SKIP", S, "real PipeWire section", "VB_YT_TEST_PIPEWIRE!=1")
        return
    needed = ["pipewire", "wireplumber", "pw-cli", "pw-dump",
              "pw-metadata", "dbus-daemon", "ffmpeg"]
    missing = [n for n in needed if not shutil.which(n)]
    if missing:
        emit("SKIP", S, "real PipeWire section",
             "missing binaries: " + ",".join(missing))
        return

    pwrun = os.path.join(ROOT, "pwrun")
    pwhome = os.path.join(ROOT, "pwhome")
    pwstate = os.path.join(ROOT, "pwstate")
    pwcache = os.path.join(ROOT, "pwcache")
    wpstate = os.path.join(ROOT, "pwwpstate")
    # Fresh private runtime dir (sockets only); HOME/state/cache are
    # separate private subdirs so no live-session path is ever used.
    shutil.rmtree(pwrun, ignore_errors=True)
    for d in (pwrun, pwhome, pwstate, pwcache, wpstate,
              os.path.join(ROOT, "media")):
        os.makedirs(d, mode=0o700, exist_ok=True)

    tone = os.path.join(ROOT, "media", "pw-tone.m4a")
    if not os.path.exists(tone):
        r = subprocess.run(
            ["ffmpeg", "-y", "-v", "error", "-f", "lavfi",
             "-i", "sine=frequency=440:duration=20",
             "-c:a", "aac", "-b:a", "128k", tone],
            capture_output=True, timeout=60)
        if r.returncode != 0:
            detail = r.stderr.decode(errors="replace")[:200] if r.stderr else ""
            emit("FAIL", S, "pw-tone fixture generation", detail)
            return

    bus_addr = f"unix:path={os.path.join(pwrun, 'bus.sock')}"
    config = os.path.join(pwhome, ".config")
    wp_config = os.path.join(config, "wireplumber", "wireplumber.conf.d")
    os.makedirs(wp_config, exist_ok=True)
    with open(os.path.join(wp_config, "90-private-graph.conf"), "w", encoding="utf-8") as conf:
        conf.write("""wireplumber.profiles = {
  main = {
    hardware.audio = disabled
    hardware.bluetooth = disabled
    hardware.video-capture = disabled
    monitor.alsa = disabled
    monitor.alsa-midi = disabled
    monitor.bluez = disabled
    monitor.bluez-midi = disabled
    monitor.v4l2 = disabled
    monitor.libcamera = disabled
  }
}
""")
    pw_env = env_for(pwrun, audio="pipewire", extra={
        "HOME": pwhome,
        "XDG_CONFIG_HOME": config,
        "XDG_DATA_HOME": os.path.join(pwhome, ".local", "share"),
        "XDG_STATE_HOME": os.path.join(pwhome, ".local", "state"),
        "XDG_CACHE_HOME": os.path.join(pwhome, ".cache"),
        "DBUS_SESSION_BUS_ADDRESS": bus_addr,
        "VB_YT_MUSIC_ALLOW_LOCAL_FILES": "1",
    })
    pw_env.pop("VB_YT_MUSIC_NO_TRAY")
    procs = []
    client = None
    shutdown_done = False
    pw_proc = None

    def terminate_procs():
        # Terminate only Popen handles created by this section.
        for p in procs:
            try:
                if p.poll() is None:
                    p.terminate()
            except Exception:
                pass
        for p in procs:
            try:
                p.wait(timeout=5)
            except Exception:
                try:
                    p.kill()
                except Exception:
                    pass

    def wait_latest(pred, timeout=10):
        # Poll the *latest* snapshot: wait_state returns the first
        # historical match, which would falsely satisfy the
        # restart-recovery check with a pre-loss "ok" snapshot.
        deadline = time.time() + timeout
        while time.time() < deadline:
            s = client.snapshot() if client else {}
            if s and pred(s):
                return s
            time.sleep(0.05)
        return None

    def create_sink():
        r = subprocess.run(
            ["pw-cli", "create-node", "adapter",
             '{ factory.name="support.null-audio-sink" node.name=yt-test-sink media.class=Audio/Sink object.linger=true audio.position=[ FL FR ] }'],
            env=pw_env, capture_output=True, text=True, timeout=15)
        time.sleep(1.0)
        # Pin the virtual sink as default BEFORE any playback stream
        # exists, so the private instance can never route to a host
        # device.
        subprocess.run(["pw-metadata", "0", "default.audio.sink",
                        "yt-test-sink"], env=pw_env,
                       capture_output=True, timeout=10)
        subprocess.run(["pw-metadata", "0",
                        "default.configured.audio.sink", "yt-test-sink"],
                       env=pw_env, capture_output=True, timeout=10)
        time.sleep(1.0)
        return r

    try:
        dbus_proc = subprocess.Popen(
            ["dbus-daemon", "--session", "--nofork",
             f"--address={bus_addr}"],
            env=pw_env, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL)
        procs.append(dbus_proc)
        deadline = time.time() + 5
        while (time.time() < deadline
               and not os.path.exists(os.path.join(pwrun, "bus.sock"))):
            time.sleep(0.05)

        pw_proc = subprocess.Popen(["pipewire"], env=pw_env,
                                   stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL)
        procs.append(pw_proc)
        wp_proc = subprocess.Popen(
            ["wireplumber"], env={**pw_env, "WP_STATE_DIR": wpstate},
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        procs.append(wp_proc)
        time.sleep(2.5)

        r = create_sink()
        check(S, "virtual sink created + pinned default",
              r.returncode == 0,
              ((r.stdout or "") + (r.stderr or "")).strip()[:200])

        nodes = json.loads(subprocess.check_output(["pw-dump"], env=pw_env, timeout=10))
        if not check(S, "private graph has no hardware devices",
                     all(n.get("type") != "PipeWire:Interface:Device" for n in nodes)):
            return
        backend = Backend(pwrun, env=pw_env, state=pwstate, cache=pwcache)
        instances[pwrun] = backend
        owned_processes.append(backend.proc)
        check(S, "private backend starts with an owned process handle",
              backend.wait_ready(20) and backend.proc.poll() is None)

        client = SockClient(sock_path(pwrun))
        check(S, "handshake carries snapshot",
              client.hello is not None and "snapshot" in client.hello)

        def dbus_call(path, method, *args):
            return subprocess.check_output(
                ["gdbus", "call", "--session", "--dest", "org.mpris.MediaPlayer2.VibraniumYtMusic",
                 "--object-path", path, "--method", method, *args],
                env=pw_env, timeout=5, text=True)

        have_gdbus = shutil.which("gdbus")
        object_path = "/org/mpris/MediaPlayer2"
        get_prop = "org.freedesktop.DBus.Properties.Get"
        player = "org.mpris.MediaPlayer2.Player"
        if have_gdbus:
            tooltip = dbus_call("/StatusNotifierItem", get_prop, "org.kde.StatusNotifierItem", "ToolTip")
            check(S, "SNI tooltip marshals its structured variant", "YouTube Music" in tooltip, tooltip)
        else:
            emit("SKIP", S, "desktop D-Bus property reads", "gdbus unavailable")

        def tray_health(expected):
            deadline = time.monotonic() + 4
            while time.monotonic() < deadline:
                status = client.request("diagnostics")["result"]["diagnostics"]["categories"]["tray"]
                if status == expected:
                    return True
                time.sleep(0.05)
            return False

        if shutil.which("dbus-test-tool"):
            for attempt in range(2):
                watcher = subprocess.Popen(
                    ["dbus-test-tool", "echo", "--session", "--name=org.kde.StatusNotifierWatcher"],
                    env=pw_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                procs.append(watcher)
                check(S, f"tray registers for private watcher owner {attempt + 1}", tray_health("ok"))
                stop_process(watcher)
                check(S, f"tray retires private watcher owner {attempt + 1}", tray_health("unavailable"))
        else:
            emit("SKIP", S, "private tray watcher registration", "dbus-test-tool unavailable")

        url = "file://" + tone
        client.request("playUrl", url=url, title="PW Tone",
                       artist="Test")
        snap = wait_latest(
            lambda s: s.get("state") == "playing"
            and s.get("outputState") == "ok"
            and s.get("audioBackend") == "pipewire", timeout=15)
        check(S, "playing with outputState ok + audioBackend pipewire",
              snap is not None, str(client.snapshot())[:300])
        pos0 = (snap or client.snapshot()).get("positionSec", 0) or 0

        # pw-dump inspection while playing.
        try:
            dump = subprocess.run(["pw-dump"], env=pw_env,
                                  capture_output=True, text=True,
                                  timeout=15)
            nodes = json.loads(dump.stdout) if dump.stdout else []
            ours = [n for n in nodes
                    if n.get("info", {}).get("props", {}).get("node.name")
                    == "vb-app-yt-music"]
            check(S, "pw-dump sees vb-app-yt-music node", len(ours) >= 1,
                  f"nodes={len(nodes)}")
        except Exception as ex:
            ours = []
            check(S, "pw-dump sees vb-app-yt-music node", False, repr(ex))
        if ours:
            info = ours[0].get("info", {})
            check(S, "pw-dump node state running",
                  info.get("state") == "running", str(info.get("state")))
            params = info.get("params", {})
            blobs = [json.dumps(params[k])
                     for k in ("EnumFormat", "Format") if k in params]
            blob = " ".join(blobs)
            fmt_ok = ("F32LE" in blob and "48000" in blob
                      and "FL" in blob and "FR" in blob
                      and '"channels": 2' in blob)
            check(S, "pw-dump EnumFormat/Format F32LE 48000 2ch FL/FR",
                  fmt_ok, blob[:250])
        else:
            check(S, "pw-dump node state running", False,
                  "no vb-app-yt-music node")
            check(S, "pw-dump EnumFormat/Format F32LE 48000 2ch FL/FR",
                  False, "no vb-app-yt-music node")

        # Fresh on-demand snapshots: broadcast "changed" events are
        # sparse while playing (state changes + a 5s anchor tick), so
        # position sampling must use the snapshot command, which
        # computes positionSec at request time.
        def fresh():
            r = client.request("snapshot", timeout=5)
            return r.get("result", {}).get("snapshot", {}) or {}

        # Volume/mute live on the PipeWire stream node: the snapshot mirrors
        # it, external WirePlumber changes arrive back, and the app's writes
        # land on the node's channelVolumes and mute props.
        node_id = ours[0].get("id") if ours else None
        if node_id is not None and shutil.which("wpctl"):
            def wpctl_volume():
                wr = subprocess.run(["wpctl", "get-volume", str(node_id)], env=pw_env,
                                    capture_output=True, text=True, timeout=5)
                return ((wr.stdout or "") + (wr.stderr or "")).strip()

            def wait_wpctl(pred, timeout=3):
                deadline = time.time() + timeout
                wp = ""
                while time.time() < deadline:
                    wp = wpctl_volume()
                    if pred(wp):
                        break
                    time.sleep(0.1)
                return wp

            def node_props():
                dr = subprocess.run(["pw-dump"], env=pw_env, capture_output=True,
                                    text=True, timeout=15)
                try:
                    items = json.loads(dr.stdout or "[]")
                except ValueError:
                    return {}
                for item in items:
                    if item.get("id") != node_id:
                        continue
                    props_list = (((item.get("info") or {}).get("params") or {})
                                  .get("Props") or [])
                    if props_list and isinstance(props_list[0], dict):
                        return props_list[0]
                return {}

            def wait_node_props(pred, timeout=3):
                deadline = time.time() + timeout
                props = {}
                while time.time() < deadline:
                    props = node_props()
                    if pred(props):
                        break
                    time.sleep(0.1)
                return props

            s_initial = wait_latest(
                lambda s: abs(float(s.get("volume", 0) or 0) - 1.0) < 0.02
                and s.get("muted") is False, timeout=5)
            check(S, "snapshot mirrors initial PipeWire stream volume",
                  s_initial is not None, str(fresh())[:200])
            subprocess.run(["wpctl", "set-volume", str(node_id), "0.5"],
                           env=pw_env, capture_output=True, timeout=5)
            s_external = wait_latest(
                lambda s: abs(float(s.get("volume", 0) or 0) - 0.5) < 0.03
                and s.get("muted") is False, timeout=5)
            check(S, "snapshot mirrors external PipeWire volume change",
                  s_external is not None, str(fresh())[:200])
            r_set = client.request("setVolume", volume=0.25)
            s_set = wait_latest(
                lambda s: abs(float(s.get("volume", 0) or 0) - 0.25) < 0.03
                and s.get("muted") is False, timeout=5)
            check(S, "app setVolume writes the live PipeWire stream",
                  r_set.get("ok") is True and s_set is not None,
                  str((r_set, fresh()))[:300])
            wp = wait_wpctl(lambda text: "0.25" in text)
            check(S, "PipeWire node owns the written volume", "0.25" in wp, wp[:200])
            props = wait_node_props(
                lambda p: abs(float(p.get("volume", 0) or 0) - 1.0) < 1e-4
                and isinstance(p.get("channelVolumes"), list)
                and len(p["channelVolumes"]) == 2
                and all(abs(v - 0.25 ** 3) < 1e-4 for v in p["channelVolumes"]))
            check(S, "stream has unity global gain and channelVolumes own the level",
                  abs(float(props.get("volume", 0) or 0) - 1.0) < 1e-4
                  and all(abs(v - 0.25 ** 3) < 1e-4
                          for v in (props.get("channelVolumes") or [])),
                  str({k: props.get(k) for k in ("volume", "mute", "channelVolumes")}))
            r_mute = client.request("setMuted", muted=True)
            s_mute = wait_latest(lambda s: s.get("muted") is True, timeout=5)
            check(S, "app setMuted writes the live PipeWire stream mute",
                  r_mute.get("ok") is True and s_mute is not None,
                  str((r_mute, fresh()))[:300])
            wp = wait_wpctl(lambda text: "MUTED" in text)
            check(S, "PipeWire node reports the mute state", "MUTED" in wp, wp[:200])
            props = wait_node_props(lambda p: p.get("mute") is True)
            check(S, "mute is owned by the PipeWire node without a second gain",
                  props.get("mute") is True
                  and abs(float(props.get("volume", 0) or 0) - 1.0) < 1e-4,
                  str({k: props.get(k) for k in ("volume", "mute", "channelVolumes")}))
            r_unmute = client.request("setVolume", volume=0.5)
            s_unmute = wait_latest(
                lambda s: s.get("muted") is False
                and abs(float(s.get("volume", 0) or 0) - 0.5) < 0.03, timeout=5)
            check(S, "positive volume write unmutes the stream",
                  r_unmute.get("ok") is True and s_unmute is not None,
                  str((r_unmute, fresh()))[:300])
            client.request("setVolume", volume=1.0)
            wait_latest(lambda s: abs(float(s.get("volume", 0) or 0) - 1.0) < 0.03
                        and s.get("muted") is False, timeout=5)
        elif node_id is not None:
            emit("SKIP", S, "PipeWire volume/mute mirror", "wpctl unavailable")

        # Position advances ~realtime over 2s.
        fa = fresh()
        pos0 = fa.get("positionSec", 0) or 0
        if have_gdbus:
            dbus_pos0 = int(re.search(r"int64 ([0-9]+)", dbus_call(object_path, get_prop, player, "Position"))[1])
            metadata = dbus_call(object_path, get_prop, player, "Metadata")
            track_path = re.search(r"objectpath '([^']+)'", metadata)[1]
        ta = time.time()
        time.sleep(2.0)
        fb = fresh()
        pos1 = fb.get("positionSec", 0) or 0
        dt = time.time() - ta
        check(S, "position advances ~realtime over 2s",
              1.0 <= (pos1 - pos0) <= 3.5,
              f"{pos0}->{pos1} dt={dt:.2f}")
        if have_gdbus:
            dbus_pos1 = int(re.search(r"int64 ([0-9]+)", dbus_call(object_path, get_prop, player, "Position"))[1])
            check(S, "MPRIS Position reports the live clock in microseconds",
                  1_000_000 < dbus_pos1 - dbus_pos0 < 3_500_000, (dbus_pos0, dbus_pos1))

        # Pause freezes position (after the 250 ms transport fade-out
        # tail drains; the Paused state itself reports immediately).
        client.request("pause")
        spawned = wait_latest(lambda s: s.get("state") == "paused",
                              timeout=5)
        time.sleep(0.5)
        p1 = fresh().get("positionSec", 0) or 0
        time.sleep(1.0)
        p2 = fresh().get("positionSec", 0) or 0
        check(S, "pause freezes position",
              spawned is not None and abs(p2 - p1) < 0.1, f"{p1}->{p2}")

        # Seek while paused, then resume advances from seek point.
        # The seek lands on a frame at/before the target (anchor is
        # offset by buffered frames), so poll fresh snapshots until
        # the playhead passes the target.
        seek_to = 10.0
        r_seek = client.request("seek", positionSec=seek_to)
        time.sleep(0.5)
        s_after_seek = fresh()
        r_play = client.request("play")
        s_seek = None
        cur = s_after_seek
        deadline = time.time() + 20
        while time.time() < deadline:
            cur = fresh()
            if (cur.get("state") == "playing"
                    and (cur.get("positionSec", 0) or 0) > seek_to + 0.5):
                s_seek = cur
                break
            time.sleep(0.25)
        check(S, "seek while paused + resume advances",
              s_seek is not None,
              f"seekOk={r_seek.get('ok')} playOk={r_play.get('ok')} "
              f"afterSeek(state={s_after_seek.get('state')},"
              f"pos={s_after_seek.get('positionSec')}) "
              f"now(state={cur.get('state')},"
              f"pos={cur.get('positionSec')},"
              f"out={cur.get('outputState')})")
        if have_gdbus:
            metadata = dbus_call(object_path, get_prop, player, "Metadata")
            check(S, "MPRIS track object path is stable across seek",
                  re.search(r"objectpath '([^']+)'", metadata)[1] == track_path, metadata)

        # Stop -> idle.
        client.request("stop")
        s_idle = wait_latest(lambda s: s.get("state") == "idle",
                             timeout=5)
        check(S, "stop -> idle", s_idle is not None,
              str(client.snapshot())[:200])

        capture_pipewire_tails(client, pwrun, pw_env)

        # Output loss: replay, then kill ONLY the private pipewire
        # Popen handle (never by name pattern -- that could hit the
        # live session).
        client.request("playUrl", url=url, title="PW Tone2",
                       artist="Test")
        s_play2 = wait_latest(lambda s: s.get("state") == "playing",
                              timeout=12)
        check(S, "replay before output loss", s_play2 is not None,
              str(client.snapshot())[:200])
        if pw_proc is not None:
            pw_proc.terminate()
            try:
                pw_proc.wait(timeout=5)
            except Exception:
                try:
                    pw_proc.kill()
                except Exception:
                    pass
        s_unavail = wait_latest(
            lambda s: s.get("outputState") == "unavailable", timeout=15)
        check(S, "pipewire loss -> outputState unavailable",
              s_unavail is not None
              and s_unavail.get("audioBackend") == "pipewire",
              str(client.snapshot())[:300])

        # Restart the private pipewire server; wireplumber (still our
        # Popen handle) reconnects. The null sink died with the old
        # server, so recreate and re-pin it best-effort.
        pw_proc = subprocess.Popen(["pipewire"], env=pw_env,
                                   stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL)
        procs.append(pw_proc)
        time.sleep(2.0)
        try:
            create_sink()
        except Exception:
            pass
        s_ok = wait_latest(lambda s: s.get("outputState") == "ok",
                           timeout=20)
        check(S, "pipewire restart -> outputState ok",
              s_ok is not None, str(client.snapshot())[:300])

        # Shutdown clean.
        r = client.request("shutdown")
        check(S, "shutdown ok", r.get("ok") is True)
        shutdown_done = True
        client.close()
        client = None
        try:
            backend.proc.wait(timeout=8)
            alive = backend.proc.poll() is None
        except subprocess.TimeoutExpired:
            alive = True
        check(S, "shutdown clean (service exited)", not alive)
    except Exception as ex:
        emit("FAIL", S, "pipewire section exception", repr(ex))
    finally:
        if client is not None and not shutdown_done:
            try:
                client.request("shutdown", timeout=5)
            except Exception:
                pass
            try:
                client.close()
            except Exception:
                pass
        terminate_procs()


def _load_search_payloads():
    """InnerTube-shaped search fixtures shared by provider/limits."""
    fixtures = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            "../../../../../src/apps/yt-music/fixtures")
    fixtures = os.path.normpath(fixtures)
    payloads = {}
    for name in ("search", "search-page2"):
        p = os.path.join(fixtures, name + ".json")
        if os.path.exists(p):
            with open(p, "rb") as fh:
                payloads[name] = fh.read()
    return payloads


def section_provider_http():
    S = "provider"
    import http.server
    import functools

    payloads = _load_search_payloads()
    if not payloads:
        emit("SKIP", S, "provider fixtures present", "no fixture files")
        return

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
            try:
                req = json.loads(body or b"{}")
            except Exception:
                req = {}
            name = "search-page2" if req.get("continuation") else "search"
            data = payloads.get(name) or payloads.get("search", b"{}")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "run4")
    os.makedirs(runtime, exist_ok=True)
    rc = daemonize(runtime, extra={
        "VB_YT_MUSIC_PROVIDER": "innertube",
        "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{port}/v1/",
    })
    if rc != 0:
        emit("SKIP", S, "provider daemonize", f"rc={rc}")
        srv.shutdown()
        return
    try:
        c = SockClient(sock_path(runtime))
        r1 = c.request("browse", kind="search", query="fixture query")
        items1 = []
        cont = ""
        if r1.get("ok"):
            items1 = r1["result"]["sections"][0]["items"]
            cont = r1["result"].get("continuation", "")
        check(S, "search page 1 parses", r1.get("ok") is True and len(items1) >= 1,
              str(r1)[:200])
        check(S, "search continuation harvested", bool(cont), f"cont={cont[:40]}")
        if cont:
            r2 = c.request("browse", kind="search", query="fixture query", continuation=cont)
            items2 = r2.get("result", {}).get("sections", [{}])[0].get("items", []) if r2.get("ok") else []
            check(S, "continuation page parses", r2.get("ok") is True and len(items2) >= 1,
                  str(r2)[:200])
        # Latest-wins: a second search supersedes the first.
        c.request("browse", kind="search", query="fixture query")
        c.request("shutdown")
        c.close()
    except Exception as ex:
        emit("FAIL", S, "provider section exception", repr(ex))
    finally:
        srv.shutdown()


def section_limits():
    S = "limits"
    import http.server

    payloads = _load_search_payloads()
    if not payloads.get("search"):
        emit("SKIP", S, "provider fixtures present", "no search fixture")
        return

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def _send(self, data):
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            # Artwork delay: keeps accepted artwork requests pending
            # long enough for the whole pipelined flood to be accounted.
            time.sleep(3.0)
            self._send(b"not-an-image")

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
            try:
                req = json.loads(body or b"{}")
            except Exception:
                req = {}
            if "slow" in str(req.get("query", "")):
                time.sleep(1.5)
            self._send(payloads.get("search", b"{}"))

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "run7")
    os.makedirs(runtime, exist_ok=True)
    rc = daemonize(runtime, extra={
        "VB_YT_MUSIC_PROVIDER": "innertube",
        "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{port}/v1/",
    })
    if rc != 0:
        emit("SKIP", S, "provider daemonize", f"rc={rc}")
        srv.shutdown()
        return
    client = None
    shutdown_done = False
    try:
        check(S, "the harness exposes no backend socket path",
              not os.path.exists(sock_path(runtime)))
        client = SockClient(sock_path(runtime))
        # --- per-client pending cap: flood 80 pipelined artwork
        # requests from ONE client. The delayed server (3s) keeps the
        # accepted ones pending while the flood is processed, so the
        # 65th+ must get an immediate "busy". All requests share one
        # URL: ArtworkCache coalesces them to a single delayed fetch
        # (so the 64 accepted settle together ~3s in), while the
        # service-level per-client pending count under test is taken
        # before the cache, per request.
        artwork_url = f"http://127.0.0.1:{port}/art.jpg"
        # Artwork is exempt from this cap (a refused artwork request
        # is final for the UI; the artwork cache bounds itself), so the cap
        # is exercised with searches (one burst: all are counted before any
        # reply can arrive), each under its own replaceKey.
        ids = list(range(5000, 5080))
        blob = b"".join(
            (json.dumps({"id": i, "cmd": "browse", "kind": "search",
                         "query": f"flood fixture {i}", "replaceKey": f"flood{i}"}) + "\n").encode()
            for i in ids)
        client.sock.sendall(blob)
        got = {}
        deadline = time.time() + 10
        while time.time() < deadline:
            with client.lock:
                got = {i: client.replies[i] for i in ids if i in client.replies}
            if len(got) >= len(ids):
                break
            time.sleep(0.05)
        busy = sum(1 for r in got.values()
                   if r.get("ok") is False
                   and (r.get("error") or {}).get("code") == "busy")
        check(S, "per-client pending cap replies busy beyond 64", busy >= 1,
              f"busy={busy} replies={len(got)}")
        check(S, "per-client flood all 80 replied", len(got) == len(ids),
              f"replies={len(got)}")
        art_ids = list(range(6000, 6080))
        client.sock.sendall(b"".join(
            (json.dumps({"id": i, "cmd": "artwork", "url": artwork_url, "size": 64}) + "\n").encode()
            for i in art_ids))
        art = {}
        deadline = time.time() + 15
        while time.time() < deadline:
            with client.lock:
                art = {i: client.replies[i] for i in art_ids if i in client.replies}
            if len(art) >= len(art_ids):
                break
            time.sleep(0.05)
        check(S, "artwork floods are exempt from the per-client cap (never busy)",
              len(art) == len(art_ids) and not any((r.get("error") or {}).get("code") == "busy" for r in art.values()),
              f"replies={len(art)}")

        # --- supersession exactly-once: browse#1 (slow query) is
        # superseded by browse#2 with the same replaceKey. #1 must get
        # exactly one reply (superseded error) arriving before #2's
        # ok reply, and #2 exactly one (ok).
        id1, id2 = 9001, 9002
        blob = b"".join(
            (json.dumps({"id": rid, "cmd": "browse", "kind": "search",
                         "query": "slow fixture", "replaceKey": "k"}) + "\n").encode()
            for rid in (id1, id2))
        client.sock.sendall(blob)
        events = []
        deadline = time.time() + 10
        while time.time() < deadline:
            with client.lock:
                events = list(client.events)
            idx = {rid: [n for n, e in enumerate(events) if e.get("id") == rid]
                   for rid in (id1, id2)}
            if idx[id1] and idx[id2]:
                break
            time.sleep(0.05)
        else:
            with client.lock:
                events = list(client.events)
            idx = {rid: [n for n, e in enumerate(events) if e.get("id") == rid]
                   for rid in (id1, id2)}
        r1 = events[idx[id1][0]] if idx[id1] else {}
        r2 = events[idx[id2][0]] if idx[id2] else {}
        check(S, "superseded browse gets exactly one reply",
              len(idx[id1]) == 1 and len(idx[id2]) == 1,
              f"counts={len(idx[id1])}/{len(idx[id2])}")
        check(S, "superseded reply is a superseded error",
              r1.get("ok") is False
              and (r1.get("error") or {}).get("code") == "superseded",
              str(r1)[:200])
        check(S, "superseding browse succeeds", r2.get("ok") is True,
              str(r2)[:200])
        check(S, "superseded reply arrives before successor data",
              bool(idx[id1] and idx[id2] and idx[id1][0] < idx[id2][0]),
              f"pos={idx[id1][:1]}/{idx[id2][:1]}")
        client.request("shutdown", timeout=5)
        shutdown_done = True
        client.close()
        client = None
    except Exception as ex:
        emit("FAIL", S, "limits section exception", repr(ex))
    finally:
        if client is not None and not shutdown_done:
            try:
                client.request("shutdown", timeout=3)
            except Exception:
                pass
            try:
                client.close()
            except Exception:
                pass
        srv.shutdown()


def section_slow_client():
    S = "slow-client"
    runtime = os.path.join(ROOT, "run6")
    os.makedirs(runtime, exist_ok=True)
    rc = daemonize(runtime)  # paced null (explicit diagnostic sink)
    if rc != 0:
        emit("SKIP", S, "daemonize", f"rc={rc}")
        return
    try:
        good = SockClient(sock_path(runtime))
        good.request("playUrl",
                     url="file://" + os.path.join(ROOT, "media", "fixture-tone-1.m4a"),
                     title="Tone", artist="Fixture")
        snap = good.wait_state(lambda s: s.get("state") == "playing", timeout=12)
        check(S, "playback running before request burst", snap is not None)
        # In-process transport has no socket backpressure path: a burst
        # of pipelined pings is answered in order while playback runs.
        burst = b"".join(b'{"id":%d,"cmd":"ping"}\n' % i for i in range(200))
        good.sock.sendall(burst)
        deadline = time.time() + 10
        while time.time() < deadline:
            with good.lock:
                if all(i in good.replies for i in range(200)):
                    break
            time.sleep(0.02)
        with good.lock:
            answered = sum(1 for i in range(200) if good.replies.get(i, {}).get("ok") is True)
        check(S, "pipelined request burst is answered while playing", answered == 200,
              f"answered={answered}")
        r = good.request("ping", timeout=5)
        snap = good.snapshot()
        check(S, "control plane responsive after burst",
              r.get("ok") is True)
        check(S, "playback still progressing",
              snap.get("state") in ("playing", "paused", "ended"),
              str(snap.get("state")))
        good.request("shutdown")
        good.close()
    except Exception as ex:
        emit("FAIL", S, "slow-client section exception", repr(ex))


def section_slow_and_corrupt():
    S = "robustness"
    # Corrupt DB: service must still start (degraded), not crash-loop.
    state = os.path.join(ROOT, "state-corrupt")
    os.makedirs(state, exist_ok=True)
    with open(os.path.join(state, "state.db"), "wb") as fh:
        fh.write(b"this is not a sqlite database" * 64)
    runtime = os.path.join(ROOT, "run5")
    os.makedirs(runtime, exist_ok=True)
    # NOTE: daemonize uses ROOT/state; corrupt section uses its own
    # direct spawn over stdio instead.
    env = env_for(runtime)
    p = subprocess.Popen([BIN, "--state-dir", state,
                          "--cache-dir", os.path.join(ROOT, "cache")],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, env=env)
    owned_processes.append(p)

    def read_line(timeout=10):
        p.stdout.flush() if False else None
        import select
        r, _, _ = select.select([p.stdout], [], [], timeout)
        if not r:
            return None
        line = p.stdout.readline()
        return json.loads(line) if line else None

    ready = read_line()
    check(S, "corrupt DB still becomes ready", ready is not None and ready.get("event") == "ready",
          str(ready)[:150])
    if ready is not None:
        p.stdin.write(b'{"id":1,"cmd":"diagnostics"}\n')
        p.stdin.flush()
        diag = None
        deadline = time.time() + 8
        while time.time() < deadline:
            m = read_line(timeout=3)
            if m and m.get("id") == 1:
                diag = m
                break
        cats = (diag or {}).get("result", {}).get("diagnostics", {}).get("categories", {})
        check(S, "corruption reported as degraded database",
              cats.get("database") in ("degraded", "unavailable"), str(cats))
        p.stdin.write(b'{"id":2,"cmd":"shutdown"}\n')
        p.stdin.flush()
    try:
        p.stdin.close()
    except Exception:
        pass
    try:
        p.wait(timeout=6)
    except Exception:
        p.kill()
    check(S, "corrupt-DB process exits cleanly", p.returncode is not None)


def section_ipc_contracts():
    import http.server
    import pathlib

    section = "ipc-contracts"
    runtime = os.path.join(ROOT, "contracts-run")
    os.makedirs(runtime, mode=0o700)
    slow_started = threading.Event()
    slow_release = threading.Event()
    audio_started = threading.Event()
    audio_release = threading.Event()
    seen_browse_ids = []
    seen_pages = []

    def item(track_id):
        return {"musicTwoRowItemRenderer": {"title": {"runs": [{"text": track_id}]},
                "navigationEndpoint": {"watchEndpoint": {"videoId": track_id}}}}

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Length", "100000")
            self.end_headers()
            audio_started.set()
            audio_release.wait(10)

        def do_POST(self):
            req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if self.path.startswith("/v1/player"):
                page = {}
            elif req.get("query"):
                if req["query"] == "held":
                    slow_started.set()
                    slow_release.wait(10)
                page = {"contents": [item(req["query"])]}
            else:
                token = req.get("continuation")
                if not token:
                    seen_browse_ids.append(req.get("browseId"))
                seen_pages.append(token)
                index = int(token or 0)
                tracks = [item("duplicate")] + [item(f"p{index}-{n}") for n in range(749)]
                page = {"contents": tracks}
                if index < 2:
                    page["continuations"] = [{"nextContinuationData": {
                        "continuation": str(index + 1)}}]
            body = json.dumps(page).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            try:
                self.wfile.write(body)
            except OSError:
                pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever)
    thread.start()
    port = server.server_address[1]
    env = {"VB_YT_MUSIC_PROVIDER": "innertube",
           "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{port}/v1/",
           "VB_YT_MUSIC_IDLE_MS": "250"}
    clients = []
    try:
        daemonize(runtime, extra=env)
        proc = owned_processes[-1]
        a = SockClient(sock_path(runtime))
        clients.append(a)
        first = a.send("browse", kind="search", query="held", replaceKey="search")
        if not slow_started.wait(3):
            raise TimeoutError("held browse did not reach fixture")
        # The in-process facade is one client: a newer request with the
        # same replace key supersedes the held one.
        superseding = a.send("browse", kind="search", query="other", replaceKey="search")
        check(section, "same replace key supersedes the held request",
              a.reply(first).get("error", {}).get("code") == "superseded"
              and a.reply(superseding).get("ok"))
        slow_release.set()

        r = a.request("playCollection", kind="playlist", browseId="VL-audit")
        start = a.request("queueWindow", offset=0, limit=1)["result"]
        second = a.request("queueWindow", offset=750, limit=1)["result"]
        tail = a.request("queueWindow", offset=2249, limit=1)["result"]
        first_row, second_row = start["entries"][0], second["entries"][0]
        check(section, "Play All follows all pages beyond frontend residency",
              r.get("result", {}).get("count") == 2250 and tail["length"] == 2250
              and tail["entries"][0]["track"]["id"] == "p2-748"
              and seen_browse_ids == ["VL-audit"] and seen_pages == [None, "1", "2"],
              (r, seen_browse_ids, seen_pages))
        check(section, "duplicate provider tracks retain distinct queue entry ids",
              first_row["track"]["id"] == second_row["track"]["id"] == "duplicate"
              and first_row["entryId"] != second_row["entryId"])
        r = a.request("queueMove", entryId=second_row["entryId"], toIndex=749,
                      revision=second["revision"])
        moved = a.request("queueWindow", offset=749, limit=1)["result"]["entries"][0]
        check(section, "windowed queue operation targets the authoritative position",
              r.get("ok") and moved["entryId"] == second_row["entryId"])
        r = a.request("queueMove", entryId=second_row["entryId"], toIndex=750,
                      revision=second["revision"])
        check(section, "a stale queue window cannot misdirect a move",
              r.get("error", {}).get("code") == "stale-queue")

        tone = pathlib.Path(ROOT, "media", "fixture-tone-1.m4a")
        if tone.is_file():
            outside = pathlib.Path(ROOT, "media-lookalike")
            outside.mkdir()
            renamed = outside / "fixture-tone-1.m4a"
            shutil.copyfile(tone, renamed)
            symlink = tone.parent / "escape.m4a"
            symlink.symlink_to(renamed)
            check(section, "fixture file access rejects sibling prefixes and symlink escapes",
                  all(not a.request("playUrl", url=path.as_uri()).get("ok")
                      for path in (renamed, symlink)))
            a.request("playUrl", url=f"http://127.0.0.1:{port}/blocked-audio",
                      title="Held HTTP")
            if not audio_started.wait(3):
                raise TimeoutError("FFmpeg did not reach held response")
            begin = time.monotonic()
            a.request("playUrl", url=tone.as_uri(), title="Replacement")
            replacement = a.wait_state(lambda s: s.get("track", {}).get("title") == "Replacement"
                                       and s.get("state") == "playing", timeout=3)
            check(section, "track replacement interrupts a blocked FFmpeg open",
                  replacement is not None and time.monotonic() - begin < 3)
            audio_release.set()
            a.request("stop")

        # The process owns the service: explicit quit ends it after the
        # final queue mutation, and a fresh harness restores persisted state.
        a.request("shutdown")
        proc.wait(timeout=8)
        check(section, "explicit quit exits the harness process", proc.returncode == 0)
        a.close()
        clients.remove(a)

        daemonize(runtime, extra=env)
        proc = owned_processes[-1]
        a = SockClient(sock_path(runtime))
        clients.append(a)
        check(section, "queue and stable ids restore from the prior process",
              a.hello["snapshot"]["queueLength"] == 2250
              and a.request("queueWindow", offset=749, limit=1)["result"]["entries"][0]["entryId"]
              == second_row["entryId"])
        # Pipeline both commands in one send, ahead of the queue save debounce.
        a.sock.sendall(b'{"id":901,"cmd":"queueClear"}\n{"id":902,"cmd":"shutdown"}\n')
        check(section, "immediate shutdown acknowledges the final queue mutation",
              a.reply(901).get("ok") and a.reply(902).get("ok"))
        proc.wait(timeout=5)
        a.close()
        clients.remove(a)

        daemonize(runtime, extra=env)
        a = SockClient(sock_path(runtime))
        clients.append(a)
        check(section, "final queue mutation survives shutdown before the debounce",
              a.hello["snapshot"]["queueLength"] == 0)
        a.request("shutdown")
    except Exception as error:
        emit("FAIL", section, "IPC contracts section exception", repr(error))
    finally:
        slow_release.set()
        audio_release.set()
        for client in clients:
            client.close()
        server.shutdown()
        thread.join()
        server.server_close()


def section_acquisition():
    """Exercise HTTP and cache invariants through the private backend."""
    import gzip
    import http.server
    import random
    import sqlite3
    import struct
    import zlib
    from contextlib import contextmanager
    from pathlib import Path

    S = "acquisition"
    directory = Path(ROOT) / "acquisition"
    directory.mkdir()
    payloads = _load_search_payloads()
    first_retry = threading.Event()
    clear_started = threading.Event()
    clear_release = threading.Event()
    retries = []
    calls = {}
    visitor = []
    size = 320
    rng = random.Random(134)
    pixels = b"".join(b"\x00" + rng.randbytes(size * 3) for _ in range(size))

    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def send_data(self, status, data, **headers):
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            for key, value in headers.items():
                self.send_header(key.replace("_", "-"), value)
            self.end_headers()
            try:
                self.wfile.write(data)
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            query = request.get("query", "")
            if query == "retry":
                retries.append(time.monotonic())
                if len(retries) == 1:
                    self.send_data(429, b"", Retry_After="1")
                    first_retry.set()
                    return
            if request.get("continuation"):
                visitor.append(self.headers.get("X-Goog-Visitor-Id"))
            name = "search-page2" if request.get("continuation") else "search"
            if query == "malformed":
                self.send_data(200, b"[]")
            else:
                self.send_data(200, payloads[name])

        def do_GET(self):
            calls[self.path] = calls.get(self.path, 0) + 1
            if self.path == "/oversized":
                self.send_data(200, gzip.compress(b"x" * (2 * 1024 * 1024 + 1)),
                               Content_Encoding="gzip")
                return
            if self.path == "/svg":
                self.send_data(200, b'<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"/>')
                return
            if self.path == "/clear":
                clear_started.set()
                if not clear_release.wait(5):
                    return
            self.send_data(200, png, Content_Type="image/png")

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server_thread = threading.Thread(target=server.serve_forever)
    server_thread.start()
    base = f"http://127.0.0.1:{server.server_address[1]}"

    @contextmanager
    def backend(name, state=None):
        instance = directory / name
        instance.mkdir(exist_ok=True)
        runtime = instance / "run"
        runtime.mkdir(mode=0o700, exist_ok=True)
        state = state or instance / "state"
        cache = instance / "cache"
        proc_backend = Backend(
            str(runtime), "null",
            extra={"VB_YT_MUSIC_PROVIDER": "innertube",
                   "VB_YT_MUSIC_INNERTUBE_BASE": base + "/v1/"},
            state=str(state), cache=str(cache))
        instances[str(runtime)] = proc_backend
        owned_processes.append(proc_backend.proc)
        c = None
        try:
            if not proc_backend.wait_ready(20):
                raise TimeoutError("backend harness did not become ready")
            c = SockClient(sock_path(str(runtime)))
            yield c, cache
        finally:
            try:
                if c and proc_backend.proc.poll() is None and proc_backend.alive:
                    c.request("shutdown", timeout=3)
            except Exception:
                pass
            finally:
                if c:
                    c.close()
                instances.pop(str(runtime), None)
                proc_backend.stop()

    def send(client, request_id, cmd, **fields):
        frame = {"id": request_id, "cmd": cmd, **fields}
        client.sock.sendall(json.dumps(frame).encode() + b"\n")

    def reply(client, request_id):
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            with client.lock:
                if request_id in client.replies:
                    return client.replies.pop(request_id)
            time.sleep(0.01)
        raise TimeoutError(f"request {request_id}")

    def result_path(response):
        return response.get("result", {}).get("path", "")

    try:
        with backend("network") as (client, cache):
            send(client, 10001, "browse", kind="search", query="retry")
            if not first_retry.wait(3):
                raise TimeoutError("429 fixture response")
            check(S, "another browse can complete during retry backoff",
                  client.request("browse", kind="search", query="independent").get("ok"))
            retry = reply(client, 10001)
            check(S, "429 retry honors Retry-After despite concurrent submission",
                  retry.get("ok") and len(retries) == 2 and retries[1] - retries[0] >= 0.97,
                  retries)

            metadata = client.request("browse", kind="search", query="scope owner")["result"]
            continuation = metadata["continuation"]
            rows = metadata["sections"][0]["items"]
            check(S, "metadata-only rows do not adopt nested browse IDs",
                  any(row.get("playable") is False and row["id"] == "" for row in rows))
            wrong = client.request("browse", kind="search", query="other scope",
                                   continuation=continuation)
            check(S, "continuation cannot cross query scopes", not wrong.get("ok"), wrong)
            second = client.request("browse", kind="search", query="scope owner",
                                    continuation=continuation)
            check(S, "continuation reuses the issued anonymous visitor",
                  second.get("ok") and visitor == ["fixture-visitor-0002"], visitor)
            check(S, "non-object provider JSON is rejected",
                  not client.request("browse", kind="search", query="malformed").get("ok"))

            url = base + "/shared"
            send(client, 10002, "artwork", url=url, size=80)
            send(client, 10003, "artwork", url=url, size=640)
            small, large = (result_path(reply(client, request_id)) for request_id in (10002, 10003))
            cache_path = cache / "artwork"
            originals = list(cache_path.glob("*.src"))
            check(S, "two artwork tiers share one download and original",
                  bool(small and large and small != large and calls.get("/shared") == 1
                       and len(originals) == 1), calls)
            if small and originals:
                Path(small).write_bytes(b"truncated")
                originals[0].write_bytes(b"invalid")
                recovered = result_path(client.request("artwork", url=url, size=80))
                check(S, "corrupt artwork thumbnail and original reacquire",
                      bool(recovered and Path(recovered).read_bytes().startswith(b"\xff\xd8")
                           and calls.get("/shared") == 2), calls)
            else:
                check(S, "corrupt artwork thumbnail and original reacquire", False)

            for endpoint in ("svg", "oversized"):
                response = client.request("artwork", url=f"{base}/{endpoint}", size=80)
                check(S, f"{endpoint} artwork is rejected without publication",
                      not result_path(response) and calls.get(f"/{endpoint}") == 1)
            send(client, 10004, "artwork", url=base + "/clear", size=80)
            if not clear_started.wait(3):
                raise TimeoutError("clear fixture request")
            clear = client.request("cacheClear")
            rejected = reply(client, 10004)
            clear_release.set()
            check(S, "cache clear settles inflight artwork and removes published data",
                  clear.get("ok") and not result_path(rejected) and not list(cache_path.iterdir()))
            diag = client.request("diagnostics")["result"]["diagnostics"]
            check(S, "cache clear releases HTTP and artwork accounting",
                  diag["artworkDiskBytes"] == 0 and diag["pendingIpc"] == 0)

        state = directory / "user-state"
        state.mkdir()
        db = state / "state.db"
        with sqlite3.connect(db) as connection:
            connection.executescript(
                "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);"
                "INSERT INTO meta VALUES('schema_version','1');"
                "CREATE TABLE browse_cache(key TEXT PRIMARY KEY,json TEXT,expires INT,updated INT);"
            )
            # 20 MiB encoded even though SQLite LENGTH(text) would report 10 MiB.
            connection.executemany("INSERT INTO browse_cache VALUES(?,?,0,?)",
                                   [(f"sample-{n}", "é" * (1024 * 1024), n) for n in range(10)])
        connection.close()
        with backend("write-mute", state) as (client, _):
            check(S, "repeat accepted", client.request("setRepeat", mode="one").get("ok"))
        with sqlite3.connect(db) as connection:
            latest, oldest, retained = connection.execute(
                "SELECT MAX(key), MIN(key), SUM(LENGTH(CAST(key AS BLOB)) + LENGTH(CAST(json AS BLOB)))"
                " FROM browse_cache"
            ).fetchone()
            check(S, "SQLite cache keeps newest entries within UTF-8 byte budget",
                  latest == "sample-9" and oldest != "sample-0" and retained <= 16 * 1024 * 1024,
                  (latest, oldest, retained))
        connection.close()
        with backend("read-mute", state) as (client, _):
            ready = client.request("snapshot")["result"]["snapshot"]
            check(S, "repeat restores exactly", ready.get("repeat") == "one",
                  ready.get("repeat"))
            check(S, "snapshot exposes the live stream volume mirror",
                  "volume" in ready and "muted" in ready, sorted(ready.keys()))
            check(S, "setVolume without a PipeWire stream is refused",
                  not client.request("setVolume", volume=0.5).get("ok"))

        with sqlite3.connect(db) as connection:
            connection.execute("UPDATE meta SET value='99' WHERE key='schema_version'")
        connection.close()
        original_db = db.read_bytes()
        with backend("future-schema", state) as (client, _):
            diag = client.request("diagnostics")["result"]["diagnostics"]
            check(S, "unknown schema is diagnosed and remains operational in memory",
                  diag["categories"]["database"] == "degraded"
                  and client.request("setRepeat", mode="all").get("ok"), diag["storeError"])
        check(S, "unknown schema is left byte-for-byte unchanged", db.read_bytes() == original_db)
    except Exception as error:
        emit("FAIL", S, "acquisition section exception", repr(error))
    finally:
        clear_release.set()
        server.shutdown()
        server_thread.join()
        server.server_close()



def section_activation():
    """Desktop activation without a frontend (private bus):
    the app process owns the frontend. Without an attached frontend
    CanRaise reports false and MPRIS Raise / tray Activate are
    unavailable: they never spawn a shell activator even when the old
    VIBRANIUM_SHELL_BIN variable is set. With a frontend attached they
    broadcast activateRequested and CanRaise becomes true."""
    S = "activation"
    import re as _re
    if not shutil.which("dbus-daemon") or not shutil.which("gdbus"):
        emit("SKIP", S, "private dbus tools", "dbus-daemon/gdbus unavailable")
        return
    runtime = os.path.join(ROOT, "runact")
    os.makedirs(runtime, exist_ok=True)
    bus_path = os.path.join(runtime, "bus.sock")
    fake = os.path.join(ROOT, "fake-vb-shell")
    log_path = os.path.join(ROOT, "activator.log")
    with open(fake, "w") as fh:
        fh.write(f'#!/bin/sh\necho "$@" >> {log_path}\n')
    os.chmod(fake, 0o755)
    bus_proc = subprocess.Popen(
        ["dbus-daemon", "--session", "--fork",
         f"--address=unix:path={bus_path}", "--print-pid"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    extra_env = {
        "DBUS_SESSION_BUS_ADDRESS": f"unix:path={bus_path}",
        "VIBRANIUM_SHELL_BIN": fake,
        "VB_YT_MUSIC_NO_TRAY": "",
    }

    def fake_log():
        return open(log_path).read() if os.path.exists(log_path) else ""

    def gdbus(*args, timeout=20):
        e = env_for(runtime, "null", extra_env)
        out = subprocess.run(["gdbus", *args], env=e, capture_output=True,
                             text=True, timeout=timeout)
        return out.stdout.strip(), out.stderr.strip(), out.returncode

    def can_raise():
        return gdbus("call", "--session", "--dest",
                     "org.mpris.MediaPlayer2.VibraniumYtMusic",
                     "--object-path", "/org/mpris/MediaPlayer2", "--method",
                     "org.freedesktop.DBus.Properties.Get",
                     "org.mpris.MediaPlayer2", "CanRaise")

    client = None
    try:
        rc = daemonize(runtime, "null", extra_env)
        check(S, "daemonize launcher exits 0", rc == 0, f"rc={rc}")
        deadline = time.time() + 8
        o, e, c = "", "", 1
        while time.time() < deadline:
            o, e, c = can_raise()
            if c == 0:
                break
            time.sleep(0.05)
        check(S, "CanRaise false with no frontend even when VIBRANIUM_SHELL_BIN is set",
              c == 0 and "false" in o, f"{o} {e}")
        gdbus("call", "--session", "--dest",
              "org.mpris.MediaPlayer2.VibraniumYtMusic",
              "--object-path", "/org/mpris/MediaPlayer2", "--method",
              "org.mpris.MediaPlayer2.Raise")
        time.sleep(0.8)
        check(S, "MPRIS Raise without a frontend spawns no shell activator",
              fake_log() == "", fake_log())
        # Tray Activate via the SNI object on its unique bus name.
        o, e, c = gdbus("call", "--session", "--dest", "org.freedesktop.DBus",
                        "--object-path", "/org/freedesktop/DBus", "--method",
                        "org.freedesktop.DBus.ListNames")
        dest = None
        for nm in _re.findall(r":1\.\d+", o):
            oo, ee, cc = gdbus("call", "--session", "--dest", nm,
                               "--object-path", "/StatusNotifierItem", "--method",
                               "org.freedesktop.DBus.Properties.Get",
                               "org.kde.StatusNotifierItem", "Menu")
            if cc == 0 and "StatusNotifierItem/Menu" in oo:
                dest = nm
                break
        check(S, "SNI item visible on private bus", dest is not None)
        if dest:
            gdbus("call", "--session", "--dest", dest,
                  "--object-path", "/StatusNotifierItem", "--method",
                  "org.kde.StatusNotifierItem.Activate", "0", "0")
            time.sleep(0.8)
            check(S, "Tray Activate without a frontend spawns no shell activator",
                  fake_log() == "", fake_log())
            # Hosts request GetLayout(0) and attach the tree to the id it
            # returns: the root must be 0 or the host's menu stays empty.
            lo, le, lc = gdbus("call", "--session", "--dest", dest, "--object-path",
                               "/StatusNotifierItem/Menu", "--method",
                               "com.canonical.dbusmenu.GetLayout", "--", "0", "-1", "[]")
            labels = _re.findall(r"'label': <'([^']+)'>", lo)
            check(S, "tray menu layout is rooted at id 0 with its entries",
                  lc == 0 and lo.startswith("(uint32") and _re.search(r"^\(uint32 \d+, \(0,", lo) is not None
                  and labels == ["Open", "Play/Pause", "Next", "Previous", "Quit"], (lo[:160], le[:160]))
        # Frontend attaches: CanRaise flips true and Raise broadcasts.
        client = SockClient(sock_path(runtime))
        client.request("clientAttached")
        o, e, c = can_raise()
        check(S, "CanRaise true with an attached frontend",
              c == 0 and "true" in o, f"{o} {e}")
        gdbus("call", "--session", "--dest",
              "org.mpris.MediaPlayer2.VibraniumYtMusic",
              "--object-path", "/org/mpris/MediaPlayer2", "--method",
              "org.mpris.MediaPlayer2.Raise")
        deadline = time.time() + 3
        seen = 0
        while time.time() < deadline:
            with client.lock:
                seen = sum(ev.get("event") == "activateRequested"
                           for ev in client.events)
            if seen >= 1:
                break
            time.sleep(0.03)
        check(S, "Raise broadcasts to attached frontend", seen >= 1, seen)
        if dest:
            gdbus("call", "--session", "--dest", dest,
                  "--object-path", "/StatusNotifierItem", "--method",
                  "org.kde.StatusNotifierItem.Activate", "0", "0")
            deadline = time.time() + 3
            while time.time() < deadline and seen < 2:
                with client.lock:
                    seen = sum(ev.get("event") == "activateRequested"
                               for ev in client.events)
                time.sleep(0.03)
            check(S, "Tray Activate broadcasts to attached frontend", seen >= 2, seen)
        time.sleep(0.3)
        check(S, "no shell activator spawn in any case", fake_log() == "", fake_log())
        client.request("clientDetached")
        o, e, c = can_raise()
        check(S, "CanRaise returns false after frontend detach",
              c == 0 and "false" in o, f"{o} {e}")
        client.request("shutdown")
        client.close()
        client = None
    except Exception as ex:
        emit("FAIL", S, "activation section exception", repr(ex))
    finally:
        if client is not None:
            try:
                client.request("shutdown", timeout=3)
                client.close()
            except Exception:
                pass
        try:
            bus_pid = int(bus_proc.stdout.read().strip())
            os.kill(bus_pid, signal.SIGTERM)
        except Exception:
            pass


def section_tray_toggle():
    """Toggling trayEnabled applies live (private bus): the SNI item owns
    a dedicated org.kde.StatusNotifierItem-<pid>-<id> bus name while
    enabled. StatusNotifierWatcher tracks items by that name and drops
    them when it leaves the bus, so disabling the tray must release the
    name, and re-enabling must acquire a new one, without a restart."""
    S = "tray-toggle"
    import re as _re
    if not (shutil.which("dbus-daemon") and shutil.which("gdbus")
            and shutil.which("dbus-test-tool")):
        emit("SKIP", S, "private dbus tools",
             "dbus-daemon/gdbus/dbus-test-tool unavailable")
        return
    runtime = os.path.join(ROOT, "runtray")
    os.makedirs(runtime, exist_ok=True)
    bus_path = os.path.join(runtime, "bus.sock")
    bus_proc = subprocess.Popen(
        ["dbus-daemon", "--session", "--fork",
         f"--address=unix:path={bus_path}", "--print-pid"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    extra_env = {
        "DBUS_SESSION_BUS_ADDRESS": f"unix:path={bus_path}",
        "VB_YT_MUSIC_NO_TRAY": "",
    }
    watcher = None
    client = None

    def gdbus(*args, timeout=20):
        e = env_for(runtime, "null", extra_env)
        out = subprocess.run(["gdbus", *args], env=e, capture_output=True,
                             text=True, timeout=timeout)
        return out.stdout.strip(), out.stderr.strip(), out.returncode

    def bus_names():
        o, _, c = gdbus("call", "--session", "--dest", "org.freedesktop.DBus",
                        "--object-path", "/org/freedesktop/DBus", "--method",
                        "org.freedesktop.DBus.ListNames")
        return _re.findall(r"org\.kde\.StatusNotifierItem-\d+-\d+", o) if c == 0 else []

    def tray_health(expected):
        deadline = time.monotonic() + 5
        status = None
        while time.monotonic() < deadline:
            diag = client.request("diagnostics")
            status = (diag.get("result", {}).get("diagnostics", {})
                      .get("categories", {}).get("tray"))
            if status == expected:
                return True
            time.sleep(0.05)
        return False

    try:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and not os.path.exists(bus_path):
            time.sleep(0.02)
        watcher = subprocess.Popen(
            ["dbus-test-tool", "echo", "--session",
             "--name=org.kde.StatusNotifierWatcher"],
            env=env_for(runtime, "null", extra_env),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            o, _, c = gdbus("call", "--session", "--dest",
                            "org.freedesktop.DBus", "--object-path",
                            "/org/freedesktop/DBus", "--method",
                            "org.freedesktop.DBus.NameHasOwner",
                            "org.kde.StatusNotifierWatcher")
            if c == 0 and "true" in o:
                break
            time.sleep(0.05)
        rc = daemonize(runtime, "null", extra_env)
        check(S, "daemonize launcher exits 0", rc == 0, f"rc={rc}")
        client = SockClient(sock_path(runtime))
        check(S, "tray registers with the private watcher", tray_health("ok"))
        names = bus_names()
        check(S, "enabled tray owns a StatusNotifierItem bus name",
              len(names) == 1, names)
        first = names[0] if names else ""
        if first:
            o, e, c = gdbus("call", "--session", "--dest", first,
                            "--object-path", "/StatusNotifierItem", "--method",
                            "org.freedesktop.DBus.Properties.Get",
                            "org.kde.StatusNotifierItem", "Menu")
            check(S, "the SNI bus name serves the StatusNotifierItem object",
                  c == 0 and "StatusNotifierItem/Menu" in o, f"{o} {e}")
        off = client.request("settingsSet", key="trayEnabled", value=False)
        check(S, "trayEnabled=false is accepted live",
              off.get("ok") is True
              and off.get("result", {}).get("settings", {}).get("trayEnabled") is False,
              off)
        check(S, "disabling the tray unregisters it from the watcher",
              tray_health("unavailable"))
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and bus_names():
            time.sleep(0.05)
        check(S, "disabling the tray releases the SNI bus name",
              first not in bus_names(), bus_names())
        if first:
            o, e, c = gdbus("call", "--session", "--dest", first,
                            "--object-path", "/StatusNotifierItem", "--method",
                            "org.freedesktop.DBus.Properties.Get",
                            "org.kde.StatusNotifierItem", "Menu")
            check(S, "the released SNI bus name no longer resolves", c != 0, o)
        on = client.request("settingsSet", key="trayEnabled", value=True)
        check(S, "trayEnabled=true is accepted live",
              on.get("ok") is True
              and on.get("result", {}).get("settings", {}).get("trayEnabled") is True,
              on)
        check(S, "re-enabling the tray registers it again", tray_health("ok"))
        deadline = time.monotonic() + 5
        second_names = []
        while time.monotonic() < deadline:
            second_names = bus_names()
            if len(second_names) == 1 and second_names[0] != first:
                break
            time.sleep(0.05)
        check(S, "re-enabling the tray owns a new SNI bus name",
              len(second_names) == 1 and second_names[0] != first,
              (first, second_names))
        if second_names:
            o, e, c = gdbus("call", "--session", "--dest", second_names[0],
                            "--object-path", "/StatusNotifierItem", "--method",
                            "org.freedesktop.DBus.Properties.Get",
                            "org.kde.StatusNotifierItem", "Menu")
            check(S, "the new SNI bus name serves the item",
                  c == 0 and "StatusNotifierItem/Menu" in o, f"{o} {e}")
        client.request("shutdown")
        client.close()
        client = None
    except Exception as ex:
        emit("FAIL", S, "tray toggle section exception", repr(ex))
    finally:
        if client is not None:
            try:
                client.request("shutdown", timeout=3)
                client.close()
            except Exception:
                pass
        if watcher is not None:
            stop_process(watcher)
        try:
            bus_pid = int(bus_proc.stdout.read().strip())
            os.kill(bus_pid, signal.SIGTERM)
        except Exception:
            pass


def section_discord_presence():
    """Run the real backend against a private Discord IPC peer."""
    import sqlite3
    from pathlib import Path

    S = "discord-presence"
    runtime = os.path.join(ROOT, "rpc-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    media = Path(ROOT) / "media"
    tone = media / "fixture-rpc.m4a"
    subprocess.run(["ffmpeg", "-y", "-v", "error", "-stream_loop", "4", "-i",
                    str(media / "fixture-tone-1.m4a"), "-c", "copy", str(tone)],
                   check=True, timeout=15)
    app_id = "1582049669947588620"
    ready = {"cmd": "DISPATCH", "evt": "READY"}

    def frame(opcode, value):
        body = json.dumps(value).encode()
        return struct.pack("<II", opcode, len(body)) + body

    def receive(peer):
        def exact(length):
            data = bytearray()
            while len(data) < length:
                part = peer.recv(length - len(data))
                if not part:
                    raise EOFError("Discord IPC peer closed the connection")
                data.extend(part)
            return data

        opcode, size = struct.unpack("<II", exact(8))
        return opcode, json.loads(exact(size))

    def accept_rpc(listener):
        peer, _ = listener.accept()
        peer.settimeout(8)
        check(S, "RPC handshake uses the built-in Application ID",
              receive(peer) == (0, {"v": 1, "client_id": app_id}))
        packet = frame(3, {"ping": "probe"})
        peer.sendall(packet[:5])
        peer.sendall(packet[5:] + frame(1, ready))
        check(S, "a fragmented ping preceding READY receives a pong",
              receive(peer) == (4, {"ping": "probe"}))
        return peer

    def activity(peer):
        opcode, message = receive(peer)
        assert opcode == 1 and message["cmd"] == "SET_ACTIVITY" and message["args"]["pid"] > 0
        return message["args"]["activity"]

    client = None
    try:
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(os.path.join(runtime, "discord-ipc-3"))
            listener.listen()
            daemonize(runtime)
            service = owned_processes[-1]
            client = SockClient(sock_path(runtime))
            settings = client.request("settingsGet")["result"]
            check(S, "sharing defaults to off and Settings exposes only the toggle",
                  settings["discordPresence"] is False and "discordApplicationId" not in settings
                  and not client.request("settingsSet", key="discordApplicationId", value="1")["ok"])
            client.request("playTracks", tracks=[{"id": "fixture-rpc", "title": "Fixture Song",
                                                  "artist": "Fixture Artist", "album": "Fixture Album"}])
            assert client.wait_state(lambda s: s.get("state") == "playing", timeout=5)
            listener.settimeout(0.25)
            try:
                with listener.accept()[0]:
                    check(S, "disabled playback opens no Discord connection", False)
            except socket.timeout:
                check(S, "disabled playback opens no Discord connection", True)

            listener.settimeout(10)
            assert client.request("settingsSet", key="discordPresence", value=True)["ok"]
            with accept_rpc(listener) as peer:
                presence = activity(peer)
                check(S, "enabling publishes Listening to YouTube Music with track timing",
                      presence["type"] == 2 and presence["name"] == "YouTube Music"
                      and presence["details"] == "Fixture Song"
                      and presence["state"] == "Fixture Artist · Fixture Album"
                      and 29 <= presence["timestamps"]["end"] - presence["timestamps"]["start"] <= 31
                      and "buttons" not in presence, presence)
                client.request("pause")
                check(S, "pausing clears the activity", activity(peer) is None)
            listener.settimeout(5.5)
            try:
                with listener.accept()[0]:
                    check(S, "Discord stays disconnected while paused", False)
            except socket.timeout:
                check(S, "Discord stays disconnected while paused", True)
            listener.settimeout(10)
            client.request("play")
            with accept_rpc(listener) as peer:
                resumed = activity(peer)
                check(S, "resuming restores timing from the playhead",
                      resumed["name"] == "YouTube Music" and resumed["details"] == "Fixture Song"
                      and resumed["state"] == presence["state"]
                      and resumed["timestamps"]["start"] >= presence["timestamps"]["start"] + 3,
                      resumed)
            with accept_rpc(listener) as peer:
                check(S, "Discord reconnect receives the playing track",
                      activity(peer)["details"] == "Fixture Song")
                client.request("settingsSet", key="discordPresence", value=False)
                check(S, "disabling clears the activity and closes the socket",
                      activity(peer) is None and not peer.recv(1))
            client.request("settingsSet", key="discordPresence", value=True)
            with accept_rpc(listener) as peer:
                check(S, "re-enabling republishes the playing track",
                      activity(peer)["details"] == "Fixture Song")
                client.request("stop")
                check(S, "stopping clears the activity", activity(peer) is None)
                client.request("play")
                check(S, "starting playback again restores the activity",
                      activity(peer)["details"] == "Fixture Song")
                client.request("shutdown")
                check(S, "shutdown clears the activity", activity(peer) is None)
            client.close()
            client = None
            service.wait(timeout=8)

            with sqlite3.connect(os.path.join(runtime, "state", "state.db")) as db:
                db.execute("UPDATE settings SET json = json_set(json, '$.discordApplicationId', '1')")
            daemonize(runtime)
            client = SockClient(sock_path(runtime))
            settings = client.request("settingsGet")["result"]
            check(S, "the toggle survives restart and the old Application ID is removed",
                  settings["discordPresence"] is True and "discordApplicationId" not in settings)
            client.request("play")
            with accept_rpc(listener) as peer:
                check(S, "restored playback uses the built-in application",
                      activity(peer)["details"] == "Fixture Song")
            client.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "Discord IPC section exception", repr(error))
    finally:
        if client:
            client.close()


def section_provider_contract():
    """Typed provider contract through the real daemon in InnerTube mode
    against a local fake: capability publication, anonymous playback via
    the unofficial player path (visitor bootstrap, one player request per
    resolution, profile User-Agent on media), the delivery boundary and
    typed denials without client hopping, the server-enforced pre-roll
    window and its cancellation, secret-free snapshots/diagnostics,
    typed browse failures, member-only collection continuation and MPRIS
    metadata on a private session bus."""
    S = "provider-contract"
    import base64
    import http.server
    from pathlib import Path

    fixtures = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                             "../../../../../src/apps/yt-music/fixtures"))

    def load(name):
        with open(os.path.join(fixtures, name), "rb") as fh:
            return fh.read()

    media = {"251": os.path.join(ROOT, "media", "fixture-tone-2.webm"),
             "140": os.path.join(ROOT, "media", "fixture-tone-1.m4a")}
    try:
        playlist, playlist2 = load("live-playlist.json"), load("live-playlist-continuation.json")
        player_ok = json.loads(load("player-ok.json"))
        player_age = load("player-age.json")
        player_protected = load("player-protected-only.json")
        for path in media.values():
            os.stat(path)
    except OSError as error:
        emit("SKIP", S, "provider fixtures and generated media present", repr(error))
        return
    page3 = json.dumps({"onResponseReceivedActions": [{"appendContinuationItemsAction": {
        "continuationItems": [{"musicResponsiveListItemRenderer": {
            "flexColumns": [{"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [
                {"text": "Last", "navigationEndpoint": {"watchEndpoint": {"videoId": "fixturePl04"}}}]}}}],
            "playlistItemData": {"videoId": "fixturePl04"}}}]}}]}).encode()
    hits = []
    media_hits = []
    lock = threading.Lock()
    port_box = []
    cover = base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEUlEQVR4nGPInrMKjhiI4wAAvAIbEYmIH9QAAAAASUVORK5CYII=")

    def player_for(video_id, preroll_ms=0):
        body = json.loads(json.dumps(player_ok))
        for f in body["streamingData"]["adaptiveFormats"]:
            f["url"] = f"http://127.0.0.1:{port_box[0]}/media/{f['itag']}?v={video_id}"
        if preroll_ms:
            body["adPlacements"] = [{"adPlacementRenderer": {
                "config": {"adPlacementConfig": {"kind": "AD_PLACEMENT_KIND_START"}},
                "renderer": {"instreamVideoAdRenderer": {"skipOffsetMilliseconds": preroll_ms}}}}]
        return json.dumps(body).encode()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def reply(self, status, data, ctype="application/json"):
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

        def do_GET(self):
            if self.path.startswith("/art/"):
                self.reply(200, cover, "image/png")
                return
            itag = self.path.split("?")[0].rsplit("/", 1)[-1]
            with lock:
                media_hits.append((time.monotonic(), self.path, self.headers.get("User-Agent", "")))
            path = media.get(itag)
            if not path:
                self.reply(404, b"")
                return
            data = open(path, "rb").read()
            rng = self.headers.get("Range", "")
            if rng.startswith("bytes="):
                start = int(rng[6:].split("-")[0] or 0)
                part = data[start:]
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{len(data) - 1}/{len(data)}")
                self.send_header("Content-Length", str(len(part)))
                self.send_header("Accept-Ranges", "bytes")
                self.end_headers()
                try:
                    self.wfile.write(part)
                except OSError:
                    pass
                return
            self.reply(200, data, "audio/webm" if itag == "251" else "audio/mp4")

        def do_POST(self):
            raw = self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}"
            req = json.loads(raw)
            endpoint = self.path.split("?", 1)[0].rsplit("/", 1)[-1]
            token = req.get("continuation", "")
            with lock:
                hits.append({"endpoint": endpoint, "browseId": req.get("browseId"), "token": token,
                             "videoId": req.get("videoId"), "raw": raw, "at": time.monotonic(),
                             "ua": self.headers.get("User-Agent", ""),
                             "visitor": self.headers.get("X-Goog-Visitor-Id", ""),
                             "client": self.headers.get("X-YouTube-Client-Name", "")})
            if endpoint == "visitor_id":
                self.reply(200, b'{"responseContext":{"visitorData":"fixtureVisitor0"}}')
            elif endpoint == "player":
                vid = req.get("videoId", "")
                self.reply(200, player_age if vid == "fixtureAge1" else player_protected
                           if vid == "fixtureProt" else player_for(vid, 1500 if vid.startswith("fixturePre") else 0))
            elif req.get("query") == "limited":
                self.reply(429, b'{"error":{"code":429}}')
            elif req.get("browseId") == "VLmissing":
                self.reply(404, b'{"error":{"code":404}}')
            elif req.get("browseId") == "VLgarbled":
                self.reply(200, b'{"unexpected": true}')
            elif token == "fixture-playlist-members-2":
                self.reply(200, playlist2)
            elif token == "fixture-playlist-members-3":
                self.reply(200, page3)
            elif token:
                self.reply(400, b'{"error":{"code":400}}')
            else:
                artwork_base = f"http://127.0.0.1:{port_box[0]}/art/".encode()
                self.reply(200, playlist.replace(b"https://example.invalid/art/", artwork_base))

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port_box.append(server.server_address[1])
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    runtime = os.path.join(ROOT, "pc-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    client = None
    bus = None

    def mpris_metadata():
        return subprocess.check_output(
            ["gdbus", "call", "--session", "--dest", "org.mpris.MediaPlayer2.VibraniumYtMusic",
             "--object-path", "/org/mpris/MediaPlayer2", "--method",
             "org.freedesktop.DBus.Properties.Get", "org.mpris.MediaPlayer2.Player", "Metadata"],
            env=env_for(runtime, "null", extra), text=True, timeout=5)

    def players():
        with lock:
            return [h for h in hits if h["endpoint"] == "player"]

    def snapshot():
        return client.request("snapshot").get("result", {}).get("snapshot", {})

    def wait_snapshot(pred, timeout):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            snap = snapshot()
            if pred(snap):
                return snap
            time.sleep(0.05)
        return snapshot()

    try:
        extra = {
            "VB_YT_MUSIC_PROVIDER": "innertube",
            "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{port_box[0]}/v1/",
            "GIO_USE_VFS": "local",
        }
        if shutil.which("dbus-daemon") and shutil.which("gdbus"):
            bus = subprocess.Popen(
                ["dbus-daemon", "--session", "--nofork", "--address=unix:tmpdir=/tmp",
                 "--print-address=1"], env=env_for(runtime), stdout=subprocess.PIPE, text=True)
            extra["DBUS_SESSION_BUS_ADDRESS"] = bus.stdout.readline().strip()
            bus.stdout.close()
            if not extra["DBUS_SESSION_BUS_ADDRESS"]:
                raise RuntimeError("private MPRIS session bus did not start")
        else:
            emit("SKIP", S, "MPRIS metadata", "dbus-daemon/gdbus unavailable")
        daemonize(runtime, extra=extra)
        client = SockClient(sock_path(runtime))
        caps = client.hello["snapshot"].get("capabilities", {})
        check(S, "the handshake snapshot publishes anonymous playback capabilities",
              caps.get("providerMode") == "innertube" and caps.get("anonymousBrowse") is True
              and caps.get("playback") is True and caps.get("seeking") is True
              and "playbackReason" not in caps and caps.get("authenticated") is False
              and caps.get("signInAvailable") is True, caps)
        diag = client.request("diagnostics").get("result", {}).get("diagnostics", {})
        check(S, "diagnostics and settings carry the same capabilities",
              diag.get("capabilities") == caps
              and client.request("settingsGet").get("result", {}).get("capabilities") == caps)

        page = client.request("browse", kind="playlist", browseId="VLfixture")
        result = page.get("result", {})
        tracks = [i for s in result.get("sections", []) for i in s.get("items", [])]
        check(S, "a playlist page carries its header title and member-shelf continuation",
              page.get("ok") and result.get("title") == "Synthetic Playlist" and len(tracks) == 2
              and tracks[0].get("artist") == "Lead & Guest" and tracks[0].get("album") == "Collab Album"
              and result.get("continuation", "").endswith("fixture-playlist-members-2"), str(page)[:240])

        r = client.request("playCollection", kind="playlist", browseId="VLfixture")
        window = client.request("queueWindow", offset=0, limit=10).get("result", {})
        ids = [e["track"]["id"] for e in window.get("entries", [])]
        with lock:
            tokens = [h["token"] for h in hits if h["token"]]
        check(S, "Play All follows member pages only, never the related-playlists token",
              r.get("result", {}).get("count") == 4
              and ids == ["fixturePl01", "fixturePl02", "fixturePl03", "fixturePl04"]
              and "fixture-related-playlists" not in tokens, (r, ids, tokens))

        snap = wait_snapshot(lambda s: s.get("state") in ("playing", "error"), 10)
        first_pos = snap.get("positionSec", 0)
        time.sleep(1.2)
        later = snapshot()
        check(S, "anonymous InnerTube playback decodes and advances",
              snap.get("state") == "playing" and later.get("state") == "playing"
              and later.get("positionSec", 0) > first_pos + 0.6
              and later.get("track", {}).get("id") == "fixturePl01",
              {"state": later.get("state"), "err": later.get("errorCode"), "pos": later.get("positionSec")})
        with lock:
            visitors = [h for h in hits if h["endpoint"] == "visitor_id"]
            gets = list(media_hits)
        p = players()
        body = json.loads(p[0]["raw"]) if p else {}
        client_ctx = body.get("context", {}).get("client", {})
        # The visitor is reused from metadata responses when present
        # (the fixtures carry one), so a bootstrap is at most one request.
        per_video = {}
        for hit in p:
            per_video[hit["videoId"]] = per_video.get(hit["videoId"], 0) + 1
        check(S, "at most one visitor bootstrap, then one player request per track with the fixed profile",
              len(visitors) <= 1 and len(p) >= 1 and p[0]["videoId"] == "fixturePl01"
              and all(v == 1 for v in per_video.values())
              and client_ctx.get("clientName") == "VISIONOS" and client_ctx.get("visitorData") == "fixtureVisitor0"
              and p[0]["visitor"] == "fixtureVisitor0" and p[0]["client"] == "101"
              and p[0]["ua"] == client_ctx.get("userAgent"),
              (len(visitors), len(p), client_ctx.get("clientName")))
        check(S, "the player request asserts no content confirmation, player state or attestation",
              p and not any(k in p[0]["raw"] for k in
                            (b"contentCheckOk", b"racyCheckOk", b"signatureTimestamp", b"poToken",
                             b"serviceIntegrityDimensions")))
        check(S, "media is fetched as the selected Opus format with the profile User-Agent",
              gets and all("/media/251" in g[1] for g in gets) and all(g[2] == client_ctx.get("userAgent")
                                                                       for g in gets), [g[1] for g in gets][:3])
        blob = json.dumps(later) + json.dumps(client.request("diagnostics"))
        check(S, "snapshots and diagnostics never expose the media URL",
              "/media/" not in blob and "fixtureVisitor0" not in blob)

        if bus:
            art_snapshot = client.wait_state(
                lambda s: s.get("track", {}).get("id") == "fixturePl01"
                and s["track"].get("artworkPath"), timeout=5) or {}
            art = art_snapshot.get("track", {}).get("artworkPath")
            metadata = mpris_metadata()
            check(S, "MPRIS exports the current cached cover as a file URL",
                  art and Path(art).is_file()
                  and f"'mpris:artUrl': <'{Path(art).as_uri()}'>" in metadata,
                  metadata)
            check(S, "MPRIS exports ordered artist credits, album and the public track link",
                  "'xesam:artist': <['Lead', 'Guest']>" in metadata
                  and "'xesam:album': <'Collab Album'>" in metadata
                  and "'xesam:url': <'https://music.youtube.com/watch?v=fixturePl01'>" in metadata
                  and "/media/" not in metadata and "fixtureVisitor0" not in metadata,
                  metadata)

        # Denials are final: one player request, no other client, no advance.
        before = len(players())
        client.request("playTracks", tracks=[{"id": "fixtureAge1", "title": "Gated", "kind": "track",
                                              "videoType": "song", "artist": "Fallback artist"},
                                             {"id": "fixturePl02", "title": "Next", "kind": "track"}])
        snap = wait_snapshot(lambda s: s.get("state") == "error", 5)
        check(S, "an age-gated track is a typed, final, track-scoped denial",
              snap.get("errorCode") == "age-restricted" and snap.get("errorScope") == "track"
              and snap.get("errorRetryable") is False and snap.get("wantPlay") is False
              and snap.get("track", {}).get("id") == "fixtureAge1", snap.get("errorCode"))
        time.sleep(0.3)
        check(S, "a denial makes exactly one player request and never hops clients",
              len(players()) == before + 1 and {h["client"] for h in players()} == {"101"},
              len(players()) - before)
        if bus:
            metadata = mpris_metadata()
            check(S, "MPRIS falls back to one artist and drops the previous album and cover",
                  "'xesam:artist': <['Fallback artist']>" in metadata
                  and "'xesam:url': <'https://music.youtube.com/watch?v=fixtureAge1'>" in metadata
                  and "xesam:album" not in metadata and "mpris:artUrl" not in metadata,
                  metadata)
        client.request("playTracks", tracks=[{"id": "fixtureProt", "title": "Protected", "kind": "track"}])
        snap = wait_snapshot(lambda s: s.get("state") == "error", 5)
        check(S, "player-code-dependent formats are refused, not deciphered",
              snap.get("errorCode") == "provider-integration-unsupported", snap.get("errorCode"))

        # Server-enforced pre-roll window, then cancellation inside it.
        with lock:
            media_before = len(media_hits)
        client.request("playTracks", tracks=[{"id": "fixturePre1", "title": "Pre", "kind": "track"}])
        snap = wait_snapshot(lambda s: s.get("state") == "playing", 6)
        with lock:
            pre_player = [h["at"] for h in hits if h["endpoint"] == "player" and h["videoId"] == "fixturePre1"]
            first_get = [g[0] for g in media_hits[media_before:]]
        waited = (first_get[0] - pre_player[0]) if pre_player and first_get else 0
        check(S, "media is requested only after the server's pre-roll window",
              snap.get("state") == "playing" and waited >= 1.4, round(waited, 2))
        with lock:
            media_before = len(media_hits)
        client.request("playTracks", tracks=[{"id": "fixturePre2", "title": "Pre", "kind": "track"}])
        wait_snapshot(lambda s: s.get("state") == "resolving", 3)
        time.sleep(0.3)
        client.request("stop")
        time.sleep(2.0)
        with lock:
            late = media_hits[media_before:]
        check(S, "stopping inside the pre-roll window cancels the resolution",
              not late and snapshot().get("state") == "idle", len(late))

        def code(**args):
            return client.request("browse", **args).get("error", {}).get("code")

        check(S, "HTTP 429 is reported as rate-limited", code(kind="search", query="limited") == "rate-limited")
        check(S, "HTTP 404 is reported as content-unavailable",
              code(kind="playlist", browseId="VLmissing") == "content-unavailable")
        check(S, "an unrecognized body is reported as provider-response-incompatible",
              code(kind="playlist", browseId="VLgarbled") == "provider-response-incompatible")
        check(S, "a continuation from another context is rejected locally",
              code(kind="playlist", browseId="VLother",
                   continuation=result.get("continuation", "x")) == "invalid-continuation")
        if bus:
            client.request("playUrl", url=Path(media["251"]).as_uri(), title="Direct fixture")
            direct = client.wait_state(lambda s: s.get("track", {}).get("title") == "Direct fixture",
                                       timeout=5)
            metadata = mpris_metadata()
            check(S, "MPRIS omits the track link for a direct source",
                  direct and "'xesam:title': <'Direct fixture'>" in metadata
                  and "xesam:url" not in metadata, metadata)
        client.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "provider contract section exception", repr(error))
    finally:
        if client:
            client.close()
        if bus:
            stop_process(bus)
        server.shutdown()
        server.server_close()

def section_source_recovery():
    """ source lifetime against a local HTTP fixture that really
    injects failures: each scenario arms one cut at an absolute file
    offset (independent of FFmpeg's Range requests), and fixture URLs
    carry the provider's resolution number (?r=N), so a renewal (new
    resolution) is distinguishable from a reopen (same URL). Paced null
    sink (explicit diagnostic mode). Scenarios: expiration renewal,
    explicit denial, transport reopen, failure while paused (intent
    preserved), replacement during renewal, and the per-segment cap."""
    S = "source-recovery"
    import http.server as _hs
    import urllib.parse as _up

    media = os.path.join(ROOT, "media")
    tone2_m4a = os.path.join(media, "fixture-tone-2.m4a")
    if not os.path.exists(tone2_m4a) and shutil.which("ffmpeg"):
        subprocess.run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i",
                        "sine=frequency=660:duration=6", "-c:a", "aac", "-b:a",
                        "128k", tone2_m4a], check=True)
    if not os.path.exists(os.path.join(media, "fixture-tone-1.m4a")):
        emit("SKIP", S, "source recovery", "fixture media unavailable")
        return
    lock = threading.Lock()
    st = {}

    def reset(**kw):
        with lock:
            st.clear()
            st.update(log=[], deny=False, deny_first=0, deny_after_cut=False,
                      cut=None, cuts_left=0, cut_done=0, delay_file=None, delay=0.0)
            st.update(kw)

    def requests(name=None):
        with lock:
            return [e for e in st["log"] if name is None or e["file"] == name]

    class Handler(_hs.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            parts = _up.urlsplit(self.path)
            name = os.path.basename(parts.path)
            fpath = os.path.join(media, name)
            if not os.path.exists(fpath):
                self.send_response(404); self.end_headers(); return
            data = open(fpath, "rb").read()
            rng = self.headers.get("Range", "")
            start = int(rng[6:].split("-")[0] or 0) if rng.startswith("bytes=") else 0
            with lock:
                after_cut = st["cut_done"] > 0
                entry = {"t": time.monotonic(), "file": name, "start": start, "after_cut": after_cut,
                         "r": _up.parse_qs(parts.query).get("r", [""])[0]}
                st["log"].append(entry)
                # deny_after_cut models an expired/refused original URL: it
                # refuses reconnects to the old resolution (r=1) while a
                # fresh resolution (r=2) is accepted.
                deny = st["deny"] or (st.get("deny_after_cut") and after_cut
                                      and entry["r"] != "2")
                if st.get("deny_first", 0) > 0:
                    deny = True
                    st["deny_first"] -= 1
                cut = st["cut"] if st["cuts_left"] > 0 else None
                if cut:
                    st["cuts_left"] -= 1
                delay = st["delay"] if after_cut and st["delay_file"] == name else 0.0
            if deny:
                self.send_response(403); self.end_headers(); return
            if delay:
                time.sleep(delay)
            end = len(data) - 1
            stop = end + 1
            if cut:
                stop = max(start + 1024, int(len(data) * cut["at"]))
            self.send_response(206 if rng else 200)
            if rng:
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
            self.send_header("Content-Length", str(end - start + 1))
            self.send_header("Content-Type", "audio/mp4")
            self.end_headers()
            try:
                self.wfile.write(data[start:stop])
                self.wfile.flush()
                if cut:
                    time.sleep(cut["hold"])
                    with lock:
                        st["cut_done"] += 1
                    self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    srv = _hs.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    prefix = f"http://127.0.0.1:{srv.server_address[1]}"
    tone = {"id": "fixture-tone-1", "title": "Tone", "artist": "Fix", "durationSec": 6, "kind": "track"}
    tone2 = {"id": "fixture-tone-2", "title": "Tone2", "artist": "Fix", "durationSec": 6, "kind": "track"}

    def fresh_client(tag, expire_sec):
        runtime = os.path.join(ROOT, f"sr-{tag}")
        os.makedirs(runtime, exist_ok=True)
        extra = {"VB_YT_MUSIC_FIXTURE_URL_PREFIX": prefix}
        if expire_sec:
            extra["VB_YT_MUSIC_FIXTURE_EXPIRE_SEC"] = str(expire_sec)
        return SockClient(sock_path(runtime)) if daemonize(runtime, "null", extra) == 0 else None

    def latest(c, pred, timeout):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            snap = c.snapshot()
            if pred(snap):
                return snap
            time.sleep(0.05)
        return None

    def follow(c, pred, timeout):
        """Polls until pred; returns (snapshot|None, largest backwards
        position jump). A restart from 0 would show a drop of the
        position reached before the failure (> 0.5 s)."""
        deadline = time.monotonic() + timeout
        prev, drop = 0.0, 0.0
        while time.monotonic() < deadline:
            snap = c.snapshot()
            pos = snap.get("positionSec", 0) or 0
            if snap.get("state") in ("playing", "paused"):
                drop = max(drop, prev - pos)
                prev = max(prev, pos)
            if pred(snap):
                return snap, drop
            time.sleep(0.05)
        return None, drop

    def past_cut(snap):
        # The cut withholds everything after 40% (~2.4 s of 6 s): a
        # position beyond 3.5 s is only reachable through recovery.
        return snap.get("state") == "playing" and snap.get("positionSec", 0) > 3.5

    clients = []
    try:
        # 1. Expiration: the cut is observed after the 1 s descriptor
        # deadline, so exactly one renewal (new resolution r=2) resumes
        # by Range near the playback position.
        reset(cut={"at": 0.4, "hold": 1.5}, cuts_left=1, deny_after_cut=True)
        c = fresh_client("expire", 1)
        clients.append(c)
        if check(S, "expire: client starts", c is not None):
            c.request("playTracks", tracks=[tone], startIndex=0)
            snap, drop = follow(c, past_cut, 25)
            post = [e for e in requests("fixture-tone-1.m4a") if e["after_cut"]]
            post_rs = [e["r"] for e in post]
            check(S, "expire: the stream was really cut", st["cut_done"] == 1)
            check(S, "expire: one renewal through a new resolution continues from the position",
                  snap is not None and post_rs and post_rs[-1] == "2"
                  and post_rs.count("2") == 1 and drop < 0.5,
                  {"post": [(e["r"], e["start"]) for e in post], "drop": round(drop, 2),
                   "snap": (c.snapshot().get("state"), c.snapshot().get("errorCode"))})
            c.request("shutdown"); c.close()

        # 2. Explicit denial on an unexpired descriptor: the retry allows
        # exactly one open retry (fresh resolution r=2 after a delay);
        # a second refusal is terminal, with no third resolution.
        reset(deny=True)
        c = fresh_client("deny", 0)
        clients.append(c)
        if check(S, "deny: client starts", c is not None):
            c.request("playTracks", tracks=[tone], startIndex=0)
            snap = latest(c, lambda s: s.get("state") == "error", 20)
            time.sleep(1.2)
            deny_rs = [e["r"] for e in requests()]
            check(S, "deny: terminal source-access-denied after one open retry, no third resolution",
                  snap is not None and snap.get("errorCode") == "source-access-denied"
                  and snap.get("errorScope") == "track"
                  and sorted(set(deny_rs)) == ["1", "2"],
                  {"code": (snap or {}).get("errorCode"), "rs": deny_rs})
            media_diag = c.request("diagnostics").get("result", {}).get("diagnostics", {}).get("media", {})
            check(S, "deny: diagnostics record the exact HTTP status without the URL, openRetries 1",
                  media_diag.get("httpStatus") == 403 and media_diag.get("kind") == "access-denied"
                  and media_diag.get("openRetries") == 1
                  and "(HTTP 403)" in (snap or {}).get("error", "")
                  and "127.0.0.1" not in json.dumps(media_diag),
                  media_diag)
            c.request("shutdown"); c.close()

        # 3. Transport interruption on an unexpired descriptor: one
        # reopen of the same URL (same r) at a non-zero offset.
        reset(cut={"at": 0.4, "hold": 0.2}, cuts_left=1)
        c = fresh_client("transport", 0)
        clients.append(c)
        if check(S, "transport: client starts", c is not None):
            c.request("playTracks", tracks=[tone], startIndex=0)
            snap, drop = follow(c, past_cut, 25)
            post = [e for e in requests("fixture-tone-1.m4a") if e["after_cut"]]
            check(S, "transport: one reopen of the same source continues from the position",
                  st["cut_done"] == 1 and snap is not None and len(post) == 1
                  and post[0]["r"] == "1" and drop < 0.5,
                  {"post": [(e["r"], e["start"]) for e in post], "drop": round(drop, 2),
                   "state": c.snapshot().get("state")})
            c.request("shutdown"); c.close()

        # 4. Failure while paused: the cut lands during the pause after
        # the deadline; renewal happens but the pause is preserved, and
        # play then resumes past the cut.
        reset(cut={"at": 0.4, "hold": 1.6}, cuts_left=1, deny_after_cut=True)
        c = fresh_client("paused", 1)
        clients.append(c)
        if check(S, "paused: client starts", c is not None):
            c.request("playTracks", tracks=[tone], startIndex=0)
            if check(S, "paused: initial playback",
                     latest(c, lambda s: s.get("state") == "playing", 15) is not None):
                time.sleep(0.4)
                c.request("pause")
                time.sleep(2.6)
                paused = c.snapshot()
                post = [e for e in requests("fixture-tone-1.m4a") if e["after_cut"]]
                post_rs = [e["r"] for e in post]
                check(S, "paused: renewal while paused keeps the pause",
                      st["cut_done"] == 1 and paused.get("state") == "paused"
                      and paused.get("wantPlay") is False and post_rs
                      and post_rs[-1] == "2" and post_rs.count("2") == 1,
                      {"state": paused.get("state"), "post": [(e["r"], e["start"]) for e in post]})
                c.request("play")
                snap, drop = follow(c, past_cut, 20)
                check(S, "paused: play continues from the paused position past the cut",
                      snap is not None and drop < 0.5 and paused.get("positionSec", 0) > 0.3,
                      {"drop": round(drop, 2), "pausedAt": paused.get("positionSec")})
            c.request("shutdown"); c.close()

        # 5. Replacement during renewal: the renewal request stalls;
        # next must win and the first track must never come back.
        reset(cut={"at": 0.4, "hold": 1.5}, cuts_left=1, delay_file="fixture-tone-1.m4a", delay=3.0)
        c = fresh_client("replace", 1)
        clients.append(c)
        if check(S, "replace: client starts", c is not None):
            c.request("playTracks", tracks=[tone, tone2], startIndex=0)
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline and not [e for e in requests("fixture-tone-1.m4a")
                                                       if e["after_cut"]]:
                time.sleep(0.02)
            renewing = bool([e for e in requests("fixture-tone-1.m4a") if e["after_cut"]])
            c.request("next")
            snap = latest(c, lambda s: s.get("track", {}).get("id") == "fixture-tone-2"
                          and s.get("state") == "playing", 10)
            time.sleep(3.5)  # outlive the stalled renewal response
            later = c.snapshot()
            check(S, "replace: next() during a stalled renewal wins; the first track never returns",
                  renewing and snap is not None and later.get("track", {}).get("id") == "fixture-tone-2"
                  and len([e for e in requests("fixture-tone-1.m4a") if e["after_cut"]]) == 1,
                  {"renewing": renewing, "track": later.get("track", {}).get("id"), "state": later.get("state")})
            c.request("shutdown"); c.close()

        # 6. A server that cuts every connection: recoveries stop at the
        # per-segment cap with a typed failure instead of reconnecting forever.
        reset(cut={"at": 0.4, "hold": 0.2}, cuts_left=100)
        c = fresh_client("storm", 0)
        clients.append(c)
        if check(S, "storm: client starts", c is not None):
            c.request("playTracks", tracks=[tone], startIndex=0)
            snap = latest(c, lambda s: s.get("state") == "error", 25)
            time.sleep(1.0)
            check(S, "storm: repeated cuts end in a typed failure after bounded retries",
                  snap is not None and snap.get("errorCode") == "transport-interrupted"
                  and len(requests()) <= 64,
                  {"code": (snap or {}).get("errorCode"), "requests": len(requests())})
            c.request("shutdown"); c.close()

        # 7. 403 at byte 0 on the first open, allowed after one
        # fresh re-resolution -> plays, exactly one extra resolution.
        reset(deny_first=1)
        c = fresh_client("openretry", 0)
        clients.append(c)
        if check(S, "openretry: client starts", c is not None):
            c.request("playTracks", tracks=[tone], startIndex=0)
            snap = latest(c, lambda s: s.get("state") == "playing"
                          and (s.get("positionSec", 0) or 0) > 0.5, 20)
            rs = [e["r"] for e in requests("fixture-tone-1.m4a")]
            media_diag = c.request("diagnostics").get("result", {}).get("diagnostics", {}).get("media", {})
            check(S, "openretry: first-open 403 retries once by re-resolution and plays",
                  snap is not None and sorted(set(rs)) == ["1", "2"]
                  and media_diag.get("openRetries") == 1,
                  {"rs": rs, "openRetries": media_diag.get("openRetries"),
                   "state": (snap or {}).get("state")})
            c.request("shutdown"); c.close()

        # 8. boundary: a 403 AFTER bytes (cut, then denied on
        # reopen at a non-zero position) stays final, no open retry.
        reset(cut={"at": 0.4, "hold": 0.2}, cuts_left=1, deny_after_cut=True)
        c = fresh_client("middeny", 0)
        clients.append(c)
        if check(S, "middeny: client starts", c is not None):
            c.request("playTracks", tracks=[tone], startIndex=0)
            snap = latest(c, lambda s: s.get("state") == "error", 20)
            time.sleep(1.0)
            rs = [e["r"] for e in requests("fixture-tone-1.m4a")]
            media_diag = c.request("diagnostics").get("result", {}).get("diagnostics", {}).get("media", {})
            check(S, "middeny: mid-stream 403 is final with openRetries 0 and no re-resolution",
                  snap is not None and snap.get("errorCode") == "source-access-denied"
                  and sorted(set(rs)) == ["1"]
                  and media_diag.get("openRetries") == 0,
                  {"code": (snap or {}).get("errorCode"), "rs": rs,
                   "openRetries": media_diag.get("openRetries")})
            c.request("shutdown"); c.close()
    except Exception as ex:
        emit("FAIL", S, "source-recovery section exception", repr(ex))
    finally:
        for client in clients:
            if client:
                client.close()
        srv.shutdown()
        srv.server_close()


def section_preparation():
    """ Next-track preparation: exactly one player resolution for
    the next entry before EOS (triggered by seek-near-end), consumed
    at advance without a second request; queue mutation cancels
    outstanding preparation. Endless playback uses the same media
    fixture with a radio response at the queue boundary."""
    S = "preparation"
    import http.server as _hs

    media = os.path.join(ROOT, "media")
    os.makedirs(media, exist_ok=True)
    vid_a, vid_b = "aaaaaaaaaa1", "aaaaaaaaaa2"
    for vid, freq in ((vid_a, 440), (vid_b, 660)):
        out = os.path.join(media, vid + ".m4a")
        if not os.path.exists(out) and shutil.which("ffmpeg"):
            subprocess.run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i",
                            f"sine=frequency={freq}:duration=6", "-c:a", "aac",
                            "-b:a", "128k", out], check=True)
    fixtures_dir = os.path.normpath(os.path.join(
        os.path.dirname(os.path.abspath(__file__)),
        "../../../../../src/apps/yt-music/fixtures"))
    template_path = os.path.join(fixtures_dir, "player-ok.json")
    if not os.path.exists(template_path) or not shutil.which("ffmpeg"):
        emit("SKIP", S, "player fixture template", "missing")
        return
    template = json.load(open(template_path))
    counts = {}
    radio_requests = []
    radio_requested = threading.Event()
    radio_release = threading.Event()
    radio_release.set()

    def radio_page(ids, continuation=None):
        panel = {"contents": [
            {"playlistPanelVideoRenderer": {"videoId": vid, "title": {"runs": [{"text": vid}]}}}
            for vid in ids
        ]}
        if continuation:
            panel["continuations"] = [{"nextRadioContinuationData": {"continuation": continuation}}]
        return {"responseContext": {"visitorData": "fixtureVisitor0"},
                "continuationContents": {"playlistPanelContinuation": panel}}

    class Handler(_hs.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            name = os.path.basename(self.path.split("?")[0])
            fpath = os.path.join(media, name)
            if not os.path.exists(fpath):
                self.send_response(404); self.end_headers(); return
            data = open(fpath, "rb").read()
            rng = self.headers.get("Range", "")
            if rng.startswith("bytes="):
                spec = rng[6:].split("-")
                start = int(spec[0]) if spec[0] else 0
                end = int(spec[1]) if len(spec) > 1 and spec[1] else len(data) - 1
                end = min(end, len(data) - 1)
                chunk = data[start:end + 1]
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.end_headers()
                self.wfile.write(chunk)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
            try:
                req = json.loads(body or b"{}")
            except Exception:
                req = {}
            if "visitor_id" in self.path:
                data = json.dumps({"responseContext": {"visitorData": "fixture-visitor-1"}}).encode()
            elif "player" in self.path:
                vid = req.get("videoId", "")
                counts[vid] = counts.get(vid, 0) + 1
                doc = json.loads(json.dumps(template))
                media_id = vid if vid in (vid_a, vid_b) else vid_b
                for f in doc.get("streamingData", {}).get("adaptiveFormats", []):
                    if "url" in f:
                        f["url"] = f"http://127.0.0.1:{port}/media/{media_id}.m4a"
                data = json.dumps(doc).encode()
            elif "/next" in self.path:
                radio_requests.append(req)
                radio_requested.set()
                radio_release.wait(5)
                if req.get("continuation"):
                    doc = radio_page([vid_b, "aaaaaaaaaa3"])
                elif req.get("videoId") == "aaaaaaaaaa3":
                    doc = radio_page(["aaaaaaaaaa4"])
                else:
                    doc = radio_page([vid_a, vid_b], "more-radio")
                data = json.dumps(doc).encode()
            else:
                data = json.dumps({"responseContext": {"visitorData": "fixture-visitor-1"},
                                   "contents": {}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    srv = _hs.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()

    def fresh(tag):
        runtime = os.path.join(ROOT, f"run-prep-{tag}")
        os.makedirs(runtime, exist_ok=True)
        rc = daemonize(runtime, "null", {
            "VB_YT_MUSIC_PROVIDER": "innertube",
            "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{port}/youtubei/v1/",
        })
        return SockClient(sock_path(runtime)) if rc == 0 else None

    def track(vid, title):
        return {"id": vid, "title": title, "artist": "Prep", "durationSec": 6,
                "kind": "track"}

    try:
        # 1. Seek near EOS triggers exactly one preparation request;
        # advance consumes it without a second resolution.
        c = fresh("consume")
        if check(S, "consume: client starts", c is not None):
            counts.clear()
            c.request("playTracks", tracks=[track(vid_a, "A"), track(vid_b, "B")],
                      startIndex=0)
            s = c.wait_state(lambda s: s.get("state") == "playing", timeout=15)
            check(S, "consume: A playing", s is not None)
            c.request("seek", positionSec=5.5)
            deadline = time.time() + 8
            while time.time() < deadline and counts.get(vid_b, 0) < 1:
                time.sleep(0.05)
            check(S, "consume: B prepared before EOS (one player request)",
                  counts.get(vid_b, 0) == 1, f"counts={counts}")
            s = c.wait_state(
                lambda s: s.get("track", {}).get("id") == vid_b
                and s.get("state") == "playing", timeout=15)
            check(S, "consume: B playing after advance", s is not None,
                  str(c.snapshot())[:200])
            check(S, "consume: no second resolution for B at advance",
                  counts.get(vid_b, 0) == 1, f"counts={counts}")
            c.request("shutdown"); c.close()

        # 2. Removing the prepared entry cancels relevance: no
        # further B requests, and A ends instead of advancing.
        c = fresh("cancel")
        if check(S, "cancel: client starts", c is not None):
            counts.clear()
            c.request("playTracks", tracks=[track(vid_a, "A"), track(vid_b, "B")],
                      startIndex=0)
            s = c.wait_state(lambda s: s.get("state") == "playing", timeout=15)
            check(S, "cancel: A playing", s is not None)
            c.request("seek", positionSec=5.5)
            deadline = time.time() + 8
            while time.time() < deadline and counts.get(vid_b, 0) < 1:
                time.sleep(0.05)
            check(S, "cancel: B prepared", counts.get(vid_b, 0) == 1, f"counts={counts}")
            r = c.request("queueWindow", offset=0, limit=10)
            entries = r.get("result", {}).get("entries", []) if r.get("ok") else []
            b_entry = next((e.get("entryId") for e in entries
                            if e.get("track", {}).get("id") == vid_b), None)
            check(S, "cancel: B entry located", b_entry is not None, str(entries)[:200])
            if b_entry is not None:
                c.request("queueRemove", entryId=b_entry)
            s = c.wait_state(lambda s: s.get("state") == "ended", timeout=15)
            check(S, "cancel: A ends without advancing to removed B", s is not None,
                  str(c.snapshot())[:200])
            time.sleep(0.5)
            check(S, "cancel: no further B requests after mutation",
                  counts.get(vid_b, 0) == 1, f"counts={counts}")
            c.request("shutdown"); c.close()

        E = "endless-playback"
        c = fresh("endless")
        if check(E, "client starts", c is not None):
            check(E, "setting defaults off",
                  c.request("settingsGet")["result"]["endlessPlayback"] is False)
            check(E, "setting rejects non-booleans",
                  not c.request("settingsSet", key="endlessPlayback", value="yes")["ok"])
            check(E, "empty tail with the setting off made no recommendation request", not radio_requests)
            check(E, "setting applies immediately",
                  c.request("settingsSet", key="endlessPlayback", value=True)["ok"])
            c.request("setRepeat", mode="all")
            c.request("playTracks", tracks=[track(vid_a, "A")], startIndex=0)
            check(E, "the seed plays", c.wait_state(lambda s: s.get("state") == "playing") is not None)
            c.request("seek", positionSec=5.5)
            seek_generation = c.snapshot()["generation"]
            check(E, "repeat takes precedence over recommendations",
                  c.wait_state(lambda s: s.get("generation", 0) > seek_generation
                               and s.get("track", {}).get("id") == vid_a
                               and s.get("state") == "playing") is not None and not radio_requests)
            c.request("setRepeat", mode="off")
            deadline = time.time() + 8
            while time.time() < deadline and len(
                    c.request("queueWindow", offset=0, limit=10)["result"]["entries"]) < 2:
                time.sleep(0.05)
            entries = c.request("queueWindow", offset=0, limit=10)["result"]["entries"]
            snap = c.request("snapshot")["result"]["snapshot"]
            check(E, "the radio is appended while the last track still plays",
                  [e["track"]["id"] for e in entries] == [vid_a, vid_b]
                  and snap.get("track", {}).get("id") == vid_a
                  and snap.get("state") in ("playing", "paused"),
                  f"entries={entries} state={snap.get('state')}")
            c.request("seek", positionSec=5.5)
            check(E, "the next track comes from YouTube Music radio",
                  c.wait_state(lambda s: s.get("track", {}).get("id") == vid_b
                               and s.get("state") == "playing") is not None)
            check(E, "the radio is seeded by the last track",
                  bool(radio_requests) and radio_requests[0].get("playlistId") == "RDAMVM" + vid_a
                  and radio_requests[0].get("tunerSettingValue") == "AUTOMIX_SETTING_NORMAL")
            deadline = time.time() + 8
            while time.time() < deadline and len(
                    c.request("queueWindow", offset=0, limit=10)["result"]["entries"]) < 3:
                time.sleep(0.05)
            entries = c.request("queueWindow", offset=0, limit=10)["result"]["entries"]
            snap = c.request("snapshot")["result"]["snapshot"]
            check(E, "the next batch is appended from the continuation while the radio track plays",
                  [e["track"]["id"] for e in entries][:3] == [vid_a, vid_b, "aaaaaaaaaa3"]
                  and snap.get("track", {}).get("id") == vid_b
                  and len(radio_requests) >= 2 and radio_requests[1].get("continuation") == "more-radio",
                  f"entries={entries} requests={radio_requests[1:]}")
            # Hold the next radio reply before the new tail starts, so it
            # is still outstanding when playback is stopped.
            radio_requested.clear()
            radio_release.clear()
            c.request("seek", positionSec=5.5)
            check(E, "the next batch follows YouTube Music's continuation",
                  c.wait_state(lambda s: s.get("track", {}).get("id") == "aaaaaaaaaa3"
                               and s.get("state") == "playing") is not None)
            entries = c.request("queueWindow", offset=0, limit=10)["result"]["entries"]
            check(E, "recommendations append in server order and skip duplicates",
                  [e["track"]["id"] for e in entries] == [vid_a, vid_b, "aaaaaaaaaa3"])

            check(E, "a new tail reseeds when the station has no continuation", radio_requested.wait(10)
                  and radio_requests[-1].get("videoId") == "aaaaaaaaaa3"
                  and not radio_requests[-1].get("continuation"))
            c.request("stop")
            radio_release.set()
            time.sleep(0.5)
            snap = c.request("snapshot")["result"]["snapshot"]
            entries = c.request("queueWindow", offset=0, limit=10)["result"]["entries"]
            check(E, "a late radio reply does not restart stopped playback",
                  snap.get("state") == "idle"
                  and [e["track"]["id"] for e in entries] == [vid_a, vid_b, "aaaaaaaaaa3"],
                  f"state={snap.get('state')} entries={entries}")

            c.request("shutdown")
            c.close()

        c = fresh("endless-stale")
        if check(E, "stale removal: client starts", c is not None):
            radio_requests.clear()
            c.request("settingsSet", key="endlessPlayback", value=True)
            c.request("playTracks", tracks=[track(vid_a, "A")], startIndex=0)
            check(E, "stale removal: the seed plays",
                  c.wait_state(lambda s: s.get("state") == "playing"
                               and s.get("track", {}).get("id") == vid_a) is not None)
            deadline = time.time() + 8
            while time.time() < deadline and len(
                    c.request("queueWindow", offset=0, limit=10)["result"]["entries"]) < 2:
                time.sleep(0.05)
            entries = c.request("queueWindow", offset=0, limit=10)["result"]["entries"]
            check(E, "stale removal: the radio tail is appended early",
                  [e["track"]["id"] for e in entries] == [vid_a, vid_b], f"entries={entries}")
            c.request("settingsSet", key="endlessPlayback", value=False)
            time.sleep(0.3)
            entries = c.request("queueWindow", offset=0, limit=10)["result"]["entries"]
            snap = c.request("snapshot")["result"]["snapshot"]
            check(E, "turning endless playback off removes the untouched early radio tail",
                  [e["track"]["id"] for e in entries] == [vid_a]
                  and snap.get("track", {}).get("id") == vid_a,
                  f"entries={entries}")
            c.request("shutdown")
            c.close()
    except Exception as ex:
        emit("FAIL", S, "preparation section exception", repr(ex))
    finally:
        srv.shutdown()


def section_ip_family():
    S = "connection-type"
    import http.server
    from pathlib import Path

    fixtures = Path(__file__).resolve().parents[5] / "src/apps/yt-music/fixtures"
    search = (fixtures / "search-typed.json").read_bytes()
    player = json.loads((fixtures / "player-ok.json").read_bytes())
    audio = Path(ROOT, "media", "fixture-tone-1.m4a").read_bytes()
    hits = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def send_body(self, body):
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            endpoint = self.path.split("?", 1)[0].rsplit("/", 1)[1]
            hits.append((self.server.address_family, endpoint, req.get("query")))
            if endpoint == "player":
                doc = copy.deepcopy(player)
                for fmt in doc["streamingData"]["adaptiveFormats"]:
                    if "url" in fmt:
                        fmt["url"] = f"http://localhost:{port}/media"
                self.send_body(json.dumps(doc).encode())
            elif endpoint == "search":
                self.send_body(search)
            else:
                self.send_body(b'{"responseContext":{"visitorData":"fixtureVisitor0"}}')

        def do_GET(self):
            hits.append((self.server.address_family, self.path, None))
            if self.path == "/media":
                range_header = self.headers.get("Range", "")
                if range_header.startswith("bytes="):
                    start, _, end = range_header[6:].partition("-")
                    start = int(start)
                    end = min(int(end), len(audio) - 1) if end else len(audio) - 1
                    body = audio[start:end + 1]
                    self.send_response(206)
                    self.send_header("Content-Range", f"bytes {start}-{end}/{len(audio)}")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_body(audio)
            else:
                self.send_body(b"[]")

    class IPv6Server(http.server.ThreadingHTTPServer):
        address_family = socket.AF_INET6

        def server_bind(self):
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            super().server_bind()

    ipv4 = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = ipv4.server_address[1]
    try:
        ipv6 = IPv6Server(("::1", port), Handler)
    except OSError as error:
        ipv4.server_close()
        emit("SKIP", S, "IPv6 loopback available", str(error))
        return
    for server in (ipv4, ipv6):
        threading.Thread(target=server.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "ip-family")
    client = None
    try:
        extra = {
            "VB_YT_MUSIC_PROVIDER": "innertube",
            "VB_YT_MUSIC_INNERTUBE_BASE": f"http://localhost:{port}/v1/",
            "VB_YT_MUSIC_LYRICS_BASE": f"http://localhost:{port}/",
        }
        daemonize(runtime, extra=extra)
        client = SockClient(sock_path(runtime))
        check(S, "the default is Automatic",
              client.request("settingsGet")["result"]["ipFamily"] == "automatic")
        check(S, "an unknown family is rejected",
              not client.request("settingsSet", key="ipFamily", value="other")["ok"])
        for value, family in (("ipv4", socket.AF_INET), ("ipv6", socket.AF_INET6)):
            chosen = client.request("settingsSet", key="ipFamily", value=value).get("ok")
            reply = client.request("browse", kind="search", query=value)
            check(S, f"{value} sends metadata over the selected family",
                  chosen and reply["ok"] and (family, "search", value) in hits,
                  reply.get("error", {}))
        client.request("playTracks", tracks=[{"id": "abcdefghijk", "title": "Family fixture"}])
        check(S, "stream resolution and media both follow forced IPv6",
              client.wait_state(lambda snap: snap.get("state") == "playing") is not None
              and (socket.AF_INET6, "player", None) in hits
              and (socket.AF_INET6, "/media", None) in hits,
              (client.snapshot().get("error"), hits))
        client.request("stop")
        ipv6.shutdown()
        ipv6.server_close()
        ipv6 = None
        reply = client.request("browse", kind="search", query="ipv6-down")
        check(S, "forced IPv6 stays on IPv6 when its listener is unavailable",
              not reply["ok"] and (socket.AF_INET, "search", "ipv6-down") not in hits)
        client.request("settingsSet", key="ipFamily", value="automatic")
        reply = client.request("browse", kind="search", query="automatic-fallback")
        check(S, "Automatic reaches IPv4 when IPv6 is unavailable",
              reply["ok"] and (socket.AF_INET, "search", "automatic-fallback") in hits,
              reply.get("error", {}))
        client.request("shutdown")
    finally:
        if client:
            client.close()
        for server in (ipv4, ipv6):
            if server:
                server.shutdown()
                server.server_close()


def section_browse_surfaces():
    """Browse surfaces added 2026-12-14 through the real daemon against a
    loopback fake: page params replayed verbatim, shelf "see all" targets,
    radio via /next with its continuation, artist info, suggestions with
    same-client supersession, and local rejection of foreign page ids."""
    S = "browse-surfaces"
    import http.server

    fixtures = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                             "../../../../../src/apps/yt-music/fixtures"))
    try:
        load = {n: open(os.path.join(fixtures, n + ".json"), "rb").read()
                for n in ("live-explore", "live-radio", "live-suggestions", "live-artist", "live-watch-next", "live-album",
                          "search-typed")}
    except OSError as error:
        emit("SKIP", S, "fixtures present", repr(error))
        return
    hits = []
    lock = threading.Lock()
    hold = threading.Event()

    clip_id, song_id, album_id = "fixtureVid1", "fixtureTrk1", "MPREfixtureAlbum"
    clip = json.loads(load["live-watch-next"])
    tabs = clip["contents"]["singleColumnMusicWatchNextResultsRenderer"]["tabbedRenderer"]["watchNextTabbedResultsRenderer"]["tabs"]
    panel = tabs[0]["tabRenderer"]["content"]["musicQueueRenderer"]["content"]["playlistPanelRenderer"]
    clip_row = panel["contents"][0]["playlistPanelVideoRenderer"]
    artist_run = clip_row["longBylineText"]["runs"][0]
    song_endpoint = copy.deepcopy(clip_row["navigationEndpoint"])
    clip_row["videoId"] = clip_id
    clip_row["title"]["runs"][0]["text"] = "Synthetic Artist - Synthetic Song (Official Audio) (feat. Video Guest)"
    clip_row["lengthText"]["runs"][0]["text"] = "4:29"
    clip_row["longBylineText"]["runs"] = [{"text": "Video Guest"}, {"text": " & "}, artist_run]
    watch = clip_row["navigationEndpoint"]["watchEndpoint"]
    watch["videoId"] = clip_id
    watch["watchEndpointMusicSupportedConfigs"]["watchEndpointMusicConfig"]["musicVideoType"] = "MUSIC_VIDEO_TYPE_OMV"
    clip_response = json.dumps(clip).encode()
    song_title = "Synthetic Song (feat. Video Guest & Album Guest)"
    release_response = (load["live-album"].replace(b"fixtureAl01", clip_id.encode())
                        .replace(b"Album Track One", song_title.encode()).replace(b"Album Artist", b"Synthetic Artist")
                        .replace(b"UCfixtureAlbumArtist", b"UCfixtureSynthetic"))

    def flex_column(*runs):
        return {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": runs}}}

    search = json.loads(load["search-typed"])
    tabs = search["contents"]["tabbedSearchResultsRenderer"]["tabs"]
    shelf = tabs[0]["tabRenderer"]["content"]["sectionListRenderer"]["contents"][1]["musicShelfRenderer"]
    song_row = {"musicResponsiveListItemRenderer": {
        "navigationEndpoint": song_endpoint,
        "flexColumns": [
            flex_column({"text": song_title}),
            flex_column(artist_run, {"text": " • "}, {
                "text": "Synthetic Album", "navigationEndpoint": {"browseEndpoint": {"browseId": album_id}},
            }),
            flex_column({"text": "3:45"}),
        ],
    }}
    wrong_version = copy.deepcopy(song_row)
    wrong_row = wrong_version["musicResponsiveListItemRenderer"]
    wrong_row["navigationEndpoint"]["watchEndpoint"]["videoId"] = "fixtureAlt1"
    wrong_row["flexColumns"][0] = flex_column({"text": "Synthetic Song (feat. Another Guest)"})
    shelf["contents"] = [wrong_version, song_row]
    song_response = json.dumps(search).encode()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            endpoint = self.path.split("?", 1)[0].split("/v1/", 1)[-1]
            with lock:
                hits.append((endpoint, req))
            if endpoint == "music/get_search_suggestions":
                if req.get("input") == "slow":
                    hold.wait(5)
                data = load["live-suggestions"]
            elif endpoint == "next":
                data = {
                    song_id: load["live-watch-next"], clip_id: clip_response,
                }.get(req.get("videoId"), load["live-radio"])
            elif endpoint == "search":
                data = song_response if req.get("query") == "Synthetic Song Synthetic Artist" else load["search-typed"]
            elif endpoint == "player":
                data = b'{"playabilityStatus":{"status":"ERROR","reason":"No media in this fixture"}}'
            elif req.get("browseId") == album_id:
                data = release_response
            elif str(req.get("browseId", "")).startswith("UC"):
                data = load["live-artist"]
            else:
                data = load["live-explore"]
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "bs-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    client = None
    try:
        daemonize(runtime, extra={"VB_YT_MUSIC_PROVIDER": "innertube",
                                  "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{server.server_address[1]}/v1/"})
        client = SockClient(sock_path(runtime))
        page = client.request("browse", kind="page", browseId="FEmusic_moods_and_genres_category",
                              params="opaque+/=params").get("result", {})
        with lock:
            sent = hits[-1][1]
        items = [i for sec in page.get("sections", []) for i in sec["items"]]
        mores = [sec.get("more") for sec in page.get("sections", []) if sec.get("more")]
        check(S, "page params are replayed verbatim with the browse id",
              sent.get("browseId") == "FEmusic_moods_and_genres_category" and sent.get("params") == "opaque+/=params")
        check(S, "page items keep their params and shelves expose see-all targets",
              any(i.get("kind") == "page" and i.get("params") == "fixtureChill" for i in items)
              and any(m.get("id") == "FEmusic_new_releases_albums" for m in mores), (len(items), mores))
        radio = client.request("browse", kind="radio", browseId="fixtureRad1").get("result", {})
        cont = radio.get("continuation", "")
        client.request("browse", kind="radio", browseId="fixtureRad1", continuation=cont)
        with lock:
            first, second = [r for e, r in hits if e == "next"][-2:]
        check(S, "radio starts with the RDAMVM seed and continues through /next with queue flags",
              first.get("playlistId") == "RDAMVMfixtureRad1" and first.get("params") == "wAEB"
              and second.get("continuation") == "fixture-radio-2" and second.get("isAudioOnly") is True
              and len(radio.get("sections", [{}])[0].get("items", [])) == 2, (first.get("playlistId"), cont[-20:]))
        with lock:
            before = len(hits)
        metadata = client.request("browse", kind="trackMetadata", browseId="fixtureTrk1").get("result", {})
        track = metadata.get("track", {})
        with lock:
            requests = hits[before:]
        check(S, "track metadata exposes the album, year and duration without browsing Related",
              track.get("album") == "Synthetic Album" and track.get("albumId") == "MPREfixtureAlbum"
              and track.get("year") == 2001 and track.get("durationSec") == 225
              and len(requests) == 1 and requests[0][0] == "next", track)
        cached = client.request("browse", kind="trackMetadata", browseId="fixtureTrk1").get("result", {})
        check(S, "track metadata reuses the browse cache",
              cached.get("source") == "cache" and cached.get("track") == track)
        artist = client.request("browse", kind="artist", browseId="UCfixtureSynthetic").get("result", {})
        check(S, "artist pages carry header info with monthly listeners",
              artist.get("info", {}).get("monthlyListeners") == 71400000, artist.get("info"))
        slow = client.send("suggest", query="slow")
        fast = client.request("suggest", query="fixture art").get("result", {})
        hold.set()
        superseded = client.reply(slow).get("error", {}).get("code")
        check(S, "suggest returns queries and items; a newer suggest supersedes the older one",
              fast.get("queries") == ["fixture artist", "fixture artist song"] and len(fast.get("items", [])) == 1
              and superseded == "superseded", (fast.get("queries"), superseded))
        # Frozen search targets: exact filter params per searchType
        # (ytmusicapi get_search_params composition; songs keeps our
        # live-verified constant). The fake records each search body.
        expected_params = {
            "all": None,
            "songs": "EgWKAQIIAWoMEAMQBBAJEAoQDhAV",
            "videos": "EgWKAQIQAWoMEA4QChADEAQQCRAF",
            "albums": "EgWKAQIYAWoMEA4QChADEAQQCRAF",
            "artists": "EgWKAQIgAWoMEA4QChADEAQQCRAF",
            "playlists": "Eg-KAQwIABAAGAAgACgBMABqChAEEAMQCRAFEAo%3D",
        }
        for stype, want in expected_params.items():
            reply = client.request("browse", kind="search", query="typed fixture",
                                   searchType=stype)
            with lock:
                sent = [r for e, r in hits if e == "search"][-1]
            got = sent.get("params")
            check(S, f"searchType {stype} sends its exact filter params",
                  reply.get("ok") is True and got == want,
                  (stype, got == want, reply.get("error", {}).get("code")))
            if stype == "artists":
                typed = [i for sec in reply.get("result", {}).get("sections", [])
                         for i in sec.get("items", [])]
                check(S, "artists-filtered search surfaces typed artist items",
                      any(i.get("kind") == "artist"
                          and str(i.get("id", "")).startswith("UC") for i in typed),
                      [(i.get("kind"), i.get("id")) for i in typed][:6])
        with lock:
            before = len(hits)
        bad = client.request("browse", kind="page", browseId="https://evil.example/x")
        time.sleep(0.2)
        with lock:
            after = len(hits)
        check(S, "foreign page ids are rejected locally, before any request",
              bad.get("error", {}).get("code") == "invalid-argument" and after == before)
        client.request("settingsSet", key="songsOnly", value=True)
        client.request("settingsSet", key="lyricsAuto", value=False)
        with lock:
            before = len(hits)
        client.request("playTracks", tracks=[{"id": clip_id, "title": "Synthetic Song"}])
        first_error = client.wait_state(lambda s: s.get("state") == "error", timeout=5) or {}
        with lock:
            song_requests = hits[before:]
        check(S, "Songs only verifies a release when an upload differs in title, credits and duration",
              [(kind, req.get("browseId") or req.get("videoId")) for kind, req in song_requests
               if kind in ("next", "browse", "player")] == [
                   ("next", clip_id), ("browse", album_id), ("player", song_id)])
        album = client.request("browse", kind="album", browseId=album_id).get("result", {})
        catalog_row = next(item for section in album["sections"] for item in section["items"] if item.get("id") == clip_id)
        with lock:
            before = len(hits)
        client.request("playTracks", tracks=[catalog_row])
        client.wait_state(lambda s: s.get("state") == "error"
                          and s.get("generation", 0) > first_error.get("generation", 0), timeout=5)
        with lock:
            song_requests = hits[before:]
        check(S, "Songs only keeps the album row's release and title through resolution",
              [(kind, req.get("browseId") or req.get("videoId")) for kind, req in song_requests
               if kind in ("next", "browse", "player")] == [("next", clip_id), ("player", song_id)])
        client.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "browse surfaces section exception", repr(error))
    finally:
        hold.set()
        if client:
            client.close()
        server.shutdown()
        server.server_close()


def section_downloads():
    """ download manager against a loopback media server (fixture
    provider, paced null sink): two downloads complete and probe back
    with matching container/tags/duration, browse items gain the
    downloaded marker, a cancel mid-transfer leaves no .part file,
    playback then works offline with the media server shut down, and
    the index survives a restart."""
    S = "downloads"
    import http.server as _hs
    import urllib.parse as _up

    media = os.path.join(ROOT, "media")
    os.makedirs(media, exist_ok=True)
    if not shutil.which("ffmpeg"):
        emit("SKIP", S, "downloads", "ffmpeg unavailable")
        return

    def ensure(name, freq):
        out = os.path.join(media, name)
        if not os.path.exists(out):
            subprocess.run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i",
                            f"sine=frequency={freq}:duration=6", "-c:a", "aac",
                            "-b:a", "128k", out], check=True)

    ensure("fixture-tone-1.m4a", 440)
    ensure("fixture-tone-2.m4a", 660)
    ensure("fixture-sweep.m4a", 880)
    ensure("fixture-open2.m4a", 990)
    lock = threading.Lock()
    slow = {"files": set(), "started": threading.Event()}
    deny_state = {"first": {}, "all": set(), "log": []}

    class Handler(_hs.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            parts = _up.urlsplit(self.path)
            name = os.path.basename(parts.path)
            fpath = os.path.join(media, name)
            if not os.path.exists(fpath):
                self.send_response(404); self.end_headers(); return
            data = open(fpath, "rb").read()
            with lock:
                deny_state["log"].append((name, _up.parse_qs(parts.query).get("r", [""])[0]))
                if name in deny_state["all"] or deny_state["first"].get(name, 0) > 0:
                    if deny_state["first"].get(name, 0) > 0:
                        deny_state["first"][name] -= 1
                    self.send_response(403); self.end_headers(); return
                is_slow = name in slow["files"]
            if is_slow:
                # Drip the first chunk, then hold: the transfer stays
                # in flight long enough for a mid-transfer cancel.
                slow["started"].set()
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Content-Type", "audio/mp4")
                self.end_headers()
                try:
                    self.wfile.write(data[:8192])
                    self.wfile.flush()
                    time.sleep(6)
                    self.wfile.write(data[8192:])
                except OSError:
                    pass
                return
            rng = self.headers.get("Range", "")
            if rng.startswith("bytes="):
                spec = rng[6:].split("-")
                start = int(spec[0]) if spec[0] else 0
                end = int(spec[1]) if len(spec) > 1 and spec[1] else len(data) - 1
                end = min(end, len(data) - 1)
                chunk = data[start:end + 1]
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.send_header("Accept-Ranges", "bytes")
                self.end_headers()
                try:
                    self.wfile.write(chunk)
                except OSError:
                    pass
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Content-Type", "audio/mp4")
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

    srv = _hs.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    prefix = f"http://127.0.0.1:{srv.server_address[1]}"
    runtime = os.path.join(ROOT, "dl-run")
    os.makedirs(runtime, exist_ok=True)
    download_dir = os.path.join(runtime, "music")
    t1 = {"id": "fixture-tone-1", "title": "DL Tone One", "artist": "DL Artist",
          "album": "DL Album", "durationSec": 6, "kind": "track"}
    t2 = {"id": "fixture-tone-2", "title": "DL Tone Two", "artist": "DL Artist",
          "album": "DL Album", "durationSec": 6, "kind": "track"}
    sweep = {"id": "fixture-sweep", "title": "DL Sweep", "artist": "DL Artist",
             "album": "DL Album", "durationSec": 6, "kind": "track"}
    env = {"VB_YT_MUSIC_FIXTURE_URL_PREFIX": prefix,
           "VB_YT_MUSIC_LYRICS_BASE": "http://127.0.0.1:9/api/"}
    clients = []
    server_down = False

    def fresh():
        return SockClient(sock_path(runtime)) if daemonize(runtime, "null", env) == 0 else None

    def wait_downloads(c, pred, timeout=30):
        deadline = time.monotonic() + timeout
        state = {}
        while time.monotonic() < deadline:
            state = c.request("downloads", offset=0, limit=100).get("result", {})
            if pred(state):
                return state
            time.sleep(0.1)
        return state

    def probe(path):
        out = subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                              "format=duration,format_name", "-show_entries",
                              "format_tags", "-of", "json", path],
                             capture_output=True, text=True, timeout=20)
        fmt = json.loads(out.stdout or "{}").get("format", {})
        tags = {k.lower(): v for k, v in fmt.get("tags", {}).items()}
        return fmt, tags

    try:
        c = fresh()
        clients.append(c)
        if check(S, "client starts", c is not None):
            r = c.request("settingsSet", key="downloadDir", value=download_dir)
            check(S, "downloadDir setting accepted", r.get("ok") is True, r)
            r = c.request("settingsSet", key="downloadDir", value="relative/path")
            check(S, "non-absolute downloadDir rejected, nothing persisted",
                  r.get("error", {}).get("code") == "invalid-argument"
                  and c.request("settingsGet").get("result", {}).get("downloadDir") == download_dir, r)
            c.request("settingsSet", key="downloadLyrics", value=False)
            r = c.request("download", tracks=[t1, t2])
            check(S, "two downloads queued",
                  r.get("result", {}).get("queued") == 2, r)
            st = wait_downloads(c, lambda s: s.get("counts", {}).get("done") == 2)
            done = {i.get("trackId"): i.get("path", "") for i in st.get("done", {}).get("items", [])}
            check(S, "two downloads complete", len(done) == 2, st.get("counts"))
            if shutil.which("ffprobe"):
                for track, label in ((t1, "first"), (t2, "second")):
                    path = done.get(track["id"], "")
                    ok = False
                    detail = path
                    if path and os.path.exists(path):
                        fmt, tags = probe(path)
                        dur = float(fmt.get("duration") or 0)
                        ok = ("matroska" in fmt.get("format_name", "")
                              and tags.get("title") == track["title"]
                              and tags.get("artist") == track["artist"]
                              and tags.get("album") == track["album"]
                              and 5.0 < dur < 7.0)
                        detail = (fmt.get("format_name"), tags, round(dur, 2))
                    check(S, f"{label} download probes back (container, tags, duration)", ok, detail)
            else:
                emit("SKIP", S, "ffprobe verification", "ffprobe unavailable")
            page = c.request("browse", kind="home").get("result", {})
            items = [i for sec in page.get("sections", []) for i in sec.get("items", [])]
            check(S, "browse items gain downloaded:true",
                  any(i.get("id") == "fixture-tone-1" and i.get("downloaded") is True for i in items),
                  [(i.get("id"), i.get("downloaded")) for i in items][:6])
            with lock:
                slow["files"].add("fixture-sweep.m4a")
            slow["started"].clear()
            r = c.request("download", tracks=[sweep])
            started_ok = r.get("result", {}).get("queued") == 1 and slow["started"].wait(10)
            time.sleep(0.5)
            c.request("downloadCancel", trackId="fixture-sweep")
            deadline = time.monotonic() + 15
            parts_left = []
            while time.monotonic() < deadline:
                st = c.request("downloads", offset=0, limit=100).get("result", {})
                parts_left = [os.path.join(dp, f) for dp, _, fs in os.walk(download_dir)
                              for f in fs if f.endswith(".part")]
                counts = st.get("counts", {})
                if not parts_left and counts.get("active", 1) == 0 and counts.get("queued", 1) == 0:
                    break
                time.sleep(0.1)
            check(S, "cancel mid-transfer leaves no .part file",
                  started_ok and not parts_left
                  and st.get("counts", {}).get("done") == 2, (started_ok, parts_left))
            with lock:
                slow["files"].discard("fixture-sweep.m4a")
            # downloads: a 403 before the first byte retries
            # once after a delay with a fresh resolution.
            with lock:
                deny_state["first"]["fixture-sweep.m4a"] = 1
                sweep_before = len([1 for (n, _) in deny_state["log"] if n == "fixture-sweep.m4a"])
            r = c.request("download", tracks=[sweep])
            st = wait_downloads(c, lambda s: s.get("counts", {}).get("done") == 3)
            with lock:
                sweep_rs = [r for (n, r) in deny_state["log"] if n == "fixture-sweep.m4a"][sweep_before:]
            # Resolution numbers are a per-daemon counter (the earlier
            # cancelled sweep consumed some); this job must use
            # exactly two consecutive resolutions: denied, then retry.
            sweep_ok = (len(set(sweep_rs)) == 2
                        and max(int(x) for x in set(sweep_rs)) - min(int(x) for x in set(sweep_rs)) == 1)
            check(S, "openretry: first-transfer 403 retries once and completes (2 resolutions)",
                  r.get("result", {}).get("queued") == 1
                  and st.get("counts", {}).get("done") == 3 and sweep_ok,
                  (st.get("counts"), sweep_rs))
            # Second refusal stays Failed with no third resolution.
            open2 = {"id": "fixture-open2", "title": "Open Denied", "artist": "DL Artist",
                     "album": "DL Album", "durationSec": 6, "kind": "track"}
            with lock:
                deny_state["all"].add("fixture-open2.m4a")
            r = c.request("download", tracks=[open2])
            st = wait_downloads(c, lambda s: s.get("counts", {}).get("failed", 0) >= 1)
            with lock:
                open2_rs = [r for (n, r) in deny_state["log"] if n == "fixture-open2.m4a"]
                deny_state["all"].discard("fixture-open2.m4a")
            failed_items = st.get("failed", {}).get("items", []) if isinstance(st.get("failed"), dict) else st.get("failed", [])
            open2_ok = (len(set(open2_rs)) == 2
                        and max(int(x) for x in set(open2_rs)) - min(int(x) for x in set(open2_rs)) == 1)
            check(S, "openretry: persistent 403 fails source-access-denied with no third resolution",
                  r.get("result", {}).get("queued") == 1
                  and st.get("counts", {}).get("failed") == 1 and open2_ok
                  and any((i.get("error") or {}).get("code") == "source-access-denied"
                          for i in failed_items),
                  (st.get("counts"), open2_rs, failed_items))
            srv.shutdown(); srv.server_close(); server_down = True
            c.request("playTracks", tracks=[t1], startIndex=0)
            snap = c.wait_state(lambda s: s.get("state") == "playing"
                                and s.get("track", {}).get("id") == "fixture-tone-1", timeout=15)
            check(S, "offline playback works with the media server shut down",
                  snap is not None, (c.snapshot().get("state"), c.snapshot().get("errorCode")))
            c.request("shutdown"); c.close()
            owned_processes[-1].wait(timeout=10)  # release the socket lock before restarting
        c2 = fresh()
        clients.append(c2)
        if check(S, "restart client starts", c2 is not None):
            # The persisted index (not session job counts) is the
            # restart evidence: the marker and offline playback both
            # come from it, with the media server still shut down.
            page = c2.request("browse", kind="home").get("result", {})
            items = [i for sec in page.get("sections", []) for i in sec.get("items", [])]
            check(S, "download index survives restart (downloaded marker)",
                  any(i.get("id") == "fixture-tone-2" and i.get("downloaded") is True for i in items))
            c2.request("playTracks", tracks=[t1], startIndex=0)
            snap = c2.wait_state(lambda s: s.get("state") == "playing"
                                 and s.get("track", {}).get("id") == "fixture-tone-1", timeout=15)
            check(S, "offline playback after restart uses the persisted index",
                  snap is not None, (c2.snapshot().get("state"), c2.snapshot().get("errorCode")))
            c2.request("shutdown"); c2.close()
    except Exception as ex:
        emit("FAIL", S, "downloads section exception", repr(ex))
    finally:
        for client in clients:
            if client:
                client.close()
        with lock:
            slow["files"].clear()
        if not server_down:
            srv.shutdown(); srv.server_close()


def section_lyrics_automation():
    """ lyrics automation against a fake lrclib (VB_YT_MUSIC_LYRICS_BASE):
    a track change emits loading->ready, a fast A->B switch never shows
    A's lyrics on B (and a replay then serves A from cache), lyricsSave
    writes an LRC with ti/ar tags and timestamps, and an existing
    sidecar beside a downloaded file is used with no network request."""
    S = "lyrics-automation"
    import http.server as _hs
    import re as _re
    import urllib.parse as _up

    media = os.path.join(ROOT, "media")
    os.makedirs(media, exist_ok=True)
    if not shutil.which("ffmpeg"):
        emit("SKIP", S, "lyrics automation", "ffmpeg unavailable")
        return

    def ensure(name, freq):
        out = os.path.join(media, name)
        if not os.path.exists(out):
            subprocess.run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i",
                            f"sine=frequency={freq}:duration=12", "-c:a", "aac",
                            "-b:a", "128k", out], check=True)

    ensure("lyrics-a.m4a", 440)
    ensure("lyrics-b.m4a", 660)
    ensure("lyrics-c.m4a", 880)
    records = {
        "Alpha Song": "[ti:Alpha Song]\n[ar:Fake Artist]\n[00:01.00]Alpha line one\n[00:03.00]Alpha line two\n",
        "Beta Song": "[ti:Beta Song]\n[ar:Fake Artist]\n[00:01.00]Beta line one\n[00:03.00]Beta line two\n",
        "Gamma Song": "[00:01.00]Gamma network line\n",
    }
    lock = threading.Lock()
    queries = []

    class Handler(_hs.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            qs = _up.parse_qs(_up.urlsplit(self.path).query)
            title = qs.get("track_name", [""])[0]
            with lock:
                queries.append(title)
            if title == "Alpha Song":
                time.sleep(2.0)  # slow A: B must win and stay current
            text = records.get(title, "")
            payload = ([{"trackName": title, "artistName": "Fake Artist", "duration": 12,
                         "syncedLyrics": text, "plainLyrics": "plain fallback"}] if text else [])
            body = json.dumps(payload).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            try:
                self.wfile.write(body)
            except OSError:
                pass

    srv = _hs.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "lyrics-run")
    os.makedirs(runtime, exist_ok=True)
    download_dir = os.path.join(runtime, "music")
    env = {"VB_YT_MUSIC_LYRICS_BASE": f"http://127.0.0.1:{srv.server_address[1]}/api/"}
    track_a = {"id": "lyrics-a", "title": "Alpha Song", "artist": "Fake Artist",
               "album": "Fake Album", "durationSec": 12, "kind": "track"}
    track_b = {"id": "lyrics-b", "title": "Beta Song", "artist": "Fake Artist",
               "album": "Fake Album", "durationSec": 12, "kind": "track"}
    track_c = {"id": "lyrics-c", "title": "Gamma Song", "artist": "Fake Artist",
               "album": "Fake Album", "durationSec": 12, "kind": "track"}
    client = None

    def lyrics_events(c):
        with c.lock:
            return [e for e in c.events if e.get("event") == "lyricsChanged"]

    def wait_lyrics(c, pred, timeout=15):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for e in lyrics_events(c):
                if pred(e):
                    return e
            time.sleep(0.03)
        return None

    def lyric_text(ev_or_state):
        lyr = ev_or_state.get("lyrics", {}) if isinstance(ev_or_state, dict) else {}
        return lyr.get("text", "") if isinstance(lyr, dict) else ""

    try:
        client = SockClient(sock_path(runtime)) if daemonize(runtime, "null", env) == 0 else None
        c = client
        if check(S, "client starts", c is not None):
            c.request("settingsSet", key="downloadDir", value=download_dir)
            c.request("settingsSet", key="downloadLyrics", value=False)
            c.request("playTracks", tracks=[track_a, track_b], startIndex=0)
            ev = wait_lyrics(c, lambda e: e.get("trackId") == "lyrics-a" and e.get("status") == "loading")
            check(S, "track change emits loading for A", ev is not None)
            c.request("next")  # fast A->B while A's lookup is still in flight
            ev_b = wait_lyrics(c, lambda e: e.get("trackId") == "lyrics-b" and e.get("status") == "ready")
            check(S, "B reaches ready after the switch", ev_b is not None and "Beta line" in lyric_text(ev_b),
                  ev_b)
            time.sleep(3)  # outlive A's delayed response
            state = c.request("lyrics").get("result", {})
            text = lyric_text(state)
            check(S, "A's late lyrics never appear on B",
                  state.get("trackId") == "lyrics-b" and state.get("status") == "ready"
                  and "Beta line" in text and "Alpha" not in text, (state.get("trackId"), text[:80]))
            c.request("playTracks", tracks=[track_a], startIndex=0)
            ev_a = wait_lyrics(c, lambda e: e.get("trackId") == "lyrics-a" and e.get("status") == "ready"
                               and "Alpha line" in lyric_text(e))
            check(S, "replaying A serves A's lyrics (from cache)", ev_a is not None)
            c.request("playTracks", tracks=[track_b], startIndex=0)
            # Poll the current state itself: an old ready event for B
            # from the first switch would satisfy an event scan early.
            deadline = time.monotonic() + 15
            state = {}
            while time.monotonic() < deadline:
                state = c.request("lyrics").get("result", {})
                if state.get("trackId") == "lyrics-b" and state.get("status") == "ready":
                    break
                time.sleep(0.05)
            r = c.request("lyricsSave")
            path = r.get("result", {}).get("path", "")
            content = open(path).read() if path and os.path.exists(path) else ""
            check(S, "lyricsSave writes an LRC with tags and timestamps",
                  r.get("ok") is True and path and "[ti:Beta Song]" in content
                  and "[ar:Fake Artist]" in content
                  and _re.search(r"\[\d{2}:\d{2}\.\d{2}\]Beta line one", content) is not None,
                  (path, content[:120]))
            r = c.request("download", tracks=[track_c])
            deadline = time.monotonic() + 30
            c_path = ""
            while time.monotonic() < deadline and not c_path:
                st = c.request("downloads", offset=0, limit=100).get("result", {})
                for item in st.get("done", {}).get("items", []):
                    if item.get("trackId") == "lyrics-c":
                        c_path = item.get("path", "")
                time.sleep(0.1)
            check(S, "sidecar track downloads", bool(c_path), r)
            if c_path:
                # Conventional sidecar name: the audio file's base name +.lrc.
                with open(os.path.splitext(c_path)[0] + ".lrc", "w") as fh:
                    fh.write("[ti:Gamma Song]\n[ar:Fake Artist]\n[00:02.00]Sidecar gamma line\n")
                with lock:
                    gamma_before = queries.count("Gamma Song")
                c.request("playTracks", tracks=[track_c], startIndex=0)
                ev_c = wait_lyrics(c, lambda e: e.get("trackId") == "lyrics-c" and e.get("status") == "ready"
                                   and "Sidecar gamma line" in lyric_text(e))
                with lock:
                    gamma_after = queries.count("Gamma Song")
                check(S, "existing sidecar is used with no network request",
                      ev_c is not None and ev_c.get("lyrics", {}).get("source") == "sidecar"
                      and gamma_after == gamma_before,
                      (gamma_before, gamma_after))
            c.request("shutdown"); c.close()
    except Exception as ex:
        emit("FAIL", S, "lyrics automation section exception", repr(ex))
    finally:
        if client:
            client.close()
        srv.shutdown(); srv.server_close()


def section_account():
    """ account wiring against a fake InnerTube server that
    records only header presence/shape (never values): signIn with a
    SAPISID cookie probes VLLM with signed WEB_REMIX headers and the
    verdict flips the snapshot capabilities, library liked browse
    works signed-in, the player request carries no signed headers,
    and after signOut library/history are gated locally. The final
    phases pin the verification episode contract: a RotateCookies
    401 with a successful probe still reaches signedIn (renewal.*
    only), an Unknown probe verdict retries bounded times then ends
    invalid/verification-failed, and an unanswered probe ends at
    the deadline as invalid/verification-timeout. The fake cookie
    values below are fictional test strings."""
    S = "account"
    import http.server

    fixtures = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                             "../../../../../src/apps/yt-music/fixtures"))
    media_path = os.path.join(ROOT, "media", "fixture-tone-2.webm")
    valid_cookie = "SAPISID=fake-sapisid-for-account-section; OTHER=fake-session"
    sapisid_value = "fake-sapisid-for-account-section"
    try:
        signed_in = open(os.path.join(fixtures, "account-probe-signed-in.json"), "rb").read()
        player_ok = json.loads(open(os.path.join(fixtures, "player-ok.json"), "rb").read())
        os.stat(media_path)
    except OSError as error:
        emit("SKIP", S, "account fixtures and generated media present", repr(error))
        return
    hits = []
    rotate_hits = []
    # Probe behaviour switch for the verifying-episode phases at the
    # end of this section: "signedin" (normal), "unknown" (a response
    # with no verdict), "hang" (answers only after the deadline).
    probe_mode = {"mode": "signedin"}
    lock = threading.Lock()
    port_box = []

    def player_for(video_id):
        body = json.loads(json.dumps(player_ok))
        for f in body["streamingData"]["adaptiveFormats"]:
            f["url"] = f"http://127.0.0.1:{port_box[0]}/media/{f['itag']}?v={video_id}"
        return json.dumps(body).encode()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def reply(self, status, data, ctype="application/json"):
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

        def do_GET(self):
            data = open(media_path, "rb").read()
            rng = self.headers.get("Range", "")
            if rng.startswith("bytes="):
                start = int(rng[6:].split("-")[0] or 0)
                part = data[start:]
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{len(data) - 1}/{len(data)}")
                self.send_header("Content-Length", str(len(part)))
                self.end_headers()
                try:
                    self.wfile.write(part)
                except OSError:
                    pass
                return
            self.reply(200, data, "audio/webm")

        def do_POST(self):
            raw = self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}"
            if self.path.split("?", 1)[0] == "/RotateCookies":
                # Renewal is always refused in this section: a 401
                # here must be reported in renewal.* only and must
                # never block or undo a successful probe verdict.
                with lock:
                    rotate_hits.append({"path": self.path})
                self.reply(401, b"{}")
                return
            req = json.loads(raw)
            endpoint = self.path.split("?", 1)[0].split("/v1/", 1)[-1]
            auth = self.headers.get("Authorization", "")
            shape = auth.startswith("SAPISIDHASH ") and "_" in auth and len(auth) > 20
            with lock:
                hits.append({
                    "endpoint": endpoint, "browseId": req.get("browseId"),
                    "videoId": req.get("videoId"),
                    "target": req.get("target"),
                    "bodyKeys": sorted(req.keys()),
                    "clientName": req.get("context", {}).get("client", {}).get("clientName", ""),
                    "cookieMatches": self.headers.get("Cookie", "") == valid_cookie,
                    "cookiePresent": bool(self.headers.get("Cookie", "")),
                    "authShape": shape, "authPresent": bool(auth),
                    "authUser": self.headers.get("X-Goog-AuthUser", ""),
                    "origin": self.headers.get("X-Origin", ""),
                    "client": self.headers.get("X-YouTube-Client-Name", ""),
                })
            if endpoint == "visitor_id":
                self.reply(200, b'{"responseContext":{"visitorData":"fixtureVisitor0"}}')
            elif endpoint == "player":
                self.reply(200, player_for(req.get("videoId", "")))
            elif endpoint in ("like/like", "like/removelike"):
                # Real success shape per ytmusicapi validate_write_response:
                # a plain object with no showEngagementPanelEndpoint action.
                self.reply(200, b'{"responseContext":{"visitorData":"fixtureVisitor0"}}')
            elif endpoint == "browse" and req.get("browseId") == "VLLM" and probe_mode["mode"] == "unknown":
                # No shelf rows and no logged-out signal: Unknown.
                self.reply(200, b'{"contents":{}}')
            elif endpoint == "browse" and req.get("browseId") == "VLLM" and probe_mode["mode"] == "hang":
                time.sleep(8)
                try:
                    self.reply(200, signed_in)
                except OSError:
                    pass # the deadline already cancelled this probe
            elif endpoint == "browse" and req.get("browseId") == "VLLM" and probe_mode["mode"] == "empty-shelf":
                # The live 2026-12-15 shape: logged_in=1 with an
                # emptyState shelf and no contents array at all.
                self.reply(200, b'{"responseContext":{"serviceTrackingParams":'
                               b'[{"params":[{"key":"logged_in","value":"1"}]}]},'
                               b'"contents":{"musicPlaylistShelfRenderer":'
                               b'{"emptyState":{},"playlistId":"VLLM","contentsMultiSelectable":true}}}')
            else:
                self.reply(200, signed_in)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port_box.append(server.server_address[1])
    threading.Thread(target=server.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "acct-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    client = None

    def browse_hits():
        with lock:
            return [h for h in hits if h["endpoint"] == "browse"]

    def player_hits():
        with lock:
            return [h for h in hits if h["endpoint"] == "player"]

    def like_hits(endpoint):
        with lock:
            return [h for h in hits if h["endpoint"] == endpoint]

    def hit_count():
        with lock:
            return len(hits)

    def wait_snapshot(pred, timeout=12):
        deadline = time.monotonic() + timeout
        snap = {}
        while time.monotonic() < deadline:
            snap = client.request("snapshot").get("result", {}).get("snapshot", {})
            if pred(snap):
                return snap
            time.sleep(0.05)
        return snap

    try:
        daemonize(runtime, extra={
            "VB_YT_MUSIC_PROVIDER": "innertube",
            "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{port_box[0]}/v1/",
            "VB_YT_MUSIC_ACCOUNTS_BASE": f"http://127.0.0.1:{port_box[0]}",
            # Short verification deadline so the hang phase below
            # concludes in seconds (production default is 30 s).
            "VB_YT_MUSIC_VERIFY_DEADLINE_MS": "4000",
        })
        client = SockClient(sock_path(runtime))
        snap = client.hello.get("snapshot", {})
        caps = snap.get("capabilities", {})
        check(S, "handshake starts anonymous",
              snap.get("authenticated") is False and caps.get("account") == "anonymous"
              and snap.get("account", {}).get("state") == "signedOut", caps.get("account"))

        gated = client.request("browse", kind="library", sub="liked")
        time.sleep(0.2)
        check(S, "library browse before sign-in is authentication-required with no request",
              gated.get("error", {}).get("code") == "authentication-required"
              and not browse_hits(), gated.get("error", {}).get("code"))

        bad = client.request("signIn", cookie="OTHER=1; SESSION=fake-session-value")
        time.sleep(0.3)
        check(S, "signIn with an invalid cookie is invalid-cookie and reaches no server",
              bad.get("error", {}).get("code") == "invalid-cookie" and not browse_hits(),
              bad.get("error", {}).get("code"))

        reply = client.request("signIn", cookie=valid_cookie)
        result = reply.get("result", {})
        check(S, "signIn replies verifying immediately and never echoes the cookie",
              reply.get("ok") is True and result.get("state") == "verifying"
              and result.get("persistence") == "session"
              and sapisid_value not in json.dumps(reply), result)

        snap = wait_snapshot(lambda s: s.get("capabilities", {}).get("authenticatedBrowse") is True)
        caps = snap.get("capabilities", {})
        check(S, "probe verdict signed-in flips snapshot and capabilities",
              snap.get("authenticated") is True and caps.get("authenticatedBrowse") is True
              and caps.get("privateLibrary") is True and caps.get("historySync") is True
              and caps.get("libraryModification") is True
              and snap.get("account", {}).get("state") == "signedIn",
              (snap.get("authenticated"), caps.get("account")))

        probes = [h for h in browse_hits() if h["browseId"] == "VLLM"]
        check(S, "the probe browse carries signed WEB_REMIX headers",
              bool(probes) and probes[0]["cookieMatches"] and probes[0]["authShape"]
              and probes[0]["authUser"] == "0"
              and probes[0]["origin"] == "https://music.youtube.com"
              and probes[0]["client"] == "67",
              bool(probes) and (probes[0]["cookieMatches"], probes[0]["authShape"],
                                probes[0]["authUser"], probes[0]["client"]))

        page_reply = client.request("browse", kind="library", sub="liked")
        page = page_reply.get("result", {})
        items = [i for sec in page.get("sections", []) for i in sec.get("items", [])]
        check(S, "library liked browse works signed-in",
              page_reply.get("ok") is True and len(items) >= 1
              and page.get("source") == "remote"
              and any(i.get("kind") == "track" for i in items),
              (page_reply.get("ok"), len(items), page.get("source")))

        client.request("playTracks", tracks=[{"id": "fixturePl01", "title": "Playback Auth Check",
                                              "kind": "track"}])
        snap = wait_snapshot(lambda s: s.get("state") in ("playing", "error"), 12)
        p = player_hits()
        check(S, "the player request carries no signed headers",
              snap.get("state") == "playing" and bool(p)
              and all(not h["cookiePresent"] and not h["authPresent"] and not h["authUser"]
                      and h["client"] == "101" for h in p),
              (snap.get("state"), len(p)))

        # Liked state (frozen heart contract): the fake VLLM page
        # carries fixture0001/fixture0002, not fixturePl01, so a
        # completed verification walk makes fixturePl01 known-false.
        snap = wait_snapshot(lambda s: "liked" in s
                             and s.get("track", {}).get("id") == "fixturePl01")
        check(S, "snapshot.liked is known-false outside the walked VLLM page",
              snap.get("liked") is False, snap.get("liked"))

        malformed = client.request("setLiked", trackId="fixturePl01")
        time.sleep(0.2)
        check(S, "setLiked without liked is invalid-argument and sends nothing",
              malformed.get("error", {}).get("code") == "invalid-argument"
              and not like_hits("like/like"),
              malformed.get("error", {}).get("code"))

        like_reply = client.request("setLiked", trackId="fixturePl01", liked=True)
        likes = like_hits("like/like")
        check(S, "setLiked sends exactly one signed like/like with the exact body",
              like_reply.get("ok") is True
              and like_reply.get("result", {}) == {"trackId": "fixturePl01", "liked": True}
              and len(likes) == 1 and likes[0]["target"] == {"videoId": "fixturePl01"}
              and likes[0]["bodyKeys"] == ["context", "target"]
              and likes[0]["clientName"] == "WEB_REMIX"
              and likes[0]["cookieMatches"] and likes[0]["authShape"],
              bool(likes) and (likes[0]["endpoint"], likes[0]["target"], likes[0]["bodyKeys"]))
        snap = wait_snapshot(lambda s: s.get("liked") is True
                             and s.get("track", {}).get("id") == "fixturePl01")
        check(S, "snapshot.liked is true after setLiked",
              snap.get("liked") is True, snap.get("liked"))

        client.request("playTracks", tracks=[{"id": "fixture0001", "title": "Fixture Song One",
                                              "kind": "track"}])
        snap = wait_snapshot(lambda s: s.get("track", {}).get("id") == "fixture0001"
                             and s.get("liked") is True)
        players_now = player_hits()
        check(S, "the VLLM walk seeds snapshot.liked for a walked track",
              snap.get("liked") is True
              and all(not h["cookiePresent"] and not h["authPresent"] for h in players_now),
              snap.get("liked"))

        unlike_reply = client.request("setLiked", trackId="fixture0001", liked=False)
        unlikes = like_hits("like/removelike")
        snap = wait_snapshot(lambda s: s.get("track", {}).get("id") == "fixture0001"
                             and s.get("liked") is False)
        check(S, "setLiked false sends like/removelike and clears snapshot.liked",
              unlike_reply.get("ok") is True
              and len(unlikes) == 1 and unlikes[0]["target"] == {"videoId": "fixture0001"}
              and unlikes[0]["cookieMatches"] and unlikes[0]["authShape"]
              and snap.get("liked") is False,
              bool(unlikes) and unlikes[0]["endpoint"])

        blob = json.dumps(client.request("snapshot")) + json.dumps(client.request("diagnostics"))
        check(S, "snapshots and diagnostics never expose credential values",
              sapisid_value not in blob and valid_cookie not in blob and "SAPISIDHASH" not in blob,
              sapisid_value in blob)

        out = client.request("signOut")
        check(S, "signOut replies signedOut",
              out.get("ok") is True and out.get("result", {}).get("state") == "signedOut",
              out.get("result", {}).get("state"))
        snap = wait_snapshot(lambda s: s.get("account", {}).get("state") == "signedOut"
                             and s.get("capabilities", {}).get("account") == "anonymous")
        check(S, "after signOut the snapshot is anonymous again",
              snap.get("authenticated") is False and "liked" not in snap
              and snap.get("capabilities", {}).get("account") == "anonymous",
              snap.get("capabilities", {}).get("account"))

        before = len(browse_hits())
        gated = client.request("browse", kind="library", sub="liked")
        time.sleep(0.3)
        check(S, "library browse after signOut is gated, not served from cache",
              gated.get("ok") is not True
              and gated.get("error", {}).get("code") == "authentication-required"
              and len(browse_hits()) == before,
              (gated.get("error", {}).get("code"), len(browse_hits()) - before))
        hist = client.request("browse", kind="history")
        check(S, "history browse after signOut is authentication-required",
              hist.get("error", {}).get("code") == "authentication-required",
              hist.get("error", {}).get("code"))
        before_hits = hit_count()
        denied_like = client.request("setLiked", trackId="fixturePl01", liked=True)
        time.sleep(0.3)
        check(S, "setLiked after signOut is authentication-required with zero requests",
              denied_like.get("error", {}).get("code") == "authentication-required"
              and hit_count() == before_hits,
              (denied_like.get("error", {}).get("code"), hit_count() - before_hits))
        # Frontend-owned sidebar lock preference: persisted opaquely
        # through settingsSet/settingsGet with bool validation.
        lock_set = client.request("settingsSet", key="sidebarLocked", value=True)
        lock_got = client.request("settingsGet").get("result", {})
        check(S, "sidebarLocked=true is accepted and echoed by settingsGet",
              lock_set.get("ok") is True
              and lock_set.get("result", {}).get("settings", {}).get("sidebarLocked") is True
              and lock_got.get("sidebarLocked") is True,
              lock_got.get("sidebarLocked"))
        lock_bad = client.request("settingsSet", key="sidebarLocked", value="yes")
        check(S, "sidebarLocked with a non-boolean value is invalid-argument",
              lock_bad.get("error", {}).get("code") == "invalid-argument",
              lock_bad.get("error", {}).get("code"))
        hint_set = client.request("settingsSet", key="trayHintShown", value=True)
        hint_got = client.request("settingsGet").get("result", {})
        check(S, "trayHintShown=true is accepted and echoed by settingsGet",
              hint_set.get("ok") is True
              and hint_set.get("result", {}).get("settings", {}).get("trayHintShown") is True
              and hint_got.get("trayHintShown") is True,
              hint_got.get("trayHintShown"))
        hint_bad = client.request("settingsSet", key="trayHintShown", value="yes")
        check(S, "trayHintShown with a non-boolean value is invalid-argument",
              hint_bad.get("error", {}).get("code") == "invalid-argument",
              hint_bad.get("error", {}).get("code"))
        # Frontend-owned recent searches: sanitized (trimmed, capped
        # at 24, blanks dropped) and echoed by settingsGet.
        rec_set = client.request(
            "settingsSet", key="recentSearches",
            value=["  juice wrld  ", "", "the kid laroi"] + ["q%d" % i for i in range(30)])
        rec_got = client.request("settingsGet").get("result", {})
        rec_list = rec_got.get("recentSearches") or []
        check(S, "recentSearches is sanitized and echoed by settingsGet",
              rec_set.get("ok") is True
              and rec_list[:2] == ["juice wrld", "the kid laroi"]
              and len(rec_list) == 24,
              rec_list[:3])
        rec_bad = client.request("settingsSet", key="recentSearches", value="juice")
        check(S, "recentSearches with a non-array value is invalid-argument",
              rec_bad.get("error", {}).get("code") == "invalid-argument",
              rec_bad.get("error", {}).get("code"))
        # Frontend-owned locally played episodes ("Mark as played"):
        # trimmed, deduped, capped at 500 and echoed by settingsGet.
        played_set = client.request(
            "settingsSet", key="playedEpisodes",
            value=[" fixtureEp01 ", "", 7, "fixtureEp02", "fixtureEp01"]
                  + ["ep%03d" % i for i in range(600)])
        played_got = client.request("settingsGet").get("result", {})
        played_list = played_got.get("playedEpisodes") or []
        check(S, "playedEpisodes is sanitized and echoed by settingsGet",
              played_set.get("ok") is True
              and played_list[:2] == ["fixtureEp01", "fixtureEp02"]
              and len(played_list) == 500,
              played_list[:3])
        played_bad = client.request("settingsSet", key="playedEpisodes", value="fixtureEp01")
        check(S, "playedEpisodes with a non-array value is invalid-argument",
              played_bad.get("error", {}).get("code") == "invalid-argument",
              played_bad.get("error", {}).get("code"))

        # --- verification episode: renewal 401 must not block a
        # successful probe (the probe decides validity; rotation
        # failure is renewal.* evidence only). The cookie carries a
        # primary session id so the rotator actually attempts.
        renewable_cookie = valid_cookie + "; __Secure-1PSID=fakePrimarySession"
        client.request("signIn", cookie=renewable_cookie)
        snap = wait_snapshot(lambda s: s.get("account", {}).get("state") == "signedIn")
        snap = wait_snapshot(
            lambda s: s.get("account", {}).get("renewal", {}).get("attempts", 0) >= 1
            and s.get("account", {}).get("renewal", {}).get("lastResult") == "http-401")
        acc = snap.get("account", {})
        with lock:
            rotations = len(rotate_hits)
        check(S, "RotateCookies 401 with a valid probe still reaches signedIn",
              acc.get("state") == "signedIn" and snap.get("authenticated") is True
              and acc.get("reason", "") == "" and rotations >= 1
              and acc.get("renewal", {}).get("consecutiveFailures", 0) >= 1,
              (acc.get("state"), acc.get("renewal"), rotations))
        probe_diag = (client.request("diagnostics").get("result", {}).get("diagnostics", {})
                      .get("provider", {}).get("sessionProbe", {}))
        check(S, "probe diagnostics record the signedIn verdict without secrets",
              probe_diag.get("lastVerdict") == "signedIn" and probe_diag.get("lastHttpStatus") == 200
              and probe_diag.get("lastShelfPresent") is True and probe_diag.get("lastShelfCount", 0) >= 1
              and probe_diag.get("lastShelfMaxArray", 0) >= 1
              and sapisid_value not in json.dumps(probe_diag), probe_diag)
        client.request("signOut")

        # --- verification episode: an Unknown probe verdict retries
        # a bounded number of times, then ends as invalid with a
        # reason (never hangs in verifying, never loops).
        def probe_hits():
            with lock:
                return sum(1 for h in hits if h["endpoint"] == "browse" and h["browseId"] == "VLLM")

        with lock:
            probe_mode["mode"] = "unknown"
        before_probes = probe_hits()
        client.request("signIn", cookie=valid_cookie)
        snap = wait_snapshot(lambda s: s.get("account", {}).get("state") == "invalid")
        acc = snap.get("account", {})
        check(S, "unknown probe verdict ends verifying as invalid/verification-failed",
              acc.get("state") == "invalid" and acc.get("reason") == "verification-failed",
              acc)
        time.sleep(2.5)
        check(S, "unknown verdict probe retries are bounded (3 attempts, no loop)",
              probe_hits() - before_probes == 3, probe_hits() - before_probes)
        probe_diag = (client.request("diagnostics").get("result", {}).get("diagnostics", {})
                      .get("provider", {}).get("sessionProbe", {}))
        check(S, "probe diagnostics distinguish a verdict-less 200 from an HTTP refusal",
              probe_diag.get("lastVerdict") == "unknown" and probe_diag.get("lastHttpStatus") == 200
              and probe_diag.get("lastShelfPresent") is False and probe_diag.get("lastShelfCount") == 0
              and probe_diag.get("lastLoggedIn1") is False
              and probe_diag.get("lastLoggedOutSignal") is False, probe_diag)
        client.request("signOut")

        # --- verification episode: a probe that never answers is
        # ended by the deadline; its late reply cannot resurrect
        # the session.
        with lock:
            probe_mode["mode"] = "hang"
        client.request("signIn", cookie=valid_cookie)
        snap = wait_snapshot(lambda s: s.get("account", {}).get("state") == "invalid")
        acc = snap.get("account", {})
        check(S, "unanswered probe ends verifying as invalid/verification-timeout",
              acc.get("state") == "invalid" and acc.get("reason") == "verification-timeout",
              acc)
        time.sleep(6) # past the fake's 8 s delayed reply
        snap = client.request("snapshot").get("result", {}).get("snapshot", {})
        acc = snap.get("account", {})
        check(S, "late probe reply after the deadline does not resurrect the session",
              acc.get("state") == "invalid" and acc.get("reason") == "verification-timeout",
              acc)
        with lock:
            probe_mode["mode"] = "signedin"
        client.request("signOut")

        # --- verification episode: the live empty-shelf shape
        # (logged_in=1, shelf present but no contents) is SignedIn.
        with lock:
            probe_mode["mode"] = "empty-shelf"
        client.request("signIn", cookie=valid_cookie)
        snap = wait_snapshot(lambda s: s.get("account", {}).get("state") == "signedIn")
        acc = snap.get("account", {})
        probe_diag = (client.request("diagnostics").get("result", {}).get("diagnostics", {})
                      .get("provider", {}).get("sessionProbe", {}))
        check(S, "logged_in=1 with an empty shelf verifies signed-in (live shape)",
              acc.get("state") == "signedIn" and acc.get("reason", "") == ""
              and probe_diag.get("lastVerdict") == "signedIn"
              and probe_diag.get("lastLoggedIn1") is True
              and probe_diag.get("lastShelfCount", 0) >= 1
              and probe_diag.get("lastShelfMaxArray") == 0,
              (acc, probe_diag))
        with lock:
            probe_mode["mode"] = "signedin"
        client.request("signOut")
        client.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "account section exception", repr(error))
    finally:
        if client:
            client.close()
        server.shutdown()
        server.server_close()


def section_account_writes():
    """ account writes against a fake InnerTube server: gated before
    sign-in (no request), signed on the wire after verification, exact
    bodies, confirmed replies, cache invalidation of the changed page,
    libraryChanged events, no retry of a failed playlist create, one
    retry of an idempotent like, the write rate limit, and gating again
    after sign-out. Cookie values are fictional test strings."""
    S = "account-writes"
    import base64
    import http.server

    fixtures = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                             "../../../../../src/apps/yt-music/fixtures"))
    cookie = "SAPISID=fake-sapisid-for-writes; OTHER=fake-session"
    try:
        signed_in = open(os.path.join(fixtures, "account-probe-signed-in.json"), "rb").read()
    except OSError as error:
        emit("SKIP", S, "account fixtures present", repr(error))
        return
    hits = []
    lock = threading.Lock()
    fail_once = {"like/like": 1}
    upload_path = "/playlist_image_upload/playlist_custom_thumbnail"
    fixture_blob = "fixture-encrypted-thumbnail"
    declared_size = 0

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def reply(self, status, data):
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

        def do_POST(self):
            nonlocal declared_size
            data = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            signed = (self.headers.get("Authorization", "").startswith("SAPISIDHASH ")
                      and bool(self.headers.get("Cookie")))
            path, _, query = self.path.partition("?")
            if path == upload_path:
                command = self.headers.get("X-Goog-Upload-Command")
                if not signed or self.headers.get("X-Goog-Upload-Protocol") != "resumable":
                    self.reply(403, b"{}")
                elif command == "start" and query == "authuser=0" and not data:
                    declared_size = int(self.headers.get("X-Goog-Upload-Header-Content-Length") or 0)
                    host, port = self.server.server_address
                    self.send_response(200)
                    self.send_header("X-Goog-Upload-URL", f"http://{host}:{port}{upload_path}?upload_id=fixture")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                elif (command == "upload, finalize" and query == "upload_id=fixture"
                      and self.headers.get("X-Goog-Upload-Offset") == "0"
                      and len(data) == declared_size and data.startswith(b"\x89PNG\r\n\x1a\n")):
                    self.reply(200, json.dumps({"encryptedBlobId": fixture_blob}).encode())
                else:
                    self.reply(400, b"{}")
                return
            req = json.loads(data or b"{}")
            endpoint = self.path.split("?", 1)[0].split("/v1/", 1)[-1]
            req.pop("context", None)
            with lock:
                hits.append({"endpoint": endpoint, "body": req,
                             "signed": signed})
                inject = endpoint == "like/like" and req.get("target", {}).get("videoId") == "retryOnce00" \
                    and fail_once["like/like"] > 0
                if inject:
                    fail_once["like/like"] -= 1
            if inject:
                self.reply(503, b"{}")
            elif endpoint == "visitor_id":
                self.reply(200, b'{"responseContext":{"visitorData":"fixtureVisitor0"}}')
            elif endpoint == "browse":
                self.reply(200, signed_in)
            elif endpoint == "playlist/create":
                if req.get("title") == "fail me":
                    self.reply(500, b"{}")
                else:
                    self.reply(200, b'{"playlistId":"PLcreatedFixture01"}')
            elif endpoint == "browse/edit_playlist":
                if req.get("playlistId") == "PLartworkRefused01" and any(
                        a.get("action") == "ACTION_SET_CUSTOM_THUMBNAIL" for a in req.get("actions", [])):
                    self.reply(403, b'{"error":{"code":403,"status":"PERMISSION_DENIED"}}')
                else:
                    self.reply(200, json.dumps({"status": "STATUS_SUCCEEDED", "playlistEditResults": [
                        {"playlistEditVideoAddedResultData": {"videoId": "dQw4w9WgXcQ", "setVideoId": "SETNEW01"}}]}).encode())
            else:
                self.reply(200, b'{"responseContext":{}}')

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "aw-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    client = None

    def ep_hits(name):
        with lock:
            return [h for h in hits if h["endpoint"] == name]

    try:
        daemonize(runtime, extra={"VB_YT_MUSIC_PROVIDER": "innertube",
                                  "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{server.server_address[1]}/v1/"})
        client = SockClient(sock_path(runtime))
        gated = client.request("like", videoId="dQw4w9WgXcQ", status="like")
        time.sleep(0.2)
        check(S, "writes before sign-in are authentication-required with no request",
              gated.get("error", {}).get("code") == "authentication-required" and not ep_hits("like/like"))
        acts = client.request("snapshot").get("result", {}).get("snapshot", {}).get("actions", {})
        check(S, "signed out: snapshot.actions marks account actions unavailable, playback available",
              acts.get("like", {}).get("available") is False and acts.get("like", {}).get("reason") == "sign-in-required"
              and acts.get("play", {}).get("available") is True, {k: acts.get(k) for k in ("like", "play")})

        client.request("signIn", cookie=cookie)
        deadline = time.monotonic() + 12
        snap = {}
        while time.monotonic() < deadline:
            snap = client.request("snapshot").get("result", {}).get("snapshot", {})
            if snap.get("authenticated"):
                break
            time.sleep(0.05)
        check(S, "verified session advertises accountWrites",
              snap.get("capabilities", {}).get("accountWrites") is True, snap.get("capabilities", {}).get("account"))
        check(S, "signed in: account actions become available in the same snapshot",
              snap.get("actions", {}).get("deletePlaylist", {}).get("available") is True)
        page = client.request("browse", kind="library", sub="playlists").get("result", {})
        page_items = [i for sec in page.get("sections", []) for i in sec.get("items", [])]
        check(S, "browse items carry structural actions",
              bool(page_items) and all(isinstance(i.get("actions"), list) and i["actions"] for i in page_items),
              [i.get("actions") for i in page_items[:2]])

        client.request("browse", kind="library", sub="liked")
        before = len(ep_hits("browse"))
        client.request("browse", kind="library", sub="liked")
        time.sleep(0.3)
        cached = len(ep_hits("browse")) == before
        liked = client.request("like", videoId="dQw4w9WgXcQ", status="like")
        w = ep_hits("like/like")[-1:] or [{}]
        check(S, "like sends one signed like/like with the video target",
              liked.get("ok") is True and w[0].get("signed") is True
              and w[0].get("body") == {"target": {"videoId": "dQw4w9WgXcQ"}}, (liked.get("error"), w[0].get("body")))
        time.sleep(0.3)
        changed = [e for e in client.events if e.get("event") == "libraryChanged" and e.get("command") == "like"]
        check(S, "a confirmed like broadcasts libraryChanged with its scope",
              bool(changed) and "library:liked" in changed[-1].get("scopes", []), changed[-1:] or None)
        client.request("browse", kind="library", sub="liked")
        time.sleep(0.3)
        check(S, "liked songs were cached before and are refetched after the like",
              cached and len(ep_hits("browse")) == before + 1, (cached, before, len(ep_hits("browse"))))

        before_force = len(ep_hits("browse"))
        force = client.request("forceFetch")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and len(ep_hits("browse")) <= before_force:
            time.sleep(0.05)
        client.request("browse", kind="library", sub="liked")
        time.sleep(0.3)
        force_events = [e for e in client.events if e.get("event") == "libraryChanged"
                        and e.get("command") == "forceFetch"]
        check(S, "forceFetch clears the browse cache and refetches library data from the network",
              force.get("ok") is True and len(ep_hits("browse")) >= before_force + 2
              and bool(force_events)
              and "library:liked" in force_events[-1].get("scopes", [])
              and "home" in force_events[-1].get("scopes", []),
              (force, before_force, len(ep_hits("browse")), force_events[-1:] or None))

        created = client.request("playlistCreate", title="Road trip", videoIds=["dQw4w9WgXcQ"])
        body = (ep_hits("playlist/create")[-1:] or [{}])[0].get("body", {})
        check(S, "playlistCreate returns the new id and sends a private playlist",
              created.get("result", {}).get("browseId") == "VLPLcreatedFixture01"
              and body.get("privacyStatus") == "PRIVATE" and body.get("videoIds") == ["dQw4w9WgXcQ"], created)
        edited = client.request("playlistEdit", playlistId="VLPLcreatedFixture01", add=["dQw4w9WgXcQ"],
                                remove=[{"videoId": "dQw4w9WgXcQ", "setVideoId": "SETOLD01"}])
        actions = (ep_hits("browse/edit_playlist")[-1:] or [{}])[0].get("body", {}).get("actions", [])
        check(S, "playlistEdit sends add and remove actions and returns added entry ids",
              edited.get("result", {}).get("added") == [{"videoId": "dQw4w9WgXcQ", "setVideoId": "SETNEW01"}]
              and [a.get("action") for a in actions] == ["ACTION_ADD_VIDEO", "ACTION_REMOVE_VIDEO"], edited)
        artwork_path = os.path.join(runtime, "playlist-cover.png")
        with open(artwork_path, "wb") as stream:
            stream.write(base64.b64decode(
                "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEUlEQVR4nGPInrMKjhiI4wAAvAIbEYmIH9QAAAAASUVORK5CYII="))
        artwork = client.request("playlistEdit", playlistId="VLPLcreatedFixture01", thumbnailPath=artwork_path)
        body = (ep_hits("browse/edit_playlist")[-1:] or [{}])[0].get("body", {})
        check(S, "playlist artwork uses a signed root-level POST handshake, uploads, then attaches the blob",
              artwork.get("ok") is True and body.get("playlistId") == "PLcreatedFixture01"
              and any(a.get("action") == "ACTION_SET_CUSTOM_THUMBNAIL"
                      and a.get("addedCustomThumbnail", {}).get("playlistScottyEncryptedBlobId") == fixture_blob
                      for a in body.get("actions", [])), artwork.get("error"))
        refused = client.request("playlistEdit", playlistId="VLPLartworkRefused01", thumbnailPath=artwork_path)
        error = refused.get("error", {})
        check(S, "a 403 attaching uploaded artwork is reported as a refusal",
              refused.get("ok") is False and error.get("code") == "provider-request-rejected"
              and "accepted the image upload" in error.get("message", "") and "HTTP 403" in error.get("message", ""),
              error)
        time.sleep(1.2)
        creates = len(ep_hits("playlist/create"))
        failed = client.request("playlistCreate", title="fail me")
        time.sleep(1.5)
        check(S, "a failed playlistCreate is reported and never resent",
              failed.get("ok") is False and len(ep_hits("playlist/create")) == creates + 1, failed.get("error"))
        time.sleep(1.2)
        retried = client.request("like", videoId="retryOnce00", status="like")
        sends = [h for h in ep_hits("like/like") if h["body"].get("target", {}).get("videoId") == "retryOnce00"]
        check(S, "an idempotent like is retried once after a 503",
              retried.get("ok") is True and len(sends) == 2, (retried.get("error"), len(sends)))
        bad = client.request("playlistDelete", playlistId="../escape")
        check(S, "malformed write arguments are rejected locally",
              bad.get("error", {}).get("code") == "invalid-argument")
        codes = [client.request("like", videoId="dQw4w9WgXcQ", status="none").get("error", {}).get("code")
                 for _ in range(8)]
        check(S, "a burst of writes hits the rate limit", "rate-limited" in codes, codes)

        client.request("signOut")
        acts = {}
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            acts = client.request("snapshot").get("result", {}).get("snapshot", {}).get("actions", {})
            if acts.get("like", {}).get("available") is False:
                break
            time.sleep(0.05)
        check(S, "sign-out withdraws account actions without any re-browse",
              acts.get("like", {}).get("available") is False and acts.get("addToPlaylist", {}).get("available") is False)
        after = client.request("like", videoId="dQw4w9WgXcQ", status="like")
        check(S, "writes after sign-out are authentication-required",
              after.get("error", {}).get("code") == "authentication-required")
        client.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "account writes section exception", repr(error))
    finally:
        if client:
            client.close()
        server.shutdown()
        server.server_close()


def section_recommendations_podcasts():
    """Recommendation feedback, mood chips, mixes/shuffle, podcasts,
    credits and playlist suggestions against a fake InnerTube server:
    home chips and menu tokens reach the UI with their actions; chip
    params, shuffle params and the podcast search filter go out on the
    wire; podcast/episode/credits pages open anonymously; feedback and
    suggestions are gated before sign-in (no request) and signed after;
    Not interested invalidates the cached home; suggestions take two
    requests, are never cached and refresh with the reload token;
    episodeSave edits SE; a dislike is reflected on later pages. Cookie
    values are fictional test strings."""
    S = "recommendations-podcasts"
    import http.server

    fixtures = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                             "../../../../../src/apps/yt-music/fixtures"))
    try:
        load = lambda name: open(os.path.join(fixtures, name), "rb").read()
        signed_in = load("account-probe-signed-in.json")
        home = load("live-home-menus.json")
        owned = load("live-playlist-owned.json")
        suggestions = load("live-playlist-suggestions.json")
        podcast = load("live-podcast.json")
        episode = load("live-episode.json")
        credits = load("live-credits.json")
        radio = load("live-radio.json")
    except OSError as error:
        emit("SKIP", S, "fixtures present", repr(error))
        return
    hits = []
    lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def reply(self, data):
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

        def do_POST(self):
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            endpoint = self.path.split("?", 1)[0].split("/v1/", 1)[-1]
            req.pop("context", None)
            signed = self.headers.get("Authorization", "").startswith("SAPISIDHASH ")
            with lock:
                hits.append({"endpoint": endpoint, "body": req, "signed": signed})
            bid = req.get("browseId", "")
            cont = req.get("continuation", "")
            if endpoint == "visitor_id":
                self.reply(b'{"responseContext":{"visitorData":"fixtureVisitor0"}}')
            elif endpoint == "feedback":
                self.reply(b'{"feedbackResponses":[{"isProcessed":true}]}')
            elif endpoint == "browse/edit_playlist":
                self.reply(b'{"status":"STATUS_SUCCEEDED"}')
            elif endpoint == "next":
                self.reply(radio)
            elif endpoint == "search":
                self.reply(b'{"contents":{}}')
            elif endpoint.startswith("like/"):
                self.reply(b'{"responseContext":{}}')
            elif cont in ("fixture-related-playlists", "fixtureSuggestionsReload"):
                self.reply(suggestions)
            elif bid == "FEmusic_home":
                self.reply(home)
            elif bid == "VLPLfixtureSynthetic":
                self.reply(owned)
            elif bid.startswith("MPSP"):
                self.reply(podcast)
            elif bid.startswith("MPED"):
                self.reply(episode)
            elif bid.startswith("MPTC"):
                self.reply(credits)
            else:
                self.reply(signed_in)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "rp-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    client = None

    def ep_hits(name, pred=lambda h: True):
        with lock:
            return [h for h in hits if h["endpoint"] == name and pred(h)]

    def first_item(page):
        return next((i for sec in page.get("sections", []) for i in sec.get("items", [])), {})

    try:
        daemonize(runtime, extra={"VB_YT_MUSIC_PROVIDER": "innertube",
                                  "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{server.server_address[1]}/v1/"})
        client = SockClient(sock_path(runtime))

        page = client.request("browse", kind="home").get("result", {})
        chips = page.get("info", {}).get("chips", [])
        song = first_item(page)
        check(S, "home publishes mood chips with their params",
              [c.get("title") for c in chips] == ["Podcasts", "Relax"] and chips[0].get("params") == "ggNfixturePodcasts",
              chips)
        check(S, "home items carry feedback tokens and their menu actions",
              song.get("notInterestedToken") == "AB_fixtureNotInterested_01"
              and song.get("notInterestedUndoToken") == "AB_fixtureNotInterestedUndo_01"
              and {"notInterested", "hideArtist", "viewCredits", "startRadio"} <= set(song.get("actions", [])),
              song.get("actions"))
        acts = client.request("snapshot").get("result", {}).get("snapshot", {}).get("actions", {})
        check(S, "signed out: feedback actions unavailable, credits and shuffle available",
              acts.get("notInterested", {}).get("reason") == "sign-in-required"
              and acts.get("viewCredits", {}).get("available") is True
              and acts.get("shuffle", {}).get("available") is True,
              {k: acts.get(k) for k in ("notInterested", "viewCredits", "shuffle")})

        client.request("browse", kind="home", params="ggNfixtureRelax")
        sent = ep_hits("browse", lambda h: h["body"].get("browseId") == "FEmusic_home")
        check(S, "a chip re-browses home with the chip's params",
              any(h["body"].get("params") == "ggNfixtureRelax" for h in sent), [h["body"] for h in sent])

        shuffled = client.request("browse", kind="radio", browseId="OLAK5uy_fixtureAlbum01", params="wAEB8gECKAE%3D")
        nxt = (ep_hits("next")[-1:] or [{}])[0].get("body", {})
        check(S, "shuffle sends the playlist with its shuffle params",
              shuffled.get("ok") is True and nxt.get("playlistId") == "OLAK5uy_fixtureAlbum01"
              and nxt.get("params") == "wAEB8gECKAE%3D", (shuffled.get("error"), nxt))
        bad = client.request("browse", kind="radio", browseId="OLAK5uy_fixtureAlbum01", params="arbitrary")
        check(S, "unknown radio params are rejected locally",
              bad.get("error", {}).get("code") == "invalid-argument", bad.get("error"))

        client.request("browse", kind="search", query="history", searchType="podcasts")
        srch = (ep_hits("search")[-1:] or [{}])[0].get("body", {})
        check(S, "podcast search sends the podcasts filter",
              srch.get("params") == "EgWKAQJQAWoMEA4QChADEAQQCRAF", srch)

        show = client.request("browse", kind="podcast", browseId="MPSPPLfixtureShow0001").get("result", {})
        ep = first_item(show)
        check(S, "a podcast opens anonymously with playable episodes",
              show.get("kind") == "podcast" and show.get("info", {}).get("libraryTarget") == "PLfixtureShow0001"
              and "saveToLibrary" in show.get("info", {}).get("actions", [])
              and ep.get("itemType") == "episode" and "saveEpisode" in ep.get("actions", [])
              and bool(show.get("continuation")), (show.get("info"), ep.get("actions")))
        epi = client.request("browse", kind="episode", browseId="MPEDfixtureEp01").get("result", {})
        check(S, "an episode page names its show and saved state",
              epi.get("info", {}).get("podcastId") == "MPSPPLfixtureShow0001"
              and epi.get("info", {}).get("savedForLater") is True
              and "saveEpisode" in epi.get("info", {}).get("actions", []), epi.get("info"))
        cr = client.request("browse", kind="credits", browseId="MPTCfixtureVid1").get("result", {})
        check(S, "song credits open as sections of names",
              [c.get("title") for c in cr.get("info", {}).get("credits", [])] == ["Performed by", "Written by"],
              cr.get("info"))
        malformed = client.request("browse", kind="episode", browseId="MPEDnot/valid")
        check(S, "malformed podcast ids are rejected locally",
              malformed.get("error", {}).get("code") == "invalid-argument")

        before = len(ep_hits("feedback"))
        gated = client.request("recommendationFeedback", feedbackToken="AB_fixtureNotInterested_01")
        sugg = client.request("browse", kind="playlistSuggestions", browseId="VLPLfixtureSynthetic")
        time.sleep(0.2)
        check(S, "feedback and suggestions before sign-in are authentication-required with no request",
              gated.get("error", {}).get("code") == "authentication-required"
              and sugg.get("error", {}).get("code") == "authentication-required"
              and len(ep_hits("feedback")) == before
              and not ep_hits("browse", lambda h: h["body"].get("browseId") == "VLPLfixtureSynthetic"),
              (gated.get("error"), sugg.get("error")))

        client.request("signIn", cookie="SAPISID=fake-sapisid-for-recs; OTHER=fake-session")
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            if client.request("snapshot").get("result", {}).get("snapshot", {}).get("authenticated"):
                break
            time.sleep(0.05)

        client.request("browse", kind="home")
        homes = len(ep_hits("browse", lambda h: h["body"].get("browseId") == "FEmusic_home" and not h["body"].get("params")))
        client.request("browse", kind="home")
        cached = len(ep_hits("browse", lambda h: h["body"].get("browseId") == "FEmusic_home" and not h["body"].get("params"))) == homes
        done = client.request("recommendationFeedback", feedbackToken="AB_fixtureNotInterested_01")
        fb = (ep_hits("feedback")[-1:] or [{}])[0]
        check(S, "Not interested sends one signed feedback with the item's token",
              done.get("ok") is True and fb.get("signed") is True
              and fb.get("body") == {"feedbackTokens": ["AB_fixtureNotInterested_01"]}, (done.get("error"), fb))
        time.sleep(0.3)
        changed = [e for e in client.events if e.get("event") == "libraryChanged"
                   and e.get("command") == "recommendationFeedback"]
        client.request("browse", kind="home")
        refetched = len(ep_hits("browse", lambda h: h["body"].get("browseId") == "FEmusic_home" and not h["body"].get("params")))
        check(S, "feedback broadcasts the home scope and the cached home is refetched",
              cached and bool(changed) and changed[-1].get("scopes") == ["home"] and refetched == homes + 1,
              (cached, changed[-1:], homes, refetched))

        sug = client.request("browse", kind="playlistSuggestions", browseId="VLPLfixtureSynthetic").get("result", {})
        steps = ep_hits("browse", lambda h: h["body"].get("browseId") == "VLPLfixtureSynthetic"
                        or h["body"].get("continuation") == "fixture-related-playlists")
        item = first_item(sug)
        check(S, "suggestions take the playlist page then its section continuation",
              len(steps) == 2 and steps[-1]["body"].get("continuation") == "fixture-related-playlists"
              and item.get("id") == "fixtureSug1" and "addSuggestion" in item.get("actions", [])
              and sug.get("info", {}).get("playlistId") == "PLfixtureSynthetic", (len(steps), item.get("actions")))
        client.request("browse", kind="playlistSuggestions", browseId="VLPLfixtureSynthetic")
        again = ep_hits("browse", lambda h: h["body"].get("browseId") == "VLPLfixtureSynthetic")
        refresh = client.request("browse", kind="playlistSuggestions", browseId="VLPLfixtureSynthetic",
                                 continuation=sug.get("continuation", ""))
        reloads = ep_hits("browse", lambda h: h["body"].get("continuation") == "fixtureSuggestionsReload")
        check(S, "suggestions are never cached and refresh with the reload token",
              len(again) == 2 and refresh.get("ok") is True and len(reloads) == 1, (len(again), refresh.get("error")))

        saved = client.request("episodeSave", videoId="fixtureEp01", saved=True)
        edit = (ep_hits("browse/edit_playlist")[-1:] or [{}])[0].get("body", {})
        check(S, "episodeSave adds to Episodes for later",
              saved.get("ok") is True and edit.get("playlistId") == "SE"
              and edit.get("actions", [{}])[0].get("addedVideoId") == "fixtureEp01", (saved.get("error"), edit))

        time.sleep(1.2)
        disliked = client.request("like", videoId="fixtureVid1", status="dislike")
        after = first_item(client.request("browse", kind="home").get("result", {}))
        check(S, "a dislike is reflected on later pages",
              disliked.get("ok") is True and after.get("disliked") is True and after.get("likeStatus") == "dislike",
              (disliked.get("error"), after.get("likeStatus"), after.get("disliked")))
        time.sleep(1.2)
        client.request("like", videoId="fixtureVid1", status="none")
        cleared = first_item(client.request("browse", kind="home").get("result", {}))
        check(S, "clearing the rating clears the dislike",
              "disliked" not in cleared and cleared.get("likeStatus") == "indifferent", cleared.get("likeStatus"))

        lib = client.request("browse", kind="library", sub="podcasts")
        check(S, "library podcasts browse the non-music audio list",
              lib.get("ok") is True and bool(ep_hits("browse", lambda h: h["body"].get("browseId")
                                                     == "FEmusic_library_non_music_audio_list")), lib.get("error"))
        client.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "recommendations/podcasts section exception", repr(error))
    finally:
        if client:
            client.close()
        server.shutdown()
        server.server_close()


def section_library_playlists():
    """ sidebar playlists: empty while signed out; loaded right after
    verification (New-playlist tile skipped, items carry actions); artwork
    pre-warmed so the UI's own artwork request hits disk; the UI's library
    browse is a cache hit; a playlist write refreshes the list; sign-out
    clears it. Cookie values are fictional test strings."""
    S = "library-playlists"
    import http.server

    fixtures = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                             "../../../../../src/apps/yt-music/fixtures"))
    jpeg = os.path.join(ROOT, "lp-art.jpg")
    try:
        signed_in = open(os.path.join(fixtures, "account-probe-signed-in.json"), "rb").read()
        library = open(os.path.join(fixtures, "live-library-playlists.json"), "r").read()
        subprocess.run(["ffmpeg", "-nostdin", "-y", "-loglevel", "error", "-f", "lavfi", "-i",
                        "color=c=red:s=226x226", "-frames:v", "1", jpeg], check=True, timeout=30)
        art = open(jpeg, "rb").read()
    except (OSError, subprocess.SubprocessError) as error:
        emit("SKIP", S, "fixtures and ffmpeg present", repr(error))
        return
    hits = []
    cookies = []
    lock = threading.Lock()
    port_box = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def reply(self, data, ctype="application/json", rotate=False):
            self.send_response(200)
            if rotate:
                # Session rotation, as Google does for __Secure-*PSIDTS.
                self.send_header("Set-Cookie", "__Secure-1PSIDTS=rotatedFixture2; Domain=.youtube.com; Path=/; Secure; HttpOnly")
                self.send_header("Set-Cookie", "TRACKER=never-stored; Path=/")
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

        def do_GET(self):
            with lock:
                hits.append(("GET", self.path))
            self.reply(art, "image/jpeg")

        def do_POST(self):
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            endpoint = self.path.split("?", 1)[0].split("/v1/", 1)[-1]
            with lock:
                hits.append((endpoint, req.get("browseId")))
                cookies.append((endpoint, self.headers.get("Cookie", "")))
            if endpoint == "browse" and req.get("browseId") == "FEmusic_liked_playlists":
                self.reply(library.replace("ART_BASE", f"http://127.0.0.1:{port_box[0]}/art").encode(), rotate=True)
            elif endpoint == "playlist/create":
                self.reply(b'{"playlistId":"PLfixtureCreated02"}')
            elif endpoint == "visitor_id":
                self.reply(b'{"responseContext":{"visitorData":"fixtureVisitor0"}}')
            else:
                self.reply(signed_in)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port_box.append(server.server_address[1])
    threading.Thread(target=server.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "lp-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    client = None

    def count(kind, value=None):
        with lock:
            return sum(1 for k, v in hits if k == kind and (value is None or v == value))

    def wait_list(pred, timeout=10):
        deadline = time.monotonic() + timeout
        state = {}
        while time.monotonic() < deadline:
            state = client.request("libraryPlaylists").get("result", {})
            if pred(state):
                return state
            time.sleep(0.05)
        return state

    try:
        daemonize(runtime, extra={"VB_YT_MUSIC_PROVIDER": "innertube",
                                  "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{port_box[0]}/v1/"})
        client = SockClient(sock_path(runtime))
        first = client.request("libraryPlaylists").get("result", {})
        check(S, "signed out: no playlists and state signedOut",
              first.get("state") == "signedOut" and first.get("items") == [], first)
        client.request("signIn", cookie="SAPISID=fake-sapisid-for-sidebar; __Secure-1PSIDTS=initialFixture1; OTHER=fake-session")
        state = wait_list(lambda st: st.get("state") == "ready" and st.get("source") == "network")
        items = state.get("items", [])
        check(S, "after verification the user's playlists load from the network, tiles without ids skipped",
              [i.get("id") for i in items] == ["VLLM", "VLPLfixtureOwned001"]
              and all(i.get("actions") for i in items) and items[1].get("shareUrl", "").endswith("PLfixtureOwned001"),
              [(i.get("id"), i.get("actions")) for i in items])
        events = [e for e in client.events if e.get("event") == "libraryPlaylists" and e.get("state") == "ready"]
        check(S, "the list is pushed as a libraryPlaylists event", bool(events))
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and count("GET") < 2:
            time.sleep(0.05)
        warmed = count("GET")
        path = client.request("artwork", url=items[1].get("artworkUrl", ""), size=160).get("result", {}).get("path", "")
        time.sleep(0.3)
        check(S, "artwork is pre-warmed: the UI's own request is served from disk with no download",
              warmed == 2 and bool(path) and os.path.isfile(path) and count("GET") == warmed, (warmed, count("GET"), path))
        before = count("browse", "FEmusic_liked_playlists")
        page = client.request("browse", kind="library", sub="playlists").get("result", {})
        time.sleep(0.3)
        check(S, "the UI's library browse is a cache hit on the preloaded page",
              page.get("source") == "cache" and count("browse", "FEmusic_liked_playlists") == before,
              (page.get("source"), before, count("browse", "FEmusic_liked_playlists")))
        client.request("playlistCreate", title="Sidebar test")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and count("browse", "FEmusic_liked_playlists") == before:
            time.sleep(0.05)
        check(S, "creating a playlist refreshes the list",
              count("browse", "FEmusic_liked_playlists") == before + 1)
        with lock:
            create_cookie = next((c for e, c in reversed(cookies) if e == "playlist/create"), "")
        account = client.request("snapshot").get("result", {}).get("snapshot", {}).get("account", {})
        check(S, "rotated session values are adopted for later signed requests (never new tracking cookies)",
              "__Secure-1PSIDTS=rotatedFixture2" in create_cookie and "initialFixture1" not in create_cookie
              and "TRACKER" not in create_cookie and account.get("sessionRefreshes", 0) >= 1,
              ("rotated" in create_cookie, account.get("sessionRefreshes")))
        before_force = count("browse", "FEmusic_liked_playlists")
        force = client.request("forceFetch")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and count("browse", "FEmusic_liked_playlists") <= before_force:
            time.sleep(0.05)
        force_events = [e for e in client.events if e.get("event") == "libraryChanged"
                        and e.get("command") == "forceFetch"]
        check(S, "forceFetch refreshes the sidebar playlist list from the network",
              force.get("ok") is True
              and count("browse", "FEmusic_liked_playlists") == before_force + 1
              and bool(force_events)
              and "library:playlists" in force_events[-1].get("scopes", [])
              and "home" in force_events[-1].get("scopes", []),
              (force, before_force, count("browse", "FEmusic_liked_playlists"),
               force_events[-1:] or None))
        client.request("signOut")
        gone = wait_list(lambda st: st.get("state") == "signedOut")
        check(S, "sign-out clears the list", gone.get("state") == "signedOut" and gone.get("items") == [], gone)
        client.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "library playlists section exception", repr(error))
    finally:
        if client:
            client.close()
        server.shutdown()
        server.server_close()


def section_resume():
    """Resume after restart: the current entry's position is saved with the
    queue, a relaunch restores it paused at that point (snapshot shows it),
    and play continues from there rather than from the start."""
    S = "resume"
    runtime = os.path.join(ROOT, "rs-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    c = None
    try:
        daemonize(runtime)
        c = SockClient(sock_path(runtime))
        home = c.request("browse", kind="home").get("result", {})
        tone = next(t for t in home["sections"][0]["items"] if t["id"] == "fixture-tone-1")
        c.request("playTracks", tracks=[tone], startIndex=0)
        c.wait_state(lambda s: s.get("state") == "playing" and s.get("positionSec", 0) >= 2.0, timeout=15)
        # Freeze at a known mid-track point: polling latency under
        # load can otherwise race past the resume window (the last
        # 3 s are discarded by design) and make this section flaky.
        c.request("seek", positionSec=2.0)
        c.request("pause")
        snap = c.wait_state(lambda s: s.get("state") == "paused", timeout=15) or {}
        saved = snap.get("positionSec", 0)
        proc = owned_processes[-1]
        watcher = SockClient(sock_path(runtime))  # stands in for an open window
        c.request("shutdown")
        c.close()
        c = None
        proc.wait(timeout=15)
        time.sleep(0.2)
        check(S, "a deliberate quit is announced to every attached client (windows close, no restart)",
              any(e.get("event") == "quitting" for e in watcher.events), [e.get("event") for e in watcher.events][-4:])
        watcher.close()
        daemonize(runtime)
        c = SockClient(sock_path(runtime))
        restored = c.hello.get("snapshot", {})
        check(S, "relaunch restores the track paused at the saved position",
              restored.get("track", {}).get("id") == "fixture-tone-1" and restored.get("state") != "playing"
              and abs(restored.get("positionSec", 0) - saved) < 0.6,
              (restored.get("state"), saved, restored.get("positionSec")))
        c.request("play")
        snap = c.wait_state(lambda s: s.get("state") == "playing", timeout=15)
        pos = (snap or {}).get("positionSec", 0)
        check(S, "play continues from the saved position, not the start",
              snap is not None and pos >= saved - 0.5, (saved, pos))
        c.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "resume section exception", repr(error))
    finally:
        if c:
            c.close()


def section_track_cache():
    """Whole-track cache: the current and next tracks are fetched whole;
    once the current one is cached a seek plays from disk; the next track
    starts with no network request; the cache survives a restart; a zero
    budget empties it."""
    S = "track-cache"
    import http.server as _hs
    import urllib.parse as _up

    media = os.path.join(ROOT, "media")
    log = []
    lock = threading.Lock()

    class Handler(_hs.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            name = os.path.basename(_up.urlsplit(self.path).path)
            fpath = os.path.join(media, name)
            if not os.path.exists(fpath):
                # The fixture provider always asks for <id>.m4a; serve a
                # same-named file of another container (FFmpeg probes content).
                stem = os.path.splitext(name)[0]
                alts = [f for f in os.listdir(media) if os.path.splitext(f)[0] == stem]
                if not alts:
                    self.send_response(404)
                    self.end_headers()
                    return
                fpath = os.path.join(media, alts[0])
            data = open(fpath, "rb").read()
            rng = self.headers.get("Range", "")
            start = int(rng[6:].split("-")[0] or 0) if rng.startswith("bytes=") else 0
            with lock:
                log.append(name)
            part = data[start:]
            self.send_response(206 if rng else 200)
            if rng:
                self.send_header("Content-Range", f"bytes {start}-{len(data) - 1}/{len(data)}")
            self.send_header("Content-Length", str(len(part)))
            self.send_header("Accept-Ranges", "bytes")
            self.end_headers()
            try:
                self.wfile.write(part)
            except OSError:
                pass

    srv = _hs.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    extra = {"VB_YT_MUSIC_FIXTURE_URL_PREFIX": f"http://127.0.0.1:{srv.server_address[1]}",
             "VB_YT_MUSIC_TRACK_CACHE_MIB": "1024"}
    tone1 = {"id": "fixture-tone-1", "title": "Tone", "artist": "Fix", "durationSec": 6, "kind": "track"}
    tone2 = {"id": "fixture-tone-2", "title": "Tone2", "artist": "Fix", "durationSec": 6, "kind": "track"}
    runtime = os.path.join(ROOT, "tc-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    c = None

    def gets(name):
        with lock:
            return log.count(name)

    def cache_diag(client):
        return client.request("diagnostics").get("result", {}).get("diagnostics", {}).get("trackCache", {})

    def wait_cache(client, n, timeout=15):
        deadline = time.monotonic() + timeout
        d = {}
        while time.monotonic() < deadline:
            d = cache_diag(client)
            if d.get("tracks", 0) >= n and not d.get("fetching"):
                return d
            time.sleep(0.1)
        return d

    try:
        daemonize(runtime, "null", extra)
        c = SockClient(sock_path(runtime))
        c.request("playTracks", tracks=[tone1, tone2], startIndex=0)
        c.wait_state(lambda s: s.get("state") == "playing", timeout=15)
        d = wait_cache(c, 2)
        check(S, "the current and next tracks are fetched whole into the cache",
              d.get("tracks", 0) >= 2 and d.get("fetched", 0) >= 2, d)
        before = gets("fixture-tone-1.m4a")
        c.request("seek", positionSec=1.0)
        c.wait_state(lambda s: s.get("state") == "playing", timeout=10)
        time.sleep(0.5)
        check(S, "once the current track is cached, a seek plays from disk (no new request)",
              gets("fixture-tone-1.m4a") == before, (before, gets("fixture-tone-1.m4a")))
        before2 = gets("fixture-tone-2.m4a")
        c.request("next")
        snap = c.wait_state(lambda s: s.get("state") == "playing"
                            and s.get("track", {}).get("id") == "fixture-tone-2", timeout=10)
        time.sleep(0.5)
        check(S, "the prefetched next track starts with no network request",
              snap is not None and gets("fixture-tone-2.m4a") == before2, (before2, gets("fixture-tone-2.m4a")))
        proc = owned_processes[-1]
        c.request("shutdown")
        c.close()
        c = None
        proc.wait(timeout=15)
        daemonize(runtime, "null", extra)
        c = SockClient(sock_path(runtime))
        check(S, "cached tracks survive a restart", cache_diag(c).get("tracks", 0) >= 2, cache_diag(c))
        c.request("settingsSet", key="trackCacheMiB", value=0)
        check(S, "a zero budget empties the cache", cache_diag(c).get("tracks") == 0, cache_diag(c))
        c.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "track cache section exception", repr(error))
    finally:
        if c:
            c.close()
        srv.shutdown()
        srv.server_close()


def section_session_reset():
    """a "burned" anonymous session (every media URL issued to the
    first visitor is refused with 403) is recovered without a restart: the
    first play fails retryably, the provider resets its anonymous session
    once, nothing is retried automatically, and the user's play works
    under a fresh visitor."""
    S = "session-reset"
    import http.server
    import urllib.parse as _up

    fixtures = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                             "../../../../../src/apps/yt-music/fixtures"))
    media_path = os.path.join(ROOT, "media", "fixture-tone-2.webm")
    try:
        player_ok = json.loads(open(os.path.join(fixtures, "player-ok.json"), "rb").read())
        media = open(media_path, "rb").read()
    except OSError as error:
        emit("SKIP", S, "player fixture and media present", repr(error))
        return
    lock = threading.Lock()
    st = {"visitors": 0, "player": 0, "media": []}
    port_box = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def send(self, status, data, ctype="application/json"):
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

        def do_GET(self):
            visitor = _up.parse_qs(_up.urlsplit(self.path).query).get("v", [""])[0]
            with lock:
                st["media"].append(visitor)
            if visitor == "burnedVisitor1":
                self.send(403, b"forbidden", "text/plain")
                return
            rng = self.headers.get("Range", "")
            start = int(rng[6:].split("-")[0] or 0) if rng.startswith("bytes=") else 0
            part = media[start:]
            self.send_response(206 if rng else 200)
            if rng:
                self.send_header("Content-Range", f"bytes {start}-{len(media) - 1}/{len(media)}")
            self.send_header("Content-Length", str(len(part)))
            self.end_headers()
            try:
                self.wfile.write(part)
            except OSError:
                pass

        def do_POST(self):
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            endpoint = self.path.split("?", 1)[0].split("/v1/", 1)[-1]
            if endpoint == "visitor_id":
                with lock:
                    st["visitors"] += 1
                    name = "burnedVisitor1" if st["visitors"] == 1 else f"freshVisitor{st['visitors']}"
                self.send(200, json.dumps({"responseContext": {"visitorData": name}}).encode())
            elif endpoint == "player":
                visitor = self.headers.get("X-Goog-Visitor-Id", "")
                with lock:
                    st["player"] += 1
                body = json.loads(json.dumps(player_ok))
                for f in body["streamingData"]["adaptiveFormats"]:
                    f["url"] = f"http://127.0.0.1:{port_box[0]}/media/{f['itag']}?v={visitor}"
                self.send(200, json.dumps(body).encode())
            else:
                self.send(200, b'{"responseContext":{}}')

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port_box.append(server.server_address[1])
    threading.Thread(target=server.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "sx-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    c = None
    try:
        daemonize(runtime, extra={"VB_YT_MUSIC_PROVIDER": "innertube",
                                  "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{port_box[0]}/v1/"})
        c = SockClient(sock_path(runtime))
        track = {"id": "fixtureSx01", "title": "Burned", "kind": "track", "durationSec": 6}
        c.request("playTracks", tracks=[track], startIndex=0)
        snap = c.wait_state(lambda s: s.get("state") == "error", timeout=15) or {}
        time.sleep(1.0)
        prov = c.request("diagnostics").get("result", {}).get("diagnostics", {}).get("provider", {})
        with lock:
            players_after_error = st["player"]
        media_diag = c.request("diagnostics").get("result", {}).get("diagnostics", {}).get("media", {})
        check(S, "a refused stream fails retryably and resets the anonymous session once",
              snap.get("errorCode") == "source-access-denied" and snap.get("errorRetryable") is True
              and prov.get("sessionResets") == 1
              and media_diag.get("openRetries") == 1, (snap.get("errorCode"), snap.get("errorRetryable"), prov.get("sessionResets"), media_diag.get("openRetries")))
        # exactly one automatic re-resolution at open (same
        # burned visitor), then the refusal is final; the session
        # reset above makes the USER's retry play under a fresh one.
        check(S, "exactly one automatic re-resolution, then final", players_after_error == 2, players_after_error)
        c.request("retryPlayback")
        snap = c.wait_state(lambda s: s.get("state") == "playing", timeout=15)
        with lock:
            fresh = [v for v in st["media"] if v.startswith("freshVisitor")]
        check(S, "the user's retry plays under a fresh visitor, without a restart",
              snap is not None and bool(fresh), (snap and snap.get("state"), st["media"][-3:]))
        c.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "session reset section exception", repr(error))
    finally:
        if c:
            c.close()
        server.shutdown()
        server.server_close()


def section_session_reset_download():
    """a "burned" anonymous session (every media URL issued to the
    first visitor is refused with 403) is recovered without a restart: the
    first play fails retryably, the provider resets its anonymous session
    once, nothing is retried automatically, and the user's play works
    under a fresh visitor."""
    S = "session-reset-download"
    import http.server
    import urllib.parse as _up

    fixtures = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                             "../../../../../src/apps/yt-music/fixtures"))
    media_path = os.path.join(ROOT, "media", "fixture-tone-2.webm")
    try:
        player_ok = json.loads(open(os.path.join(fixtures, "player-ok.json"), "rb").read())
        media = open(media_path, "rb").read()
    except OSError as error:
        emit("SKIP", S, "player fixture and media present", repr(error))
        return
    lock = threading.Lock()
    st = {"visitors": 0, "player": 0, "media": []}
    port_box = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def send(self, status, data, ctype="application/json"):
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

        def do_GET(self):
            visitor = _up.parse_qs(_up.urlsplit(self.path).query).get("v", [""])[0]
            with lock:
                st["media"].append(visitor)
            if visitor == "burnedVisitor1":
                self.send(403, b"forbidden", "text/plain")
                return
            rng = self.headers.get("Range", "")
            start = int(rng[6:].split("-")[0] or 0) if rng.startswith("bytes=") else 0
            part = media[start:]
            self.send_response(206 if rng else 200)
            if rng:
                self.send_header("Content-Range", f"bytes {start}-{len(media) - 1}/{len(media)}")
            self.send_header("Content-Length", str(len(part)))
            self.end_headers()
            try:
                self.wfile.write(part)
            except OSError:
                pass

        def do_POST(self):
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            endpoint = self.path.split("?", 1)[0].split("/v1/", 1)[-1]
            if endpoint == "visitor_id":
                with lock:
                    st["visitors"] += 1
                    name = "burnedVisitor1" if st["visitors"] == 1 else f"freshVisitor{st['visitors']}"
                self.send(200, json.dumps({"responseContext": {"visitorData": name}}).encode())
            elif endpoint == "player":
                visitor = self.headers.get("X-Goog-Visitor-Id", "")
                with lock:
                    st["player"] += 1
                body = json.loads(json.dumps(player_ok))
                for f in body["streamingData"]["adaptiveFormats"]:
                    f["url"] = f"http://127.0.0.1:{port_box[0]}/media/{f['itag']}?v={visitor}"
                self.send(200, json.dumps(body).encode())
            else:
                self.send(200, b'{"responseContext":{}}')

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port_box.append(server.server_address[1])
    threading.Thread(target=server.serve_forever, daemon=True).start()
    runtime = os.path.join(ROOT, "sxd-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    c = None
    try:
        daemonize(runtime, extra={"VB_YT_MUSIC_PROVIDER": "innertube",
                                  "VB_YT_MUSIC_INNERTUBE_BASE": f"http://127.0.0.1:{port_box[0]}/v1/"})
        c = SockClient(sock_path(runtime))
        track = {"id": "fixtureSx02", "title": "Burned", "kind": "track", "durationSec": 6}
        c.request("settingsSet", key="downloadDir", value=os.path.join(runtime, "music"))
        c.request("download", tracks=[track])
        deadline = time.monotonic() + 20
        dst = {}
        while time.monotonic() < deadline:
            dst = c.request("downloads").get("result", {})
            if dst.get("counts", {}).get("queued", 0) + dst.get("counts", {}).get("active", 0) == 0:
                break
            time.sleep(0.2)
        prov = c.request("diagnostics").get("result", {}).get("diagnostics", {}).get("provider", {})
        # The fake player's declared length differs from the 6 s test file, so
        # the retry may end at the length verifier; what matters here is that
        # the refusal was overcome under a fresh session.
        codes = [f.get("error", {}).get("code") for f in dst.get("failed", [])]
        check(S, "a refused download resets the session and its retry fetches under a fresh visitor",
              "source-access-denied" not in codes and any(v.startswith("freshVisitor") for v in st["media"])
              and prov.get("sessionResets") == 1
              and prov.get("lastSessionResetReason") == "download",
              (dst.get("counts"), prov.get("sessionResets"), prov.get("lastSessionResetReason"),
               [f.get("error", {}).get("code") for f in dst.get("failed", [])], st["media"][-4:], st["player"]))
        c.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "session reset section exception", repr(error))
    finally:
        if c:
            c.close()
        server.shutdown()
        server.server_close()


def section_session_renewal():
    """a signed session whose short-lived part lapsed is renewed
    (RotateCookies) before a "signed out" verdict is accepted; when renewal
    is refused the session ends as invalid. Cookie values are fictional."""
    S = "session-renewal"
    import http.server

    fixtures = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                             "../../../../../src/apps/yt-music/fixtures"))
    try:
        signed_in = open(os.path.join(fixtures, "account-probe-signed-in.json"), "rb").read()
        signed_out = open(os.path.join(fixtures, "account-probe-signed-out.json"), "rb").read()
    except OSError as error:
        emit("SKIP", S, "probe fixtures present", repr(error))
        return
    lock = threading.Lock()
    st = {"rotations": 0, "refuse": False}

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def send(self, status, data, cookie=None):
            self.send_response(status)
            if cookie:
                self.send_header("Set-Cookie", cookie)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

        def do_POST(self):
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            path = self.path.split("?", 1)[0]
            if path == "/RotateCookies":
                with lock:
                    st["rotations"] += 1
                    n, refuse = st["rotations"], st["refuse"]
                if refuse:
                    self.send(401, b"{}")
                else:
                    self.send(200, b"{}", f"__Secure-1PSIDTS=renewedFixture{n}; Domain=.google.com; Path=/; Secure")
                return
            fresh = "__Secure-1PSIDTS=renewedFixture" in self.headers.get("Cookie", "")
            self.send(200, signed_in if fresh else signed_out)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    runtime = os.path.join(ROOT, "sn-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    c = None

    def wait_account(pred, timeout=15):
        deadline = time.monotonic() + timeout
        acc = {}
        while time.monotonic() < deadline:
            acc = c.request("snapshot").get("result", {}).get("snapshot", {}).get("account", {})
            if pred(acc):
                return acc
            time.sleep(0.1)
        return acc

    try:
        daemonize(runtime, extra={"VB_YT_MUSIC_PROVIDER": "innertube",
                                  "VB_YT_MUSIC_INNERTUBE_BASE": base + "/v1/",
                                  "VB_YT_MUSIC_ACCOUNTS_BASE": base})
        c = SockClient(sock_path(runtime))
        stale = "SAPISID=fake-sapisid-renewal; __Secure-1PSID=fakePrimary; __Secure-1PSIDTS=staleFixture0"
        c.request("signIn", cookie=stale)
        acc = wait_account(lambda a: a.get("state") in ("signedIn", "invalid"))
        check(S, "a lapsed session is renewed and verified instead of being dropped",
              acc.get("state") == "signedIn" and acc.get("renewal", {}).get("renewals", 0) >= 1,
              (acc.get("state"), acc.get("renewal")))
        c.request("signOut")
        with lock:
            st["refuse"] = True
        c.request("signIn", cookie=stale)
        acc = wait_account(lambda a: a.get("state") in ("signedIn", "invalid"))
        check(S, "when renewal is refused the session ends as invalid (no loop)",
              acc.get("state") == "invalid", (acc.get("state"), acc.get("renewal", {}).get("lastResult")))
        c.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "session renewal section exception", repr(error))
    finally:
        if c:
            c.close()
        server.shutdown()
        server.server_close()


def section_local_library():
    """ offline library: app downloads and hand-added files are indexed
    (tags read), browsable by songs/albums/artists/folders, searchable,
    playable (local: ids), deletable; downloads expose batch progress and
    list management."""
    S = "local-library"
    runtime = os.path.join(ROOT, "ll-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    music = os.path.join(runtime, "music")
    c = None

    def wait(pred, timeout=20):
        deadline = time.monotonic() + timeout
        value = None
        while time.monotonic() < deadline:
            value = pred()
            if value:
                return value
            time.sleep(0.1)
        return value

    try:
        daemonize(runtime)
        c = SockClient(sock_path(runtime))
        c.request("settingsSet", key="downloadDir", value=music)
        # The generated tones are 6 s long (the fixture catalog's nominal
        # length is not): the download verifier checks the real length.
        tones = [{"id": "fixture-tone-1", "title": "Tone One", "artist": "Vb Fixtures", "album": "Generated Signals",
                  "durationSec": 6, "kind": "track"},
                 {"id": "fixture-tone-2", "title": "Tone Two", "artist": "Vb Fixtures", "album": "Generated Signals",
                  "durationSec": 6, "kind": "track"}]
        c.request("download", tracks=tones)
        st = wait(lambda: (lambda r: r if r.get("counts", {}).get("done") == 2 else None)(
            c.request("downloads").get("result", {})))
        batch = (st or {}).get("batch", {})
        check(S, "downloads report batch progress", batch.get("total") == 2 and batch.get("finished") == 2
              and batch.get("progress") == 1 and batch.get("running") is False, batch)
        manual_dir = os.path.join(music, "Manual Artist", "Manual Album")
        os.makedirs(manual_dir, exist_ok=True)
        manual = os.path.join(manual_dir, "01 Handmade.m4a")
        subprocess.run(["ffmpeg", "-nostdin", "-y", "-loglevel", "error", "-i", os.path.join(ROOT, "media", "fixture-tone-1.m4a"),
                        "-c", "copy", "-metadata", "title=Handmade Song", "-metadata", "artist=Manual Artist",
                        "-metadata", "album=Manual Album", "-metadata", "track=1", manual], check=True, timeout=30)
        c.request("localRescan")
        summary = wait(lambda: (lambda r: r if r.get("info", {}).get("tracks") == 3 and not r["info"].get("scanning") else None)(
            c.request("localLibrary", view="tracks").get("result", {})))
        songs = [i for sec in (summary or {}).get("sections", []) for i in sec["items"]]
        handmade = next((i for i in songs if i.get("title") == "Handmade Song"), {})
        check(S, "app downloads and hand-added files are indexed with their tags",
              len(songs) == 3 and handmade.get("id", "").startswith("local:") and handmade.get("album") == "Manual Album"
              and any(i.get("id") == "fixture-tone-1" for i in songs), [(i.get("id"), i.get("title")) for i in songs])
        albums = [i for sec in c.request("localLibrary", view="albums")["result"]["sections"] for i in sec["items"]]
        artists = [i for sec in c.request("localLibrary", view="artists")["result"]["sections"] for i in sec["items"]]
        album = c.request("localLibrary", view="album", target=handmade.get("localAlbumId", ""))["result"]
        check(S, "albums, artists and album detail views group the library",
              any(a.get("title") == "Manual Album" for a in albums) and any(a.get("title") == "Manual Artist" for a in artists)
              and album.get("title") == "Manual Album" and len(album["sections"][0]["items"]) == 1,
              ([a.get("title") for a in albums], [a.get("title") for a in artists]))
        root = c.request("localLibrary", view="folder", path="")["result"]
        folders = [i.get("title") for sec in root["sections"] for i in sec["items"] if i.get("kind") == "folder"]
        sub = c.request("localLibrary", view="folder", path="Manual Artist/Manual Album")["result"]
        escape = c.request("localLibrary", view="folder", path="../..")
        check(S, "folder browsing lists subfolders and files, and refuses escapes",
              "Manual Artist" in folders and sub["info"].get("parent") == "Manual Artist"
              and [i.get("title") for i in sub["sections"][-1]["items"]] == ["Handmade Song"]
              and escape.get("error", {}).get("code") == "invalid-argument", (folders, escape.get("error")))
        found = [i.get("title") for sec in c.request("localLibrary", view="search", query="handmade")["result"]["sections"]
                 for i in sec["items"] if i.get("kind") == "track"]
        check(S, "search finds local songs by any word", found == ["Handmade Song"], found)
        c.request("playTracks", tracks=[handmade], startIndex=0)
        snap = c.wait_state(lambda s: s.get("state") == "playing", timeout=15)
        check(S, "a hand-added local file plays", snap is not None and snap.get("track", {}).get("id") == handmade.get("id"))
        c.request("stop")
        deleted = c.request("localDelete", trackId=handmade.get("id"))
        left = wait(lambda: (lambda r: r if r.get("info", {}).get("tracks") == 2 else None)(
            c.request("localLibrary", view="tracks").get("result", {})))
        check(S, "deleting a local file removes it from disk and the library",
              deleted.get("ok") is True and not os.path.exists(manual) and left is not None)
        cleared = c.request("downloadsClear", what="done").get("result", {})
        st = c.request("downloads").get("result", {})
        check(S, "the downloads list can be cleared (files stay)",
              cleared.get("cleared") == 2 and st.get("counts", {}).get("done") == 0
              and os.path.exists(os.path.join(music)) and c.request("downloadRetry").get("result", {}).get("queued") == 0)
        snapshot = c.request("snapshot").get("result", {}).get("snapshot", {})
        check(S, "the snapshot reports network state", snapshot.get("network") in ("online", "offline", "unknown"))
        c.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "local library section exception", repr(error))
    finally:
        if c:
            c.close()


def section_artwork_storm():
    """hundreds of simultaneous artwork requests (a big grid plus the
    queue) all end with an image: over-capacity requests wait instead of
    being answered empty, and a transient failure is retried."""
    S = "artwork-storm"
    import http.server

    jpeg = os.path.join(ROOT, "storm.jpg")
    try:
        subprocess.run(["ffmpeg", "-nostdin", "-y", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=blue:s=96x96",
                        "-frames:v", "1", jpeg], check=True, timeout=30)
        data = open(jpeg, "rb").read()
    except (OSError, subprocess.SubprocessError) as error:
        emit("SKIP", S, "ffmpeg present", repr(error))
        return
    lock = threading.Lock()
    st = {"gets": 0, "flaky": 0}

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            with lock:
                st["gets"] += 1
                flaky_first = self.path.startswith("/img/flaky") and st["flaky"] == 0
                if self.path.startswith("/img/flaky"):
                    st["flaky"] += 1
            time.sleep(0.02)
            if flaky_first:
                self.send_response(503)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", "image/jpeg")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}/img/"
    runtime = os.path.join(ROOT, "as-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    c = None
    try:
        daemonize(runtime)
        c = SockClient(sock_path(runtime))
        urls = [f"{base}{n}.jpg" for n in range(300)] + [f"{base}flaky.jpg"]
        ids = [c.send("artwork", url=u, size=160) for u in urls]
        replies = []
        for rid in ids:
            try:
                replies.append(c.reply(rid, 60, "artwork"))
            except TimeoutError:
                replies.append({})
        paths = [r.get("result", {}).get("path", "") for r in replies]
        empty = sum(1 for p in paths if not p)
        check(S, "300 simultaneous artwork requests all resolve to an image (none dropped)",
              empty == 0 and all(os.path.isfile(p) for p in paths[:300]), (empty, [r.get("error") for r in replies if not r.get("result", {}).get("path")][:3]))
        check(S, "a transient artwork failure is retried, not answered empty",
              bool(paths[-1]) and st["flaky"] == 2, (paths[-1], st["flaky"]))
        again = c.request("artwork", url=urls[0], size=160).get("result", {}).get("path", "")
        with lock:
            gets = st["gets"]
        time.sleep(0.2)
        check(S, "a cached artwork is served without another download", again == paths[0] and st["gets"] == gets)
        c.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "artwork storm section exception", repr(error))
    finally:
        if c:
            c.close()
        server.shutdown()
        server.server_close()


def section_shell_settings():
    """Settings live in the app file
    (apps/org.vibranium.YtMusic/settings.json, same {"data":{"ytMusic":...}}
    wrapper). The daemon imports the shell.jsonc section on first start
    (shell.jsonc keeps its copy for rollback), writes only the app file
    afterwards, outside edits to the app file apply live, and restarts
    keep them."""
    S = "shell-settings"
    runtime = os.path.join(ROOT, "ss-run")
    os.makedirs(runtime, mode=0o700, exist_ok=True)
    state = os.path.join(runtime, "vbstate")
    os.makedirs(state, exist_ok=True)
    path = os.path.join(state, "shell.jsonc")
    with open(path, "w") as fh:
        fh.write('{\n  // owned by the shell\n  "data": {"fileManager": {"columns": 3}, "ytMusic": {"imported": true, "keepPlayingOnShellRestart": true}}\n}\n')
    app_path = os.path.join(state, "apps", "org.vibranium.YtMusic", "settings.json")
    extra = {"VIBRANIUM_STATE": state}
    c = None

    def section():
        with open(app_path) as fh:
            return json.load(fh).get("data", {})

    try:
        daemonize(runtime, extra=extra)
        c = SockClient(sock_path(runtime))
        first = c.request("settingsGet").get("result", {})
        check(S, "first start imports the shell.jsonc section",
              first.get("imported") is True and os.path.isfile(app_path),
              os.path.isfile(app_path))
        check(S, "an old settings file with keepPlayingOnShellRestart still loads without the key",
              "keepPlayingOnShellRestart" not in first
              and not c.request("settingsSet", key="keepPlayingOnShellRestart", value=True).get("ok"),
              first)
        c.request("settingsSet", key="songsOnly", value=True)
        c.request("settingsSet", key="endlessPlayback", value=True)
        time.sleep(0.3)
        data = section()
        check(S, "settingsSet writes the ytMusic section to the app file",
              data.get("ytMusic", {}).get("songsOnly") is True
              and data.get("ytMusic", {}).get("endlessPlayback") is True
              and data.get("ytMusic", {}).get("imported") is True, data)
        with open(path) as fh:
            shell_data = json.loads("\n".join(
                l for l in fh.read().splitlines() if not l.strip().startswith("//"))).get("data", {})
        check(S, "the shell.jsonc copy is never rewritten by the daemon",
              shell_data.get("fileManager", {}).get("columns") == 3
              and "songsOnly" not in shell_data.get("ytMusic", {}), shell_data)
        data["ytMusic"]["songsOnly"] = False
        with open(app_path + ".tmp", "w") as fh:
            json.dump({"data": data}, fh, indent=2)
        os.replace(app_path + ".tmp", app_path)
        deadline = time.monotonic() + 5
        got = None
        while time.monotonic() < deadline:
            got = c.request("settingsGet").get("result", {}).get("songsOnly")
            if got is False:
                break
            time.sleep(0.1)
        check(S, "an outside edit of the section applies live", got is False, got)
        c.request("settingsSet", key="trackCacheMiB", value=512)
        proc = owned_processes[-1]
        c.request("shutdown")
        c.close()
        c = None
        proc.wait(timeout=15)
        daemonize(runtime, extra=extra)
        c = SockClient(sock_path(runtime))
        restored = c.request("settingsGet").get("result", {})
        check(S, "settings survive a restart",
              restored.get("trackCacheMiB") == 512 and restored.get("endlessPlayback") is True)
        c.request("shutdown")
    except Exception as error:
        emit("FAIL", S, "shell settings section exception", repr(error))
    finally:
        if c:
            c.close()


def main():
    if not BIN or not ROOT:
        emit("FAIL", "setup", "artifact env present", f"BIN={BIN!r} ROOT={ROOT!r}")
        return 1
    os.makedirs(os.path.join(ROOT, "home"), exist_ok=True)
    media_ok = gen_media()
    if media_ok:
        section_lifecycle()
        section_output_unavailable()
        section_discord_presence()
        section_ip_family()
    else:
        emit("SKIP", "lifecycle", "ffmpeg fixture generation", "ffmpeg unavailable")
    section_provider_http()
    section_provider_contract()
    section_account()
    section_account_writes()
    section_recommendations_podcasts()
    section_library_playlists()
    section_resume()
    section_track_cache()
    section_session_reset()
    section_session_reset_download()
    section_session_renewal()
    section_local_library()
    section_artwork_storm()
    section_shell_settings()
    section_browse_surfaces()
    section_acquisition()
    section_limits()
    section_ipc_contracts()
    section_slow_client()
    section_slow_and_corrupt()
    section_pipewire()
    section_source_recovery()
    section_preparation()
    section_downloads()
    section_lyrics_automation()
    section_activation()
    section_tray_toggle()
    print(f"RESULT\t{'FAIL' if failures else 'PASS'}\t{len(failures)} failures", flush=True)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
