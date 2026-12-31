#!/usr/bin/env python3
"""Direct-impl probe for cli/portal-impl.

Calls org.freedesktop.impl.portal.FileChooser directly on the impl bus
name (no xdg-desktop-portal frontend, no shell) against the hooks
binary activated from the shipped service file, and drives the
in-process window through the VB_PICKER_TEST_DRIVER JSON socket
(state / select / cancel - see src/tools/file-picker-portal/src/
testdriver.cpp and PickerService.qml testState/testFinish).

Terminal settlement in this direct-impl shape is the delayed method
reply itself (the impl interface has no Response signal; that is the
frontend interface). Each ImplCall therefore counts, per handle:
  * method replies delivered to its dedicated connection (callback),
  * raw METHOD_RETURN / METHOD_ERROR messages via a connection filter
    (catches a duplicate reply inside the post-reply grace window),
  * Created signals from org.freedesktop.impl.portal.Request via a
    dedicated monitor connection.

Emits ##KV## key=value lines plus ##DONE##; the bash suite asserts
them. Note: the driver select command carries paths[] plus
pathKeys[] (base64url raw bytes). The newline-byte half round-trips
through paths[] (JSON escapes it); the 0xFF half depends on pathKeys
reaching PortalService::rawPathFromJson - see the p7* keys.
"""

import base64
import json
import os
import shlex
import shutil
import socket
import subprocess
import threading
import time
import urllib.parse

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

BUS_NAME = "org.freedesktop.impl.portal.desktop.vibranium"
OBJ = "/org/freedesktop/portal/desktop"
IMPL_IFACE = "org.freedesktop.impl.portal.FileChooser"
REQ_IFACE = "org.freedesktop.impl.portal.Request"
FIXTURE = os.environ["VB_PICKER_FIXTURE"]
MAIN_DRIVER = os.environ["VB_PICKER_TEST_DRIVER"]
MAIN_ADDR = os.environ["DBUS_SESSION_BUS_ADDRESS"]


def kv(key, value):
    print(f"##KV## {key}={value}", flush=True)


def _join(values):
    return ",".join(str(v) for v in values)


class Driver:
    def __init__(self, path):
        self.path = path

    def cmd(self, obj, timeout=8):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout)
        sock.connect(self.path)
        try:
            sock.sendall((json.dumps(obj) + "\n").encode("utf-8"))
            buf = b""
            while b"\n" not in buf:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                buf += chunk
        finally:
            sock.close()
        return json.loads(buf.split(b"\n")[0])

    def state(self):
        return self.cmd({"cmd": "state"})

    def wait_state(self, pred, timeout=25):
        deadline = time.time() + timeout
        last = {}
        while time.time() < deadline:
            try:
                last = self.state()
                if pred(last):
                    return last
            except Exception as exc:  # activating / socket not up yet
                last = {"error": str(exc)}
            time.sleep(0.08)
        return last

    def select(self, paths, path_keys=None, choices=None, filter_index=-1):
        msg = {"cmd": "select", "paths": paths,
               "filterIndex": filter_index}
        if path_keys is not None:
            msg["pathKeys"] = path_keys
        if choices is not None:
            msg["choices"] = choices
        return self.cmd(msg)

    def wait_presented(self, timeout=25):
        return self.wait_state(lambda s: bool(s.get("presented")), timeout)

    def wait_not_presented(self, timeout=15):
        st = self.wait_state(lambda s: not s.get("presented"), timeout)
        return not st.get("presented", True)

    def wait_queue(self, n, timeout=20):
        return self.wait_state(lambda s: s.get("queueSize") == n, timeout)


class Monitor(threading.Thread):
    """Created (+ frontend Response, expected silent) signal counter."""

    def __init__(self, session):
        super().__init__(daemon=True)
        self.session = session
        self.created = []          # object paths, in arrival order
        self.frontend_responses = 0
        self.lock = threading.Lock()
        self.loop = None

    def created_for(self, handle):
        with self.lock:
            return sum(1 for p in self.created if p == handle)

    def run(self):
        conn = self.session.new_conn()
        conn.signal_subscribe(
            BUS_NAME, REQ_IFACE, "Created", None, None,
            Gio.DBusSignalFlags.NONE, self._on_created)
        # The frontend Request.Response signal must never fire here:
        # there is no frontend. Subscribed so a stray emission is
        # counted, not silently missed.
        conn.signal_subscribe(
            "org.freedesktop.portal.Desktop",
            "org.freedesktop.portal.Request", "Response", None, None,
            Gio.DBusSignalFlags.NONE, self._on_response)
        self.loop = GLib.MainLoop()
        self.loop.run()

    def _on_created(self, _conn, _sender, path, _iface, _signal, _params):
        with self.lock:
            self.created.append(path)

    def _on_response(self, *_args):
        with self.lock:
            self.frontend_responses += 1

    def wait_created(self, handle, count=1, timeout=15):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.created_for(handle) >= count:
                return True
            time.sleep(0.05)
        return False

    def stop(self):
        if self.loop is not None:
            self.loop.quit()


