#!/usr/bin/env python3
"""Exercise File Manager Set mount point against real Qt D-Bus calls.

The backend harness talks to fake UDisks2 and systemd services on a private
system bus.  No privileged helper or child process is used by the feature.
"""

import json
import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest


ROOT = Path(__file__).resolve().parents[5]
FIXTURES = ROOT / "tests/shell/fixtures/cli/fixtures"
sys.path.insert(0, str(FIXTURES))
import fake_mountstate  # noqa: E402

UDISKS_FAKE = FIXTURES / "udisks2-fake.py"
SYSTEMD_FAKE = FIXTURES / "systemd-fake.py"
HARNESS = os.environ.get(
    "VB_FM_HARNESS_BIN",
    str(ROOT / "src/apps/file-manager/build/tests/file-manager-backend-harness"),
)
ESCAPE_HELPER = os.environ.get("VB_FM_ESCAPE_HELPER", "")
TARGET = "/mnt/Example Disk"
OLD_PATH = "/run/media/user/Disk"
MANAGED_OPTIONS = "rw,noexec,nosuid,nodev,noauto,x-vibranium-managed"
TARGET_UNIT = "mnt-Example\\x20Disk.mount"
OLD_UNIT = "run-media-user-Disk.mount"


def mount_line(device, target, fstype="ext4", options="rw,relatime"):
    esc = fake_mountstate.escape_mount_field
    return "100 1 0:0 / %s rw,relatime shared:1 - %s %s %s" % (
        esc(target), esc(fstype), esc(device), esc(options))


def fstab_entry(device="/dev/fake0", fsname="UUID=uuid-backup", directory=TARGET,
                fstype="ext4", options=MANAGED_OPTIONS):
    return {"device": device, "fsname": fsname, "dir": directory,
            "type": fstype, "opts": options, "freq": 0, "passno": 0}


def text_value(value):
    if isinstance(value, list) and all(isinstance(item, int) for item in value):
        return bytes(item for item in value if 0 <= item <= 255).rstrip(b"\0").decode(
            "utf-8", "replace")
    return value


def save_request(device="/dev/fake0", target=TARGET, **overrides):
    request = {
        "cmd": "setMountPoint", "operation": "save", "device": device,
        "target": target, "readOnly": False, "executable": False,
        "suid": False, "deviceNodes": False, "startup": False,
        "allowUserMount": False, "options": "",
    }
    request.update(overrides)
    return request


class LiveBackend:
    def __init__(self, env):
        self.proc = subprocess.Popen(
            [HARNESS, "--vb-backend"], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            bufsize=1, env=env)
        self.lines = []
        self.queue = queue.Queue()
        self.stderr = []
        self.next_id = 0
        threading.Thread(target=self._read_stdout, daemon=True).start()
        threading.Thread(target=self._read_stderr, daemon=True).start()

    def _read_stdout(self):
        for line in self.proc.stdout:
            line = line.rstrip("\n")
            if line:
                self.queue.put(line)

    def _read_stderr(self):
        for line in self.proc.stderr:
            self.stderr.append(line)

    def send(self, payload):
        request = dict(payload)
        request.setdefault("id", "live-%d" % self.next_id)
        self.next_id += 1
        request.setdefault("interactive", True)
        self.proc.stdin.write(json.dumps(request) + "\n")
        self.proc.stdin.flush()
        return request["id"]

    def wait(self, predicate, timeout=15, description="reply"):
        deadline = time.monotonic() + timeout
        while True:
            for index, line in enumerate(self.lines):
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if predicate(obj):
                    return obj
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError("timed out waiting for %s; lines=%r stderr=%r" % (
                    description, self.lines, "".join(self.stderr)))
            try:
                self.lines.append(self.queue.get(timeout=min(0.2, remaining)))
            except queue.Empty:
                if self.proc.poll() is not None and self.queue.empty():
                    raise AssertionError("backend exited before %s; lines=%r stderr=%r" % (
                        description, self.lines, "".join(self.stderr)))

    def wait_reply(self, request_id, timeout=15):
        return self.wait(lambda obj: obj.get("id") == request_id, timeout,
                         "reply %s" % request_id)

    def wait_ready(self):
        return self.wait(lambda obj: obj.get("event") == "ready", 10, "ready")

    def close(self):
        try:
            self.proc.stdin.close()
        except OSError:
            pass
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5)
        for stream in (self.proc.stdout, self.proc.stderr):
            try:
                stream.close()
            except OSError:
                pass
        return "".join(self.stderr)


