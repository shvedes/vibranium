#!/usr/bin/env python3
"""Live-lane probe for cli/clipboard-service.

Drives the REAL vb-core-clipboard service in live mode (never --test-mode)
against this suite's nested Hyprland: real Wayland capture via wl-copy
and via a small custom multi-mime wl_data_source (compiled here with cc;
wl-copy only makes single-type offers), real replay via wl-paste, and
the D-Bus surface (org.vibranium.Clipboard1) over the suite's private bus.

Emits ##KV## key=value lines plus ##DONE##; the bash suite asserts them.
No payload bytes are ever printed: KV carries booleans, counts, ids and
short sha256 prefixes only (the sensitive secret never appears in output).

Service lifecycle (start / restart / stop, retry-on-75 once, respawn-once
if the process dies between phases) is owned here; the bash suite owns the
nested compositor and the bus. Every client process spawned here uses the
suite's WAYLAND_DISPLAY/XDG_RUNTIME_DIR from the environment - the host
session is never addressed.
"""

import hashlib
import json
import os
import subprocess
import sys
import threading
import time

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

BIN = os.environ["VB_CLIPBOARD_SERVICE_BIN"]
SVC_LOG = os.environ["VB_CLIPBOARD_SVC_LOG"]
WORK = os.environ["VB_CLIPBOARD_WORK"]
REPO = os.environ.get("VB_CLIPBOARD_REPO") or str(
    __import__("pathlib").Path(__file__).resolve().parents[5])
CACHE_ROOT = os.environ["VIBRANIUM_CACHE"]
CACHE_DIR = os.path.join(CACHE_ROOT, "clipboard")
HISTORY = os.path.join(CACHE_DIR, "clipboard.json")
STATE_DIR = os.environ.get("VB_CLIPBOARD_DIR", "")
RUNTIME_DIR = os.environ.get("VB_CLIPBOARD_RUNTIME_DIR", "")
SOCK_PATH = os.path.join(RUNTIME_DIR, "clipboard.sock") if RUNTIME_DIR else ""
ADDR = os.environ["DBUS_SESSION_BUS_ADDRESS"]
RAND = os.urandom(4).hex()

KV = {}


def kv(key, value):
    KV[key] = value
    print(f"##KV## {key}={value}", flush=True)


def kv_err(tag, exc):
    msg = f"{type(exc).__name__}: {exc}".replace("\n", " ").replace("=", " ")[:240]
    kv(f"{tag}Error", msg)


MULTISRC_C = r"""
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <wayland-client.h>
struct Item { const char *mime; unsigned char *data; size_t len; };
static struct Item items[16];
static int nitems;
static unsigned char *readfile(const char *p, size_t *n) {
    FILE *f = fopen(p, "rb");
    if (!f) { perror(p); exit(2); }
    fseek(f, 0, SEEK_END); long s = ftell(f); fseek(f, 0, SEEK_SET);
    unsigned char *b = malloc(s > 0 ? s : 1);
    *n = fread(b, 1, s, f); fclose(f);
    return b;
}
static int writeall(int fd, unsigned char *b, size_t n) {
    while (n) { ssize_t w = write(fd, b, n); if (w <= 0) return -1; b += w; n -= w; }
    return 0;
}
static void src_send(void *d, struct wl_data_source *s, const char *mime, int32_t fd) {
    (void)d; (void)s;
    for (int i = 0; i < nitems; i++)
        if (!strcmp(mime, items[i].mime)) writeall(fd, items[i].data, items[i].len);
    close(fd);
}
static void src_cancelled(void *d, struct wl_data_source *s) { (void)d; (void)s; _exit(0); }
static const struct wl_data_source_listener src_listener = { .send = src_send, .cancelled = src_cancelled };
static struct wl_data_device_manager *mgr;
static struct wl_seat *seat;
static void reg(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t ver) {
    (void)d; (void)ver;
    if (!strcmp(iface, "wl_data_device_manager"))
        mgr = wl_registry_bind(r, name, &wl_data_device_manager_interface, 3);
    else if (!strcmp(iface, "wl_seat"))
        seat = wl_registry_bind(r, name, &wl_seat_interface, 5);
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_listener = { .global = reg, .global_remove = reg_remove };
int main(int argc, char **argv) {
    if (argc < 2 || argc > 17) { fprintf(stderr, "usage: %s mime=file...\n", argv[0]); return 2; }
    for (int i = 1; i < argc; i++) {
        char *eq = strrchr(argv[i], '=');
        if (!eq) { fprintf(stderr, "bad arg\n"); return 2; }
        *eq = 0;
        items[nitems].mime = argv[i];
        items[nitems].data = readfile(eq + 1, &items[nitems].len);
        nitems++;
    }
    struct wl_display *disp = wl_display_connect(NULL);
    if (!disp) { fprintf(stderr, "connect failed\n"); return 1; }
    struct wl_registry *regi = wl_display_get_registry(disp);
    wl_registry_add_listener(regi, &reg_listener, NULL);
    wl_display_roundtrip(disp);
    if (!mgr || !seat) { fprintf(stderr, "missing mgr/seat\n"); return 1; }
    struct wl_data_device *dev = wl_data_device_manager_get_data_device(mgr, seat);
    struct wl_data_source *src = wl_data_device_manager_create_data_source(mgr);
    wl_data_source_add_listener(src, &src_listener, NULL);
    for (int i = 0; i < nitems; i++) wl_data_source_offer(src, items[i].mime);
    wl_data_device_set_selection(dev, src, 0);
    wl_display_roundtrip(disp);
    fprintf(stderr, "MULTISRC_READY\n"); fflush(stderr);
    while (wl_display_dispatch(disp) >= 0) {}
    return 0;
}
"""


