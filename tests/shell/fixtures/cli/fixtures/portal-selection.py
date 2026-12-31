#!/usr/bin/env python3
"""Backend-selection probe for cli/portal-selection.

Drives the real /usr/lib/xdg-desktop-portal frontend (started manually
here, --verbose for its XDP selection log, restarted between phases so
it re-reads portals.conf and re-creates its backend proxies - the
frontend resolves its backends at startup, as the migration's restart
of the frontend also assumes) on the suite's private bus:

  Phase A  frontend up on the pre-enable conf (FileChooser=gtk);
           Settings/OpenURI selection lines are extracted from its log.
  enable   `vb::portal_backend_enable` from src/commands/vb-lib-core plus `status`.
  Phase B  frontend restarted on the enabled conf; a frontend OpenFile
           must reach org.freedesktop.impl.portal.desktop.vibranium
           (name owner poll + impl Request Created delta), completed by
           the VB_PICKER_TEST_DRIVER socket `select` of one file
           (single path only - see the portal-impl suite for the
           multi-path driver limitation). Settings/OpenURI selection
           lines must be identical to Phase A. The vibranium impl is
           then killed explicitly (owner pid on this bus) so that its
           absence in Phase C is meaningful and not idle-timer luck.
  disable  `vb::portal_backend_disable` plus `status`; the conf sha256
           is recorded for the bash suite to compare byte-for-byte
           against its pre-enable sha256.
  Phase C  a python stub owning
           org.freedesktop.impl.portal.desktop.gtk (FileChooser only:
           registers the Request object, emits Created, replies
           (0, {uris:[canned]})) is registered *before* the frontend
           is restarted on the restored conf; a frontend OpenFile must
           reach the stub, and the vibranium impl name must stay
           unowned.

Emits ##KV## key=value lines plus ##DONE##; the bash suite asserts
them and diffs the selection-line files (selection-a/b/c.txt under
VB_PORTAL_SELECTION_ROOT).
"""

import hashlib
import json
import os
import re
import socket
import subprocess
import threading
import time

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

ROOT = os.environ["VB_PORTAL_SELECTION_ROOT"]
CONF = os.environ["VB_PORTAL_SELECTION_CONF"]
FRONTEND_BIN = os.environ.get(
    "VB_PORTAL_SELECTION_FRONTEND", "/usr/lib/xdg-desktop-portal")
FIXTURE = os.environ["VB_PICKER_FIXTURE"]
DRIVER_PATH = os.environ["VB_PICKER_TEST_DRIVER"]
MAIN_ADDR = os.environ["DBUS_SESSION_BUS_ADDRESS"]
STATE_DIR = os.environ.get("VIBRANIUM_STATE", "")
STATE_FILE = os.path.join(STATE_DIR, "portal-backend.json") if STATE_DIR else ""

IMPL_NAME = "org.freedesktop.impl.portal.desktop.vibranium"
GTK_NAME = "org.freedesktop.impl.portal.desktop.gtk"
FRONTEND_NAME = "org.freedesktop.portal.Desktop"
IMPL_IFACE = "org.freedesktop.impl.portal.FileChooser"
REQ_IFACE = "org.freedesktop.impl.portal.Request"
FRONTEND_OBJ = "/org/freedesktop/portal/desktop"

_repo = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))))
TOOL_LIB = os.path.join(_repo, "src", "commands", "vb-lib-core")
TOOL_SH = r'''
: "${VIBRANIUM_RUNTIME:=${XDG_RUNTIME_DIR:-/tmp}/vibranium}"
: "${VIBRANIUM_STATE:=${XDG_STATE_HOME:-${HOME:-}/.local/state}/vibranium}"
: "${USER:=${LOGNAME:-vibranium}}"
: "${VIBRANIUM:=${XDG_DATA_HOME:-${HOME:-}/.local/share}/vibranium}"
source "${1%/*}/vb-lib-cli"
source "$1"
set -euo pipefail
case "$2" in
  enable)
    vb::portal_backend_enable || exit 1
    ;;
  disable)
    vb::portal_backend_disable || exit 1
    ;;
  status)
    status=0
    if vb::portal_backend_status; then enabled=yes; else enabled=no; status=1; fi
    printf 'conf: %s\n' "$VB_PORTAL_BACKEND_CONF"
    printf 'enabled: %s\n' "$enabled"
    printf 'line: %s\n' "$VB_PORTAL_BACKEND_LINE"
    exit "$status"
    ;;
  *) exit 2 ;;
esac
'''

