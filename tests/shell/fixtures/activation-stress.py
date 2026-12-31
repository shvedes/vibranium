import json
import os
import pathlib
import random
import subprocess
import sys
import threading
import time

from gi.repository import Gio, GLib

APP_BIN, TMP = sys.argv[1], sys.argv[2]
BUS = "org.vibranium.MediaPlayer"
OBJ = "/org/vibranium/MediaPlayer"
CTL = "org.vibranium.AppControl1"
APP_IFACE = "org.freedesktop.Application"
DBUS = "org.freedesktop.DBus"
DBUS_OBJ = "/org/freedesktop/DBus"
CONN = Gio.bus_get_sync(Gio.BusType.SESSION, None)


def raw_call(conn, dest, path, iface, method, params=None, reply="(s)", timeout=5000):
    return conn.call_sync(dest, path, iface, method, params,
                          GLib.VariantType.new(reply),
                          Gio.DBusCallFlags.NO_AUTO_START, timeout, None)


def app_call(method, params=None):
    return raw_call(CONN, BUS, OBJ, CTL, method, params).unpack()[0]


def open_uri(uri):
    raw_call(CONN, BUS, OBJ, APP_IFACE, "Open",
             GLib.Variant("(asa{sv})", ([uri], {})), "()")


def name_has_owner():
    return raw_call(CONN, DBUS, DBUS_OBJ, DBUS, "NameHasOwner",
                    GLib.Variant("(s)", (BUS,)), "(b)", 300).unpack()[0]


def wait_no_owner(timeout=5.0):
    deadline = time.monotonic() + timeout
    while name_has_owner():
        if time.monotonic() >= deadline:
            raise RuntimeError("owner did not release the name")
        time.sleep(0.002)


def start_owner():
    wait_no_owner()
    proc = subprocess.Popen([APP_BIN, "--dbus-activate"],
                            stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL)
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError("owner exited before claiming the name: %s" % proc.returncode)
        if name_has_owner():
            return proc
        time.sleep(0.002)
    proc.kill()
    proc.wait()
    raise RuntimeError("owner did not claim the name")


def stop_owner(proc, graceful=False):
    if proc is None:
        return None
    if proc.poll() is None:
        if graceful:
            try:
                proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                pass
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5.0)
    try:
        wait_no_owner()
    except RuntimeError:
        pass
    return proc.returncode