class ImplCall(threading.Thread):
    """One direct-impl OpenFile/SaveFile/SaveFiles call on its own
    connection + main loop, counting every terminal reply."""

    def __init__(self, session, method, handle, options=None,
                 parent="", grace_ms=400):
        super().__init__(daemon=True)
        self.session = session
        self.method = method
        self.handle = handle
        self.options = options or {}
        self.parent = parent
        self.grace_ms = grace_ms
        self.replies = []        # unpacked (code, results)
        self.errors = []         # bus-level errors as strings
        self.returns = 0         # raw METHOD_RETURN messages seen
        self.err_returns = 0     # raw METHOD_ERROR messages seen
        self.lock = threading.Lock()

    def reply_count(self):
        with self.lock:
            return len(self.replies) + len(self.errors)

    def code(self):
        with self.lock:
            if self.replies:
                return self.replies[0][0]
            return None

    def results(self):
        with self.lock:
            if self.replies:
                return self.replies[0][1] or {}
            return {}

    def uris(self):
        return self.results().get("uris") or []

    def wait_reply(self, timeout=20):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.reply_count() > 0:
                return True
            time.sleep(0.03)
        return False

    def run(self):
        conn = self.session.new_conn()

        def _filter(_c, msg, _incoming, _ud=None):
            try:
                mtype = msg.get_message_type()
                with self.lock:
                    if mtype == Gio.DBusMessageType.METHOD_RETURN:
                        self.returns += 1
                    elif mtype == Gio.DBusMessageType.METHOD_ERROR:
                        self.err_returns += 1
            except Exception:
                pass
            return msg

        conn.add_filter(_filter)
        params = GLib.Variant(
            "(osssa{sv})",
            (self.handle, "org.example.PortalImplTest", self.parent,
             "Title", self.options))
        loop = GLib.MainLoop()

        def _on_reply(c, res, _data):
            try:
                value = c.call_finish(res).unpack()
                with self.lock:
                    self.replies.append(value)
            except Exception as exc:  # GLib.Error etc.
                with self.lock:
                    self.errors.append(str(exc))
            GLib.timeout_add(self.grace_ms, loop.quit)

        conn.call(BUS_NAME, OBJ, IMPL_IFACE, self.method, params,
                  GLib.VariantType("(ua{sv})"), Gio.DBusCallFlags.NONE,
                  60000, None, _on_reply, None)
        loop.run()


class Session:
    def __init__(self, address, driver_path, label):
        self.address = address
        self.driver = Driver(driver_path)
        self.label = label
        self.calls = []
        self._sync_conn = None
        self._counter = 0

    def new_conn(self):
        return Gio.DBusConnection.new_for_address_sync(
            self.address,
            Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
            | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
            None, None)

    def sync_conn(self):
        if self._sync_conn is None:
            self._sync_conn = self.new_conn()
        return self._sync_conn

    def call_sync(self, dest, path, iface, method, params, rtype,
                  timeout=10000):
        return self.sync_conn().call_sync(
            dest, path, iface, method, params, rtype,
            Gio.DBusCallFlags.NONE, timeout, None)

    def handle(self, tag):
        self._counter += 1
        return (f"/org/freedesktop/portal/desktop/request/portalimpl/"
                f"{tag}{self._counter}")

    def start(self, method, tag, options=None, parent="", grace_ms=400,
              handle=None):
        call = ImplCall(self, method, handle or self.handle(tag),
                        options, parent, grace_ms)
        self.calls.append(call)
        call.start()
        return call

    def name_owned(self, name):
        try:
            reply = self.call_sync(
                "org.freedesktop.DBus", "/org/freedesktop/DBus",
                "org.freedesktop.DBus", "NameHasOwner",
                GLib.Variant("(s)", (name,)), GLib.VariantType("(b)"),
                timeout=5000)
            return bool(reply.get_child_value(0).get_boolean())
        except Exception:
            return False

    def wait_name_gone(self, name, timeout=10):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if not self.name_owned(name):
                return True
            time.sleep(0.1)
        return False

    def object_exists(self, path):
        try:
            self.call_sync(BUS_NAME, path,
                           "org.freedesktop.DBus.Introspectable",
                           "Introspect", None, GLib.VariantType("(s)"),
                           timeout=5000)
            return True
        except Exception:
            return False

    def close_handle(self, handle):
        try:
            self.call_sync(BUS_NAME, handle, REQ_IFACE, "Close", None,
                           GLib.VariantType("()"), timeout=8000)
            return True
        except Exception:
            return False

    def cleanup_pending(self):
        for call in reversed(self.calls):
            if call.is_alive() and call.reply_count() == 0:
                self.close_handle(call.handle)
                call.join(4)
        for call in self.calls:
            if call.is_alive():
                call.join(2)