FILECHOOSER_LINE_PRE = "org.freedesktop.impl.portal.FileChooser=gtk"
FILECHOOSER_LINE_ENABLED = \
    "org.freedesktop.impl.portal.FileChooser=vibranium;gtk"
UNRELATED_LINE = "org.freedesktop.impl.portal.ScreenCast=gtk"

SEL_RE = re.compile(
    r"^XDP: (?:"
    r"Using \S+\.portal for org\.freedesktop\.impl\.portal\."
    r"(?:Settings|OpenURI)\b|"
    r"Preferred portals for interface "
    r"'org\.freedesktop\.impl\.portal\.(?:Settings|OpenURI)':|"
    r"Found '.*' in configuration for org\.freedesktop\.impl\.portal\."
    r"(?:Settings|OpenURI)\b)")


def kv(key, value):
    text = "" if value is None else str(value)
    text = text.replace("\n", " ")[:600]
    print(f"##KV## {key}={text}", flush=True)


def _join(values):
    return ",".join(str(v) for v in values)


def record_error(tag, exc):
    kv(f"{tag}Error", str(exc).replace("\n", " ")[:300])


# ------------------------------------------------------------------ driver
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

    def wait_presented(self, timeout=25):
        deadline = time.time() + timeout
        last = {}
        while time.time() < deadline:
            try:
                last = self.state()
                if last.get("presented"):
                    return last
            except Exception as exc:
                last = {"error": str(exc)}
            time.sleep(0.08)
        return last

    def select(self, paths):
        return self.cmd({"cmd": "select", "paths": paths,
                         "filterIndex": -1})


# ------------------------------------------------------------------- utils
def pid_dead(pid):
    try:
        with open(f"/proc/{pid}/stat") as fh:
            stat = fh.read()
    except OSError:
        return True
    state = stat.rsplit(") ", 1)[-1].split(" ", 1)[0]
    return state == "Z"


def sha256_file(path):
    try:
        with open(path, "rb") as fh:
            return hashlib.sha256(fh.read()).hexdigest()
    except OSError:
        return ""


def conf_lines():
    try:
        with open(CONF, "r", encoding="utf-8", errors="surrogateescape") as fh:
            return fh.read().splitlines()
    except OSError:
        return []


def conf_line(prefix):
    for line in conf_lines():
        if line.startswith(prefix):
            return line
    return ""


def run_tool(*args):
    env = dict(os.environ)
    tool_dir = os.path.dirname(TOOL_LIB)
    if tool_dir:
        env["PATH"] = tool_dir + os.pathsep + env.get("PATH", "")
    try:
        proc = subprocess.run(["bash", "-c", TOOL_SH, "portal-backend-probe",
                               TOOL_LIB, *args], capture_output=True,
                              text=True, timeout=30, env=env)
        out = (proc.stdout + proc.stderr).strip().replace("\n", " ")
        return proc.returncode, proc.stdout, out
    except Exception as exc:  # tool missing / timeout
        return -1, "", str(exc).replace("\n", " ")


def parse_status(stdout):
    fields = {}
    for line in stdout.splitlines():
        if ": " in line:
            key, value = line.split(": ", 1)
            fields[key.strip()] = value.strip()
    return fields


def selection_lines(log_text):
    lines = []
    for line in log_text.splitlines():
        if SEL_RE.match(line):
            lines.append(line.strip())
    return lines


def write_selection(label, lines):
    path = os.path.join(ROOT, f"selection-{label}.txt")
    content = ("\n".join(lines) + "\n") if lines else ""
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(content)
    return hashlib.sha256(content.encode()).hexdigest()


def selection_counts(lines):
    settings = sum(1 for ln in lines if "impl.portal.Settings" in ln)
    openuri = sum(1 for ln in lines if "impl.portal.OpenURI" in ln)
    return settings, openuri