class Poller(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.lock = threading.Lock()
        self.epoch = 0
        self.active = False
        self.visible_any = False
        self.windows_any = False
        self.samples = 0
        self.errors = 0
        self.stop_event = threading.Event()

    def begin(self):
        with self.lock:
            self.epoch += 1
            self.active = True
            self.visible_any = False
            self.windows_any = False
            self.samples = 0
            self.errors = 0
        time.sleep(0.003)  # let the poller take an initial Status sample

    def end(self):
        with self.lock:
            self.active = False
            self.epoch += 1
            return self.visible_any, self.windows_any, self.samples, self.errors

    def run(self):
        conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        while not self.stop_event.is_set():
            with self.lock:
                if not self.active:
                    self.stop_event.wait(0.002)
                    continue
                epoch = self.epoch
            try:
                res = conn.call_sync(BUS, OBJ, CTL, "Status", None,
                                     GLib.VariantType.new("(s)"),
                                     Gio.DBusCallFlags.NO_AUTO_START, 500, None)
                doc = json.loads(res.unpack()[0])
                with self.lock:
                    if self.active and self.epoch == epoch:
                        self.samples += 1
                        if doc.get("visible") is True:
                            self.visible_any = True
                        if int(doc.get("windows") or 0) > 0:
                            self.windows_any = True
            except Exception:
                with self.lock:
                    if self.active and self.epoch == epoch:
                        self.errors += 1
            time.sleep(0.0005)


POLLER = Poller()
POLLER.start()


def scenario_toggle_toggle(gap):
    proc = start_owner()
    try:
        POLLER.begin()
        first = app_call("Toggle")
        started = time.monotonic()
        time.sleep(gap)
        second = app_call("Toggle")
        elapsed = time.monotonic() - started
        time.sleep(0.025)
        visible_any, _, samples, _ = POLLER.end()
        status = json.loads(app_call("Status"))
        ok = (first == "created" and second == "hidden"
              and status.get("visible") is False
              and status.get("intent") == "hidden"
              and visible_any is False
              and samples > 0)
        return ok, {"first": first, "second": second,
                    "visible": status.get("visible"),
                    "intent": status.get("intent"),
                    "samples": samples, "visible_any": visible_any,
                    "elapsed": round(elapsed, 4),
                    "slow": elapsed > max(gap + 0.02, gap * 3)}
    finally:
        stop_owner(proc)


def scenario_toggle_close(gap):
    proc = start_owner()
    try:
        POLLER.begin()
        app_call("Toggle")
        started = time.monotonic()
        time.sleep(gap)
        reply = app_call("GracefulClose")
        elapsed = time.monotonic() - started
        try:
            rc = proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            rc = None
        _, windows_any, samples, _ = POLLER.end()
        ok = (reply == "closed" and rc == 0
              and windows_any is False and samples > 0)
        return ok, {"reply": reply, "rc": rc, "samples": samples,
                    "windows_any": windows_any,
                    "elapsed": round(elapsed, 4),
                    "slow": elapsed > max(gap + 0.02, gap * 3)}
    finally:
        stop_owner(proc, graceful=True)


def status_path(doc):
    detail = str(doc.get("detail", ""))
    if "path=" not in detail:
        return ""
    return detail.split("path=", 1)[1].split(" ", 1)[0]


def scenario_open_open(gap, path_a, path_b):
    proc = start_owner()
    try:
        uri_a = pathlib.Path(path_a).as_uri()
        uri_b = pathlib.Path(path_b).as_uri()
        open_uri(uri_a)
        time.sleep(gap)
        open_uri(uri_b)
        deadline = time.monotonic() + 10.0
        doc = {}
        while time.monotonic() < deadline:
            try:
                doc = json.loads(app_call("Status"))
                if (doc.get("visible") is True
                        and status_path(doc) == path_b):
                    break
            except Exception:
                pass
            time.sleep(0.005)
        got = status_path(doc)
        ok = doc.get("visible") is True and got == path_b
        return ok, {"visible": doc.get("visible"), "path": got}
    finally:
        try:
            app_call("GracefulClose")
        except Exception:
            pass
        stop_owner(proc, graceful=True)


path_a = os.path.join(TMP, "a2-open-a.txt")
path_b = os.path.join(TMP, "a2-open-b.txt")
for p in (path_a, path_b):
    with open(p, "w"):
        pass

base_ok = True
for name, fn, args in (
    ("toggle-toggle", scenario_toggle_toggle, (0.005,)),
    ("toggle-close", scenario_toggle_close, (0.005,)),
    ("open-open", scenario_open_open, (0.005, path_a, path_b)),
):
    try:
        ok, info = fn(*args)
    except Exception as exc:
        ok, info = False, {"error": str(exc)}
    if not ok:
        base_ok = False
    print("stress base %s: %s %s" % (name, "PASS" if ok else "FAIL", info))

seed = int(os.environ.get("VB_STRESS_SEED", "20261231")); print("stress seed=%d" % seed)
rng = random.Random(seed)
repeat_ok = True
min_gap = 1.0
max_gap = 0.0
open_b_count = 0
retries = 0
for i in range(200):
    for name, fn, extra in (
        ("toggle-toggle", scenario_toggle_toggle, ()),
        ("toggle-close", scenario_toggle_close, ()),
        ("open-open", scenario_open_open, (path_a, path_b)),
    ):
        gap = rng.uniform(0.0, 0.05)
        min_gap = min(min_gap, gap)
        max_gap = max(max_gap, gap)
        attempts = 0
        for attempt in range(1, 6):
            attempts = attempt
            try:
                ok, info = fn(gap, *extra)
            except Exception as exc:
                ok, info = False, {"error": str(exc)}
            if ok:
                break
            retryable = name in ("toggle-toggle", "toggle-close") and (
                info.get("samples", 0) == 0 or info.get("slow") is True)
            if not retryable:
                break
            retries += 1
        if name == "open-open" and ok:
            open_b_count += 1
        if not ok:
            repeat_ok = False
            print("stress repeat FAIL iteration=%d scenario=%s gap=%.4f attempts=%d %s"
                  % (i + 1, name, gap, attempts, info))
            break
    if not repeat_ok:
        break

print("stress randomized: iterations=%d gaps=%.4f..%.4f open_path_b=%d repeat_ok=%s base_ok=%s retries=%d"
      % (200, min_gap, max_gap, open_b_count, repeat_ok, base_ok, retries))

POLLER.stop_event.set()
POLLER.join(timeout=1.0)
if not (base_ok and repeat_ok and open_b_count == 200):
    sys.exit(1)
