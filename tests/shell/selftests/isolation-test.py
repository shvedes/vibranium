#!/usr/bin/env python3
"""Isolation regressions: hostile inherited environments stay outside."""
import os
import stat
import sys
import tempfile
import unittest

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                     "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tests/shell"))

from runner import isolation as isolation_mod

HOSTILE = {
    "PATH": "/usr/bin:.:relative/bin:/home/victim/bin",
    "HOME": "/home/victim",
    "XDG_CONFIG_HOME": "/home/victim/.config",
    "XDG_CACHE_HOME": "/home/victim/.cache",
    "WAYLAND_DISPLAY": "wayland-victim",
    "DISPLAY": ":99",
    "HYPRLAND_INSTANCE_SIGNATURE": "victim-sig",
    "DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1000/bus",
    "DBUS_SYSTEM_BUS_ADDRESS": "unix:path=/var/run/dbus/system_bus_socket",
    "QT_QPA_PLATFORMTHEME": "victim-theme",
    "XDG_CURRENT_DESKTOP": "Hyprland",
    "GSETTINGS_BACKEND": "keyfile",
    "PULSE_SERVER": "unix:/run/user/1000/pulse/native",
    "PIPEWIRE_RUNTIME_DIR": "/run/user/1000",
    "CUPS_SERVER": "victim-cups",
    "VIBRANIUM_FILE_MANAGER_BACKEND": "/home/victim/.local/lib/vibranium/current/bin/vb-app-file-manager",
    "VIBRANIUM_NATIVE_ROOT": "/home/victim/.local/lib/vibranium",
    "LD_PRELOAD": "/home/victim/evil.so",
    "LD_LIBRARY_PATH": "/home/victim/lib",
    "SSH_AUTH_SOCK": "/run/user/1000/keyring/ssh",
    "QML2_IMPORT_PATH": "/home/victim/qml",
}


class IsolationCase(unittest.TestCase):
    def setUp(self):
        self.parent = tempfile.mkdtemp(prefix="vb-iso-test-")
        self.root = isolation_mod.make_private_root(self.parent, "target")

    def test_hostile_session_never_reaches_target(self):
        env = isolation_mod.build_env(HOSTILE, self.root,
                                      bus_address="unix:path=" + self.root + "/run/bus")
        for key in ("WAYLAND_DISPLAY", "DISPLAY", "HYPRLAND_INSTANCE_SIGNATURE",
                    "XDG_CURRENT_DESKTOP", "GSETTINGS_BACKEND", "CUPS_SERVER",
                    "QT_QPA_PLATFORMTHEME", "LD_PRELOAD", "LD_LIBRARY_PATH",
                    "SSH_AUTH_SOCK", "QML2_IMPORT_PATH", "DBUS_SYSTEM_BUS_ADDRESS"):
            self.assertNotIn(key, env, f"{key} leaked into the target environment")
        self.assertNotIn("victim", env.get("VIBRANIUM_FILE_MANAGER_BACKEND", ""))
        self.assertNotIn("victim", env.get("VIBRANIUM_NATIVE_ROOT", ""))
        self.assertEqual(env["HOME"], os.path.join(self.root, "home"))
        for var, sub in (("XDG_CONFIG_HOME", "config"), ("XDG_CACHE_HOME", "cache"),
                         ("XDG_STATE_HOME", "state"), ("XDG_DATA_HOME", "data"),
                         ("XDG_RUNTIME_DIR", "run"), ("TMPDIR", "tmp")):
            self.assertEqual(env[var], os.path.join(self.root, sub), var)
            self.assertTrue(os.path.isdir(env[var]), var)
        self.assertTrue(env["DBUS_SESSION_BUS_ADDRESS"].startswith("unix:path=" + self.root))
        self.assertEqual(env["PIPEWIRE_RUNTIME_DIR"], os.path.join(self.root, "run"))
        self.assertIn(self.root, env["PULSE_SERVER"])
        self.assertEqual(env["QT_QPA_PLATFORM"], "offscreen")
        self.assertEqual(env["TZ"], "UTC")
        self.assertEqual(env["LC_ALL"], "C.UTF-8")
        self.assertTrue(env["VIBRANIUM_NATIVE_ROOT"].startswith(self.root))
        self.assertTrue(env["VIBRANIUM_STATE"].startswith(self.root))

    def test_paths_are_absolute_and_system_only(self):
        env = isolation_mod.build_env(HOSTILE, self.root)
        entries = env["PATH"].split(":")
        for entry in entries:
            self.assertTrue(os.path.isabs(entry), entry)
            self.assertNotEqual(entry, ".")
        self.assertIn("/usr/bin", entries)

    def test_private_dirs_are_private(self):
        for sub in isolation_mod.PRIVATE_DIRS:
            mode = stat.S_IMODE(os.stat(os.path.join(self.root, sub)).st_mode)
            self.assertEqual(mode, 0o700, sub)
        mode = stat.S_IMODE(os.stat(self.root).st_mode)
        self.assertEqual(mode, 0o700)

    def test_host_home_path_entries_are_dropped(self):
        # The installed generation links native binaries into
        # ~/.local/bin; a target must only resolve this run's artifacts.
        home = tempfile.mkdtemp(prefix="vb-iso-home-")
        self.addCleanup(__import__("shutil").rmtree, home, ignore_errors=True)
        tools = os.path.join(home, "bin")
        os.makedirs(tools)
        env = isolation_mod.build_env(
            {"PATH": tools + ":/usr/bin", "HOME": home}, self.root)
        entries = env["PATH"].split(":")
        self.assertNotIn(tools, entries, "host home PATH entry survived isolation")
        self.assertIn("/usr/bin", entries)

    def test_qpa_platform_theme_config_cannot_be_inherited(self):
        # The inherited qt5ct/gtk theme config lives under the *host*
        # XDG_CONFIG_HOME; with a private one and no platformtheme
        # variable there is nothing for Qt to discover.
        env = isolation_mod.build_env(HOSTILE, self.root)
        self.assertFalse(os.path.exists(os.path.join(env["XDG_CONFIG_HOME"], "qt5ct")))
        self.assertNotIn("QT_QPA_PLATFORMTHEME", env)


def main():
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(IsolationCase)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    out = os.environ.get("SHELL_TEST_RESULTS", "")
    # Fail closed on a zero-case run: success with no cases
    # executed demonstrates nothing.
    ok = result.wasSuccessful() and result.testsRun > 0
    if out:
        status = "PASS" if ok else "FAIL"
        try:
            from runner.collector import write_internal_counts
            write_internal_counts(
                out, kind="selftest", checks=result.testsRun,
                failed=len(result.failures) + len(result.errors),
                skipped=len(result.skipped), wrapper_rows=1,
                wrapper_failed_rows=0 if ok else 1)
        except OSError:
            pass
        with open(out, "a") as fh:
            fh.write(f"{status}\tsummary\tisolation regressions\t{result.testsRun} cases\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
