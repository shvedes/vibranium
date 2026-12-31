#!/usr/bin/env python3
"""Drive the file manager's application service over the JSON-lines protocol.

The fixture owns an isolated XDG tree, so application discovery, MIME
resolution and launching are exercised against known desktop entries instead of
whatever the host happens to have installed. It covers:

  * filtering of hidden, TryExec-less and NoDisplay entries
  * association lookup through mimeapps.list, including inode/directory
  * multi-selection intersection and an unknown path
  * Exec field codes (%f, %F, %u), paths with spaces and '&', argv boundaries
    (%u accepts a local path; either form is permitted for local files)
  * a stale application id, install and removal while the process runs
"""

import base64
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time

BINARY = sys.argv[1]
ROOT = pathlib.Path(tempfile.mkdtemp(prefix="vb-fm-open-with."))
DATA = ROOT / "data"
CONFIG = ROOT / "config"
SYSTEM = ROOT / "system"
OUT = ROOT / "out"
FILES = ROOT / "files"
APPS = DATA / "applications"
BIN = ROOT / "bin"


def path_key(path):
    return base64.urlsafe_b64encode(os.fsencode(path)).decode().rstrip("=")



def write(path, text, mode=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    if mode is not None:
        path.chmod(mode)


def desktop(stem, name, exec_line, mime=None, extra=""):
    body = "[Desktop Entry]\nType=Application\nName=%s\nExec=%s\nIcon=utilities-terminal\n" % (
        name, exec_line)
    if mime:
        body += "MimeType=%s;\n" % mime
    body += extra
    write(APPS / (stem + ".desktop"), body)


def associations(text):
    write(CONFIG / "mimeapps.list", "[Added Associations]\n" + text)


def start():
    env = os.environ.copy()
    env.update({
        "HOME": str(ROOT / "home"),
        "XDG_DATA_HOME": str(DATA),
        "XDG_CONFIG_HOME": str(CONFIG),
        # The system data dirs carry the shared-mime-info database; without
        # them no file can be typed at all. Fixture assertions below name only
        # the entries this fixture installs.
        "XDG_DATA_DIRS": "%s:%s:%s" % (DATA, SYSTEM, "/usr/share"),
        "XDG_CURRENT_DESKTOP": "Hyprland",
        # D-Bus activation cannot reach a bus, so the DBus-only fixture entry
        # fails at launch instead of starting something on the real session.
        "DBUS_SESSION_BUS_ADDRESS": "unix:path=%s" % (ROOT / "no-bus"),
        "VB_PROBE_OUT": str(OUT),
        "PATH": str(BIN) + os.pathsep + env.get("PATH", "/usr/bin:/bin"),
        "LANG": "C.UTF-8",
    })
    (ROOT / "home").mkdir(exist_ok=True)
    return subprocess.Popen([BINARY, "--vb-backend"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True, env=env)


def read_reply(proc):
    while True:
        line = proc.stdout.readline()
        if not line:
            raise SystemExit("backend exited: " + proc.stderr.read())
        message = json.loads(line)
        # The device monitor follows the host mount table; unrelated mount
        # activity while the suite runs must not break request/reply waits.
        if message.get("event") in ("ready", "devicesChanged"):
            continue
        return message


def call(proc, ident, command, **args):
    args.update({"id": ident, "cmd": command, "interactive": True})
    proc.stdin.write(json.dumps(args) + "\n")
    proc.stdin.flush()
    return read_reply(proc)


def ids(reply):
    return [app["id"] for app in reply["result"]["apps"]]


FIXTURE = ("alpha-probe.desktop", "beta-batch.desktop", "gamma-uri.desktop",
           "late-app.desktop")


def fixture_ids(reply):
    return [ident for ident in ids(reply) if ident in FIXTURE]


def wait_for(predicate, message):
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.05)
    raise SystemExit(message)


def wait_argv(expected):
    target = OUT / "argv.txt"
    wait_for(target.exists, "the application was never launched")

    def matches():
        if not target.exists():
            return False
        try:
            return target.read_text(encoding="utf-8").splitlines() == expected
        except OSError:
            return False

    wait_for(matches, "argv was not %r (got %r)" % (
        expected, target.read_text(encoding="utf-8") if target.exists() else "missing"))
    target.unlink()


def expect(condition, message):
    if not condition:
        raise SystemExit(message)


def main():
    OUT.mkdir(parents=True)
    FILES.mkdir(parents=True)
    SYSTEM.mkdir(parents=True)
    BIN.mkdir(parents=True)
    write(OUT / "probe.sh", '#!/bin/sh\nprintf \'%s\\n\' "$@" > "$VB_PROBE_OUT/argv.txt"\n', 0o755)
    write(OUT / "default-probe.sh",
          '#!/bin/sh\nprintf \'%s\\n\' "$@" > "$VB_PROBE_OUT/xdg-argv.txt"\n'
          'printf \'%s\\n\' "$$" > "$VB_PROBE_OUT/xdg-pid.txt"\nsleep 5\n', 0o755)

    note = FILES / "note with space & specials.txt"
    note.write_text("hello\n", encoding="utf-8")
    second = FILES / "second (copy).txt"
    second.write_text("second\n", encoding="utf-8")
    # An ELF binary has a type no fixture desktop entry declares, which makes
    # it the "no common application" half of the mixed-selection check.
    unrelated_type = FILES / "tool"
    shutil.copy2("/bin/true", unrelated_type)
    folder = FILES / "a folder"
    folder.mkdir()

    probe_exec = str(OUT / "probe.sh")
    desktop("alpha-probe", "Alpha Probe", probe_exec + " %f", "text/plain;inode/directory")
    desktop("beta-batch", "Beta Batch", probe_exec + " %F", "text/plain")
    desktop("gamma-uri", "Gamma Uri", probe_exec + " %u", "text/plain")
    desktop("unrelated-app", "Unrelated App", probe_exec + " %f", "application/x-vb-unrelated")
    desktop("hidden-app", "Hidden App", probe_exec + " %f", extra="NoDisplay=true\n")
    desktop("broken-app", "Broken App", probe_exec + " %f", "text/plain;",
            extra="TryExec=vb-definitely-not-installed-xyz\n")
    # A D-Bus-activatable entry with no Exec: GIO indexes and offers it, and
    # only the launch fails, because the fixture has no session bus to activate
    # the service on.
    write(APPS / "dbus-only.desktop", "[Desktop Entry]\nType=Application\n"
          "Name=DBus Only\nDBusActivatable=true\nMimeType=text/plain;\n")
    associations("text/plain=alpha-probe.desktop;beta-batch.desktop;gamma-uri.desktop;\n"
                 "inode/directory=alpha-probe.desktop;\n")

    proc = start()
    try:
        inventory = ids(call(proc, 1, "applications"))
        for present in ("alpha-probe.desktop", "beta-batch.desktop",
                        "gamma-uri.desktop", "unrelated-app.desktop"):
            expect(present in inventory, "inventory lost %s: %r" % (present, inventory))
        for absent in ("hidden-app.desktop", "broken-app.desktop"):
            expect(absent not in inventory, "inventory kept %s: %r" % (absent, inventory))
        print("inventory filtering: ok")

        text = call(proc, 2, "openWithCandidates", paths=[str(note)])
        expect(fixture_ids(text) == ["alpha-probe.desktop", "beta-batch.desktop",
                                     "gamma-uri.desktop"],
               "text/plain associations: %r" % ids(text))
        expect(ids(text)[0] == "alpha-probe.desktop", "the default application is not first")
        expect(text["result"]["mimeTypes"] == ["text/plain"], "text/plain type: %r"
               % text["result"]["mimeTypes"])
        print("MIME associations: ok")

        # History resolution: most recent first, at most three, no duplicate,
        # an uninstalled id dropped and an installed but MIME-unrelated id kept
        # (the picker can launch anything, so the menu must remember it too).
        recent = call(proc, 20, "openWithCandidates", paths=[str(note)], recent={
            "text/plain": ["gamma-uri.desktop", "alpha-probe.desktop",
                           "gamma-uri.desktop", "vb-late.desktop",
                           "unrelated-app.desktop", "hidden-app.desktop"]})
        recent_ids = [app["id"] for app in recent["result"]["recentApps"]]
        expect(recent_ids == ["gamma-uri.desktop", "alpha-probe.desktop",
                              "unrelated-app.desktop"],
               "recent applications: %r" % recent_ids)
        expect(recent["result"]["apps"][0]["id"] == "alpha-probe.desktop",
               "a recent entry displaced the association list: %r"
               % [app["id"] for app in recent["result"]["apps"]])
        print("recent application resolution: ok")

        # The Open row takes the default icon only when every selected type
        # resolves to the same default application.
        expect(recent["result"]["sharedDefaultId"] == "alpha-probe.desktop",
               "single type shared default: %r" % recent["result"]["sharedDefaultId"])
        same = call(proc, 21, "openWithCandidates", paths=[str(note), str(second)])
        expect(same["result"]["sharedDefaultId"] == "alpha-probe.desktop",
               "two files of one type lost their shared default: %r"
               % same["result"]["sharedDefaultId"])
        differing = call(proc, 22, "openWithCandidates",
                         paths=[str(note), str(unrelated_type)])
        expect(differing["result"]["sharedDefaultId"] == "",
               "a mixed selection kept a default: %r"
               % differing["result"]["sharedDefaultId"])
        print("shared default resolution: ok")

        # The Open with lane depends on GIO, so Diagnostics must report the
        # library with its runtime version next to the thumbnail libraries.
        diagnostic = call(proc, 23, "diagnostics")
        glib = {row["name"]: row for row in diagnostic["result"]["daemons"]}.get("glib")
        expect(glib is not None and glib["state"] == "healthy"
               and glib.get("version", "") != ""
               and glib["message"].startswith("Desktop entries"),
               "GLib diagnostics: %r" % glib)
        print("GLib diagnostics: ok")

        directories = call(proc, 3, "openWithCandidates", paths=[str(folder)])
        expect(directories["result"]["mimeTypes"] == ["inode/directory"],
               "folders are not inode/directory: %r" % directories["result"]["mimeTypes"])
        expect(fixture_ids(directories) == ["alpha-probe.desktop"],
               "inode/directory associations: %r" % ids(directories))
        print("folder MIME resolution: ok")

        # A disappeared selected path is an explicit failure, not a successful
        # empty association answer that could become a cached picker fallback.
        missing = call(proc, 4, "openWithCandidates", paths=[str(FILES / "gone.txt")])
        expect(missing.get("ok") is False, "a missing path was accepted: %r" % missing)
        expect(missing["error"]["code"] == "not-found", missing)
        print("missing path: ok")

        # The window sends the opaquely keyed identity. Associating and
        # launching must use that identity, not the display text (which may be
        # shared by a different entry).
        keyed = call(proc, 24, "openWithCandidates", paths=[{
            "path": str(note), "pathKey": path_key(note), "mime": "text/plain"}])
        expect(fixture_ids(keyed) == ["alpha-probe.desktop", "beta-batch.desktop",
                                      "gamma-uri.desktop"],
               "keyed candidates: %r" % ids(keyed))
        launched = call(proc, 25, "openWith", appId="alpha-probe.desktop", paths=[{
            "path": str(note), "pathKey": path_key(note), "mime": "text/plain"}])
        expect(launched.get("ok") is True, "keyed launch failed: %r" % launched)
        wait_argv([str(note)])
        malformed = call(proc, 26, "openWithCandidates", paths=[{
            "path": str(note), "pathKey": "not-a-key"}])
        expect(malformed.get("ok") is False, "a malformed key was accepted: %r" % malformed)
        expect(malformed["error"]["code"] == "invalid-path", malformed)
        print("keyed identity and malformed key: ok")

        both = call(proc, 5, "openWithCandidates", paths=[str(note), str(folder)])
        expect(both["result"]["mixed"] is True, "a mixed selection is not marked mixed")
        expect(fixture_ids(both) == ["alpha-probe.desktop"],
               "multi-selection intersection: %r" % ids(both))

        no_common = call(proc, 6, "openWithCandidates", paths=[str(note), str(unrelated_type)])
        expect(fixture_ids(no_common) == [],
               "an unassociated type kept candidates: %r" % ids(no_common))
        expect(no_common["result"]["unknown"] is False,
               "an ELF binary is reported unknown: %r" % no_common["result"]["mimeTypes"])
        print("multi-selection semantics: ok")

        launched = call(proc, 7, "openWith", paths=[str(note)], appId="alpha-probe.desktop")
        expect(launched.get("ok") is True, "launch failed: %r" % launched)
        wait_argv([str(note)])
        print("Exec %f with spaces and '&': ok")

        launched = call(proc, 8, "openWith", paths=[str(note), str(second)],
                        appId="beta-batch.desktop")
        expect(launched.get("ok") is True, "batched launch failed: %r" % launched)
        wait_argv([str(note), str(second)])
        print("Exec %F argument boundaries: ok")

        launched = call(proc, 9, "openWith", paths=[str(note)], appId="gamma-uri.desktop")
        expect(launched.get("ok") is True, "percent-u launch failed: %r" % launched)
        # The desktop entry specification allows a local file to reach %u as
        # either a file: URI or a path; GIO chooses the path.
        wait_argv([str(note)])
        print("Exec %u local target: ok")

        stale = call(proc, 10, "openWith", paths=[str(note)], appId="vb-late.desktop")
        expect(stale.get("ok") is False and stale["error"]["code"] == "unavailable",
               "a stale application id was not refused: %r" % stale)

        desktop("late-app", "Late App", probe_exec + " %f", "text/plain")
        associations("text/plain=alpha-probe.desktop;late-app.desktop;\n")

        def late_visible():
            reply = call(proc, 11, "openWithCandidates", paths=[str(note)])
            return fixture_ids(reply) == ["alpha-probe.desktop", "late-app.desktop"]

        wait_for(late_visible, "an installed application was not picked up")
        print("application installation invalidation: ok")

        (APPS / "late-app.desktop").unlink()

        def late_gone():
            reply = call(proc, 12, "openWithCandidates", paths=[str(note)])
            return fixture_ids(reply) == ["alpha-probe.desktop"]

        wait_for(late_gone, "an removed application stayed in the associations")
        print("application removal invalidation: ok")

        associations("text/plain=beta-batch.desktop;\n")

        def override_applied():
            reply = call(proc, 13, "openWithCandidates", paths=[str(note)])
            return fixture_ids(reply) == ["beta-batch.desktop"]

        wait_for(override_applied, "a mimeapps.list override was not applied")
        print("association override invalidation: ok")

        # A launch GIO refuses (no session bus for the D-Bus-only entry) must
        # arrive as an error reply, not as a silent no-op.
        broken = call(proc, 15, "openWith", paths=[str(note)], appId="dbus-only.desktop")
        expect(broken.get("ok") is False and broken["error"]["code"] == "failed",
               "a launch failure was not reported: %r" % broken)
        print("launch failure feedback: ok")

        bad = call(proc, 14, "openWith", paths=[str(FILES / "gone.txt")],
                   appId="alpha-probe.desktop")
        expect(bad.get("ok") is False and bad["error"]["code"] == "not-found",
               "a missing target was not refused: %r" % bad)
        print("missing target: ok")

        # The direct-open launcher resolves the default handler through GIO
        # (mimeapps plus a .desktop in the private XDG_DATA_HOME) and returns
        # as soon as the program has started, even when it runs for seconds.
        desktop("detached-default", "Detached Default",
                str(OUT / "default-probe.sh") + " %u", "text/plain")
        associations("text/plain=detached-default.desktop;\n")

        def detached_default_ready():
            reply = call(proc, 28, "openWithCandidates", paths=[str(note)])
            return ids(reply) and ids(reply)[0] == "detached-default.desktop"

        wait_for(detached_default_ready, "the default association was not updated")
        started = time.monotonic()
        opened = call(proc, 27, "open", path=str(note))
        elapsed = time.monotonic() - started
        expect(opened.get("ok") is True, "detached open failed: %r" % opened)
        expect(elapsed < 3.0, "detached open blocked for %.2fs" % elapsed)
        pid_file = OUT / "xdg-pid.txt"
        wait_for(lambda: pid_file.exists() and pid_file.read_text().strip() != "",
                 "the default application never started")
        target = (OUT / "xdg-argv.txt").read_text(encoding="utf-8").strip()
        expect(target == str(note) or target.startswith("file://"),
               "GIO default handler got the wrong argument: %r" % target)
        pid = int(pid_file.read_text().strip())
        os.kill(pid, 0)
        state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], text=True,
                               capture_output=True, check=False).stdout.strip()
        expect(state and not state.startswith("Z"),
               "the detached program is a zombie: %r" % state)
        try:
            os.kill(pid, 15)
        except ProcessLookupError:
            pass
        print("detached launch returns promptly and leaves no zombie: ok")
    finally:
        try:
            proc.stdin.close()
        except Exception:
            pass
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
        shutil.rmtree(ROOT, ignore_errors=True)


if __name__ == "__main__":
    main()