# ------------------------------------------------------------------- session
class Session:
    def __init__(self, address):
        self.address = address
        self._sync_conn = None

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

    def wait_name_owned(self, name, timeout=15):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.name_owned(name):
                return True
            time.sleep(0.08)
        return False

    def wait_name_gone(self, name, timeout=10):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if not self.name_owned(name):
                return True
            time.sleep(0.08)
        return False

    def owner_pid(self, name):
        try:
            reply = self.call_sync(
                "org.freedesktop.DBus", "/org/freedesktop/DBus",
                "org.freedesktop.DBus", "GetNameOwner",
                GLib.Variant("(s)", (name,)), GLib.VariantType("(s)"),
                timeout=5000)
            owner = reply.get_child_value(0).get_string()
            reply = self.call_sync(
                "org.freedesktop.DBus", "/org/freedesktop/DBus",
                "org.freedesktop.DBus", "GetConnectionUnixProcessID",
                GLib.Variant("(s)", (owner,)), GLib.VariantType("(u)"),
                timeout=5000)
            return reply.get_child_value(0).get_uint32()
        except Exception:
            return None

    def kill_name_owner(self, name):
        pid = self.owner_pid(name)
        if pid is None:
            return True
        try:
            os.kill(pid, 15)
        except OSError:
            pass
        deadline = time.time() + 5
        while time.time() < deadline and not pid_dead(pid):
            time.sleep(0.05)
        if not pid_dead(pid):
            try:
                os.kill(pid, 9)
            except OSError:
                pass
            time.sleep(0.3)
        return pid_dead(pid)


# ------------------------------------------------------------------ monitor
class CreatedMonitor(threading.Thread):
    """Counts org.freedesktop.impl.portal.Request Created signals
    emitted by the vibranium impl (any handle path)."""

    def __init__(self, session):
        super().__init__(daemon=True)
        self.session = session
        self.created = []
        self.lock = threading.Lock()
        self.loop = None

    def run(self):
        conn = self.session.new_conn()
        conn.signal_subscribe(
            IMPL_NAME, REQ_IFACE, "Created", None, None,
            Gio.DBusSignalFlags.NONE, self._on_created)
        self.loop = GLib.MainLoop()
        self.loop.run()

    def _on_created(self, _conn, _sender, path, _iface, _signal, _params):
        with self.lock:
            self.created.append(path)

    def count(self):
        with self.lock:
            return len(self.created)

    def wait_delta_loaded(self, target, timeout=15):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.count() >= target:
                return True
            time.sleep(0.05)
        return False

    def stop(self):
        if self.loop is not None:
            self.loop.quit()


# ------------------------------------------------------------------ frontend
class Frontend:
    def __init__(self, session):
        self.session = session
        self.proc = None
        self.log_fh = None
        self.log_path = ""

    def start(self, label):
        self.stop()
        self.log_path = os.path.join(ROOT, f"frontend-{label}.log")
        self.log_fh = open(self.log_path, "wb")
        env = dict(os.environ)
        env["XDP_DEBUG"] = "1"
        self.proc = subprocess.Popen(
            [FRONTEND_BIN, "--verbose"], stdout=self.log_fh,
            stderr=subprocess.STDOUT, env=env)
        owned = self.session.wait_name_owned(FRONTEND_NAME, timeout=20)
        # Selection lines are emitted during startup, before the name
        # is acquired; wait for the acquired line so the log is stable
        # before it is read (bounded: proceed with what we have).
        deadline = time.time() + 10
        while time.time() < deadline:
            if "org.freedesktop.portal.Desktop acquired" in self.log_text():
                break
            time.sleep(0.1)
        time.sleep(0.3)
        return owned

    def log_text(self):
        try:
            if self.log_fh is not None:
                self.log_fh.flush()
        except Exception:
            pass
        try:
            with open(self.log_path, "r", encoding="utf-8",
                      errors="replace") as fh:
                return fh.read()
        except OSError:
            return ""

    def stop(self):
        if self.proc is not None:
            try:
                self.proc.terminate()
            except Exception:
                pass
            try:
                self.proc.wait(timeout=5)
            except Exception:
                try:
                    self.proc.kill()
                except Exception:
                    pass
                try:
                    self.proc.wait(timeout=5)
                except Exception:
                    pass
            self.proc = None
        if self.log_fh is not None:
            try:
                self.log_fh.close()
            except Exception:
                pass
            self.log_fh = None


