#!/usr/bin/env python3
"""Private-bus org.freedesktop.systemd1 fake for File Manager mount tests.

It generates .mount units from the fake UDisks2 fstab state on Reload,
implements StartUnit/StartTransientUnit jobs, and updates the shared fake
mountinfo file when a unit starts. Modes can be changed at runtime through
VB_SYSTEMD_CONTROL_FILE (JSON keys reloadMode, startMode, transientMode,
jobDelayMs).
"""

import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fake_mountstate import add_mount, read_fstab

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

BUS_NAME = "org.freedesktop.systemd1"
ROOT = "/org/freedesktop/systemd1"
MANAGER_IFACE = "org.freedesktop.systemd1.Manager"
UNIT_IFACE = "org.freedesktop.systemd1.Unit"
MOUNT_IFACE = "org.freedesktop.systemd1.Mount"
AUTOMOUNT_IFACE = "org.freedesktop.systemd1.Automount"

FSTAB_PATH = os.environ.get("VB_SYSTEMD_FSTAB", "")
MOUNTINFO_PATH = os.environ.get("VB_SYSTEMD_MOUNTINFO", "")
LOG_PATH = os.environ.get("VB_SYSTEMD_LOG", "")
READY_PATH = os.environ.get("VB_SYSTEMD_READY", "")
CONTROL_FILE = os.environ.get("VB_SYSTEMD_CONTROL_FILE", "")
SEED_PATH = os.environ.get("VB_SYSTEMD_SEED", "")
RELOAD_MODE = os.environ.get("VB_SYSTEMD_RELOAD_MODE", "normal")
START_MODE = os.environ.get("VB_SYSTEMD_START_MODE", "normal")
TRANSIENT_MODE = os.environ.get("VB_SYSTEMD_TRANSIENT_MODE", "normal")
JOB_DELAY_MS = int(os.environ.get("VB_SYSTEMD_JOB_DELAY_MS", "60"))
RELOAD_DELAY_MS = int(os.environ.get("VB_SYSTEMD_RELOAD_DELAY_MS", "0"))

MANAGER_XML = """
<node>
<interface name="org.freedesktop.systemd1.Manager">
  <method name="Reload"/>
  <method name="LoadUnit">
    <arg type="s" name="name" direction="in"/>
    <arg type="o" name="unit" direction="out"/>
  </method>
  <method name="StartUnit">
    <arg type="s" name="name" direction="in"/>
    <arg type="s" name="mode" direction="in"/>
    <arg type="o" name="job" direction="out"/>
  </method>
  <method name="StartTransientUnit">
    <arg type="s" name="name" direction="in"/>
    <arg type="s" name="mode" direction="in"/>
    <arg type="a(sv)" name="properties" direction="in"/>
    <arg type="a(sa(sv))" name="aux" direction="in"/>
    <arg type="o" name="job" direction="out"/>
  </method>
  <method name="GetJob">
    <arg type="u" name="id" direction="in"/>
    <arg type="o" name="job" direction="out"/>
  </method>
  <method name="ListUnits">
    <arg type="a(ssssssouso)" name="units" direction="out"/>
  </method>
</interface>
</node>
"""

UNIT_XML = """
<node>
<interface name="org.freedesktop.systemd1.Unit">
  <property name="LoadState" type="s" access="read"/>
  <property name="ActiveState" type="s" access="read"/>
  <property name="SubState" type="s" access="read"/>
  <property name="FragmentPath" type="s" access="read"/>
  <property name="SourcePath" type="s" access="read"/>
</interface>
</node>
"""

MOUNT_XML = """
<node>
<interface name="org.freedesktop.systemd1.Mount">
  <property name="Where" type="s" access="read"/>
  <property name="What" type="s" access="read"/>
  <property name="Type" type="s" access="read"/>
  <property name="Options" type="s" access="read"/>
</interface>
</node>
"""

AUTOMOUNT_XML = """
<node>
<interface name="org.freedesktop.systemd1.Automount">
  <property name="Where" type="s" access="read"/>
</interface>
</node>
"""