class World:
    def __init__(self, *, fstab=None, mounts=None, seed_units=None,
                 fake0_type="ext4", fake1_uuid="uuid-vault"):
        self.fstab = list(fstab or [])
        self.mounts = list(mounts or [])
        self.seed_units = seed_units
        self.fake0_type = fake0_type
        self.fake1_uuid = fake1_uuid
        self.dir = Path(tempfile.mkdtemp(prefix="vb-fm-mp-"))
        self.procs = []
        self.bus_pid = None
        self.bus_addr = ""
        self.udisks_control = {}
        self.systemd_control = {}
        self.request_counter = 0
        self._files = []

    def __enter__(self):
        try:
            self._start()
        except Exception:
            self._cleanup()
            raise
        return self

    def __exit__(self, *_exc):
        self._cleanup()

    def _start(self):
        for name in ("run", "run/vibranium", "home", "config/vibranium",
                     "cache", "data", "state", "root"):
            (self.dir / name).mkdir(parents=True, exist_ok=True)
        os.chmod(self.dir / "run", 0o700)
        (self.dir / "config/vibranium/settings.json").write_text("{}\n")
        self.fstab_path = self.dir / "fstab.json"
        self.mountinfo_path = self.dir / "mountinfo"
        self.udisks_log = self.dir / "udisks.jsonl"
        self.systemd_log = self.dir / "systemd.jsonl"
        self.udisks_control_path = self.dir / "udisks-control.json"
        self.systemd_control_path = self.dir / "systemd-control.json"
        self.udisks_ready = self.dir / "udisks-ready"
        self.systemd_ready = self.dir / "systemd-ready"
        self.seed_path = self.dir / "systemd-seed.json"
        fake_mountstate.write_fstab(str(self.fstab_path), self.fstab)
        self.mountinfo_path.write_text(
            "".join(line + "\n" for line in
                    (mount_line(*entry) if isinstance(entry, tuple) else entry
                     for entry in self.mounts)))
        self.udisks_control_path.write_text("{}\n")
        self.systemd_control_path.write_text("{}\n")
        if self.seed_units is not None:
            self.seed_path.write_text(json.dumps({"units": self.seed_units}))

        bus_socket = self.dir / "bus.sock"
        started = subprocess.run(
            ["dbus-daemon", "--session", "--address=unix:path=%s" % bus_socket,
             "--fork", "--print-address=1", "--print-pid=1"],
            capture_output=True, text=True, check=True)
        lines = [line.strip() for line in started.stdout.splitlines() if line.strip()]
        self.bus_addr = next(line for line in lines if line.startswith("unix:"))
        self.bus_pid = int(next(line for line in lines if line.isdigit()))

        fake_env = os.environ.copy()
        fake_env.update({
            "DBUS_SYSTEM_BUS_ADDRESS": self.bus_addr,
            "PYTHONUNBUFFERED": "1",
            "VB_UDISKS2_ROOT": str(self.dir / "root"),
            "VB_UDISKS2_FSTAB": str(self.fstab_path),
            "VB_UDISKS2_MOUNTINFO": str(self.mountinfo_path),
            "VB_UDISKS2_CONTROL_FILE": str(self.udisks_control_path),
            "VB_UDISKS2_LOG": str(self.udisks_log),
            "VB_UDISKS2_READY": str(self.udisks_ready),
            "VB_UDISKS2_SMART_MODE": "ata",
            "VB_UDISKS2_FAKE0_TYPE": self.fake0_type,
            "VB_UDISKS2_FAKE1_UUID": self.fake1_uuid,
            "VB_SYSTEMD_FSTAB": str(self.fstab_path),
            "VB_SYSTEMD_MOUNTINFO": str(self.mountinfo_path),
            "VB_SYSTEMD_CONTROL_FILE": str(self.systemd_control_path),
            "VB_SYSTEMD_LOG": str(self.systemd_log),
            "VB_SYSTEMD_READY": str(self.systemd_ready),
            "VB_SYSTEMD_SEED": str(self.seed_path) if self.seed_units is not None else "",
        })
        self._spawn("udisks", UDISKS_FAKE, fake_env)
        self._spawn("systemd", SYSTEMD_FAKE, fake_env)
        self._wait_ready(self.udisks_ready, "udisks")
        self._wait_ready(self.systemd_ready, "systemd")

    def _spawn(self, name, script, env):
        out = open(self.dir / (name + ".out"), "w", encoding="utf-8")
        err = open(self.dir / (name + ".err"), "w", encoding="utf-8")
        self._files.extend([out, err])
        proc = subprocess.Popen([sys.executable, str(script)], env=env,
                                stdout=out, stderr=err)
        self.procs.append((name, proc))

    def _wait_ready(self, path, name):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if path.exists():
                return
            for proc_name, proc in self.procs:
                if proc_name == name and proc.poll() is not None:
                    raise RuntimeError("%s fake exited %s: %s" % (
                        name, proc.returncode,
                        (self.dir / (name + ".err")).read_text()))
            time.sleep(0.05)
        raise RuntimeError("%s fake did not become ready: %s" % (
            name, (self.dir / (name + ".err")).read_text()))

    def _cleanup(self):
        for _name, proc in self.procs:
            if proc.poll() is None:
                proc.terminate()
        for _name, proc in self.procs:
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2)
        if self.bus_pid:
            try:
                os.kill(self.bus_pid, 15)
            except OSError:
                pass
        for handle in self._files:
            try:
                handle.close()
            except OSError:
                pass
        shutil.rmtree(self.dir, ignore_errors=True)

    def env(self, extra=None):
        env = os.environ.copy()
        env.update({
            "HOME": str(self.dir / "home"),
            "XDG_CONFIG_HOME": str(self.dir / "config"),
            "XDG_CACHE_HOME": str(self.dir / "cache"),
            "XDG_DATA_HOME": str(self.dir / "data"),
            "XDG_RUNTIME_DIR": str(self.dir / "run"),
            "VIBRANIUM_RUNTIME": str(self.dir / "run/vibranium"),
            "VIBRANIUM_STATE": str(self.dir / "state"),
            "VIBRANIUM_CACHE": str(self.dir / "cache"),
            "DBUS_SYSTEM_BUS_ADDRESS": self.bus_addr,
            "DBUS_SESSION_BUS_ADDRESS": self.bus_addr,
            "VB_FILE_MANAGER_MOUNTINFO": str(self.mountinfo_path),
            "VB_FILE_MANAGER_SYSTEMD_UNIT_DIRS": str(self.dir / "units"),
            "VB_FILE_MANAGER_MOUNT_TIMEOUT_MS": "5000",
            "VB_FILE_MANAGER_MOUNT_JOB_TIMEOUT_MS": "4000",
            "QT_QPA_PLATFORM": "offscreen",
            "QT_FORCE_STDERR_LOGGING": "1",
        })
        env.pop("WAYLAND_DISPLAY", None)
        if extra:
            env.update(extra)
        return env

    def request(self, payload, env_extra=None, timeout=30):
        request = dict(payload)
        self.request_counter += 1
        request.setdefault("id", "req-%d" % self.request_counter)
        request.setdefault("interactive", True)
        proc = subprocess.run(
            [HARNESS, "--vb-backend"], input=json.dumps(request) + "\n",
            capture_output=True, text=True, timeout=timeout,
            env=self.env(env_extra))
        self.assert_no_stderr(proc.stderr)
        replies = []
        for line in proc.stdout.splitlines():
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if obj.get("id") == request["id"]:
                replies.append(obj)
        if len(replies) != 1:
            raise AssertionError("expected one reply for %r, got %r; stdout=%r stderr=%r" % (
                request["id"], replies, proc.stdout, proc.stderr))
        return replies[0]

    def assert_no_stderr(self, stderr):
        if stderr.strip():
            raise AssertionError("backend wrote to stderr: %r" % stderr)

    def set_udisks(self, **values):
        self.udisks_control.update(values)
        self.udisks_control_path.write_text(json.dumps(self.udisks_control) + "\n")

    def set_systemd(self, **values):
        self.systemd_control.update(values)
        self.systemd_control_path.write_text(json.dumps(self.systemd_control) + "\n")

    def clear_logs(self):
        self.udisks_log.write_text("")
        self.systemd_log.write_text("")

    def log_records(self, path):
        if not path.exists():
            return []
        records = []
        for line in path.read_text().splitlines():
            if not line.strip():
                continue
            try:
                records.append(json.loads(line))
            except ValueError:
                pass
        return records

    def ulog(self):
        return self.log_records(self.udisks_log)

    def slog(self):
        return self.log_records(self.systemd_log)

    def methods(self, records):
        return [record.get("method") for record in records]

    def fstab_entries(self):
        return fake_mountstate.read_fstab(str(self.fstab_path))

    def mount_entries(self):
        return fake_mountstate.entries(str(self.mountinfo_path))

    def find_mount(self, target):
        escaped = fake_mountstate.escape_mount_field(target)
        return [entry for entry in self.mount_entries()
                if entry["target"] == escaped]

    def set_mounts(self, entries):
        self.mountinfo_path.write_text(
            "".join((mount_line(*entry) if isinstance(entry, tuple) else entry) + "\n"
                    for entry in entries))

    def wait_log(self, path, method, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if any(record.get("method") == method for record in self.log_records(path)):
                return
            time.sleep(0.02)
        raise AssertionError("no %s in %s log: %r" % (
            method, path, self.log_records(path)))

    def systemd_props(self, unit_name):
        import gi
        gi.require_version("Gio", "2.0")
        from gi.repository import Gio, GLib
        flags = (Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
                 | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION)
        conn = Gio.DBusConnection.new_for_address_sync(
            self.bus_addr, flags, None, None)
        manager = "org.freedesktop.systemd1.Manager"
        reply = conn.call_sync(
            "org.freedesktop.systemd1", "/org/freedesktop/systemd1", manager,
            "LoadUnit", GLib.Variant("(s)", (unit_name,)), None,
            Gio.DBusCallFlags.NONE, 3000, None)
        path = reply.unpack()[0]
        unit = conn.call_sync(
            "org.freedesktop.systemd1", path, "org.freedesktop.DBus.Properties",
            "GetAll", GLib.Variant("(s)", ("org.freedesktop.systemd1.Unit",)),
            None, Gio.DBusCallFlags.NONE, 3000, None).unpack()[0]
        try:
            mount = conn.call_sync(
                "org.freedesktop.systemd1", path,
                "org.freedesktop.DBus.Properties", "GetAll",
                GLib.Variant("(s)", ("org.freedesktop.systemd1.Mount",)),
                None, Gio.DBusCallFlags.NONE, 3000, None).unpack()[0]
        except Exception:
            mount = {}
        conn.close_sync(None)
        return unit, mount

    def write_mount_unit(self, name, what, where, options="defaults",
                         fstype="ext4", enabled=False):
        unit_dir = self.dir / "units"
        unit_dir.mkdir(exist_ok=True)
        (unit_dir / name).write_text(
            "[Unit]\nDescription=Test mount\n\n[Mount]\nWhat=%s\nWhere=%s\n"
            "Type=%s\nOptions=%s\n" % (what, where, fstype, options))
        if enabled:
            wants = unit_dir / "multi-user.target.wants"
            wants.mkdir(exist_ok=True)
            link = wants / name
            if not link.exists() and not link.is_symlink():
                link.symlink_to(unit_dir / name)

    def live_backend(self, env_extra=None):
        backend = LiveBackend(self.env(env_extra))
        backend.wait_ready()
        return backend


class MountPointCase(unittest.TestCase):
    def assert_no_stderr(self, stderr):
        if stderr.strip():
            raise AssertionError("backend wrote to stderr: %r" % stderr)

    def assertFail(self, reply, code):
        self.assertIs(reply.get("ok"), False, reply)
        error = reply.get("error") or {}
        self.assertEqual(error.get("code"), code, reply)
        self.assertTrue(error.get("message"), reply)
        return error

    def assertStructuredFailure(self, reply, code, saved=True):
        self.assertIs(reply.get("ok"), True, reply)
        result = reply.get("result") or {}
        self.assertIs(result.get("ok"), False, reply)
        self.assertEqual(result.get("code"), code, reply)
        self.assertIs(result.get("saved"), saved, reply)
        self.assertTrue(result.get("message"), reply)
        return result

    def assertMounted(self, reply, target=TARGET, outcome="mounted"):
        self.assertIs(reply.get("ok"), True, reply)
        result = reply.get("result") or {}
        self.assertIs(result.get("ok"), True, reply)
        self.assertIs(result.get("saved"), True, reply)
        self.assertEqual(result.get("outcome"), outcome, reply)
        self.assertEqual(result.get("target"), target, reply)
        return result


class EscapeConventions(unittest.TestCase):
    def test_in_process_escaping_matches_systemd_escape(self):
        if not ESCAPE_HELPER:
            self.skipTest("escape helper was not supplied")
        escape = shutil.which("systemd-escape")
        if not escape:
            self.skipTest("systemd-escape is not installed")
        paths = [
            "/mnt/Example Disk", "/media/foo", "/mnt/a-b", "/mnt/-",
            "/mnt/.hidden", "/mnt/foo.bar", "/mnt/foo_bar", "/mnt/a:b",
            "/mnt/foo//bar", "/mnt/./foo", "/mnt/foo/", "/", "//mnt/foo",
            "/../foo", "/..", "/mnt/..", "/mnt/../foo", "/mnt/foo/../bar",
            "/mnt/caf\u00e9", "/mnt/100%", "/mnt/a\\b", "/mnt/foo\tbar",
            "/mnt/.", "/mnt/...", "/media/R\u00e9sum\u00e9 2026",
        ]
        for path in paths:
            with self.subTest(path=path):
                systemd = subprocess.run(
                    [escape, "--path", "--suffix=mount", path],
                    capture_output=True, text=True)
                ours = subprocess.run(
                    [ESCAPE_HELPER, "--escape", path],
                    capture_output=True, text=True, check=True)
                if systemd.returncode == 0:
                    self.assertEqual(ours.stdout.strip(), systemd.stdout.strip())
                else:
                    self.assertEqual(ours.stdout.strip(), "")


class InspectAndValidation(MountPointCase):
    def test_inspect_defaults_and_input_validation(self):
        with World() as w:
            reply = w.request({"cmd": "setMountPoint", "operation": "inspect",
                               "device": "/dev/fake0", "target": ""})
            self.assertIs(reply.get("ok"), True, reply)
            result = reply["result"]
            self.assertIs(result["ok"], True)
            self.assertIs(result["saved"], False)
            self.assertIs(result["managed"], False)
            self.assertEqual(result["target"], "")
            self.assertEqual(result["device"], "/dev/fake0")
            self.assertEqual(result["fstype"], "ext4")
            self.assertEqual(result["uuid"], "uuid-backup")
            self.assertEqual(result["options"], "")
            self.assertIs(result["executable"], True)
            for key in ("readOnly", "suid", "deviceNodes", "startup",
                        "allowUserMount"):
                self.assertIs(result[key], False)
            self.assertTrue(w.ulog(), "inspect reads UDisks2 objects")
            self.assertEqual(set(w.methods(w.ulog())), {"GetManagedObjects"})
            self.assertEqual(w.slog(), [])

            hinted = w.request({"cmd": "setMountPoint", "operation": "inspect",
                                "device": "/dev/fake0", "target": TARGET})
            self.assertEqual(hinted["result"]["target"], TARGET)
            custom = w.request({"cmd": "setMountPoint", "operation": "inspect",
                                "device": "/dev/fake0", "target": "/data/My Disk"})
            self.assertEqual(custom["result"]["target"], "/data/My Disk")

            self.assertFail(w.request({
                "cmd": "setMountPoint", "operation": "inspect",
                "device": "/dev/fake1", "target": ""}), "unsupported-filesystem")
            for device in ("/dev/../etc", "/dev/fake9", "sda1"):
                self.assertFail(w.request({
                    "cmd": "setMountPoint", "operation": "inspect",
                    "device": device, "target": ""}), "invalid-device")

            for target in ("/etc/data", "/home/user/data", "/tmp/data",
                           "/var/lib/data", "/usr/local/data", "/run/media/user/data",
                           "/mnt", "/media", "/mnt/foo/", "/data/", "/mnt/../etc",
                           "/mnt/bad%name", "/mnt/a//b", "/mnt/a\nb", "/mnt/ disk"):
                self.assertFail(w.request(save_request(target=target)), "invalid-path")
            for bad in ({"readOnly": "yes"}, {"options": 5},
                        {"options": "ro"}, {"options": "uid=1000"},
                        {"options": "compress=zstd;noatime;"}, {"startup": 1}):
                request = save_request()
                request.update(bad)
                self.assertFail(w.request(request), "invalid-options")
            self.assertEqual(w.fstab_entries(), [])
            self.assertNotIn("AddConfigurationItem", w.methods(w.ulog()))

            w.set_mounts([("/dev/other", TARGET, "ext4", "rw,relatime")])
            self.assertFail(w.request(save_request()), "occupied")
            self.assertEqual(w.fstab_entries(), [])
            w.set_mounts([])
            self.assertFail(w.request(save_request(target="/mnt/missing/child")),
                            "invalid-path")
            self.assertEqual(w.fstab_entries(), [])

    def test_inspect_prefills_current_mount_options(self):
        esc = fake_mountstate.escape_mount_field
        line = ("100 1 0:0 / %s ro,noexec,nosuid,nodev,relatime shared:1 - "
                "vfat /dev/fake0 ro,uid=1000,gid=1000,umask=022" % esc(OLD_PATH))
        with World(fake0_type="vfat", mounts=[line]) as w:
            reply = w.request({"cmd": "setMountPoint", "operation": "inspect",
                               "device": "/dev/fake0", "target": ""})
            self.assertIs(reply.get("ok"), True, reply)
            result = reply["result"]
            self.assertIs(result["ok"], True)
            self.assertIs(result["saved"], False)
            self.assertIs(result["managed"], False)
            self.assertEqual(result["target"], "")
            self.assertIs(result["readOnly"], True)
            self.assertIs(result["executable"], False)
            self.assertIs(result["suid"], False)
            self.assertIs(result["deviceNodes"], False)
            self.assertIs(result["startup"], False)
            self.assertIs(result["allowUserMount"], False)
            self.assertEqual(result["options"],
                             "relatime,uid=1000,gid=1000,umask=022")
            self.assertNotIn("AddConfigurationItem", w.methods(w.ulog()))

            w.set_mounts([("/dev/fake0", OLD_PATH, "vfat", "rw,relatime")])
            current = w.request({"cmd": "setMountPoint", "operation": "inspect",
                                 "device": "/dev/fake0", "target": ""})
            live = current["result"]
            self.assertIs(live["readOnly"], False)
            self.assertIs(live["executable"], True)
            self.assertIs(live["suid"], True)
            self.assertIs(live["deviceNodes"], True)
            self.assertEqual(live["options"], "relatime")

        managed_options = ("rw,user,exec,suid,dev,nofail,compress=zstd,"
                           "x-vibranium-managed")
        live_line = ("100 1 0:0 / %s ro,noexec,nosuid,nodev,relatime shared:1 - "
                     "ext4 /dev/fake0 ro,noexec,relatime"
                     % esc("/mnt/Real Disk"))
        with World(fstab=[fstab_entry(directory="/mnt/Saved Disk",
                                      options=managed_options)],
                   mounts=[live_line]) as w:
            reply = w.request({"cmd": "setMountPoint", "operation": "inspect",
                               "device": "/dev/fake0", "target": ""})
            result = reply["result"]
            self.assertIs(result["ok"], True, result)
            self.assertIs(result["saved"], True, result)
            self.assertIs(result["managed"], True, result)
            self.assertEqual(result["target"], "/mnt/Real Disk")
            self.assertIs(result["readOnly"], True)
            self.assertIs(result["executable"], False)
            self.assertIs(result["suid"], False)
            self.assertIs(result["deviceNodes"], False)
            self.assertEqual(result["options"], "relatime")
            self.assertIs(result["startup"], True)
            self.assertIs(result["allowUserMount"], True)

        live_line = ("100 1 0:0 / %s rw,relatime shared:1 - "
                     "ext4 /dev/fake0 rw,relatime" % esc(OLD_PATH))
        with World(fstab=[fstab_entry()], mounts=[live_line]) as w:
            reply = w.request({"cmd": "setMountPoint", "operation": "inspect",
                               "device": "/dev/fake0", "target": ""})
            result = reply["result"]
            self.assertIs(result["ok"], True, result)
            self.assertEqual(result["target"], TARGET)
            self.assertIs(result["readOnly"], False)
            self.assertIs(result["executable"], True)
            self.assertIs(result["suid"], True)
            self.assertIs(result["deviceNodes"], True)
            self.assertEqual(result["options"], "relatime")
            self.assertIs(result["startup"], False)
            self.assertIs(result["allowUserMount"], False)

    def test_inspect_reads_existing_systemd_mount_unit(self):
        request = {"cmd": "setMountPoint", "operation": "inspect",
                   "device": "/dev/fake0", "target": ""}
        with World() as w:
            w.write_mount_unit(
                "mnt-Native.mount", "UUID=uuid-backup", "/mnt/Native",
                "ro,noexec,nosuid,nodev,relatime,nofail", enabled=True)
            result = w.request(request)["result"]
            self.assertIs(result["ok"], True, result)
            self.assertIs(result["saved"], False, result)
            self.assertIs(result["managed"], False, result)
            self.assertEqual(result["target"], "/mnt/Native")
            self.assertIs(result["readOnly"], True)
            self.assertIs(result["executable"], False)
            self.assertIs(result["suid"], False)
            self.assertIs(result["deviceNodes"], False)
            self.assertIs(result["startup"], True)
            self.assertIs(result["allowUserMount"], False)
            self.assertEqual(result["options"], "relatime")
            self.assertEqual(w.slog(), [], "inspect reads no systemd D-Bus state")

        live_line = mount_line("/dev/fake0", "/mnt/Live", "ext4", "rw,relatime")
        with World(mounts=[live_line]) as w:
            w.write_mount_unit(
                "mnt-Native.mount", "UUID=uuid-backup", "/mnt/Native",
                "ro,noexec,relatime")
            result = w.request(request)["result"]
            self.assertIs(result["ok"], True, result)
            self.assertEqual(result["target"], "/mnt/Live")
            self.assertIs(result["readOnly"], False)
            self.assertIs(result["executable"], True)
            self.assertIs(result["suid"], True)
            self.assertIs(result["deviceNodes"], True)
            self.assertIs(result["startup"], False)
            self.assertEqual(result["options"], "relatime")

        live_invalid = mount_line("/dev/fake0", OLD_PATH, "ext4", "rw,relatime")
        with World(mounts=[live_invalid]) as w:
            w.write_mount_unit(
                "mnt-Native.mount", "UUID=uuid-backup", "/mnt/Native",
                "ro,noexec,relatime", enabled=True)
            result = w.request(request)["result"]
            self.assertEqual(result["target"], "/mnt/Native")

        with World() as w:
            w.write_mount_unit("mnt-Native.mount", "UUID=uuid-backup",
                               "/mnt/Native", "rw", enabled=True)
            w.write_mount_unit("mnt-OtherNative.mount", "/dev/fake0",
                               "/mnt/OtherNative", "rw")
            self.assertStructuredFailure(w.request(request), "unit-conflict", saved=False)

        with World(fstab=[fstab_entry()]) as w:
            w.write_mount_unit("mnt-Native.mount", "UUID=uuid-backup",
                               "/mnt/Native", "rw", enabled=True)
            self.assertStructuredFailure(w.request(request), "unit-conflict", saved=False)

    def test_ambiguous_uuid_is_rejected(self):
        with World(fake1_uuid="uuid-backup") as w:
            self.assertFail(w.request({"cmd": "setMountPoint", "operation": "inspect",
                                       "device": "/dev/fake0", "target": ""}),
                            "ambiguous-device")
            self.assertFail(w.request(save_request()), "ambiguous-device")
            self.assertEqual(w.fstab_entries(), [])


class SaveFlows(MountPointCase):
    def test_unmounted_save_start_verify_and_update(self):
        with World() as w:
            request = save_request(readOnly=True, executable=True, suid=True,
                                   deviceNodes=True, startup=False,
                                   allowUserMount=True,
                                   options="compress=zstd;noatime")
            result = self.assertMounted(w.request(request))
            self.assertEqual(result["oldPath"], "")
            entries = w.fstab_entries()
            self.assertEqual(len(entries), 1, entries)
            entry = entries[0]
            self.assertEqual(entry["device"], "/dev/fake0")
            self.assertEqual(entry["fsname"], "UUID=uuid-backup")
            self.assertEqual(entry["dir"], TARGET)
            self.assertEqual(entry["type"], "ext4")
            self.assertEqual(entry["freq"], 0)
            self.assertEqual(entry["passno"], 0)
            initial_options = ("ro,user,exec,suid,dev,noauto,compress=zstd,noatime,"
                               "x-vibranium-managed")
            self.assertEqual(entry["opts"], initial_options)

            ulog = w.ulog()
            adds = [record for record in ulog
                    if record.get("method") == "AddConfigurationItem"]
            self.assertEqual(len(adds), 1, ulog)
            self.assertEqual(adds[0]["object"],
                             "/org/freedesktop/UDisks2/block_devices/fake0")
            self.assertEqual(adds[0]["args"][0][0], "fstab")
            self.assertEqual(text_value(adds[0]["args"][0][1]["dir"]), TARGET)
            self.assertEqual(text_value(adds[0]["args"][0][1]["fsname"]),
                             "UUID=uuid-backup")
            self.assertEqual(adds[0]["args"][1].get("auth.no_user_interaction"),
                             False)
            self.assertNotIn("UpdateConfigurationItem", w.methods(ulog))
            self.assertNotIn("RemoveConfigurationItem", w.methods(ulog))

            slog = w.slog()
            methods = w.methods(slog)
            self.assertIn("Reload", methods)
            starts = [record for record in slog
                      if record.get("method") == "StartUnit"]
            self.assertEqual(len(starts), 1, slog)
            self.assertEqual(starts[0]["name"], TARGET_UNIT)
            self.assertEqual(starts[0]["mode"], "fail")
            self.assertLess(methods.index("Reload"),
                            methods.index("StartUnit"))
            self.assertNotIn("StartTransientUnit", methods)

            mounts = w.find_mount(TARGET)
            self.assertEqual(len(mounts), 1, mounts)
            self.assertEqual(mounts[0]["target"],
                             fake_mountstate.escape_mount_field(TARGET))
            self.assertEqual(mounts[0]["source"], "/dev/fake0")
            self.assertEqual(mounts[0]["fstype"], "ext4")
            self.assertIn("noauto", mounts[0]["super_options"])

            inspected = w.request({
                "cmd": "setMountPoint", "operation": "inspect",
                "device": "/dev/fake0", "target": ""})
            self.assertEqual(inspected["result"]["saved"], True)
            self.assertEqual(inspected["result"]["managed"], True)
            self.assertEqual(inspected["result"]["target"], TARGET)
            self.assertEqual(inspected["result"]["options"],
                             "relatime,compress=zstd,noatime")
            for key in ("readOnly", "executable", "suid", "deviceNodes",
                        "allowUserMount"):
                self.assertEqual(inspected["result"][key], True)

            w.clear_logs()
            live_before = w.find_mount(TARGET)
            update = save_request(readOnly=False, executable=False, suid=False,
                                  deviceNodes=False, startup=True,
                                  options="strictatime")
            result = self.assertMounted(w.request(update), outcome="unchanged")
            self.assertEqual(result["oldPath"], TARGET)
            entries = w.fstab_entries()
            self.assertEqual(len(entries), 1)
            self.assertEqual(entries[0]["opts"],
                             "rw,noexec,nosuid,nodev,nofail,strictatime,"
                             "x-vibranium-managed")
            ulog = w.ulog()
            updates = [record for record in ulog
                       if record.get("method") == "UpdateConfigurationItem"]
            self.assertEqual(len(updates), 1, ulog)
            self.assertEqual(text_value(updates[0]["args"][0][1]["opts"]),
                             initial_options)
            self.assertEqual(updates[0]["args"][2].get("auth.no_user_interaction"),
                             False)
            self.assertNotIn("AddConfigurationItem", w.methods(ulog))
            self.assertNotIn("StartUnit", w.methods(w.slog()))
            self.assertEqual(w.find_mount(TARGET), live_before)
            inspected = w.request({
                "cmd": "setMountPoint", "operation": "inspect",
                "device": "/dev/fake0", "target": ""})
            self.assertEqual(inspected["result"]["startup"], True)
            self.assertEqual(inspected["result"]["allowUserMount"], False)
            # The live mount still has its original options, so inspect reports
            # those instead of the edited fstab values.
            self.assertEqual(inspected["result"]["readOnly"], True)
            self.assertEqual(inspected["result"]["executable"], True)
            self.assertEqual(inspected["result"]["suid"], True)
            self.assertEqual(inspected["result"]["deviceNodes"], True)
            self.assertEqual(inspected["result"]["options"],
                             "relatime,compress=zstd,noatime")

            # Saving identical settings again must not rewrite fstab or reload
            # systemd, so it cannot trigger another authorization prompt.
            w.clear_logs()
            result = self.assertMounted(w.request(update), outcome="unchanged")
            self.assertNotIn("AddConfigurationItem", w.methods(w.ulog()))
            self.assertNotIn("UpdateConfigurationItem", w.methods(w.ulog()))
            slog = w.slog()
            for method in ("Reload", "StartUnit", "StartTransientUnit"):
                self.assertNotIn(method, w.methods(slog))

    def test_legacy_relatime_managed_entry_loads_as_option(self):
        legacy = "rw,noexec,nosuid,nodev,relatime,noauto,x-vibranium-managed"
        with World(fstab=[fstab_entry(options=legacy)]) as w:
            reply = w.request({
                "cmd": "setMountPoint", "operation": "inspect",
                "device": "/dev/fake0", "target": ""})
            self.assertIs(reply.get("ok"), True, reply)
            result = reply["result"]
            self.assertIs(result["ok"], True, result)
            self.assertIs(result["saved"], True, result)
            self.assertEqual(result["options"], "relatime")
            self.assertIs(result["startup"], False)
            self.assertIs(result["readOnly"], False)
            self.assertIs(result["allowUserMount"], False)

    def test_vfat_mount_options_and_mounted_same_path(self):
        with World(fake0_type="vfat",
                   mounts=[("/dev/fake0", TARGET, "vfat", "rw,relatime")]) as w:
            request = save_request(readOnly=True, startup=True, allowUserMount=True,
                                   options="uid=1000, gid=1000, umask=022")
            result = self.assertMounted(w.request(request), outcome="unchanged")
            self.assertEqual(result["oldPath"], "")
            entries = w.fstab_entries()
            self.assertEqual(len(entries), 1)
            self.assertEqual(entries[0]["type"], "vfat")
            self.assertEqual(
                entries[0]["opts"],
                "ro,user,noexec,nosuid,nodev,nofail,uid=1000,gid=1000,"
                "umask=022,x-vibranium-managed")
            self.assertNotIn("StartUnit", w.methods(w.slog()))
            self.assertEqual(len(w.find_mount(TARGET)), 1)
            inspected = w.request({
                "cmd": "setMountPoint", "operation": "inspect",
                "device": "/dev/fake0", "target": ""})
            self.assertEqual(inspected["result"]["saved"], True)
            self.assertEqual(inspected["result"]["options"], "relatime")
            self.assertEqual(inspected["result"]["readOnly"], False)
            self.assertEqual(inspected["result"]["executable"], True)
            self.assertEqual(inspected["result"]["suid"], True)
            self.assertEqual(inspected["result"]["deviceNodes"], True)
            self.assertEqual(inspected["result"]["startup"], True)
            self.assertEqual(inspected["result"]["allowUserMount"], True)
            self.assertFail(w.request(save_request(
                readOnly=True, startup=True,
                options="uid=1000,umask=022,dmask=022")), "invalid-options")
            self.assertEqual(len(w.fstab_entries()), 1)

    def test_config_errors_and_client_timeout_are_distinct(self):
        with World() as w:
            for mode, code, text in (
                    ("denied", "authorization-denied", "Authorization was denied."),
                    ("dismissed", "authorization-dismissed", "Authorization was dismissed."),
                    ("timeout", "timeout", "timed out"),
                    ("error", "config-failed", "Simulated configuration failure")):
                with self.subTest(mode=mode):
                    w.clear_logs()
                    w.set_udisks(configMode=mode)
                    error = self.assertFail(w.request(save_request()), code)
                    self.assertIn(text, error["message"])
                    self.assertEqual(w.fstab_entries(), [])
                    self.assertNotIn("Reload", w.methods(w.slog()))
                    self.assertNotIn("StartUnit", w.methods(w.slog()))
            w.set_udisks(configMode="normal")

        with World() as w:
            w.set_udisks(configMode="apply-timeout")
            self.assertMounted(w.request(save_request()))
            self.assertEqual(len(w.fstab_entries()), 1)
            self.assertIn("Reload", w.methods(w.slog()))
            self.assertIn("StartUnit", w.methods(w.slog()))

        with World() as w:
            w.set_udisks(configDelayMs=300)
            self.assertMounted(w.request(
                save_request(),
                env_extra={"VB_FILE_MANAGER_MOUNT_TIMEOUT_MS": "50"}))
            self.assertEqual(len(w.fstab_entries()), 1)
            self.assertIn("AddConfigurationItem", w.methods(w.ulog()))
            self.assertIn("Reload", w.methods(w.slog()))
            self.assertIn("StartUnit", w.methods(w.slog()))

    def test_mount_start_failures_report_saved_and_reconcile(self):
        with World() as w:
            for mode, code, text in (
                    ("failed", "mount-failed", "The mount unit failed."),
                    ("unverified", "mount-unverified", "could not be verified"),
                    ("denied", "authorization-denied", "Authorization was denied."),
                    ("dismissed", "authorization-dismissed", "Authorization was dismissed."),
                    ("error", "mount-failed", "Simulated systemd failure"),
                    ("timeout", "timeout", "timed out")):
                with self.subTest(mode=mode):
                    w.clear_logs()
                    w.set_systemd(startMode=mode)
                    reply = w.request(save_request())
                    result = self.assertStructuredFailure(reply, code, saved=True)
                    self.assertIs(result.get("restored"), False)
                    self.assertIn(text, result["message"])
                    self.assertIn("saved configuration remains", result["message"])
                    self.assertEqual(len(w.fstab_entries()), 1)
                    self.assertEqual(w.find_mount(TARGET), [])
                    self.assertNotIn("StartTransientUnit", w.methods(w.slog()))
            w.set_systemd(startMode="timeout-apply")
            self.assertMounted(w.request(save_request()))
            self.assertEqual(len(w.find_mount(TARGET)), 1)

        with World() as w:
            for mode, code in (("denied", "authorization-denied"),
                               ("dismissed", "authorization-dismissed"),
                               ("error", "reload-failed"),
                               ("timeout", "timeout")):
                with self.subTest(reload=mode):
                    w.clear_logs()
                    w.set_systemd(reloadMode=mode)
                    reply = w.request(save_request())
                    result = self.assertStructuredFailure(reply, code, saved=True)
                    self.assertIn("saved configuration remains", result["message"])
                    self.assertEqual(len(w.fstab_entries()), 1)
                    self.assertNotIn("StartUnit", w.methods(w.slog()))
            w.set_systemd(reloadMode="apply-timeout")
            self.assertMounted(w.request(save_request()))
            self.assertEqual(len(w.find_mount(TARGET)), 1)

    def test_fstab_manual_entries_and_conflicts(self):
        unrelated = fstab_entry(device="/dev/other", fsname="UUID=other",
                                directory="/mnt/Other", options="defaults")
        fake1 = fstab_entry(device="/dev/fake1", fsname="/dev/fake1",
                            directory="/mnt/Vault", fstype="ext4",
                            options="noauto")
        with World(fstab=[unrelated, fake1]) as w:
            self.assertMounted(w.request(save_request(target="/mnt/Data")),
                               target="/mnt/Data")
            entries = w.fstab_entries()
            by_device = {entry["device"]: entry for entry in entries}
            self.assertIn("/dev/fake0", by_device)
            self.assertIn("/dev/other", by_device)
            self.assertIn("/dev/fake1", by_device)
            self.assertEqual(by_device["/dev/other"]["dir"], "/mnt/Other")
            self.assertEqual(by_device["/dev/other"]["opts"], "defaults")
            self.assertEqual(by_device["/dev/fake1"]["dir"], "/mnt/Vault")

        with World(fstab=[fstab_entry(device="/dev/fake0",
                                      fsname="/dev/fake0",
                                      directory="/mnt/Manual",
                                      options="rw,relatime")]) as w:
            inspected = w.request({
                "cmd": "setMountPoint", "operation": "inspect",
                "device": "/dev/fake0", "target": ""})
            self.assertIs(inspected["result"]["saved"], False)
            self.assertFail(w.request(save_request(target="/mnt/Data")),
                            "fstab-conflict")
            self.assertEqual(len(w.fstab_entries()), 1)
            self.assertNotIn("AddConfigurationItem", w.methods(w.ulog()))

        with World(fstab=[fstab_entry(device="/dev/fake1",
                                      fsname="UUID=other",
                                      directory=TARGET,
                                      options="rw")]) as w:
            self.assertFail(w.request(save_request()), "fstab-conflict")
            self.assertEqual(len(w.fstab_entries()), 1)

        with World(fstab=[fstab_entry(options=MANAGED_OPTIONS + ",x-systemd.automount")]) as w:
            inspected = w.request({
                "cmd": "setMountPoint", "operation": "inspect",
                "device": "/dev/fake0", "target": ""})
            self.assertIs(inspected["ok"], True)
            self.assertIs(inspected["result"]["ok"], False)
            self.assertEqual(inspected["result"]["code"], "fstab-conflict")
            self.assertFail(w.request(save_request()), "fstab-conflict")
            self.assertNotIn("UpdateConfigurationItem", w.methods(w.ulog()))

    def test_native_systemd_units_conflict_and_survive(self):
        unrelated = {
            "name": "mnt-Other.mount", "loadState": "loaded",
            "activeState": "active", "subState": "mounted",
            "fragmentPath": "/etc/systemd/system/mnt-Other.mount",
            "sourcePath": "/etc/systemd/system/mnt-Other.mount",
            "mountProps": {"Where": "/mnt/Other", "What": "/dev/other",
                           "Type": "ext4", "Options": "rw"},
        }
        with World(seed_units=[unrelated]) as w:
            self.assertMounted(w.request(save_request()))
            unit, mount = w.systemd_props("mnt-Other.mount")
            self.assertEqual(unit.get("LoadState"), "loaded")
            self.assertEqual(unit.get("ActiveState"), "active")
            self.assertEqual(unit.get("SubState"), "mounted")
            self.assertEqual(mount.get("Where"), "/mnt/Other")
            self.assertEqual(mount.get("What"), "/dev/other")
            self.assertEqual(mount.get("Options"), "rw")

        native_target = {
            "name": TARGET_UNIT, "loadState": "loaded",
            "activeState": "inactive", "subState": "dead",
            "fragmentPath": "/etc/systemd/system/" + TARGET_UNIT,
            "sourcePath": "/etc/systemd/system/" + TARGET_UNIT,
            "mountProps": {"Where": TARGET, "What": "/dev/fake0",
                           "Type": "ext4", "Options": MANAGED_OPTIONS},
        }
        with World(seed_units=[native_target]) as w:
            self.assertFail(w.request(save_request()), "unit-conflict")
            self.assertEqual(w.fstab_entries(), [])
            unit, mount = w.systemd_props(TARGET_UNIT)
            self.assertEqual(unit.get("FragmentPath"),
                             "/etc/systemd/system/" + TARGET_UNIT)
            self.assertEqual(mount.get("Where"), TARGET)

        other_where = {
            "name": "mnt-Old.mount", "loadState": "loaded",
            "activeState": "inactive", "subState": "dead",
            "fragmentPath": "/etc/systemd/system/mnt-Old.mount",
            "sourcePath": "/etc/systemd/system/mnt-Old.mount",
            "mountProps": {"Where": TARGET, "What": "/dev/sdz",
                           "Type": "ext4", "Options": "rw"},
        }
        with World(seed_units=[other_where]) as w:
            self.assertFail(w.request(save_request()), "unit-conflict")
            self.assertEqual(w.fstab_entries(), [])

        automount = {
            "name": "mnt-Example\\x20Disk.automount",
            "loadState": "loaded", "activeState": "active",
            "subState": "waiting", "fragmentPath": "/etc/systemd/system/a.automount",
            "sourcePath": "/etc/systemd/system/a.automount",
            "automountWhere": TARGET,
        }
        with World(seed_units=[automount]) as w:
            self.assertFail(w.request(save_request()), "unit-conflict")
            self.assertEqual(w.fstab_entries(), [])


class MoveFlows(MountPointCase):
    def test_confirm_move_then_move_and_move_validation(self):
        with World(mounts=[("/dev/fake0", OLD_PATH, "ext4", "rw,relatime")]) as w:
            reply = w.request(save_request())
            result = self.assertMounted(reply, outcome="confirmMove")
            self.assertEqual(result["oldPath"], OLD_PATH)
            self.assertEqual(len(w.fstab_entries()), 1)
            self.assertEqual(len(w.find_mount(OLD_PATH)), 1)
            self.assertEqual(w.find_mount(TARGET), [])
            self.assertNotIn("Unmount", w.methods(w.ulog()))
            self.assertNotIn("StartUnit", w.methods(w.slog()))
            self.assertIn("Reload", w.methods(w.slog()))

            mismatched = w.request({
                "cmd": "setMountPoint", "operation": "move",
                "device": "/dev/fake0", "target": TARGET, "oldPath": OLD_PATH,
                "readOnly": True, "executable": False, "suid": False,
                "deviceNodes": False, "startup": False,
                "options": ""})
            self.assertFail(mismatched, "config-changed")
            bad_old = w.request({
                "cmd": "setMountPoint", "operation": "move",
                "device": "/dev/fake0", "target": TARGET, "oldPath": "/etc/foo",
                "readOnly": False, "executable": False, "suid": False,
                "deviceNodes": False, "startup": False,
                "options": ""})
            self.assertFail(bad_old, "invalid-path")
            same_old = w.request({
                "cmd": "setMountPoint", "operation": "move",
                "device": "/dev/fake0", "target": TARGET, "oldPath": TARGET,
                "readOnly": False, "executable": False, "suid": False,
                "deviceNodes": False, "startup": False,
                "options": ""})
            self.assertFail(same_old, "invalid-path")
            changed_old = w.request({
                "cmd": "setMountPoint", "operation": "move",
                "device": "/dev/fake0", "target": TARGET,
                "oldPath": "/run/media/user/Other",
                "readOnly": False, "executable": False, "suid": False,
                "deviceNodes": False, "startup": False,
                "options": ""})
            self.assertFail(changed_old, "mount-changed")
            self.assertEqual(len(w.find_mount(OLD_PATH)), 1)
            self.assertNotIn("Unmount", w.methods(w.ulog()))

            w.clear_logs()
            moved = w.request({
                "cmd": "setMountPoint", "operation": "move",
                "device": "/dev/fake0", "target": TARGET, "oldPath": OLD_PATH,
                "readOnly": False, "executable": False, "suid": False,
                "deviceNodes": False, "startup": False,
                "options": ""})
            self.assertMounted(moved)
            self.assertEqual(moved["result"]["oldPath"], OLD_PATH)
            ulog = w.ulog()
            unmounts = [record for record in ulog
                        if record.get("method") == "Unmount"]
            self.assertEqual(len(unmounts), 1, ulog)
            self.assertEqual(
                unmounts[0]["args"][0].get("auth.no_user_interaction"), False)
            slog = w.slog()
            starts = [record for record in slog
                      if record.get("method") == "StartUnit"]
            self.assertEqual(len(starts), 1, slog)
            self.assertEqual(starts[0]["name"], TARGET_UNIT)
            self.assertEqual(w.find_mount(OLD_PATH), [])
            mounts = w.find_mount(TARGET)
            self.assertEqual(len(mounts), 1)
            self.assertEqual(mounts[0]["source"], "/dev/fake0")
            self.assertEqual(len(w.fstab_entries()), 1)
            self.assertEqual(w.fstab_entries()[0]["dir"], TARGET)

    def _move_seed(self):
        return {
            "fstab": [fstab_entry()],
            "mounts": [("/dev/fake0", OLD_PATH, "ext4", "rw,relatime")],
            "seed_units": [{
                "name": TARGET_UNIT, "loadState": "loaded",
                "activeState": "inactive", "subState": "dead",
                "fragmentPath": "/run/systemd/generator/" + TARGET_UNIT,
                "sourcePath": "/etc/fstab", "generated": True,
                "mountProps": {"Where": TARGET, "What": "UUID=uuid-backup",
                               "Type": "ext4", "Options": MANAGED_OPTIONS},
            }],
        }

    def _move_request(self):
        return {
            "cmd": "setMountPoint", "operation": "move",
            "device": "/dev/fake0", "target": TARGET, "oldPath": OLD_PATH,
            "readOnly": False, "executable": False, "suid": False,
            "deviceNodes": False, "startup": False,
            "options": "",
        }

    def test_move_unmount_errors_and_apply_timeout(self):
        with World(**self._move_seed()) as w:
            for mode, code, text in (
                    ("busy", "unmount-failed", "busy"),
                    ("denied", "authorization-denied", "Authorization was denied."),
                    ("dismissed", "authorization-dismissed",
                     "Authorization was dismissed."),
                    ("timeout", "timeout", "timed out"),
                    ("error", "unmount-failed", "Simulated unmount failure")):
                with self.subTest(mode=mode):
                    w.clear_logs()
                    w.set_udisks(unmountMode=mode)
                    reply = w.request(self._move_request())
                    result = self.assertStructuredFailure(reply, code, saved=True)
                    self.assertIn(text, result["message"])
                    self.assertIn("saved configuration remains", result["message"])
                    self.assertEqual(len(w.find_mount(OLD_PATH)), 1)
                    self.assertEqual(w.find_mount(TARGET), [])
                    self.assertNotIn("StartUnit", w.methods(w.slog()))
                    self.assertNotIn("StartTransientUnit", w.methods(w.slog()))
                    self.assertEqual(len(w.fstab_entries()), 1)
            w.clear_logs()
            w.set_udisks(unmountMode="apply-timeout")
            moved = w.request(self._move_request())
            self.assertMounted(moved)
            self.assertEqual(w.find_mount(OLD_PATH), [])
            self.assertEqual(len(w.find_mount(TARGET)), 1)

    def test_move_mount_failure_restores_previous_mount(self):
        with World(**self._move_seed()) as w:
            w.set_systemd(startMode="failed")
            reply = w.request(self._move_request())
            result = self.assertStructuredFailure(reply, "mount-failed", saved=True)
            self.assertIs(result["restored"], True)
            self.assertIn("previous mount at %s was restored" % OLD_PATH,
                          result["message"])
            self.assertIn("saved configuration remains", result["message"])
            self.assertEqual(w.find_mount(TARGET), [])
            mounts = w.find_mount(OLD_PATH)
            self.assertEqual(len(mounts), 1)
            self.assertEqual(mounts[0]["source"], "/dev/fake0")
            self.assertEqual(len(w.fstab_entries()), 1)
            self.assertEqual(w.fstab_entries()[0]["dir"], TARGET)
            transient = [record for record in w.slog()
                         if record.get("method") == "StartTransientUnit"]
            self.assertEqual(len(transient), 1, w.slog())
            self.assertEqual(transient[0]["name"], OLD_UNIT)
            props = transient[0]["properties"]
            self.assertEqual(props.get("Where"), OLD_PATH)
            self.assertEqual(props.get("What"), "UUID=uuid-backup")
            self.assertEqual(props.get("Type"), "ext4")
            self.assertIn("rw", props.get("Options", ""))

        with World(**self._move_seed()) as w:
            w.set_systemd(startMode="failed", transientMode="denied")
            reply = w.request(self._move_request())
            result = self.assertStructuredFailure(reply, "mount-failed", saved=True)
            self.assertIs(result["restored"], False)
            self.assertIn("could not be restored", result["message"])
            self.assertIn("Authorization was denied.", result["message"])
            self.assertIn("saved configuration remains", result["message"])
            self.assertEqual(w.find_mount(OLD_PATH), [])
            self.assertEqual(w.find_mount(TARGET), [])
            self.assertEqual(len(w.fstab_entries()), 1)
            self.assertIn("StartTransientUnit", w.methods(w.slog()))

    def test_move_restore_reloads_stale_old_generated_unit(self):
        with World(**self._move_seed()) as w:
            w.set_systemd(startMode="failed", transientMode="exists-once")
            reply = w.request(self._move_request())
            result = self.assertStructuredFailure(reply, "mount-failed", saved=True)
            self.assertIs(result["restored"], True)
            self.assertIn("previous mount at %s was restored" % OLD_PATH,
                          result["message"])
            self.assertEqual(w.find_mount(TARGET), [])
            mounts = w.find_mount(OLD_PATH)
            self.assertEqual(len(mounts), 1)
            self.assertEqual(mounts[0]["source"], "/dev/fake0")
            methods = w.methods(w.slog())
            self.assertGreaterEqual(methods.count("StartTransientUnit"), 2, w.slog())
            self.assertIn("Reload", methods, w.slog())
            self.assertLess(methods.index("StartTransientUnit"),
                            methods.index("Reload"))
            last_transient = [record for record in w.slog()
                              if record.get("method") == "StartTransientUnit"][-1]
            self.assertEqual(last_transient["name"], OLD_UNIT)
            self.assertEqual(last_transient["properties"].get("Where"), OLD_PATH)
            self.assertEqual(last_transient["properties"].get("What"),
                             "UUID=uuid-backup")

        with World(**self._move_seed()) as w:
            w.set_systemd(startMode="failed", transientMode="exists-once",
                          reloadMode="denied")
            reply = w.request(self._move_request())
            result = self.assertStructuredFailure(reply, "mount-failed", saved=True)
            self.assertIs(result["restored"], False)
            self.assertIn("could not be restored", result["message"])
            self.assertIn("Authorization was denied.", result["message"])
            self.assertEqual(w.find_mount(OLD_PATH), [])
            self.assertEqual(w.find_mount(TARGET), [])
            methods = w.methods(w.slog())
            self.assertEqual(methods.count("StartTransientUnit"), 1, w.slog())
            self.assertIn("Reload", methods, w.slog())


class CancellationFlows(MountPointCase):
    def test_cancel_before_state_change_stops_without_writes(self):
        with World() as w:
            w.set_udisks(objectDelayMs=500)
            backend = w.live_backend()
            try:
                request_id = backend.send(save_request())
                w.wait_log(w.udisks_log, "GetManagedObjects")
                cancel_id = backend.send({"cmd": "cancel", "target": request_id})
                reply = backend.wait_reply(request_id)
                self.assertFail(reply, "cancelled")
                cancel_reply = backend.wait_reply(cancel_id)
                self.assertIs(cancel_reply.get("ok"), True, cancel_reply)
                self.assertIs(cancel_reply["result"].get("cancelled"), True)
            finally:
                stderr = backend.close()
            self.assert_no_stderr(stderr)
            self.assertEqual(w.fstab_entries(), [])
            methods = w.methods(w.ulog())
            for forbidden in ("AddConfigurationItem", "UpdateConfigurationItem",
                              "RemoveConfigurationItem", "Unmount"):
                self.assertNotIn(forbidden, methods)
            self.assertNotIn("Reload", w.methods(w.slog()))
            self.assertNotIn("StartUnit", w.methods(w.slog()))

    def test_cancel_while_config_pending_reconciles_and_stops(self):
        with World() as w:
            w.set_udisks(configDelayMs=600, configMode="normal")
            backend = w.live_backend()
            try:
                request_id = backend.send(save_request())
                w.wait_log(w.udisks_log, "AddConfigurationItem")
                cancel_id = backend.send({"cmd": "cancel", "target": request_id})
                reply = backend.wait_reply(request_id, timeout=15)
                result = self.assertStructuredFailure(reply, "cancelled", saved=True)
                self.assertIn("saved configuration remains", result["message"])
                cancel_reply = backend.wait_reply(cancel_id)
                self.assertIs(cancel_reply.get("ok"), True, cancel_reply)
                self.assertIs(cancel_reply["result"].get("cancelled"), True)
            finally:
                stderr = backend.close()
            self.assert_no_stderr(stderr)
            entries = w.fstab_entries()
            self.assertEqual(len(entries), 1)
            self.assertEqual(entries[0]["dir"], TARGET)
            self.assertIn("AddConfigurationItem", w.methods(w.ulog()))
            self.assertNotIn("Reload", w.methods(w.slog()))
            self.assertNotIn("StartUnit", w.methods(w.slog()))
            self.assertEqual(w.find_mount(TARGET), [])


if __name__ == "__main__":
    if not os.access(HARNESS, os.X_OK):
        print("backend harness is not executable: %s" % HARNESS, file=sys.stderr)
        sys.exit(2)
    unittest.main(verbosity=2)