def svc_env():
    env = dict(os.environ)
    env.pop("QT_QPA_PLATFORM", None)
    env.pop("VB_CLIPBOARD_TEST_MODE", None)
    return env


def pid_dead(pid):
    try:
        with open(f"/proc/{pid}/stat") as fh:
            stat = fh.read()
    except OSError:
        return True
    state = stat.rsplit(") ", 1)[-1].split(" ", 1)[0]
    return state == "Z"


class Harness:
    def __init__(self):
        self.conn = Gio.DBusConnection.new_for_address_sync(
            ADDR,
            Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
            | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)
        self.svc = None
        self.svc_pid = 0
        self.svc_log_fh = None
        self.tracked = []          # client processes (wl-copy / multisrc)
        self.respawns = 0
        self.owner_checkpoints = []
        self.multisrc_bin = None

    # -- D-Bus ---------------------------------------------------------
    def call(self, method, params=None, rtype=None, timeout=10000):
        return self.conn.call_sync(
            "org.vibranium.Clipboard", "/org/vibranium/Clipboard1",
            "org.vibranium.Clipboard1", method, params, rtype,
            Gio.DBusCallFlags.NONE, timeout, None)

    def call_raw(self, dest, path, iface, method, params, rtype, timeout=5000):
        return self.conn.call_sync(dest, path, iface, method, params, rtype,
                                   Gio.DBusCallFlags.NONE, timeout, None)

    def list_rows(self, bucket="normal"):
        raw = self.call("List", GLib.Variant("(s)", (bucket,)),
                        GLib.VariantType("(s)")).get_child_value(0).get_string()
        return raw, json.loads(raw)

    def all_rows(self):
        rows = []
        for bucket in ("normal", "pinned"):
            _, got = self.list_rows(bucket)
            rows.extend(got)
        return rows

    def owner_pid(self):
        v = self.call_raw("org.freedesktop.DBus", "/org/freedesktop/DBus",
                          "org.freedesktop.DBus", "GetNameOwner",
                          GLib.Variant("(s)", ("org.vibranium.Clipboard",)),
                          GLib.VariantType("(s)"))
        owner = v.get_child_value(0).get_string()
        v = self.call_raw("org.freedesktop.DBus", "/org/freedesktop/DBus",
                          "org.freedesktop.DBus", "GetConnectionUnixProcessID",
                          GLib.Variant("(s)", (owner,)),
                          GLib.VariantType("(u)"))
        return v.get_child_value(0).get_uint32()

    def checkpoint_owner(self):
        try:
            pid = self.owner_pid()
        except Exception:
            pid = -1
        self.owner_checkpoints.append(pid)
        return pid

    # -- service lifecycle ---------------------------------------------
    def start_service(self, allow_retry=True):
        self.svc_log_fh = open(SVC_LOG, "ab", buffering=0)
        self.svc = subprocess.Popen([BIN], stdout=self.svc_log_fh,
                                    stderr=self.svc_log_fh, env=svc_env())
        self.svc_pid = self.svc.pid
        deadline = time.time() + 70
        retried75 = False
        while time.time() < deadline:
            rc = self.svc.poll()
            if rc is not None:
                if rc == 75 and allow_retry and not retried75:
                    # Nested compositor not yet advertising data-control:
                    # one restart after a short settle.
                    retried75 = True
                    kv("svcRetry75", "True")
                    time.sleep(0.5)
                    return self.start_service(allow_retry=False)
                return False
            try:
                self.list_rows("normal")
                return True
            except Exception:
                time.sleep(0.25)
        return False

    def stop_service(self):
        if self.svc is None:
            return True
        pid = self.svc_pid
        if self.svc.poll() is None:
            self.svc.terminate()
            try:
                self.svc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.svc.kill()
                try:
                    self.svc.wait(timeout=3)
                except Exception:
                    pass
        dead = pid_dead(pid)
        if self.svc_log_fh is not None:
            try:
                self.svc_log_fh.close()
            except Exception:
                pass
            self.svc_log_fh = None
        return dead

    def ensure_alive(self):
        if self.svc is not None and self.svc.poll() is None:
            return True
        self.respawns += 1
        kv("svcRespawns", self.respawns)
        return self.start_service()

    def restart_service(self):
        self.stop_service()
        time.sleep(0.3)
        return self.start_service()

    # -- Wayland clients -------------------------------------------------
    def track(self, proc):
        self.tracked.append(proc)
        return proc

    def kill_tracked_one(self, proc):
        try:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)
        except Exception:
            pass

    def wl_copy(self, data, extra=None):
        proc = subprocess.Popen(["wl-copy", "-f"] + (extra or []),
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=svc_env())
        self.track(proc)
        try:
            proc.stdin.write(data)
            proc.stdin.close()
        except (BrokenPipeError, OSError):
            pass
        return proc

    def paste(self, mime=None):
        cmd = ["wl-paste", "-n"]
        if mime:
            cmd += ["-t", mime]
        p = subprocess.run(cmd, capture_output=True, timeout=10, env=svc_env())
        return p.returncode, p.stdout

    def paste_types(self):
        p = subprocess.run(["wl-paste", "--list-types"], capture_output=True,
                           timeout=10, env=svc_env())
        if p.returncode != 0:
            return []
        return [ln.strip() for ln in p.stdout.decode("utf-8", "replace").splitlines() if ln.strip()]

    def wait_entry(self, pred, timeout=8):
        deadline = time.time() + timeout
        last = []
        while time.time() < deadline:
            try:
                last = self.all_rows()
                for row in last:
                    if pred(row):
                        return row
            except Exception:
                pass
            time.sleep(0.1)
        return None

    def multisrc(self, pairs):
        # pairs: [(mime, payload_bytes)] written to work files.
        args = []
        for index, (mime, payload) in enumerate(pairs):
            path = os.path.join(WORK, f"multi-{index}.bin")
            with open(path, "wb") as fh:
                fh.write(payload)
            args.append(f"{mime}={path}")
        proc = subprocess.Popen([self.multisrc_bin] + args, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=svc_env())
        self.track(proc)
        return proc

    def offer_text(self, text):
        """One D-Bus Offer(text/plain;charset=utf-8, fd) with a regular-file fd."""
        path = os.path.join(WORK, "offer.txt")
        with open(path, "wb") as fh:
            fh.write(text.encode())
        fd = os.open(path, os.O_RDONLY)
        try:
            fd_list = Gio.UnixFDList.new_from_array([fd])
            params = GLib.Variant("(sh)", ("text/plain;charset=utf-8", 0))
            value, _ = self.conn.call_with_unix_fd_list_sync(
                "org.vibranium.Clipboard", "/org/vibranium/Clipboard1",
                "org.vibranium.Clipboard1", "Offer", params,
                GLib.VariantType("(b)"), Gio.DBusCallFlags.NONE, 8000,
                fd_list, None)
            return bool(value.get_child_value(0).get_boolean())
        finally:
            os.close(fd)

    def offer_and_select_fd(self, mime, fd, conn=None):
        """One OfferAndSelect(mime, fd) call; returns the stored row id.

        Gio's UnixFDList takes ownership of fd, so callers must not close it.
        """
        conn = conn if conn is not None else self.conn
        fd_list = Gio.UnixFDList.new_from_array([fd])
        params = GLib.Variant("(sh)", (mime, 0))
        value, _ = conn.call_with_unix_fd_list_sync(
            "org.vibranium.Clipboard", "/org/vibranium/Clipboard1",
            "org.vibranium.Clipboard1", "OfferAndSelect", params,
            GLib.VariantType("(u)"), Gio.DBusCallFlags.NONE, 10000,
            fd_list, None)
        return int(value.get_child_value(0).get_uint32())

    def offer_and_select_bytes(self, mime, data):
        path = os.path.join(WORK, "offer-select.bin")
        with open(path, "wb") as fh:
            fh.write(data)
        fd = os.open(path, os.O_RDONLY)
        return self.offer_and_select_fd(mime, fd)

    def offer_and_select_sparse(self, mime, size):
        path = os.path.join(WORK, "offer-select-big.bin")
        with open(path, "wb") as fh:
            fh.truncate(size)
        fd = os.open(path, os.O_RDONLY)
        return self.offer_and_select_fd(mime, fd)

    def offer_and_select_busy(self, mime, payload):
        """Hold one OfferAndSelect in flight on an open pipe, then probe with a second."""
        rfd, wfd = os.pipe()
        result = {}

        def worker():
            conn = None
            try:
                conn = Gio.DBusConnection.new_for_address_sync(
                    ADDR,
                    Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
                    | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)
                result["id"] = self.offer_and_select_fd(mime, rfd, conn)
            except Exception as exc:
                result["error"] = str(exc)
            finally:
                if conn is not None:
                    try:
                        conn.close_sync(None)
                    except Exception:
                        pass

        thread = threading.Thread(target=worker)
        thread.start()
        second = None
        deadline = time.time() + 5.0
        probe = 0
        while time.time() < deadline and thread.is_alive() and "id" not in result:
            time.sleep(0.1)
            probe += 1
            try:
                second = self.offer_and_select_bytes(
                    mime, f"busy-probe-{RAND}-{probe}".encode())
            except Exception as exc:
                kv_err("c9busyProbe", exc)
                break
            if second == 0:
                break
        if second == 0:
            try:
                os.write(wfd, payload)
            except OSError:
                pass
        try:
            os.close(wfd)
        except OSError:
            pass
        thread.join(timeout=10)
        first = result.get("id", 0)
        ok = (isinstance(first, int) and first > 0 and second == 0
              and not thread.is_alive())
        return first, second, ok