# ---------------------------------------------------------------- client call
class FrontendCall(threading.Thread):
    """One org.freedesktop.portal.FileChooser.OpenFile app call:
    method reply gives the frontend handle; the terminal settlement
    is the org.freedesktop.portal.Request Response signal."""

    def __init__(self, session, token, options):
        super().__init__(daemon=True)
        self.session = session
        self.token = token
        self.options = options
        self.response = None
        self.results = None
        self.handle = None
        self.errors = []
        self.lock = threading.Lock()

    def run(self):
        conn = self.session.new_conn()
        opts = dict(self.options)
        opts["handle_token"] = GLib.Variant("s", self.token)
        params = GLib.Variant("(ssa{sv})", ("", "Pick a file", opts))
        loop = GLib.MainLoop()
        self._loop = loop

        def _on_response(_c, _sender, path, _iface, _signal, rparams):
            with self.lock:
                if self.handle is None and path.endswith(self.token):
                    self.handle = path
                if self.handle is not None and path == self.handle:
                    self.response = rparams.get_child_value(0).get_uint32()
                    self.results = rparams.get_child_value(1).unpack()
            loop.quit()

        def _on_reply(c, res, _data):
            try:
                handle_variant = c.call_finish(res)
                with self.lock:
                    self.handle = handle_variant.get_child_value(0).get_string()
            except Exception as exc:
                with self.lock:
                    self.errors.append(str(exc))
                    self.response = -1
                    self.results = {}
                loop.quit()

        conn.signal_subscribe(
            FRONTEND_NAME, "org.freedesktop.portal.Request", "Response",
            None, None, Gio.DBusSignalFlags.NONE, _on_response)
        conn.call(FRONTEND_NAME, FRONTEND_OBJ,
                  "org.freedesktop.portal.FileChooser", "OpenFile", params,
                  GLib.VariantType("(o)"), Gio.DBusCallFlags.NONE, 30000,
                  None, _on_reply, None)
        loop.run()

    def wait(self, timeout=25):
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self.lock:
                if self.response is not None:
                    return True
            time.sleep(0.03)
        return False

    def code(self):
        with self.lock:
            return self.response

    def uris(self):
        with self.lock:
            results = self.results or {}
        return results.get("uris") or []

    def error_text(self):
        with self.lock:
            return ";".join(self.errors)


# ------------------------------------------------------------------ gtk stub
def _interface_info(xml):
    # PyGObject has no DBusInterfaceInfo.new_from_xml; the node-info
    # wrapper takes a <node> document and exposes its interfaces.
    return Gio.DBusNodeInfo.new_for_xml(xml).interfaces[0]


FILECHOOSER_XML = """
<node>
<interface name="org.freedesktop.impl.portal.FileChooser">
  <method name="OpenFile">
    <arg type="o" name="handle" direction="in"/>
    <arg type="s" name="app_id" direction="in"/>
    <arg type="s" name="parent_window" direction="in"/>
    <arg type="s" name="title" direction="in"/>
    <arg type="a{sv}" name="options" direction="in"/>
    <arg type="u" name="response" direction="out"/>
    <arg type="a{sv}" name="results" direction="out"/>
  </method>
  <method name="SaveFile">
    <arg type="o" name="handle" direction="in"/>
    <arg type="s" name="app_id" direction="in"/>
    <arg type="s" name="parent_window" direction="in"/>
    <arg type="s" name="title" direction="in"/>
    <arg type="a{sv}" name="options" direction="in"/>
    <arg type="u" name="response" direction="out"/>
    <arg type="a{sv}" name="results" direction="out"/>
  </method>
  <method name="SaveFiles">
    <arg type="o" name="handle" direction="in"/>
    <arg type="s" name="app_id" direction="in"/>
    <arg type="s" name="parent_window" direction="in"/>
    <arg type="s" name="title" direction="in"/>
    <arg type="a{sv}" name="options" direction="in"/>
    <arg type="u" name="response" direction="out"/>
    <arg type="a{sv}" name="results" direction="out"/>
  </method>
  <property name="version" type="u" access="read"/>
</interface>
</node>
"""