def folder_opt(path):
    return GLib.Variant("ay", (path + "\x00").encode())


def uri_of(path):
    return "file://" + path


def record_error(tag, exc):
    kv(f"{tag}Error", str(exc).replace("\n", " ")[:300])


def helper_pids(helper_path):
    if not helper_path:
        return []
    pids = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            with open(f"/proc/{entry}/cmdline", "rb") as fh:
                parts = fh.read().split(b"\0")
            if any(os.fsdecode(part) == helper_path for part in parts):
                pids.append(int(entry))
        except OSError:
            pass
    return pids


def helper_cmdline(pid):
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as fh:
            parts = fh.read().split(b"\0")
        return [os.fsdecode(part) for part in parts if part]
    except OSError:
        return []


def wait_no_helper(helper_path, timeout=3.0):
    if not helper_path:
        return True
    deadline = time.time() + timeout
    while time.time() < deadline:
        if not helper_pids(helper_path):
            return True
        time.sleep(0.05)
    return not helper_pids(helper_path)


def pid_alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def wait_pid_gone(pid, timeout=3.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if not pid_alive(pid):
            return True
        time.sleep(0.05)
    return not pid_alive(pid)


def run_cases(session, monitor):
    fixture = FIXTURE
    hello = os.path.join(fixture, "hello.txt")
    second = os.path.join(fixture, "second.txt")
    subdir = os.path.join(fixture, "subdir")

    # ---- OpenFile single -------------------------------------
    try:
        c = session.start("OpenFile", "p1",
                          {"current_folder": folder_opt(fixture)})
        session.driver.wait_presented()
        session.driver.select([hello])
        c.join(15)
        kv("p1Code", c.code())
        kv("p1Uris", _join(c.uris()))
        kv("p1ReplyCount", c.reply_count())
        kv("p1Returns", c.returns)
        kv("p1ErrReturns", c.err_returns)
        kv("p1Created", monitor.created_for(c.handle))
        kv("p1Error", ";".join(c.errors))
        kv("p8HappyCount", c.reply_count())
        kv("p8HappyReturns", c.returns)
    except Exception as exc:
        record_error("p1", exc)
    finally:
        session.cleanup_pending()

    # ---- multiple, selection order ---------------------------
    try:
        c = session.start("OpenFile", "p2", {
            "multiple": GLib.Variant("b", True),
            "current_folder": folder_opt(fixture)})
        session.driver.wait_presented()
        session.driver.select([second, hello])
        c.join(15)
        kv("p2Code", c.code())
        kv("p2Uris", _join(c.uris()))
        kv("p2ReplyCount", c.reply_count())
    except Exception as exc:
        record_error("p2", exc)
    finally:
        session.cleanup_pending()

    # ---- directory mode --------------------------------------
    try:
        c = session.start("OpenFile", "p3", {
            "directory": GLib.Variant("b", True),
            "current_folder": folder_opt(fixture)})
        session.driver.wait_presented()
        session.driver.select([subdir])
        c.join(15)
        kv("p3FolderCode", c.code())
        kv("p3FolderUris", _join(c.uris()))

        # A file selection through finish reaches the C++ validator,
        # which rejects non-directories for directory requests (2).
        c2 = session.start("OpenFile", "p3f", {
            "directory": GLib.Variant("b", True),
            "current_folder": folder_opt(fixture)})
        session.driver.wait_presented()
        session.driver.select([hello])
        c2.join(15)
        kv("p3FileCode", c2.code())
        kv("p3FileUris", _join(c2.uris()))
    except Exception as exc:
        record_error("p3", exc)
    finally:
        session.cleanup_pending()

    # ---- SaveFile, no create ---------------------------------
    try:
        target = os.path.join(fixture, "saved-new.txt")
        c = session.start("SaveFile", "p4", {
            "current_folder": folder_opt(fixture),
            "current_name": GLib.Variant("s", "saved-new.txt")})
        session.driver.wait_presented()
        session.driver.select([target])
        c.join(15)
        kv("p4Code", c.code())
        kv("p4Uris", _join(c.uris()))
        kv("p4ExistsAfter", os.path.exists(target))
    except Exception as exc:
        record_error("p4", exc)
    finally:
        session.cleanup_pending()

    # ---- SaveFiles collision-safe ----------------------------
    try:
        folder = os.path.join(fixture, "savefiles")
        c = session.start("SaveFiles", "p5", {
            "files": GLib.Variant("aay", [b"a\x00", b"b\x00", b"a\x00"])})
        session.driver.wait_presented()
        session.driver.select([folder])
        c.join(15)
        kv("p5Code", c.code())
        decoded = [urllib.parse.unquote_to_bytes(u).decode("utf-8", "surrogateescape")
                   for u in c.uris()]
        kv("p5Basenames", _join(os.path.basename(p) for p in decoded))
        kv("p5Uris", _join(c.uris()))
        with open(os.path.join(folder, "a"), "rb") as fh:
            kv("p5ExistingUnchanged", fh.read() == b"orig\n")
    except Exception as exc:
        record_error("p5", exc)
    finally:
        session.cleanup_pending()

    # ---- typed filters / current_filter / choices ------------
    try:
        c = session.start("OpenFile", "p6", {
            "current_folder": folder_opt(fixture),
            "filters": GLib.Variant("a(sa(us))", [
                ("Text", [(0, "*.txt")]), ("Images", [(1, "image/*")])]),
            "current_filter": GLib.Variant("(sa(us))",
                                            ("Images", [(1, "image/*")])),
            "choices": GLib.Variant("a(ssa(ss)s)", [
                ("encoding", "Encoding",
                 [("utf8", "Unicode"), ("latin", "Western")], "latin"),
                ("confirm", "Confirm overwrite",
                 [("yes", "Yes"), ("no", "No")], "no")]),
        })
        st = session.driver.wait_presented()
        kv("p6StateFilters", _join(st.get("filters") or []))
        kv("p6StateFilterIndex", st.get("filterIndex"))
        kv("p6StateChoices", _join(st.get("choices") or []))
        # The reply round-trip uses the preselected index (1 = Images,
        # from the current_filter option); whether the *window* state
        # presents that preselection is asserted separately above from
        # testState (p6State*), so a window-side drop stays visible.
        sel = session.driver.select(
            [hello], choices={"encoding": "utf8"}, filter_index=1)
        kv("p6SelectOk", sel.get("ok"))
        c.join(15)
        kv("p6Code", c.code())
        results = c.results()
        choices = results.get("choices") or []
        kv("p6Choices", _join(f"{a}={b}" for a, b in choices))
        cur = results.get("current_filter")
        if isinstance(cur, (list, tuple)) and cur:
            kv("p6CurrentFilterName", cur[0])
            pats = cur[1] if len(cur) > 1 else []
            kv("p6CurrentFilterPatterns",
               _join(f"{t}:{p}" for t, p in pats))
        else:
            kv("p6CurrentFilterName", "")
            kv("p6CurrentFilterPatterns", "")
    except Exception as exc:
        record_error("p6", exc)
    finally:
        session.cleanup_pending()

    # ---- raw-byte URI encoding -------------------------------
    try:
        nl_bytes = os.path.join(os.fsencode(fixture), b"line\nname.txt")
        nl_path = os.fsdecode(nl_bytes)
        c = session.start("OpenFile", "p7n", {})
        session.driver.wait_presented()
        session.driver.select([nl_path])
        c.join(15)
        kv("p7NewlineCode", c.code())
        kv("p7NewlineUri", _join(c.uris()))
        uri = c.uris()[0] if c.uris() else ""
        decoded = (urllib.parse.unquote_to_bytes(uri[len("file://"):] or "")
                   if uri.startswith("file://") else b"")
        kv("p7NewlineRoundtrip", decoded == nl_bytes)
    except Exception as exc:
        record_error("p7n", exc)
    finally:
        session.cleanup_pending()

    try:
        raw_bytes = os.path.join(os.fsencode(fixture), b"raw\xff\nname.txt")
        key = base64.urlsafe_b64encode(raw_bytes).rstrip(b"=").decode()
        expected_uri = ("file://" + os.fsdecode(os.path.join(
            os.fsencode(fixture), b"raw%FF%0Aname.txt")))
        detail = ""
        got_uri = ""
        # Attempt 1: lossy display path (surrogateescape, as a listing
        # would show it) plus the pathKey carrying the true bytes.
        c = session.start("OpenFile", "p7c", {})
        session.driver.wait_presented()
        session.driver.select([os.fsdecode(raw_bytes)], path_keys=[key])
        c.join(15)
        got_uri = c.uris()[0] if c.uris() else ""
        detail = (f"attempt1(fsdecode+pathKey) code={c.code()} "
                  f"uris={_join(c.uris())}")
        if got_uri != expected_uri:
            # Attempt 2: clean placeholder path; only pathKey carries
            # the raw bytes, so a correct reply proves key handling.
            c2 = session.start("OpenFile", "p7d", {})
            session.driver.wait_presented()
            session.driver.select([hello], path_keys=[key])
            c2.join(15)
            got_uri = c2.uris()[0] if c2.uris() else ""
            detail += (f" attempt2(placeholder+pathKey) code={c2.code()} "
                       f"uris={_join(c2.uris())}")
        kv("p7CombinedUri", got_uri)
        kv("p7CombinedExpected", expected_uri)
        kv("p7CombinedDetail", detail)
    except Exception as exc:
        record_error("p7c", exc)
    finally:
        session.cleanup_pending()

    # ---- close-during-present: Close active -------------
    try:
        c = session.start("OpenFile", "p9a", {})
        session.driver.wait_presented()
        session.close_handle(c.handle)
        c.join(15)
        kv("p9ActiveCode", c.code())
        kv("p9ActiveReplyCount", c.reply_count())
        kv("p9ActiveReturns", c.returns)
        kv("p8ClosePresentCount", c.reply_count())
        kv("p9ActiveCreated", monitor.created_for(c.handle))
        kv("p9ActiveShownAfter",
           not session.driver.wait_not_presented())
    except Exception as exc:
        record_error("p9", exc)
    finally:
        session.cleanup_pending()

    # ---- stale select after Close --------------------------
    try:
        c = session.start("OpenFile", "p12a", {}, grace_ms=1500)
        session.driver.wait_presented()
        session.close_handle(c.handle)
        c.wait_reply(10)
        stale = session.driver.select([hello])
        kv("p12CloseCode", c.code())
        kv("p12StaleAfterCloseOk", stale.get("ok"))
        c.join(15)
        kv("p12AfterCloseReplyCount", c.reply_count())
        kv("p12AfterCloseReturns", c.returns)
        kv("p8AfterCloseCount", c.reply_count())
        kv("p12AfterCloseShown",
           not session.driver.wait_not_presented())
    except Exception as exc:
        record_error("p12a", exc)
    finally:
        session.cleanup_pending()

    # ---- stale select after result --------------------
    try:
        c = session.start("OpenFile", "p12b", {}, grace_ms=1500)
        session.driver.wait_presented()
        session.driver.select([hello])
        c.wait_reply(10)
        stale = session.driver.select([hello])
        kv("p12ResultCode", c.code())
        kv("p12StaleAfterResultOk", stale.get("ok"))
        c.join(15)
        kv("p12AfterResultReplyCount", c.reply_count())
        kv("p12AfterResultReturns", c.returns)
        kv("p8AfterResultCount", c.reply_count())
    except Exception as exc:
        record_error("p12b", exc)
    finally:
        session.cleanup_pending()

    # ---- Close queued ---------------------------------------
    try:
        active = session.start("OpenFile", "p9b1", {})
        session.driver.wait_presented()
        queued = session.start("OpenFile", "p9b2", {})
        st = session.driver.wait_queue(1)
        kv("p9QueuedQueueSizeSeen", st.get("queueSize"))
        session.close_handle(queued.handle)
        queued.join(15)
        st = session.driver.state()
        kv("p9QueuedCode", queued.code())
        kv("p9QueuedStillPresented", st.get("presented"))
        kv("p9QueuedQueueSizeAfter", st.get("queueSize"))
        session.driver.select([hello])
        active.join(15)
        kv("p9QueuedActiveCode", active.code())
    except Exception as exc:
        record_error("p9b", exc)
    finally:
        session.cleanup_pending()

    # ---- overflow (1 active + 31 queued, 33rd rejected) -----
    try:
        admitted = []
        all_created = True
        for _ in range(32):
            c = session.start("OpenFile", "p10", {})
            admitted.append(c)
            if not monitor.wait_created(c.handle, 1, timeout=15):
                all_created = False
        st = session.driver.wait_queue(31)
        kv("p10AdmittedCreated", all_created)
        kv("p10QueueSize", st.get("queueSize"))
        rejected_handle = session.handle("p10x")
        t0 = time.time()
        rejected = session.start("OpenFile", "p10x", {},
                                 handle=rejected_handle)
        rejected.join(8)
        elapsed_ms = int((time.time() - t0) * 1000)
        kv("p10RejectedCode", rejected.code())
        kv("p10RejectedElapsedMs", elapsed_ms)
        kv("p10RejectedCreated", monitor.created_for(rejected_handle))
        kv("p10RejectedObjectExists",
           session.object_exists(rejected_handle))
        kv("p10RejectedReplyCount", rejected.reply_count())
        # Cleanup: close each admitted handle in order; every one
        # must settle exactly once with response 2.
        for c in admitted:
            session.close_handle(c.handle)
            c.join(6)
        kv("p10CleanupAll2",
           all(c.code() == 2 for c in admitted))
        kv("p10CleanupCounts1",
           all(c.reply_count() == 1 for c in admitted))
        kv("p10CreatedTotal",
           sum(monitor.created_for(c.handle) for c in admitted))
    except Exception as exc:
        record_error("p10", exc)
    finally:
        session.cleanup_pending()

    # ---- duplicate handle -----------------------------------
    try:
        dup = session.handle("p11")
        first = session.start("OpenFile", "p11", {}, handle=dup)
        session.driver.wait_presented()
        monitor.wait_created(dup, 1, timeout=10)
        second = session.start("OpenFile", "p11", {}, handle=dup)
        second.join(8)
        kv("p11SecondCode", second.code())
        kv("p11SecondReplyCount", second.reply_count())
        kv("p11CreatedTotal", monitor.created_for(dup))
        st = session.driver.state()
        kv("p11FirstStillPresented", st.get("presented"))
        kv("p11FirstQueueSize", st.get("queueSize"))
        session.driver.select([hello])
        first.join(15)
        kv("p11FirstCode", first.code())
        kv("p11FirstReplyCount", first.reply_count())
    except Exception as exc:
        record_error("p11", exc)
    finally:
        session.cleanup_pending()

    # ---- invalid parent_window is not fatal ------------------
    try:
        c = session.start("OpenFile", "p13", {}, parent="wayland:999999")
        session.driver.wait_presented()
        session.driver.select([hello])
        c.join(15)
        kv("p13Code", c.code())
        kv("p13Uris", _join(c.uris()))
    except Exception as exc:
        record_error("p13", exc)
    finally:
        session.cleanup_pending()

    # ---- FileChooser Busy property and busy helper ----------
    def busy_property():
        reply = session.call_sync(
            BUS_NAME, OBJ, "org.freedesktop.DBus.Properties", "Get",
            GLib.Variant("(ss)", (IMPL_IFACE, "Busy")),
            GLib.VariantType("(v)"), timeout=5000)
        return reply.get_child_value(0).get_variant().get_boolean()

    def busy_helper():
        lib = os.path.join(os.environ.get("VIBRANIUM", ""), "src", "commands", "vb-lib-core")
        return subprocess.run(
            ["bash", "-c", 'source "$1"; vb::file_picker_busy', "x", lib],
            capture_output=True, text=True, timeout=10)

    try:
        c = session.start("OpenFile", "p17", {})
        session.driver.wait_presented()
        kv("p17Busy", busy_property())
        busy = busy_helper()
        kv("p17BusyOut", busy.stdout.strip())
        kv("p17BusyRc", busy.returncode)
        session.driver.select([hello])
        c.join(15)
        kv("p17Code", c.code())
        kv("p17Idle", busy_property())
        idle = busy_helper()
        kv("p17IdleOut", idle.stdout.strip())
        kv("p17IdleRc", idle.returncode)
    except Exception as exc:
        record_error("p17", exc)
    finally:
        session.cleanup_pending()

    # ---- idle portal starts no helper and no window ----------
    helper_path = os.environ.get("VB_PICKER_HELPER_PATH", "")
    try:
        idle_no_helper = wait_no_helper(helper_path, 3.0)
        st = session.driver.state()
        kv("p20IdleNoHelper", idle_no_helper and not helper_pids(helper_path))
        kv("p20IdleNoWindow", not bool(st.get("presented")))
    except Exception as exc:
        record_error("p20", exc)

    # ---- FUSE stall, Close completes and helper group dies ---
    stall_dir = os.environ.get("VB_PICKER_STALL_DIR", "")
    if stall_dir and helper_path:
        try:
            c = session.start("OpenFile", "p22",
                              {"current_folder": folder_opt(stall_dir)})
            session.driver.wait_presented()
            started = False
            deadline = time.time() + 3.0
            while time.time() < deadline:
                if helper_pids(helper_path):
                    started = True
                    break
                time.sleep(0.05)
            kv("p22HelperStarted", started)
            if started:
                pids = helper_pids(helper_path)
                cmd = helper_cmdline(pids[0]) if pids else []
                kv("p22HelperPath", cmd[0] if cmd else "")
            t0 = time.time()
            session.close_handle(c.handle)
            c.wait_reply(5)
            elapsed_ms = int((time.time() - t0) * 1000)
            kv("p22CloseElapsedMs", elapsed_ms)
            kv("p22CloseFast", elapsed_ms < 1000)
            kv("p22ReplyCount", c.reply_count())
            kv("p22HelperGone", wait_no_helper(helper_path, 3.0))
        except Exception as exc:
            record_error("p22", exc)
        finally:
            session.cleanup_pending()

    # ---- fake helper ignores stdin; group is killed after 2 s -
    pidfile = os.environ.get("VB_PICKER_FAKE_HELPER_PIDFILE", "")
    if helper_path and pidfile:
        real_copy = helper_path + ".real"
        try:
            wait_no_helper(helper_path, 3.0)
            shutil.copyfile(helper_path, real_copy)
            script = ("#!/bin/sh\n"
                      "read -r _ _ _ _ pgid _ < /proc/$$/stat\n"
                      f"echo \"$$ $pgid\" > {shlex.quote(pidfile)}\n"
                      "exec sleep 60\n")
            with open(helper_path, "w") as fh:
                fh.write(script)
            os.chmod(helper_path, 0o755)
            try:
                os.unlink(pidfile)
            except OSError:
                pass
            c = session.start("OpenFile", "p21", {})
            session.driver.wait_presented()
            started = False
            deadline = time.time() + 3.0
            while time.time() < deadline:
                if os.path.exists(pidfile):
                    started = True
                    break
                time.sleep(0.05)
            kv("p21HelperStarted", started)
            pid = 0
            if started:
                with open(pidfile) as fh:
                    parts = fh.read().split()
                if parts:
                    pid = int(parts[0])
            t0 = time.time()
            session.close_handle(c.handle)
            c.wait_reply(5)
            elapsed_ms = int((time.time() - t0) * 1000)
            kv("p21CloseElapsedMs", elapsed_ms)
            kv("p21CloseFast", elapsed_ms < 1000)
            kv("p21ReplyCount", c.reply_count())
            kv("p21HelperGone", wait_pid_gone(pid, 3.0) if pid > 0 else False)
        except Exception as exc:
            record_error("p21", exc)
        finally:
            session.cleanup_pending()
            try:
                if os.path.exists(real_copy):
                    shutil.copyfile(real_copy, helper_path)
                    os.chmod(helper_path, 0o755)
                    os.unlink(real_copy)
            except OSError:
                pass

    # ---- portal halves -----------------------------------
    try:
        # Every case above ran direct-to-impl with no frontend: the
        # frontend bus name must be unowned on this private bus.
        kv("p1819NoFrontend",
           not session.name_owned("org.freedesktop.portal.Desktop"))
        kv("p1819FrontendResponses", monitor.frontend_responses)
    except Exception as exc:
        record_error("p1819", exc)


def pid_dead(pid):
    try:
        with open(f"/proc/{pid}/stat") as fh:
            stat = fh.read()
    except OSError:
        return True
    state = stat.rsplit(") ", 1)[-1].split(" ", 1)[0]
    return state == "Z"


def run_p16(fixture):
    """on a dedicated bus whose daemon env carries a small
    VB_FILE_PICKER_PORTAL_IDLE_MS (the impl reads it at construction,
    i.e. at activation, on the bus daemon's environment)."""
    runtime = os.environ.get("XDG_RUNTIME_DIR") or "/tmp"
    driver_path = os.path.join(runtime, "p16-driver.sock")
    state_dir = os.path.join(runtime, "p16-state")
    os.makedirs(state_dir, exist_ok=True)
    env = dict(os.environ)
    env.pop("DBUS_SESSION_BUS_ADDRESS", None)
    env.update({
        "VB_FILE_PICKER_PORTAL_IDLE_MS": "800",
        "VB_PICKER_TEST_DRIVER": driver_path,
        "VB_PICKER_PRESENTATION": "window",
        "QT_QPA_PLATFORM": "offscreen",
        "VIBRANIUM_STATE": state_dir,
    })
    try:
        out = subprocess.run(
            ["dbus-daemon", "--session", "--fork",
             "--print-address=1", "--print-pid=1"],
            env=env, capture_output=True, text=True, timeout=15)
        lines = [ln.strip() for ln in out.stdout.splitlines() if ln.strip()]
        if out.returncode != 0 or len(lines) < 2:
            kv("p16Exited", f"bus-start-failed rc={out.returncode} "
                            f"{out.stderr.strip()[:200]}")
            kv("p16ReactivatedPresented", False)
            kv("p16SecondCode", "")
            kv("p16BusCleaned", False)
            return
        address, bus_pid = lines[0], int(lines[1])
    except Exception as exc:
        kv("p16Exited", f"bus-start-exception {exc}")
        kv("p16ReactivatedPresented", False)
        kv("p16SecondCode", "")
        kv("p16BusCleaned", False)
        return

    session = Session(address, driver_path, "p16")
    hello = os.path.join(fixture, "hello.txt")
    try:
        c1 = session.start("OpenFile", "p16a", {})
        session.driver.wait_presented()
        session.driver.select([hello])
        c1.join(15)
        kv("p16FirstCode", c1.code())
        kv("p16Exited", session.wait_name_gone(BUS_NAME, timeout=6))
        c2 = session.start("OpenFile", "p16b", {})
        st = session.driver.wait_presented()
        kv("p16ReactivatedPresented", bool(st.get("presented")))
        session.driver.select([hello])
        c2.join(15)
        kv("p16SecondCode", c2.code())
        # Drain again so the bus can die with no live impl child.
        session.wait_name_gone(BUS_NAME, timeout=6)
    except Exception as exc:
        record_error("p16", exc)
    finally:
        session.cleanup_pending()
        # Kill the impl child explicitly before its bus: killing only
        # the bus would orphan it (it does not die with the bus).
        impl_cleaned = True
        try:
            reply = session.call_sync(
                "org.freedesktop.DBus", "/org/freedesktop/DBus",
                "org.freedesktop.DBus", "GetNameOwner",
                GLib.Variant("(s)", (BUS_NAME,)), GLib.VariantType("(s)"),
                timeout=5000)
            owner = reply.get_child_value(0).get_string()
            reply = session.call_sync(
                "org.freedesktop.DBus", "/org/freedesktop/DBus",
                "org.freedesktop.DBus", "GetConnectionUnixProcessID",
                GLib.Variant("(s)", (owner,)), GLib.VariantType("(u)"),
                timeout=5000)
            impl_pid = reply.get_child_value(0).get_uint32()
            os.kill(impl_pid, 15)
            deadline = time.time() + 4
            while time.time() < deadline and not pid_dead(impl_pid):
                time.sleep(0.05)
            if not pid_dead(impl_pid):
                os.kill(impl_pid, 9)
                time.sleep(0.3)
            impl_cleaned = pid_dead(impl_pid)
        except Exception:
            impl_cleaned = not session.name_owned(BUS_NAME)
        kv("p16ImplCleaned", impl_cleaned)
        try:
            os.kill(bus_pid, 15)
        except OSError:
            pass
        deadline = time.time() + 8
        dead = False
        while time.time() < deadline:
            if pid_dead(bus_pid):
                dead = True
                break
            time.sleep(0.1)
        if not dead:
            try:
                os.kill(bus_pid, 9)
            except OSError:
                pass
            time.sleep(0.3)
            dead = pid_dead(bus_pid)
        kv("p16BusCleaned", dead)


def main():
    session = Session(MAIN_ADDR, MAIN_DRIVER, "main")
    monitor = Monitor(session)
    monitor.start()
    time.sleep(0.3)  # let the monitor subscription land
    try:
        run_cases(session, monitor)
    except Exception as exc:
        record_error("main", exc)
    finally:
        session.cleanup_pending()
        monitor.stop()
    run_p16(FIXTURE)
    print("##DONE##", flush=True)


main()