def stream_snapshot(timeout=5):
    """Subscribe on the shell socket and return the first (full) sync frame."""
    import socket as unix_socket
    sock = unix_socket.socket(unix_socket.AF_UNIX, unix_socket.SOCK_STREAM)
    sock.settimeout(timeout)
    sock.connect(SOCK_PATH)
    stream = sock.makefile("r")
    try:
        sock.sendall(b"sub - 0\n")
        deadline = time.time() + timeout
        while time.time() < deadline:
            line = stream.readline()
            if not line:
                break
            frame = json.loads(line)
            if frame.get("t") == "sync":
                return frame
        return None
    finally:
        stream.close()
        sock.close()


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def build_multisrc(h):
    src = os.path.join(WORK, "multisrc.c")
    out = os.path.join(WORK, "multisrc")
    with open(src, "w") as fh:
        fh.write(MULTISRC_C)
    try:
        p = subprocess.run(["cc", "-O1", "-o", out, src, "-lwayland-client"],
                           capture_output=True, text=True, timeout=60, env=svc_env())
        ok = p.returncode == 0 and os.access(out, os.X_OK)
        kv("multiBuildOk", ok)
        if not ok:
            kv("multiBuildErr", (p.stderr or p.stdout).replace("\n", " ").replace("=", " ")[:240])
        if ok:
            h.multisrc_bin = out
        return ok
    except Exception as exc:
        kv("multiBuildOk", False)
        kv_err("multiBuild", exc)
        return False