def interface_info(xml):
    return Gio.DBusNodeInfo.new_for_xml(xml).interfaces[0]


def jsonable(value):
    if isinstance(value, GLib.Variant):
        return jsonable(value.unpack())
    if isinstance(value, (bytes, bytearray)):
        return bytes(value).decode("utf-8", "replace").rstrip("\0")
    if isinstance(value, dict):
        return {str(k): jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [jsonable(v) for v in value]
    return value


def escape_mount_unit_name(path):
    if not path or not path.startswith("/"):
        return ""
    parts = [part for part in path.split("/") if part not in ("", ".")]
    if any(part == ".." for part in parts):
        return ""
    if not parts:
        return "-.mount"
    data = "/".join(parts).encode("utf-8")
    out = []
    for byte in data:
        if byte == ord("/"):
            out.append("-")
        elif byte == ord("-"):
            out.append("\\x2d")
        elif (65 <= byte <= 90) or (97 <= byte <= 122) or (48 <= byte <= 57) \
                or byte in (ord(":"), ord("_")) \
                or (byte == ord(".") and out):
            out.append(chr(byte))
        else:
            out.append("\\x%02x" % byte)
    name = "".join(out) + ".mount"
    return name if len(name.encode()) <= 255 else ""


class SystemdFake:
    def __init__(self):
        self.conn = None
        self.loop = None
        self.units = {}
        self.unit_paths = {}
        self.path_to_unit = {}
        self.registered = set()
        self.registrations = []
        self.jobs = {}
        self.next_job = 1
        self.next_unit_id = 1
        self.seed_units = []
        self.transient_conflict_cleared = False
        if SEED_PATH:
            try:
                with open(SEED_PATH, "r", encoding="utf-8") as stream:
                    data = json.load(stream)
                if isinstance(data, dict):
                    self.seed_units = data.get("units", [])
                elif isinstance(data, list):
                    self.seed_units = data
            except (OSError, ValueError):
                self.seed_units = []

    def control(self, key, default):
        if CONTROL_FILE:
            try:
                with open(CONTROL_FILE, "r", encoding="utf-8") as stream:
                    data = json.load(stream)
                if isinstance(data, dict) and key in data:
                    return data[key]
            except (OSError, ValueError):
                pass
        return default

    def reload_mode(self):
        return str(self.control("reloadMode", RELOAD_MODE))

    def start_mode(self):
        return str(self.control("startMode", START_MODE))

    def transient_mode(self):
        return str(self.control("transientMode", TRANSIENT_MODE))

    def job_delay(self):
        try:
            return int(self.control("jobDelayMs", JOB_DELAY_MS))
        except (TypeError, ValueError):
            return JOB_DELAY_MS

    def log(self, method, **extra):
        if not LOG_PATH:
            return
        entry = {"method": method, "object": ROOT}
        entry.update(extra)
        with open(LOG_PATH, "a", encoding="utf-8") as stream:
            stream.write(json.dumps(entry, sort_keys=True) + "\n")

    def unit_path(self, name):
        path = self.unit_paths.get(name)
        if path is None:
            path = "%s/unit/vb_%d" % (ROOT, self.next_unit_id)
            self.next_unit_id += 1
            self.unit_paths[name] = path
            self.path_to_unit[path] = name
            self.register_unit_interfaces(name)
        elif self.conn is not None:
            self.register_unit_interfaces(name)
        return path

    def register_unit_interfaces(self, name):
        path = self.unit_paths.get(name)
        if path is None:
            return
        unit = self.units.get(name, {})
        load_state = unit.get("loadState", "not-found")
        wanted = [(UNIT_IFACE, UNIT_XML, self.on_unit_get)]
        if load_state != "not-found":
            if name.endswith(".mount"):
                wanted.append((MOUNT_IFACE, MOUNT_XML, self.on_mount_get))
            elif name.endswith(".automount"):
                wanted.append((AUTOMOUNT_IFACE, AUTOMOUNT_XML, self.on_automount_get))
        for iface, xml, getter in wanted:
            key = (path, iface)
            if key in self.registered:
                continue
            info = interface_info(xml)
            reg = self.conn.register_object(path, info, self.on_unit_method,
                                            getter, None)
            if reg == 0:
                raise RuntimeError(f"could not register {path} {iface}")
            self.registered.add(key)
            self.registrations.append(reg)

    def ensure_unit_object(self, name):
        self.unit_path(name)

    def unit_props(self, name):
        unit = self.units.get(name, {})
        return {
            "LoadState": str(unit.get("loadState", "not-found")),
            "ActiveState": str(unit.get("activeState", "inactive")),
            "SubState": str(unit.get("subState", "dead")),
            "FragmentPath": str(unit.get("fragmentPath", "")),
            "SourcePath": str(unit.get("sourcePath", "")),
        }

    def mount_props(self, name):
        unit = self.units.get(name, {})
        props = unit.get("mountProps", {})
        return {
            "Where": str(props.get("Where", "")),
            "What": str(props.get("What", "")),
            "Type": str(props.get("Type", "")),
            "Options": str(props.get("Options", "")),
        }

    def automount_props(self, name):
        unit = self.units.get(name, {})
        return {"Where": str(unit.get("automountWhere", ""))}

    def on_unit_get(self, _conn, _sender, path, _iface, prop):
        name = self.path_to_unit.get(path, "")
        return GLib.Variant("s", self.unit_props(name).get(prop, ""))

    def on_mount_get(self, _conn, _sender, path, _iface, prop):
        name = self.path_to_unit.get(path, "")
        return GLib.Variant("s", self.mount_props(name).get(prop, ""))

    def on_automount_get(self, _conn, _sender, path, _iface, prop):
        name = self.path_to_unit.get(path, "")
        return GLib.Variant("s", self.automount_props(name).get(prop, ""))

    def on_unit_method(self, _conn, _sender, _path, _iface, _method, _params,
                       invocation):
        invocation.return_dbus_error(
            "org.freedesktop.DBus.Error.NotSupported", "unsupported unit method")

    def error_reply(self, invocation, mode):
        errors = {
            "denied": ("org.freedesktop.DBus.Error.AccessDenied",
                       "Not authorized to manage units"),
            "dismissed": ("org.freedesktop.PolicyKit1.Error.Cancelled",
                          "Authentication dialog was dismissed"),
            "timeout": ("org.freedesktop.DBus.Error.NoReply",
                        "The request timed out"),
            "error": ("org.freedesktop.systemd1.Failed",
                      "Simulated systemd failure"),
        }
        if mode not in errors:
            return False
        name, text = errors[mode]
        try:
            invocation.return_dbus_error(name, text)
        except GLib.Error:
            pass
        return True

    def resolve_device(self, what):
        value = str(what or "").strip()
        entries = read_fstab(FSTAB_PATH)
        for entry in entries:
            if str(entry.get("fsname", "")) == value:
                return str(entry.get("device", ""))
            if value.startswith("UUID=") and str(entry.get("fsname", "")) == value:
                return str(entry.get("device", ""))
            if value.startswith("/dev/disk/by-uuid/"):
                uuid = value.rsplit("/", 1)[-1]
                if str(entry.get("fsname", "")) == "UUID=" + uuid:
                    return str(entry.get("device", ""))
        if value.startswith("/dev/"):
            return value
        return value

    def regenerate_from_fstab(self):
        generated = {}
        for entry in read_fstab(FSTAB_PATH):
            directory = str(entry.get("dir", ""))
            fstype = str(entry.get("type", ""))
            if not directory.startswith("/") or fstype in ("swap", ""):
                continue
            unit_name = escape_mount_unit_name(directory)
            if not unit_name:
                continue
            generated[unit_name] = entry
        for name, unit in list(self.units.items()):
            if unit.get("generated") and name not in generated:
                if unit.get("activeState") not in ("active", "activating", "deactivating"):
                    unit.update({
                        "loadState": "not-found",
                        "activeState": "inactive",
                        "subState": "dead",
                        "fragmentPath": "",
                        "sourcePath": "",
                        "mountProps": {},
                        "entry": None,
                    })
        for name, entry in generated.items():
            existing = self.units.get(name, {})
            active = existing.get("activeState", "inactive")
            sub = existing.get("subState", "dead")
            if active not in ("active", "activating", "deactivating"):
                active = "inactive"
                sub = "dead"
            self.units[name] = {
                "loadState": "loaded",
                "activeState": active,
                "subState": sub,
                "fragmentPath": "/run/systemd/generator/" + name,
                "sourcePath": "/etc/fstab",
                "generated": True,
                "entry": entry,
                "mountProps": {
                    "Where": str(entry.get("dir", "")),
                    "What": str(entry.get("fsname", "")),
                    "Type": str(entry.get("type", "")),
                    "Options": str(entry.get("opts", "")),
                },
            }
            self.ensure_unit_object(name)

    def apply_entry_mount(self, unit_name):
        unit = self.units.get(unit_name, {})
        props = unit.get("mountProps", {})
        target = str(props.get("Where", ""))
        fstype = str(props.get("Type", ""))
        options = str(props.get("Options", "defaults"))
        device = self.resolve_device(props.get("What", ""))
        if target and MOUNTINFO_PATH:
            add_mount(MOUNTINFO_PATH, device, target, fstype or "ext4", options)

    def enqueue_job(self, unit_name, action):
        job_id = self.next_job
        self.next_job += 1
        job_path = "%s/job/%d" % (ROOT, job_id)
        self.jobs[job_id] = {"path": job_path, "unit": unit_name, "action": action}
        delay = self.job_delay()
        if delay > 0:
            GLib.timeout_add(delay, lambda: self.complete_job(job_id))
        else:
            GLib.idle_add(lambda: self.complete_job(job_id))
        return job_path

    def complete_job(self, job_id):
        job = self.jobs.pop(job_id, None)
        if job is None:
            return False
        unit_name = job["unit"]
        action = job["action"]
        unit = self.units.get(unit_name)
        if unit is None:
            return False
        if action == "start":
            self.apply_entry_mount(unit_name)
            unit["activeState"] = "active"
            unit["subState"] = "mounted"
        elif action == "start-failed":
            unit["activeState"] = "failed"
            unit["subState"] = "failed"
        elif action == "start-unverified":
            unit["activeState"] = "active"
            unit["subState"] = "mounted"
        elif action == "transient":
            self.apply_entry_mount(unit_name)
            unit["activeState"] = "active"
            unit["subState"] = "mounted"
        elif action == "transient-failed":
            unit["activeState"] = "failed"
            unit["subState"] = "failed"
        self.log("JobDone", unit=unit_name, action=action)
        return False

    def on_reload(self, _conn, _sender, _path, _iface, _method, _params,
                  invocation):
        mode = self.reload_mode()
        self.log("Reload", mode=mode)

        def finish():
            if self.error_reply(invocation, mode):
                return False
            self.regenerate_from_fstab()
            self.transient_conflict_cleared = True
            if mode in ("apply-error", "apply-timeout"):
                try:
                    invocation.return_dbus_error(
                        "org.freedesktop.DBus.Error.NoReply",
                        "The request timed out")
                except GLib.Error:
                    pass
                return False
            try:
                invocation.return_value(GLib.Variant("()", ()))
            except GLib.Error:
                pass
            return False

        if RELOAD_DELAY_MS > 0:
            GLib.timeout_add(RELOAD_DELAY_MS, finish)
        else:
            finish()

    def on_load_unit(self, _conn, _sender, _path, _iface, _method, params,
                     invocation):
        values = params.unpack()
        name = str(values[0]) if values else ""
        self.log("LoadUnit", name=name)
        if name not in self.units:
            self.units[name] = {
                "loadState": "not-found",
                "activeState": "inactive",
                "subState": "dead",
                "fragmentPath": "",
                "sourcePath": "",
            }
        path = self.unit_path(name)
        self.register_unit_interfaces(name)
        invocation.return_value(GLib.Variant("(o)", (path,)))

    def on_start_unit(self, _conn, _sender, _path, _iface, _method, params,
                      invocation):
        values = params.unpack()
        name = str(values[0]) if values else ""
        mode = str(values[1]) if len(values) > 1 else "replace"
        start_mode = self.start_mode()
        self.log("StartUnit", name=name, mode=mode, testMode=start_mode)
        unit = self.units.get(name)
        if unit is None or unit.get("loadState") == "not-found":
            try:
                invocation.return_dbus_error(
                    "org.freedesktop.systemd1.NoSuchUnit", "Unit not found")
            except GLib.Error:
                pass
            return
        if self.error_reply(invocation, start_mode):
            return
        if start_mode in ("timeout-apply", "apply-error"):
            self.apply_entry_mount(name)
            unit["activeState"] = "active"
            unit["subState"] = "mounted"
            try:
                invocation.return_dbus_error(
                    "org.freedesktop.DBus.Error.NoReply",
                    "The request timed out")
            except GLib.Error:
                pass
            return
        if start_mode == "failed":
            action = "start-failed"
        elif start_mode == "unverified":
            action = "start-unverified"
        else:
            action = "start"
        job_path = self.enqueue_job(name, action)
        try:
            invocation.return_value(GLib.Variant("(o)", (job_path,)))
        except GLib.Error:
            pass

    def on_start_transient(self, _conn, _sender, _path, _iface, _method, params,
                           invocation):
        values = params.unpack()
        name = str(values[0]) if values else ""
        mode = str(values[1]) if len(values) > 1 else "replace"
        raw_props = values[2] if len(values) > 2 else []
        props = {}
        for pair in raw_props or []:
            if isinstance(pair, (list, tuple)) and len(pair) == 2:
                props[str(pair[0])] = pair[1]
        transient_mode = self.transient_mode()
        self.log("StartTransientUnit", name=name, mode=mode,
                 properties=jsonable(props), testMode=transient_mode)
        if transient_mode == "exists-once" and not self.transient_conflict_cleared:
            try:
                invocation.return_dbus_error(
                    "org.freedesktop.systemd1.UnitExists",
                    "Unit %s was already loaded or has a fragment file." % name)
            except GLib.Error:
                pass
            return
        if self.error_reply(invocation, transient_mode):
            return
        if transient_mode in ("timeout-apply", "apply-error"):
            unit = {
                "loadState": "loaded",
                "activeState": "active",
                "subState": "mounted",
                "fragmentPath": "",
                "sourcePath": "",
                "transient": True,
                "mountProps": {
                    "Where": str(props.get("Where", "")),
                    "What": str(props.get("What", "")),
                    "Type": str(props.get("Type", "")),
                    "Options": str(props.get("Options", "defaults")),
                },
            }
            self.units[name] = unit
            self.unit_path(name)
            self.register_unit_interfaces(name)
            self.apply_entry_mount(name)
            try:
                invocation.return_dbus_error(
                    "org.freedesktop.DBus.Error.NoReply",
                    "The request timed out")
            except GLib.Error:
                pass
            return
        self.units[name] = {
            "loadState": "loaded",
            "activeState": "activating",
            "subState": "start",
            "fragmentPath": "",
            "sourcePath": "",
            "transient": True,
            "mountProps": {
                "Where": str(props.get("Where", "")),
                "What": str(props.get("What", "")),
                "Type": str(props.get("Type", "")),
                "Options": str(props.get("Options", "defaults")),
            },
        }
        self.unit_path(name)
        self.register_unit_interfaces(name)
        action = "transient-failed" if transient_mode == "failed" else "transient"
        job_path = self.enqueue_job(name, action)
        try:
            invocation.return_value(GLib.Variant("(o)", (job_path,)))
        except GLib.Error:
            pass

    def on_get_job(self, _conn, _sender, _path, _iface, _method, params,
                   invocation):
        values = params.unpack()
        job_id = int(values[0]) if values else -1
        self.log("GetJob", id=job_id)
        job = self.jobs.get(job_id)
        if job is None:
            try:
                invocation.return_dbus_error(
                    "org.freedesktop.systemd1.NoSuchJob", "No such job")
            except GLib.Error:
                pass
            return
        try:
            invocation.return_value(GLib.Variant("(o)", (job["path"],)))
        except GLib.Error:
            pass

    def on_list_units(self, _conn, _sender, _path, _iface, _method, _params,
                      invocation):
        self.log("ListUnits")
        rows = []
        for name in sorted(self.units):
            unit = self.units[name]
            if unit.get("loadState") in ("not-found", ""):
                continue
            path = self.unit_paths.get(name, "/")
            rows.append((
                name,
                "",
                str(unit.get("loadState", "loaded")),
                str(unit.get("activeState", "inactive")),
                str(unit.get("subState", "dead")),
                "",
                path,
                0,
                "",
                "/",
            ))
        try:
            invocation.return_value(
                GLib.Variant("(a(ssssssouso))", (rows,)))
        except GLib.Error:
            pass

    def dispatch_manager(self, conn, sender, path, iface, method, params,
                         invocation):
        if method == "Reload":
            self.on_reload(conn, sender, path, iface, method, params, invocation)
        elif method == "LoadUnit":
            self.on_load_unit(conn, sender, path, iface, method, params, invocation)
        elif method == "StartUnit":
            self.on_start_unit(conn, sender, path, iface, method, params, invocation)
        elif method == "StartTransientUnit":
            self.on_start_transient(conn, sender, path, iface, method, params,
                                    invocation)
        elif method == "GetJob":
            self.on_get_job(conn, sender, path, iface, method, params, invocation)
        elif method == "ListUnits":
            self.on_list_units(conn, sender, path, iface, method, params, invocation)
        else:
            invocation.return_dbus_error(
                "org.freedesktop.DBus.Error.UnknownMethod", "unknown method")

    def on_name_acquired(self, _conn, _name):
        if READY_PATH:
            with open(READY_PATH, "w", encoding="utf-8") as stream:
                stream.write("ready\n")
        print("READY", flush=True)

    def install_seed_units(self):
        for seed in self.seed_units:
            if not isinstance(seed, dict) or not seed.get("name"):
                continue
            name = str(seed["name"])
            self.units[name] = {
                "loadState": str(seed.get("loadState", "loaded")),
                "activeState": str(seed.get("activeState", "inactive")),
                "subState": str(seed.get("subState", "dead")),
                "fragmentPath": str(seed.get("fragmentPath", "")),
                "sourcePath": str(seed.get("sourcePath", "")),
                "generated": bool(seed.get("generated", False)),
                "mountProps": dict(seed.get("mountProps", {})),
                "automountWhere": str(seed.get("automountWhere", "")),
            }
            self.unit_path(name)
            self.register_unit_interfaces(name)

    def run(self):
        address = os.environ.get("DBUS_SYSTEM_BUS_ADDRESS", "")
        if not address:
            print("DBUS_SYSTEM_BUS_ADDRESS is required", file=sys.stderr)
            return 2
        self.conn = Gio.DBusConnection.new_for_address_sync(
            address,
            Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
            | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
            None, None)
        if self.conn is None:
            print("could not connect to private system bus", file=sys.stderr)
            return 1
        info = interface_info(MANAGER_XML)
        reg = self.conn.register_object(
            ROOT, info, self.dispatch_manager, None, None)
        if reg == 0:
            print("could not register Manager", file=sys.stderr)
            return 1
        self.registrations.append(reg)
        self.install_seed_units()
        self.loop = GLib.MainLoop()
        Gio.bus_own_name_on_connection(
            self.conn, BUS_NAME, Gio.BusNameOwnerFlags.NONE,
            self.on_name_acquired, None)
        self.loop.run()
        return 0


if __name__ == "__main__":
    sys.exit(SystemdFake().run())