REQUEST_XML = """
<node>
<interface name="org.freedesktop.impl.portal.Request">
  <method name="Close"/>
  <signal name="Created"/>
  <property name="version" type="u" access="read"/>
</interface>
</node>
"""


class GtkStub(threading.Thread):
    """Stub org.freedesktop.impl.portal.desktop.gtk FileChooser.

    OpenFile/SaveFile/SaveFiles: record the call, register the
    Request object at the handle the frontend passed, emit Created,
    then reply (0, {uris:[canned]}) immediately. Runs its own Gio
    connection + main loop in a daemon thread; the object is
    registered before the well-known name is owned so the frontend's
    startup proxy introspection sees it.
    """

    def __init__(self, session_address, canned_uri):
        super().__init__(daemon=True)
        self.address = session_address
        self.canned_uri = canned_uri
        self.calls = []
        self.errors = []
        self.closes = []
        self.lock = threading.Lock()
        self.ready = threading.Event()
        self.loop = None
        self._request_ids = {}

    # -- callbacks (stub loop thread)
    # PyGObject's register_object closures are called without the
    # trailing user_data argument, so these callbacks end at the
    # invocation/property argument.
    def _fc_method(self, _conn, sender, path, iface, method, params,
                   invocation):
        with self.lock:
            values = params.unpack()
            raw_handle = values[0] if values else ""
            # PyGObject unpacks an 'o' argument as a Variant, not str.
            handle = (raw_handle.get_string()
                      if isinstance(raw_handle, GLib.Variant)
                      else str(raw_handle))
            self.calls.append({
                "method": method, "handle": handle, "sender": sender,
                "path": path})
        # Register the Request object and announce it before replying,
        # so a frontend Close racing the reply finds the object.
        try:
            info = _interface_info(REQUEST_XML)
            rid = _conn.register_object(
                handle, info, self._req_method, self._req_get_prop,
                None)
            with self.lock:
                self._request_ids[handle] = rid
            _conn.emit_signal(None, handle, REQ_IFACE, "Created",
                              GLib.Variant("()", ()))
        except Exception as exc:
            with self.lock:
                self.errors.append(f"{method} handle={handle}: {exc}")
        invocation.return_value(GLib.Variant(
            "(ua{sv})", (0, {"uris": GLib.Variant("as", [self.canned_uri])})))

    def _fc_get_prop(self, _conn, _sender, _path, _iface, prop):
        if prop == "version":
            return GLib.Variant("u", 3)
        return None

    def _req_method(self, _conn, _sender, path, _iface, method,
                    _params, invocation):
        with self.lock:
            self.closes.append({"method": method, "path": path})
        invocation.return_value(GLib.Variant("()", ()))

    def _req_get_prop(self, _conn, _sender, _path, _iface, prop):
        if prop == "version":
            return GLib.Variant("u", 2)
        return None

    def run(self):
        try:
            conn = Gio.DBusConnection.new_for_address_sync(
                self.address,
                Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
                | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
                None, None)
            info = _interface_info(FILECHOOSER_XML)
            conn.register_object(FRONTEND_OBJ, info, self._fc_method,
                                 self._fc_get_prop, None)
            self.loop = GLib.MainLoop()

            def _acquired(_c, _name):
                self.ready.set()

            def _lost(_c, _name):
                self.ready.set()

            Gio.bus_own_name_on_connection(
                conn, GTK_NAME, Gio.BusNameOwnerFlags.NONE,
                _acquired, _lost)
            self.loop.run()
        except Exception as exc:
            # Surface in the fixture output instead of dying silently
            # in the thread (the bash suite shows probe errors), and
            # wake the waiter so it does not stall full timeout.
            print(f"##KV## stubError={exc}", flush=True)
            self.ready.set()

    def call_count(self):
        with self.lock:
            return len(self.calls)

    def stop(self):
        if self.loop is not None:
            self.loop.quit()