def phase(h, tag, fn):
    try:
        if tag != "c7":
            h.ensure_alive()
        fn()
    except Exception as exc:
        kv_err(tag, exc)


def main():
    h = Harness()
    state = {}
    try:
        build_multisrc(h)
        ready = h.start_service()
        kv("svcReady", ready)
        kv("svcPid", h.svc_pid)
        if not ready:
            return
        kv("svcOwnerMatchesPid", h.owner_pid() == h.svc_pid)
        state["svc_pid_at_start"] = h.svc_pid
        state["owner_start"] = h.checkpoint_owner()

        # ---- typed replay from a true 3-mime live source ----------
        def g_c1():
            plain = f"multi-text-{RAND}".encode()
            html = f"<i>multi-html-{RAND}</i>".encode()
            png = b"\x89PNG\r\n\x1a\n" + (f"FAKEPNG-{RAND}-".encode() * 4)
            state["c1"] = (plain, html, png)
            proc = h.multisrc([
                ("text/plain;charset=utf-8", plain),
                ("text/html", html),
                ("image/png", png),
            ])
            time.sleep(0.4)
            kv("c1SrcPollEarly", proc.poll())
            entry = h.wait_entry(lambda r: r.get("mime") == "image/png"
                                 and {o.get("mime") for o in (r.get("offers") or [])}
                                 >= {"text/html", "text/plain;charset=utf-8"})
            kv("c1EntryHas3Types", entry is not None)
            try:
                rows_now = h.all_rows()
                observed = ";".join(
                    f"id{r.get('id')}:{r.get('type')}:{r.get('mime')}:["
                    + ",".join(o.get("mime", "?") for o in (r.get("offers") or [])) + "]"
                    for r in rows_now) or "no-rows"
                kv("c1Observed", observed.replace("=", " ")[:300])
                kv("c1SrcPoll", proc.poll())
                if proc.poll() is not None:
                    try:
                        _o, err = proc.communicate(timeout=3)
                        kv("c1SrcErr", (err or b"").decode("utf-8", "replace").replace("\n", " ").replace("=", " ")[:200])
                    except Exception:
                        pass
            except Exception as exc:
                kv_err("c1obs", exc)
            types = h.paste_types()
            kv("c1PasteTypes", ",".join(types).replace("=", " ")[:200])
            kv("c1ListTypes3", {"text/plain;charset=utf-8", "text/html", "image/png"} <= set(types))
            for mime, payload, key in (
                    ("text/plain;charset=utf-8", plain, "c1PlainMatch"),
                    ("text/html", html, "c1HtmlMatch"),
                    ("image/png", png, "c1PngMatch")):
                rc, got = h.paste(mime)
                kv(key, rc == 0 and sha256_hex(got) == sha256_hex(payload))
            ok = False
            if entry is not None:
                v = h.call("Activate", GLib.Variant("(u)", (entry["id"],)),
                           GLib.VariantType("(b)"))
                ok = bool(v.get_child_value(0).get_boolean())
                time.sleep(0.4)
                for mime, payload in (("text/plain;charset=utf-8", plain),
                                      ("text/html", html), ("image/png", png)):
                    rc, got = h.paste(mime)
                    ok = ok and rc == 0 and got == payload
            kv("c1ActivateReplayOk", ok)
            # Preview + the shell stream agree with the captured image.
            preview_ok = False
            pub_ok = False
            if entry is not None:
                try:
                    v = h.call("Preview", GLib.Variant("(u)", (entry["id"],)),
                               GLib.VariantType("(s)"))
                    path = v.get_child_value(0).get_string()
                    preview_ok = (path.startswith("/") and os.path.isfile(path)
                                  and (os.stat(path).st_mode & 0o777) == 0o600)
                except Exception as exc:
                    kv_err("c1preview", exc)
                try:
                    frame = stream_snapshot()
                    pub_ok = (frame is not None and frame.get("full") is True
                              and isinstance(frame.get("rev"), int)
                              and entry["id"] in frame.get("order", [])
                              and any(r.get("id") == entry["id"] and r.get("type") == "image"
                                      for r in frame.get("rows", [])))
                except Exception as exc:
                    kv_err("c1stream", exc)
            kv("c1PreviewOk", preview_ok)
            kv("c1StreamOk", pub_ok)
            if proc.poll() is None:
                h.kill_tracked_one(proc)
            state["c1_proc"] = proc
        phase(h, "c1", g_c1)
        h.checkpoint_owner()

        # ---- source-exit persistence ----------------------------
        def g_c2():
            text = f"source-exit-{RAND}\n".encode()
            proc = h.wl_copy(text)
            entry = h.wait_entry(lambda r: r.get("raw") == text.decode())
            # Make the source exit explicitly if the service's re-offer has
            # not already cancelled it.
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)
            time.sleep(1.0)
            rc, got = h.paste()
            kv("c2PasteAfterExitOk", entry is not None and rc == 0 and got == text)
            kv("c2OwnerIsService", h.owner_pid() == h.svc_pid)
            kv("c2SourceGone", proc.poll() is not None and proc.pid != h.svc_pid)
        phase(h, "c2", g_c2)
        h.checkpoint_owner()

        # ---- cut marker (FM-shaped offer) -------------------------
        def g_c3():
            marker = b"cut\nfile:///tmp/x"
            uri = b"file:///tmp/x\n"
            proc = h.multisrc([
                ("text/uri-list", uri),
                ("x-special/gnome-copied-files", marker),
            ])
            time.sleep(0.4)
            entry = h.wait_entry(
                lambda r: any(o.get("mime") == "x-special/gnome-copied-files"
                              for o in (r.get("offers") or [])))
            kv("c3ListShowsMarker", entry is not None)
            rc, got = h.paste("x-special/gnome-copied-files")
            kv("c3MarkerMatch", rc == 0 and sha256_hex(got) == sha256_hex(marker))
            rc, got = h.paste("text/uri-list")
            kv("c3UriMatch", rc == 0 and got == b"file:///tmp/x")
            if proc.poll() is None:
                h.kill_tracked_one(proc)
        phase(h, "c3", g_c3)
        h.checkpoint_owner()

        # ---- dedupe / pin / cap (before the secret exists) -------
        def g_c5():
            text_a = f"dedupe-a-{RAND}"
            text_b = f"dedupe-b-{RAND}"
            pa = h.wl_copy(text_a.encode())
            h.wait_entry(lambda r: r.get("raw") == text_a)
            if pa.poll() is None:
                h.kill_tracked_one(pa)
            pb = h.wl_copy(text_b.encode())
            entry_b = h.wait_entry(lambda r: r.get("raw") == text_b)
            if pb.poll() is None:
                h.kill_tracked_one(pb)
            pa2 = h.wl_copy(text_a.encode())
            top = h.wait_entry(lambda r: r.get("raw") == text_a, timeout=6)
            # wait_entry finds A anywhere; confirm order explicitly.
            deadline = time.time() + 6
            ordered = False
            while time.time() < deadline:
                _, rows = h.list_rows("normal")
                ordered = bool(rows) and rows[0].get("raw") == text_a
                if ordered:
                    break
                time.sleep(0.1)
            kv("c5DedupeTopOk", top is not None and ordered)
            if pa2.poll() is None:
                h.kill_tracked_one(pa2)
            state["pinned_raw"] = text_b
            pinned_ok = False
            if entry_b is not None:
                v = h.call("Pin", GLib.Variant("(ub)", (entry_b["id"], True)),
                           GLib.VariantType("(b)"))
                pinned_ok = bool(v.get_child_value(0).get_boolean())
            kv("c5PinOk", pinned_ok)
            # Flood >20 unpinned entries. D-Bus Offer bulk first; fall back
            # to live wl-copy captures if fd-passing fails here.
            method = "dbus-offer"
            done = True
            for i in range(25):
                try:
                    if not h.offer_text(f"flood-{RAND}-{i}"):
                        done = False
                        break
                except Exception:
                    done = False
                    break
            if not done:
                method = "wl-copy-live"
                for i in range(25):
                    p = h.wl_copy(f"flood-{RAND}-{i}".encode())
                    h.wait_entry(lambda r, i=i: r.get("raw") == f"flood-{RAND}-{i}", timeout=6)
                    if p.poll() is None:
                        h.kill_tracked_one(p)
            kv("c5FloodDone", True)
            kv("c5FloodMethod", method)
            _, pinned_rows = h.list_rows("pinned")
            _, normal_rows = h.list_rows("normal")
            kv("c5PinnedSurvivesFlood",
               any(r.get("raw") == text_b and r.get("pinned") for r in pinned_rows)
               and len(normal_rows) == 20)
        phase(h, "c5", g_c5)
        h.checkpoint_owner()

        # ---- command socket: the shell's mutation channel ------------
        def g_c8():
            import socket as unix_socket

            text = f"sock-{RAND}"
            h.offer_text(text)
            entry = h.wait_entry(lambda r: r.get("raw") == text)
            kv("c8Seeded", entry is not None)
            if entry is None:
                return
            path = os.path.join(RUNTIME_DIR, "clipboard.sock")
            kv("c8SockMode0600",
               os.path.exists(path) and (os.stat(path).st_mode & 0o777) == 0o600)
            sock = unix_socket.socket(unix_socket.AF_UNIX, unix_socket.SOCK_STREAM)
            sock.settimeout(5)
            sock.connect(path)
            stream = sock.makefile("r")

            def cmd(line):
                sock.sendall((line + "\n").encode())
                return json.loads(stream.readline().strip())

            rep = cmd(f"pin {entry['id']} 1")
            _, pinned_now = h.list_rows("pinned")
            kv("c8PinOk", rep.get("ok") is True
               and any(r.get("id") == entry["id"] for r in pinned_now))
            rep = cmd(f"pin {entry['id']} 0")
            _, normal_now = h.list_rows("normal")
            kv("c8UnpinOk", rep.get("ok") is True
               and any(r.get("id") == entry["id"] for r in normal_now))
            rep = cmd(f"activate {entry['id']}")
            kv("c8ActivateOk", rep.get("ok") is True)
            rep = cmd("bogus verb")
            kv("c8BadRejected", rep.get("ok") is False)
            copied = f"sock copy {RAND} \u2713"
            from urllib.parse import quote
            rep = cmd("copy " + quote(copied, safe=""))
            rc_paste, pasted = h.paste()
            kv("c8CopyOk", rep.get("ok") is True
               and h.wait_entry(lambda r: r.get("raw") == copied) is not None
               and rc_paste == 0 and pasted.decode("utf-8", "replace") == copied)
            rep = cmd(f"delete {entry['id']}")
            kv("c8DeleteOk", rep.get("ok") is True
               and not any(r.get("id") == entry["id"] for r in h.all_rows()))
            # Clear runs on a sacrificial row so the c5 pinned row the
            # restart phase checks survives untouched.
            sacrificial = f"sock-clear-{RAND}"
            h.offer_text(sacrificial)
            victim = h.wait_entry(lambda r: r.get("raw") == sacrificial)
            rep = cmd("clear normal") if victim is not None else {}
            kv("c8ClearOk", victim is not None
               and isinstance(rep.get("removed"), int) and rep["removed"] >= 1
               and not any(r.get("id") == victim["id"] for r in h.all_rows()))
            stream.close()
            sock.close()
        phase(h, "c8", g_c8)
        h.checkpoint_owner()

        # ---- OfferAndSelect: success, oversize, single-flight ----
        def g_c9():
            png = b"\x89PNG\r\n\x1a\n" + (f"SELECT-{RAND}-".encode() * 16)
            row_id = 0
            try:
                row_id = h.offer_and_select_bytes("image/png", png)
            except Exception as exc:
                kv_err("c9success", exc)
            entry = h.wait_entry(lambda r: r.get("id") == row_id) if row_id else None
            rc, got = h.paste("image/png")
            kv("c9SuccessRowOk",
               row_id > 0 and entry is not None and entry.get("mime") == "image/png")
            kv("c9SuccessSelectionOk", rc == 0 and got == png)
            big = -1
            try:
                big = h.offer_and_select_sparse("image/png", 32 * 1024 * 1024 + 1)
            except Exception as exc:
                kv_err("c9oversize", exc)
            kv("c9OversizeZero", big == 0)
            busy_png = b"\x89PNG\r\n\x1a\n" + (f"BUSY-{RAND}-".encode() * 8)
            first, second, busy_ok = h.offer_and_select_busy("image/png", busy_png)
            rc_busy, got_busy = h.paste("image/png")
            kv("c9BusySecondZero", second == 0)
            kv("c9BusyOk", busy_ok)
            kv("c9BusyFirstStored", first > 0 and busy_ok)
            kv("c9BusySelectionOk", rc_busy == 0 and got_busy == busy_png)
        phase(h, "c9", g_c9)
        h.checkpoint_owner()

        # ---- vb-core-screenshot clipboard handoff over OfferAndSelect
        def g_c10():
            shot_bin = os.environ.get("VB_SCREENSHOT_BIN", "")
            saved_dir = os.path.join(WORK, "screenshot-pictures")
            os.makedirs(saved_dir, exist_ok=True)
            env = svc_env()
            env["XDG_PICTURES_DIR"] = saved_dir
            p = subprocess.run(
                [shot_bin, "--all", "--save", "--clipboard", "--json", "--timeout", "20"],
                capture_output=True, text=True, timeout=30, env=env)
            kv("c10Exit", p.returncode)
            obj = {}
            try:
                obj = json.loads((p.stdout or "").strip().splitlines()[-1])
            except Exception:
                kv_err("c10json", RuntimeError((p.stdout or p.stderr or "")[:160]))
            paths = obj.get("paths") or []
            saved_ok = (p.returncode == 0 and obj.get("outcome") == "success"
                        and obj.get("clipboard") is True and len(paths) == 1
                        and os.path.isfile(paths[0]))
            kv("c10JsonOk", saved_ok and obj.get("clipboard_holder_pid") is None)
            saved_bytes = b""
            if saved_ok:
                with open(paths[0], "rb") as fh:
                    saved_bytes = fh.read()
            rc, got = h.paste("image/png")
            kv("c10ClipboardExactPng",
               saved_ok and rc == 0 and saved_bytes[:8] == b"\x89PNG\r\n\x1a\n"
               and got == saved_bytes)
            leaked = []
            for base in (os.environ.get("XDG_RUNTIME_DIR", ""), STATE_DIR, WORK):
                if not base or not os.path.isdir(base):
                    continue
                for root, _dirs, files in os.walk(base):
                    if "clipboard.png" in files:
                        leaked.append(os.path.join(root, "clipboard.png"))
            kv("c10NoClipboardTemp", not leaked)
        phase(h, "c10", g_c10)
        h.checkpoint_owner()

        # ---- sensitive-data absence -------------------------------
        def g_c4():
            secret = f"S3CRET-{RAND}".encode()
            state["secret"] = secret
            proc = h.wl_copy(secret, ["--sensitive"])
            entry = h.wait_entry(lambda r: r.get("type") == "secret")
            typed_ok = (entry is not None and entry.get("raw", "?") == ""
                        and entry.get("preview", "?") == "")
            kv("c4ListSecretTyped", typed_ok)
            raw_normal, _ = h.list_rows("normal")
            raw_pinned, _ = h.list_rows("pinned")
            needle = secret.decode()
            kv("c4PlaintextAbsentFromList",
               needle not in raw_normal and needle not in raw_pinned)
            rc, got = h.paste("text/plain")
            kv("c4PasteWhileRunningOk", rc == 0 and got == secret)
            replay_ok = False
            if entry is not None:
                v = h.call("Activate", GLib.Variant("(u)", (entry["id"],)),
                           GLib.VariantType("(b)"))
                replay_ok = bool(v.get_child_value(0).get_boolean())
                time.sleep(0.4)
            if proc.poll() is None:
                h.kill_tracked_one(proc)
            time.sleep(0.3)
            rc, got = h.paste("text/plain")
            kv("c4ActivateReplayOk", replay_ok and rc == 0 and got == secret)
            # grep -r over the temp cache dir + the service log file.
            absent = True
            for base in (STATE_DIR, RUNTIME_DIR):
                for root, _dirs, files in os.walk(base):
                    for name in files:
                        try:
                            with open(os.path.join(root, name), "rb") as fh:
                                if secret in fh.read():
                                    absent = False
                        except OSError:
                            pass
            if h.svc_log_fh is not None:
                h.svc_log_fh.flush()
            try:
                with open(SVC_LOG, "rb") as fh:
                    if secret in fh.read():
                        absent = False
            except OSError:
                pass
            kv("c4AbsentCacheLog", absent)
        phase(h, "c4", g_c4)
        h.checkpoint_owner()

        # ---- restart: pins reload, secrets gone ----------
        def g_restart():
            ok = h.restart_service()
            kv("svcRestartOk", ok)
            if not ok:
                return
            state["owner_start"] = h.owner_pid()
            _, pinned_rows = h.list_rows("pinned")
            kv("c5PinnedAfterRestart",
               any(r.get("raw") == state.get("pinned_raw") and r.get("pinned")
                   for r in pinned_rows))
            rows = h.all_rows()
            kv("c4SecretAbsentAfterRestart",
               not any(r.get("type") == "secret" for r in rows))
        phase(h, "restart", g_restart)

        # ---- verdicts (pre-restart owner stability) ---------------
        checkpoints = h.owner_checkpoints
        first = checkpoints[0] if checkpoints else -1
        kv("c6OwnerStable",
           bool(checkpoints) and all(pid == first for pid in checkpoints)
           and first == state.get("svc_pid_at_start", first)
           and h.respawns == 0)
        kv("c6PasteAtBoundariesOk",
           all(pid == first for pid in checkpoints) and len(checkpoints) >= 4)

        # ---- startup under a foreign selection ---------------------------
        # Regression: the service used to create a zwlr data device and
        # drop it for ext a moment later. With a selection already owned
        # by another client, the compositor's data_offer to the dropped
        # device left its new object id unregistered, the next offer was
        # a fatal protocol error, and the loop then spun at 100% CPU.
        def g_foreign():
            h.stop_service()
            owner = h.wl_copy(f"foreign-owner-{RAND}".encode())
            time.sleep(0.5)
            log_start = os.path.getsize(SVC_LOG) if os.path.exists(SVC_LOG) else 0
            ok = h.start_service()
            kv("foreignStarted", ok)
            if not ok:
                return
            time.sleep(2.0)

            def ticks():
                with open(f"/proc/{h.svc_pid}/stat") as fh:
                    f = fh.read().rsplit(")", 1)[1].split()
                return int(f[11]) + int(f[12])

            t0 = ticks()
            time.sleep(2.0)
            used = ticks() - t0
            with open(SVC_LOG, "rb") as fh:
                fh.seek(log_start)
                tail = fh.read().decode("utf-8", "replace")
            kv("foreignNoProtocolError", "not a valid new object id" not in tail
               and "Wayland connection failed" not in tail)
            kv("foreignIdleCpuTicks", used)
            kv("foreignIdle", used <= 10)  # <= 0.1 s of CPU in 2 s
            text = f"after-foreign-{RAND}"
            h.wl_copy(text.encode())
            kv("foreignCaptureWorks", h.wait_entry(lambda r: r.get("raw") == text) is not None)
            if owner.poll() is None:
                h.kill_tracked_one(owner)
        phase(h, "foreign", g_foreign)

        # ---- legacy file ignored + ClipboardLib reverse over the stream --
        def g_c7():
            h.stop_service()
            time.sleep(0.3)
            # A legacy clipboard.json at the old cache location must be
            # ignored: the service owns a fresh SQLite store.
            os.makedirs(CACHE_DIR, exist_ok=True)
            key = "0123456789abcdef" * 4
            entries = [
                {"id": 7, "ts": 1700000003000, "type": "text",
                 "mime": "text/plain;charset=utf-8", "pinned": False, "filePaths": [],
                 "imageFile": "", "imageDataFile": "", "imageSha": "", "git": None,
                 "fileMeta": None, "foldersCount": 0, "allFolders": False, "imageW": 0,
                 "imageH": 0, "missing": False, "missingText": "",
                 "preview": "hello\nworld", "raw": "hello\nworld"},
                {"id": 3, "ts": 1700000000400, "type": "secret", "mime": "text/plain",
                 "pinned": False, "filePaths": [], "imageFile": "", "imageDataFile": "",
                 "imageSha": "", "git": None, "fileMeta": None, "foldersCount": 0,
                 "allFolders": False, "imageW": 0, "imageH": 0, "missing": False,
                 "missingText": "", "preview": "", "raw": "clearsecret"},
            ]
            doc = json.dumps({"version": 2, "key": key, "entries": entries},
                             separators=(",", ":"), ensure_ascii=False)
            with open(HISTORY, "w") as fh:
                fh.write(doc)
            os.chmod(HISTORY, 0o600)
            ok = h.start_service()
            kv("c7ServiceStarted", ok)
            if not ok:
                return
            raw_normal, normal = h.list_rows("normal")
            raw_pinned, pinned = h.list_rows("pinned")
            by_id = {r.get("id"): r for r in normal + pinned}
            kv("c7LegacyIgnoredOk",
               7 not in by_id and "hello\nworld" not in raw_normal + raw_pinned)
            kv("c7NoPlainInList", "clearsecret" not in raw_normal + raw_pinned)
            # Reverse: import the stream's full frame with the real
            # ClipboardLib.js through the js-suite qmlloader harness.
            time.sleep(0.3)
            frame = None
            try:
                frame = stream_snapshot()
            except Exception as exc:
                kv_err("c7stream", exc)
            by_frame = {r.get("id"): r for r in (frame or {}).get("rows") or []}
            pub_rows = [by_frame[i] for i in (frame or {}).get("order") or [] if i in by_frame]
            pub_ok = (frame is not None and frame.get("full") is True
                      and isinstance(frame.get("rev"), int)
                      and len(pub_rows) == len((frame or {}).get("order") or [])
                      and [r.get("id") for r in pub_rows]
                          == [r.get("id") for r in pinned + normal])
            stream_doc = os.path.join(WORK, "stream-rows.json")
            with open(stream_doc, "w") as fh:
                json.dump({"entries": pub_rows}, fh)
            kv("c7StreamOk", pub_ok)
            expected_ids = ",".join(str(r.get("id")) for r in pub_rows)
            node_rows = None
            try:
                harness_path = os.path.join(WORK, "nodeprobe.mjs")
                loader = os.path.join(REPO, "tests/shell/lib/qmlloader.mjs")
                lib = os.path.join(REPO, "shell/features/clipboard/ClipboardLib.js")
                with open(harness_path, "w") as fh:
                    fh.write(
                        "import { loadLib } from " + json.dumps(loader) + ";\n"
                        "import fs from 'node:fs';\n"
                        "const CL = loadLib(" + json.dumps(lib) + ");\n"
                        "const doc = CL.parseHistoryDocument(fs.readFileSync(process.argv[2], 'utf8'));\n"
                        "const rows = doc.entries.map(o => CL.entryFromStored(o, 1, '', false, "
                        "CL.decryptSecret, 0).entry).map(e => ({id: e.id, type: e.type, "
                        "pinned: e.pinned === true, raw: e.raw}));\n"
                        "process.stdout.write(JSON.stringify(rows));\n")
                p = subprocess.run(["node", harness_path, stream_doc],
                                   capture_output=True, text=True, timeout=30,
                                   env=svc_env())
                if p.returncode == 0:
                    node_rows = json.loads(p.stdout)
                else:
                    kv("c7NodeErr", (p.stderr or "")[:240].replace("\n", " ").replace("=", " "))
            except Exception as exc:
                kv_err("c7node", exc)
            node_ids = ",".join(str(r.get("id")) for r in (node_rows or []))
            match = node_rows is not None and node_ids == expected_ids
            if match:
                by_node = {r.get("id"): r for r in node_rows}
                for r in pub_rows:
                    got = by_node.get(r.get("id"))
                    if got is None or got.get("pinned") is not bool(r.get("pinned")):
                        match = False
            kv("c7NodeMatch", match)
            kv("c7ExpectedIds", expected_ids)
            kv("c7NodeIds", node_ids)
        phase(h, "c7", g_c7)
    finally:
        # Stop everything this fixture started; record dead-ness for bash.
        svc_dead = h.stop_service()
        kv("svcAllDead", svc_dead)
        for proc in h.tracked:
            h.kill_tracked_one(proc)
        all_dead = all(pid_dead(p.pid) for p in h.tracked) and svc_dead
        kv("clientsAllDead", all_dead)
        kv("svcFinalPid", h.svc_pid)
        kv("svcRespawnCount", h.respawns)
        kv("ownerCheckpoints", ",".join(str(p) for p in h.owner_checkpoints))
    print("##DONE##", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