# ---------------------------------------------------------------------- main
def main():
    session = Session(MAIN_ADDR)
    monitor = CreatedMonitor(session)
    monitor.start()
    frontend = Frontend(session)
    stub = None
    driver = Driver(DRIVER_PATH)
    hello = os.path.join(FIXTURE, "hello.txt")
    canned = os.path.join(FIXTURE, "stub.txt")
    canned_uri = "file://" + canned
    picked_uri = "file://" + hello
    folder_variant = GLib.Variant("ay", (FIXTURE + "\x00").encode())

    try:
        time.sleep(0.3)  # let the monitor subscription land

        # ---- pre-enable conf snapshot (bash compares its own sha too)
        kv("confShaPre", sha256_file(CONF))
        kv("confLinePre", conf_line("org.freedesktop.impl.portal.FileChooser="))
        kv("unrelatedPre", UNRELATED_LINE in conf_lines())
        kv("statePreExists", bool(STATE_FILE and os.path.exists(STATE_FILE)))

        # ---- Phase A: frontend on the pre-enable conf
        try:
            a_owned = frontend.start("a")
            kv("aFrontendOwned", a_owned)
            a_lines = selection_lines(frontend.log_text())
            a_settings, a_openuri = selection_counts(a_lines)
            kv("aSelCount", len(a_lines))
            kv("aSelSettingsCount", a_settings)
            kv("aSelOpenURICount", a_openuri)
            kv("aSelSha", write_selection("a", a_lines))
        except Exception as exc:
            record_error("a", exc)
            kv("aFrontendOwned", False)
            kv("aSelCount", 0)
            kv("aSelSettingsCount", 0)
            kv("aSelOpenURICount", 0)
            kv("aSelSha", write_selection("a", []))
        frontend.stop()

        # ---- enable (real tool) + status
        try:
            rc, _out, _combined = run_tool("enable")
            kv("enableRc", rc)
            kv("confLineAfterEnable",
               conf_line("org.freedesktop.impl.portal.FileChooser="))
            kv("confShaAfterEnable", sha256_file(CONF))
            kv("stateAfterEnableExists",
               bool(STATE_FILE and os.path.isfile(STATE_FILE)))
            try:
                with open(STATE_FILE, "r", encoding="utf-8") as fh:
                    kv("stateAfterEnableContent", fh.read().strip())
            except OSError:
                kv("stateAfterEnableContent", "")
            kv("unrelatedAfterEnable", UNRELATED_LINE in conf_lines())
        except Exception as exc:
            record_error("enable", exc)
            kv("enableRc", -1)
        try:
            rc, out, _combined = run_tool("status")
            fields = parse_status(out)
            kv("statusEnableRc", rc)
            kv("statusEnableEnabled", fields.get("enabled", ""))
            kv("statusEnableConf", fields.get("conf", ""))
            kv("statusEnableLine", fields.get("line", ""))
        except Exception as exc:
            record_error("statusEnable", exc)

        # ---- Phase B: frontend restarted on the enabled conf
        b_created_before = monitor.count()
        try:
            b_owned = frontend.start("b")
            kv("bFrontendOwned", b_owned)
            b_lines = selection_lines(frontend.log_text())
            b_settings, b_openuri = selection_counts(b_lines)
            kv("bSelCount", len(b_lines))
            kv("bSelSettingsCount", b_settings)
            kv("bSelOpenURICount", b_openuri)
            kv("bSelSha", write_selection("b", b_lines))
            kv("bCreatedBefore", monitor.count())
            b_created_before = monitor.count()
            # Full-log FileChooser selection line (outside the
            # Settings/OpenURI extraction): recorded for the bash note.
            full_b = frontend.log_text()
            fc_line = ""
            for line in full_b.splitlines():
                if ("Using " in line and ".portal for "
                        "org.freedesktop.impl.portal.FileChooser" in line):
                    fc_line = line.strip()
            kv("bFileChooserUsingLine", fc_line)
        except Exception as exc:
            record_error("bstart", exc)
            kv("bFrontendOwned", False)

        try:
            call = FrontendCall(session, "selb1", {
                "multiple": GLib.Variant("b", False),
                "current_folder": folder_variant})
            call.start()
            kv("bImplOwnedDuring", session.wait_name_owned(IMPL_NAME, 20))
            kv("bCreatedSeen",
               monitor.wait_delta_loaded(b_created_before + 1, 20))
            st = driver.wait_presented(25)
            kv("bPresented", bool(st.get("presented")))
            sel = driver.select([hello])
            kv("bDriverSelectOk", sel.get("ok") if isinstance(sel, dict) else "")
            kv("bResponded", call.wait(25))
            time.sleep(0.5)  # grace for any duplicate Created
            kv("bCode", call.code())
            kv("bUris", _join(call.uris()))
            kv("bCreatedDelta", monitor.count() - b_created_before)
            kv("bError", call.error_text())
        except Exception as exc:
            record_error("b", exc)
            kv("bResponded", False)

        # Kill the vibranium impl so Phase C absence is meaningful.
        try:
            killed = session.kill_name_owner(IMPL_NAME)
            kv("bImplKilled", killed)
            kv("bImplGoneAfterKill",
               session.wait_name_gone(IMPL_NAME, 10) if killed else False)
        except Exception as exc:
            record_error("bkill", exc)
            kv("bImplKilled", False)
        frontend.stop()

        # ---- disable (real tool) + status
        try:
            rc, _out, _combined = run_tool("disable")
            kv("disableRc", rc)
            kv("confLineAfterDisable",
               conf_line("org.freedesktop.impl.portal.FileChooser="))
            kv("confShaAfterDisable", sha256_file(CONF))
            kv("stateAfterDisableExists",
               bool(STATE_FILE and os.path.exists(STATE_FILE)))
            kv("unrelatedAfterDisable", UNRELATED_LINE in conf_lines())
        except Exception as exc:
            record_error("disable", exc)
            kv("disableRc", -1)
        try:
            rc, out, _combined = run_tool("status")
            fields = parse_status(out)
            kv("statusDisableRc", rc)
            kv("statusDisableEnabled", fields.get("enabled", ""))
            kv("statusDisableLine", fields.get("line", ""))
        except Exception as exc:
            record_error("statusDisable", exc)

        # ---- gtk stub, registered before the Phase C frontend starts
        stub = GtkStub(MAIN_ADDR, canned_uri)
        stub.start()
        try:
            stub_ready = stub.ready.wait(10) and \
                session.wait_name_owned(GTK_NAME, 10)
        except Exception:
            stub_ready = False
        kv("stubOwnedBeforeFrontendC", stub_ready)

        # ---- Phase C: frontend restarted on the restored conf
        try:
            c_owned = frontend.start("c")
            kv("cFrontendOwned", c_owned)
            c_lines = selection_lines(frontend.log_text())
            kv("cSelCount", len(c_lines))
            kv("cSelSha", write_selection("c", c_lines))
        except Exception as exc:
            record_error("cstart", exc)
            kv("cFrontendOwned", False)

        try:
            call = FrontendCall(session, "selc1", {
                "multiple": GLib.Variant("b", False),
                "current_folder": folder_variant})
            call.start()
            kv("cResponded", call.wait(25))
            time.sleep(1.0)  # grace: an erroneous vibranium activation
            # would have happened at frontend startup or this call
            kv("cCode", call.code())
            kv("cUris", _join(call.uris()))
            kv("cError", call.error_text())
        except Exception as exc:
            record_error("c", exc)
            kv("cResponded", False)
        kv("stubCalls", stub.call_count() if stub else 0)
        kv("stubErrors", ";".join(stub.errors) if stub else "")
        try:
            kv("cVibraniumOwnedAfter", session.name_owned(IMPL_NAME))
        except Exception:
            kv("cVibraniumOwnedAfter", True)
        kv("pickedUri", picked_uri)
        kv("cannedUri", canned_uri)
    except Exception as exc:
        record_error("main", exc)
    finally:
        try:
            frontend.stop()
        except Exception:
            pass
        if stub is not None:
            try:
                stub.stop()
            except Exception:
                pass
        try:
            monitor.stop()
        except Exception:
            pass
    print("##DONE##", flush=True)


main()
