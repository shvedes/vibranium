#!/usr/bin/env python3
"""Private PipeWire checks for cli/audio-coordinator.

Runs against a private PipeWire/WirePlumber instance, private D-Bus session
bus and isolated runtime/config trees. No live session bus, PipeWire daemon
or systemd user manager is used.

Two sections:
  * playback (needs mpv, ffmpeg and playerctl): starts an mpv MPRIS player
    through a vibranium_eq filter chain and checks the coordinator's read-only
    EQ observation leaves playback, metadata and links unchanged.
  * loopback: creates a virtual source and sink, drives the publication and
    checks link creation/removal, observed GetState fields, idempotent
    reconciliation, restart adoption, endpoint replacement, rapid toggles and
    the 5 s exit timer.

Output lines: STATUS<TAB>label<TAB>detail, where STATUS is PASS/FAIL/SKIP.
"""

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time


def emit(status, label, detail=""):
    print(f"{status}\t{label}\t{detail}", flush=True)


def check(label, cond, detail=""):
    emit("PASS" if cond else "FAIL", label, detail)
    return bool(cond)


def skip(label, detail=""):
    emit("SKIP", label, detail)


def stop(proc):
    if proc is None or proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except Exception:
        proc.kill()
        try:
            proc.wait(timeout=2)
        except Exception:
            pass


def atomic_write(path, data):
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=directory)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def write_publication(pubdir, loopback):
    body = {
        "revision": 1,
        "epoch": "test-epoch",
        "values": {"shell.audio.loopback": loopback},
        "raw": {},
        "idle": {},
        "fault": "",
    }
    raw = json.dumps(body, separators=(",", ":")).encode()
    atomic_write(os.path.join(pubdir, "settings.pub.json"), raw)
    manifest = {
        "revision": 1,
        "epoch": "test-epoch",
        "files": {"settings.pub.json": hashlib.sha256(raw).hexdigest()},
    }
    atomic_write(os.path.join(pubdir, "manifest.json"),
                 json.dumps(manifest, separators=(",", ":")).encode())


def dump(env):
    out = subprocess.check_output(["pw-dump"], env=env, timeout=10)
    return json.loads(out)


def node_id(doc, name):
    for item in doc:
        if item.get("type") != "PipeWire:Interface:Node":
            continue
        props = item.get("info", {}).get("props", {})
        if props.get("node.name") == name:
            return item.get("id")
    return None


def chain_node_id(env):
    return node_id(dump(env), "vibranium_eq")


def filter_disabled(env, subject):
    for item in dump(env):
        if item.get("props", {}).get("metadata.name") != "filters":
            continue
        for entry in item.get("metadata", []):
            if entry["subject"] == subject and entry["key"] == "filter.smart.disabled":
                return entry["value"]
    return None


def loopback_links(doc, source_name, sink_name):
    nodes = {}
    for item in doc:
        if item.get("type") != "PipeWire:Interface:Node":
            continue
        props = item.get("info", {}).get("props", {})
        nodes[item.get("id")] = props.get("node.name")
    links = []
    for item in doc:
        if item.get("type") != "PipeWire:Interface:Link":
            continue
        info = item.get("info", {})
        out = info.get("output-node-id")
        inn = info.get("input-node-id")
        if nodes.get(out) == source_name and nodes.get(inn) == sink_name:
            links.append((item.get("id"), out, info.get("output-port-id"),
                          inn, info.get("input-port-id")))
    return sorted(links)


def source_links(doc):
    return loopback_links(doc, "test_source", "test_sink")


def wait_for(fn, timeout=8.0, interval=0.05):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        last = fn()
        if last:
            return last
        time.sleep(interval)
    return last


def wait_name(env, timeout=8.0):
    def probe():
        r = subprocess.run(["busctl", "--user", "status", "org.vibranium.Audio"],
                           env=env, capture_output=True)
        return r.returncode == 0
    return wait_for(probe, timeout=timeout)


def get_state(env):
    raw = subprocess.check_output(
        ["busctl", "--user", "--json=short", "call", "org.vibranium.Audio",
         "/org/vibranium/Audio1", "org.vibranium.Audio1", "GetState"],
        env=env, timeout=10, text=True)
    return json.loads(json.loads(raw)["data"][0])


def reconcile(env):
    r = subprocess.run(
        ["busctl", "--user", "call", "org.vibranium.Audio",
         "/org/vibranium/Audio1", "org.vibranium.Audio1", "Reconcile"],
        env=env, capture_output=True, timeout=10)
    return r.returncode == 0


def dbus_call(env, method, *args):
    cmd = ["busctl", "--user", "--json=short", "call", "org.vibranium.Audio",
           "/org/vibranium/Audio1", "org.vibranium.Audio1", method, *args]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=10)
    if r.returncode != 0:
        return None
    try:
        envelope = json.loads(json.loads(r.stdout)["data"][0])
    except Exception:
        return None
    return envelope


def main():
    if len(sys.argv) < 4:
        raise SystemExit("usage: audio-coordinator-pipewire.py <app> <coordinator> <root>")
    binary, coordinator, root = sys.argv[1:4]
    core_needed = ["pipewire", "wireplumber", "pw-cli", "pw-dump", "pw-metadata",
                   "dbus-daemon", "busctl"]
    missing_core = [name for name in core_needed if not shutil.which(name)]
    if missing_core:
        skip("private PipeWire checks", "missing: " + ",".join(missing_core))
        return
    playback_needed = ["mpv", "ffmpeg", "playerctl"]
    missing_playback = [name for name in playback_needed if not shutil.which(name)]

    os.makedirs(root, mode=0o700, exist_ok=True)
    runtime = os.path.join(root, "runtime")
    home = os.path.join(root, "home")
    config = os.path.join(home, ".config")
    state = os.path.join(root, "state")
    cache = os.path.join(root, "cache")
    cfg = os.path.join(root, "cfg")
    rt = os.path.join(root, "rt")
    pub = os.path.join(rt, "pub")
    loop_cfg = os.path.join(root, "loop-cfg")
    loop_rt = os.path.join(root, "loop-rt")
    loop_pub = os.path.join(loop_rt, "pub")
    for path in (runtime, home, config, state, cache, cfg, pub,
                 loop_cfg, loop_pub):
        os.makedirs(path, mode=0o700, exist_ok=True)
    os.chmod(runtime, 0o700)

    wp_conf = os.path.join(config, "wireplumber", "wireplumber.conf.d")
    os.makedirs(wp_conf, exist_ok=True)
    with open(os.path.join(wp_conf, "90-private-graph.conf"), "w", encoding="utf-8") as fh:
        fh.write("""wireplumber.profiles = {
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

    bus_addr = f"unix:path={os.path.join(runtime, 'bus.sock')}"
    env = os.environ.copy()
    env.update({
        "HOME": home,
        "XDG_CONFIG_HOME": config,
        "XDG_DATA_HOME": os.path.join(home, ".local", "share"),
        "XDG_STATE_HOME": os.path.join(home, ".local", "state"),
        "XDG_CACHE_HOME": cache,
        "XDG_RUNTIME_DIR": runtime,
        "PIPEWIRE_RUNTIME_DIR": runtime,
        "PIPEWIRE_REMOTE": "pipewire-0",
        "DBUS_SESSION_BUS_ADDRESS": bus_addr,
        "VIBRANIUM_RUNTIME": rt,
        "VIBRANIUM_STATE": state,
        "VIBRANIUM_CACHE": cache,
    })

    procs = []
    try:
        bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork",
                                f"--address={bus_addr}"], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        procs.append(bus)
        deadline = time.time() + 5
        while time.time() < deadline and not os.path.exists(os.path.join(runtime, "bus.sock")):
            time.sleep(0.05)

        pw = subprocess.Popen(["pipewire"], env=env,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        procs.append(pw)
        wp = subprocess.Popen(["wireplumber"], env={**env, "WP_STATE_DIR": state},
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        procs.append(wp)
        time.sleep(2.0)

        r = subprocess.run(
            ["pw-cli", "create-node", "adapter",
             '{ factory.name="support.null-audio-sink" node.name=test_sink media.class=Audio/Sink object.linger=true audio.position=[ FL FR ] }'],
            env=env, capture_output=True, text=True, timeout=15)
        check("virtual sink created", r.returncode == 0,
              (r.stdout + r.stderr).strip()[:200])
        r = subprocess.run(
            ["pw-cli", "create-node", "adapter",
             '{ factory.name="support.null-audio-sink" node.name=test_source media.class=Audio/Source/Virtual object.linger=true audio.position=[ FL FR ] }'],
            env=env, capture_output=True, text=True, timeout=15)
        check("virtual source created", r.returncode == 0,
              (r.stdout + r.stderr).strip()[:200])
        for key, value in (("default.audio.sink", "test_sink"),
                           ("default.configured.audio.sink", "test_sink"),
                           ("default.audio.source", "test_source"),
                           ("default.configured.audio.source", "test_source")):
            subprocess.run(["pw-metadata", "0", key, value],
                           env=env, capture_output=True, timeout=10)
        time.sleep(1.0)
        initial = dump(env)
        check("virtual sink and source are visible",
              node_id(initial, "test_sink") is not None
              and node_id(initial, "test_source") is not None,
              f"sink={node_id(initial, 'test_sink')} source={node_id(initial, 'test_source')}")

        # --- playback section (optional when its tools are absent) ---
        if missing_playback:
            skip("private PipeWire playback", "missing: " + ",".join(missing_playback))
        else:
            tone = os.path.join(root, "tone.wav")
            r = subprocess.run(
                ["ffmpeg", "-y", "-v", "error", "-f", "lavfi",
                 "-i", "sine=frequency=440:duration=30", "-c:a", "pcm_s16le", tone],
                capture_output=True, timeout=60)
            if check("tone fixture generated", r.returncode == 0,
                     r.stderr.decode(errors="replace")[:200]):
                state_path = os.path.join(cfg, ".state.json")
                with open(state_path, "w", encoding="utf-8") as fh:
                    json.dump({
                        "bands": [1.0, 0.0, 0.0, 0.0, 0.0],
                        "frequencies": [60, 230, 910, 3600, 14000],
                        "qualities": [1, 1, 1, 1, 1],
                        "limiter": 0, "preamp": 0, "active": "test-preset",
                        "favorites": ["test-preset"], "output": "test_sink",
                        "outputLabel": "Test Output", "enabled": True,
                    }, fh)
                r = subprocess.run([binary, "--prepare-equalizer", "--state-dir", cfg,
                                    "--runtime-dir", rt], env=env, capture_output=True, timeout=15)
                check("chain config prepared", r.returncode == 0,
                      r.stderr.decode(errors="replace")[:200])
                chain = subprocess.Popen(["pipewire", "-c", os.path.join(rt, "eq-chain.conf")],
                                         env=env, stdout=subprocess.DEVNULL,
                                         stderr=subprocess.DEVNULL)
                procs.append(chain)
                time.sleep(2.0)
                cid = chain_node_id(env)
                check("vibranium_eq chain is running", cid is not None, f"id={cid}")
                player = subprocess.Popen(
                    ["mpv", "--no-video", "--no-terminal", "--loop-file=inf",
                     "--audio-client-name=vb-audio-coordinator-test", tone],
                    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                procs.append(player)
                time.sleep(2.0)
                status = subprocess.run(["playerctl", "status"], env=env,
                                        capture_output=True, text=True, timeout=10)
                check("test player is Playing before coordinator",
                      status.stdout.strip() == "Playing",
                      status.stdout.strip() + status.stderr.strip())
                before = dump(env)
                coord = subprocess.Popen(
                    [coordinator, "--state-dir", cfg, "--runtime-dir", rt],
                    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                procs.append(coord)
                wait_name(env)
                time.sleep(1.0)
                status = subprocess.run(["playerctl", "status"], env=env,
                                        capture_output=True, text=True, timeout=10)
                check("MPRIS stays Playing after coordinator starts",
                      status.stdout.strip() == "Playing", status.stdout.strip())
                check("chain node ID unchanged", chain_node_id(env) == cid,
                      f"{cid} -> {chain_node_id(env)}")
                try:
                    state_json = get_state(env)
                    desired = state_json.get("desired", {})
                    check("GetState reports live=true with saved parameters",
                          state_json.get("live") is True
                          and desired.get("output") == "test_sink"
                          and desired.get("bands") == [1, 0, 0, 0, 0],
                          json.dumps(state_json)[:300])
                except Exception as exc:
                    check("GetState reports live=true with saved parameters", False, str(exc))
                after = dump(env)
                before_meta = [n for n in before if n.get("type") == "PipeWire:Interface:Metadata"]
                after_meta = [n for n in after if n.get("type") == "PipeWire:Interface:Metadata"]
                check("metadata unchanged", before_meta == after_meta,
                      f"before={len(before_meta)} after={len(after_meta)}")
                before_links = [n for n in before if n.get("type") == "PipeWire:Interface:Link"]
                after_links = [n for n in after if n.get("type") == "PipeWire:Interface:Link"]
                check("links unchanged", before_links == after_links,
                      f"before={len(before_links)} after={len(after_links)}")
                stop(coord)
                stop(player)
                stop(chain)
                wait_for(lambda: chain_node_id(env) is None)

        # Exercise the actual PipeWire power change and coordinator idle exit
        # even when the optional playback tools are unavailable.
        atomic_write(os.path.join(cfg, ".state.json"),
                     b'{"enabled":true,"output":"test_sink","preamp":-4}\n')
        chain_file = os.path.join(rt, "eq-chain.conf")
        if os.path.exists(chain_file):
            os.unlink(chain_file)
        r = subprocess.run([binary, "--prepare-equalizer", "--state-dir", cfg,
                            "--runtime-dir", rt], env=env, capture_output=True, timeout=15)
        if check("cold start prepares the saved equalizer", r.returncode == 0,
                 r.stderr.decode(errors="replace")[:200]):
            chain = subprocess.Popen(["pipewire", "-c", chain_file], env=env,
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            procs.append(chain)
            cid = wait_for(lambda: chain_node_id(env))
            check("the equalizer loads without an Audio Settings process", cid is not None)
            coord = subprocess.Popen(
                [coordinator, "--state-dir", cfg, "--runtime-dir", rt],
                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            procs.append(coord)
            if check("the coordinator adopts the saved chain",
                     wait_name(env) and wait_for(lambda: get_state(env)["live"])):
                for enabled in (False, True):
                    reply = dbus_call(env, "SetEq", "s", json.dumps({"enabled": enabled}))
                    check(f"setting power to {enabled} updates WirePlumber metadata",
                          bool(reply and reply.get("ok")) and wait_for(
                              lambda: filter_disabled(env, cid) is (not enabled), timeout=3))
                try:
                    check("the coordinator exits while the enabled DSP stays live",
                          coord.wait(timeout=8) == 0 and chain.poll() is None
                          and chain_node_id(env) == cid and filter_disabled(env, cid) is False)
                except subprocess.TimeoutExpired:
                    check("the coordinator exits while the enabled DSP stays live", False)
            stop(coord)
            stop(chain)

        # --- loopback section ---
        write_publication(loop_pub, True)
        loop_env = {**env, "VIBRANIUM_RUNTIME": loop_rt, "XDG_STATE_HOME": os.path.join(root, "loop-state"),
                    "VIBRANIUM_STATE": os.path.join(root, "loop-state")}
        coord = subprocess.Popen(
            [coordinator, "--state-dir", loop_cfg, "--runtime-dir", loop_rt],
            env=loop_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        procs.append(coord)
        started = wait_name(loop_env)
        check("coordinator starts for loopback publication", started)
        links = wait_for(lambda: (lambda l: l if len(l) >= 2 else None)(
            source_links(dump(loop_env))), timeout=8.0)
        if not isinstance(links, list):
            links = []
        check("loopback links appear for the virtual source and sink",
              len(links) == 2, f"links={links}")
        live = wait_for(lambda: (lambda s: s if s.get("loopbackLive") is True
                                 and s.get("loopbackLinks") == 2 else None)(
            get_state(loop_env)), timeout=5.0)
        state_ok = bool(live) and live.get("loopback") is True \
            and live.get("loopbackError") == ""
        check("GetState reports desired and observed loopback state", state_ok,
              json.dumps(live or {})[:300])
        first_ids = [entry[0] for entry in links]

        check("Reconcile returns without error", reconcile(loop_env))
        time.sleep(0.4)
        after_reconcile = source_links(dump(loop_env))
        check("idempotent Reconcile keeps the same link count and IDs",
              [entry[0] for entry in after_reconcile] == first_ids
              and len(after_reconcile) == 2,
              f"before={first_ids} after={[entry[0] for entry in after_reconcile]}")
        state_after = get_state(loop_env)
        check("idempotent Reconcile keeps observed link count",
              state_after.get("loopbackLinks") == 2
              and state_after.get("loopbackLive") is True,
              json.dumps(state_after)[:250])

        # Coordinator restart: links linger and are adopted without duplicates.
        stop(coord)
        time.sleep(0.3)
        lingering = source_links(dump(loop_env))
        check("loopback links outlive a coordinator stop",
              [entry[0] for entry in lingering] == first_ids,
              f"lingering={[entry[0] for entry in lingering]}")
        coord = subprocess.Popen(
            [coordinator, "--state-dir", loop_cfg, "--runtime-dir", loop_rt],
            env=loop_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        procs.append(coord)
        started = wait_name(loop_env)
        adopted = wait_for(lambda: (lambda s: s if s.get("loopbackLive") is True
                                    and s.get("loopbackLinks") == 2 else None)(
            get_state(loop_env) if started else None), timeout=5.0)
        adopted_links = source_links(dump(loop_env))
        check("restarted coordinator adopts lingering links without duplicates",
              bool(adopted) and [entry[0] for entry in adopted_links] == first_ids
              and len(adopted_links) == 2,
              f"state={json.dumps(adopted or {})[:160]} ids={[entry[0] for entry in adopted_links]}")

        # Endpoint loss: remove the default source, replace it with the same
        # name and let the graph event resolve a fresh endpoint.
        old_source = node_id(dump(loop_env), "test_source")
        r = subprocess.run(["pw-cli", "destroy", str(old_source)], env=loop_env,
                           capture_output=True, text=True, timeout=10)
        gone = wait_for(lambda: len(source_links(dump(loop_env))) == 0, timeout=5.0)
        check("removing the source removes its loopback links", bool(gone) and r.returncode == 0,
              (r.stdout + r.stderr).strip()[:120])
        time.sleep(0.4)
        r = subprocess.run(
            ["pw-cli", "create-node", "adapter",
             '{ factory.name="support.null-audio-sink" node.name=test_source media.class=Audio/Source/Virtual object.linger=true audio.position=[ FL FR ] }'],
            env=loop_env, capture_output=True, text=True, timeout=15)
        check("replacement source created", r.returncode == 0,
              (r.stdout + r.stderr).strip()[:160])
        new_source = wait_for(lambda: node_id(dump(loop_env), "test_source"), timeout=5.0)
        # WirePlumber may clear default.audio.source when the old node goes and
        # restore it once the same-named replacement is ready; make the
        # replacement the default explicitly so the reconcile path is stable.
        subprocess.run(["pw-metadata", "0", "default.audio.source", "test_source"],
                       env=loop_env, capture_output=True, timeout=10)
        subprocess.run(["pw-metadata", "0", "default.configured.audio.source", "test_source"],
                       env=loop_env, capture_output=True, timeout=10)
        replaced = wait_for(lambda: (lambda l: l if len(l) == 2 else None)(
            source_links(dump(loop_env))), timeout=8.0)
        if not isinstance(replaced, list):
            replaced = []
        replacement_state = None
        try:
            replacement_state = get_state(loop_env)
        except Exception:
            pass
        check("graph events reconcile onto the replacement endpoint",
              len(replaced) == 2 and all(entry[1] == new_source for entry in replaced)
              and new_source is not None,
              f"old={old_source} new={new_source} links={replaced} "
              f"loopback={replacement_state.get('loopback') if replacement_state else None} "
              f"live={replacement_state.get('loopbackLive') if replacement_state else None} "
              f"count={replacement_state.get('loopbackLinks') if replacement_state else None} "
              f"error={replacement_state.get('loopbackError') if replacement_state else None}")
        state_replaced = wait_for(lambda: (lambda s: s if s.get("loopbackLive") is True
                                           and s.get("loopbackLinks") == 2
                                           and s.get("loopbackError") == "" else None)(
            get_state(loop_env)), timeout=5.0)
        check("observed state follows the replacement endpoint", bool(state_replaced),
              json.dumps(state_replaced or {})[:250])

        # 50 rapid enable/disable publication replacements end on the last intent.
        toggle_start = time.time()
        for i in range(50):
            write_publication(loop_pub, i % 2 == 1)
        toggle_elapsed = time.time() - toggle_start
        check("50 rapid publication replacements complete within 2 s",
              toggle_elapsed < 2.0, f"{toggle_elapsed:.3f} s")
        final_links = wait_for(lambda: (lambda l: l if len(l) == 2 else None)(
            source_links(dump(loop_env))), timeout=8.0)
        if not isinstance(final_links, list):
            final_links = []
        final_state = None
        if len(final_links) == 2:
            final_state = wait_for(lambda: (lambda s: s if s.get("loopback") is True
                                            and s.get("loopbackLive") is True
                                            and s.get("loopbackLinks") == 2 else None)(
                get_state(loop_env)), timeout=5.0)
        try:
            rapid_dbg = get_state(loop_env)
        except Exception:
            rapid_dbg = None
        check("rapid toggles settle on the final links without duplicates",
              len(final_links) == 2 and bool(final_state),
              f"links={len(final_links)} loopback={rapid_dbg.get('loopback') if rapid_dbg else None} "
              f"live={rapid_dbg.get('loopbackLive') if rapid_dbg else None} "
              f"count={rapid_dbg.get('loopbackLinks') if rapid_dbg else None} "
              f"error={rapid_dbg.get('loopbackError') if rapid_dbg else None}")
        for i in range(50):
            write_publication(loop_pub, i % 2 == 0)
        final_off_links = wait_for(lambda: source_links(dump(loop_env)) == [], timeout=8.0)
        final_off_state = wait_for(lambda: (lambda s: s if s.get("loopback") is False
                                            and s.get("loopbackLive") is False
                                            and s.get("loopbackLinks") == 0 else None)(
            get_state(loop_env)), timeout=5.0)
        try:
            rapid_off_dbg = get_state(loop_env)
        except Exception:
            rapid_off_dbg = None
        check("rapid toggles ending off settle with no links and desired false",
              bool(final_off_links) and bool(final_off_state),
              f"links={len(source_links(dump(loop_env)))} "
              f"loopback={rapid_off_dbg.get('loopback') if rapid_off_dbg else None} "
              f"live={rapid_off_dbg.get('loopbackLive') if rapid_off_dbg else None} "
              f"count={rapid_off_dbg.get('loopbackLinks') if rapid_off_dbg else None} "
              f"error={rapid_off_dbg.get('loopbackError') if rapid_off_dbg else None}")
        # Repeat the rapid cycles ending off: disable can land while an
        # enable's link globals are still pending; no orphan links may remain.
        for cycle in range(1, 3):
            for i in range(50):
                write_publication(loop_pub, i % 2 == 1)
            cycle_on = wait_for(lambda: (lambda l: l if len(l) == 2 else None)(
                source_links(dump(loop_env))), timeout=8.0)
            for i in range(50):
                write_publication(loop_pub, i % 2 == 0)
            cycle_off = wait_for(lambda: source_links(dump(loop_env)) == [], timeout=5.0)
            cycle_state = wait_for(lambda: (lambda s: s if s.get("loopback") is False
                                            and s.get("loopbackLive") is False
                                            and s.get("loopbackLinks") == 0 else None)(
                get_state(loop_env)), timeout=5.0)
            check(f"rapid toggle cycle {cycle} ends with no orphan links",
                  isinstance(cycle_on, list) and len(cycle_on) == 2
                  and bool(cycle_off) and bool(cycle_state),
                  f"links={len(source_links(dump(loop_env)))} "
                  f"state={json.dumps(cycle_state or {})[:160]}")
        write_publication(loop_pub, True)
        reenabled = wait_for(lambda: (lambda s: s if s.get("loopback") is True
                                      and s.get("loopbackLive") is True
                                      and s.get("loopbackLinks") == 2 else None)(
            get_state(loop_env)), timeout=8.0)
        check("loopback re-enables cleanly after rapid toggle cycles", bool(reenabled),
              json.dumps(reenabled or {})[:220])
        check("coordinator wrote no EQ files in the loopback run",
              not os.path.exists(os.path.join(loop_cfg, ".state.json"))
              and not os.path.exists(os.path.join(loop_rt, "eq-chain.conf")),
              f"cfg={os.listdir(loop_cfg)} rt={os.listdir(loop_rt)}")

        # Disable and exit: links go away, then the coordinator exits about 5 s
        # after the last reason disappears and its in-flight work settles.
        # The rapid-off loop above already ended with desired false.
        disable_t0 = time.time()
        write_publication(loop_pub, False)
        removed = wait_for(lambda: len(source_links(dump(loop_env))) == 0, timeout=5.0)
        check("disabling loopback removes the links", bool(removed))
        off_state = wait_for(lambda: (lambda s: s if s.get("loopback") is False
                                      and s.get("loopbackLive") is False
                                      and s.get("loopbackLinks") == 0 else None)(
            get_state(loop_env)), timeout=3.0)
        check("GetState reports loopback off with no observed links",
              bool(off_state), json.dumps(off_state or {})[:220])
        exit_try = 0
        while exit_try < 160 and coord.poll() is None:
            time.sleep(0.05)
            exit_try += 1
        elapsed = time.time() - disable_t0
        check("coordinator exits cleanly after loopback turns off",
              coord.poll() == 0, f"rc={coord.poll()}")
        check("coordinator exits about 5 s after a loopback reconcile settles",
              4.4 <= elapsed <= 8.0, f"{elapsed:.2f} s")
        if coord.poll() is None:
            stop(coord)

        # --- writer section: D-Bus EQ writes without a systemd manager ---
        writer_cfg = os.path.join(root, "writer-cfg")
        writer_rt = os.path.join(root, "writer-rt")
        os.makedirs(writer_cfg, exist_ok=True)
        os.makedirs(writer_rt, exist_ok=True)
        with open(os.path.join(writer_cfg, ".state.json"), "w", encoding="utf-8") as fh:
            json.dump({
                "bands": [0.0, 0.0, 0.0, 0.0, 0.0],
                "frequencies": [60, 230, 910, 3600, 14000],
                "qualities": [1, 1, 1, 1, 1],
                "limiter": 0, "preamp": 0, "active": "pw",
                "favorites": ["pw"], "output": "test_sink",
                "outputLabel": "Test Output", "enabled": True,
            }, fh)
        writer_env = {**env, "VIBRANIUM_RUNTIME": writer_rt}
        wcoord = subprocess.Popen(
            [coordinator, "--state-dir", writer_cfg, "--runtime-dir", writer_rt],
            env=writer_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        procs.append(wcoord)
        wstarted = wait_name(writer_env)
        check("writer coordinator starts on the private PipeWire graph", wstarted)
        if wstarted:
            try:
                wstate = get_state(writer_env)
                check("writer coordinator reports writer=self",
                      wstate.get("writer") == "self", json.dumps(wstate)[:200])
            except Exception as exc:
                check("writer coordinator reports writer=self", False, str(exc))
            check("writer coordinator created .writer.lock",
                  os.path.exists(os.path.join(writer_cfg, ".writer.lock")),
                  writer_cfg)
            req = json.dumps({
                "bands": [0, 0, 0, 0, 2.5],
                "frequencies": [60, 230, 910, 3600, 14000],
                "qualities": [1, 1, 1, 1, 1],
                "limiter": -2, "preamp": 1, "enabled": True,
                "output": "test_sink", "outputLabel": "Test Output",
                "activePreset": "pw", "favorites": [],
            })
            envelope = dbus_call(writer_env, "SetEq", "s", req)
            check("SetEq through D-Bus returns ok",
                  envelope is not None and envelope.get("ok") is True,
                  json.dumps(envelope or {})[:200])

            def writer_files_ready():
                state_file = os.path.join(writer_cfg, ".state.json")
                chain_file = os.path.join(writer_rt, "eq-chain.conf")
                if not (os.path.exists(state_file) and os.path.exists(chain_file)):
                    return None
                try:
                    with open(state_file, encoding="utf-8") as fh:
                        doc = json.load(fh)
                except Exception:
                    return None
                bands = doc.get("bands", [])
                if len(bands) <= 4 or abs(float(bands[4]) - 2.5) >= 0.001:
                    return None
                return doc

            written = wait_for(writer_files_ready, timeout=5.0)
            check("SetEq writes .state.json and eq-chain.conf", bool(written),
                  json.dumps(written or {})[:200])
            chain_file = os.path.join(writer_rt, "eq-chain.conf")
            if os.path.exists(chain_file):
                with open(chain_file, encoding="utf-8") as fh:
                    chain_text = fh.read()
                check("eq-chain.conf targets the saved sink",
                      "test_sink" in chain_text, chain_text[:120])
            else:
                check("eq-chain.conf targets the saved sink", False, "missing")
            envelope = dbus_call(writer_env, "SetEqOutput", "ss", "test_sink", "Test Output")
            check("SetEqOutput through D-Bus returns ok",
                  envelope is not None and envelope.get("ok") is True,
                  json.dumps(envelope or {})[:200])
        stop(wcoord)

        # --- mixer teardown section ---
        # A mixer process creates monitor links (object.linger=true), so they
        # outlive its PipeWire connection unless the Service destructor sends
        # the destroys before the loop stops. Close stdin to reach the
        # destructor without the shutdown command, which disconnects links in
        # its own handler. A second client (pw-dump) checks after exit.
        mixer_cfg = os.path.join(root, "mixer-cfg")
        mixer_rt = os.path.join(root, "mixer-rt")
        os.makedirs(mixer_cfg, mode=0o700, exist_ok=True)
        os.makedirs(mixer_rt, mode=0o700, exist_ok=True)
        mixer_env = {**env, "VIBRANIUM_RUNTIME": mixer_rt}
        mixer = subprocess.Popen(
            [binary, "--vb-backend", "--state-dir", mixer_cfg,
             "--runtime-dir", mixer_rt],
            env=mixer_env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1)
        procs.append(mixer)
        mixer_messages = []

        def mixer_reader():
            for line in mixer.stdout:
                line = line.strip()
                if not line:
                    continue
                try:
                    mixer_messages.append(json.loads(line))
                except Exception:
                    pass

        threading.Thread(target=mixer_reader, daemon=True).start()
        snap = wait_for(
            lambda: next((m for m in list(mixer_messages)
                          if m.get("event") == "graphSnapshot"), None),
            timeout=10.0)
        check("mixer backend reports a graph snapshot", isinstance(snap, dict))
        mixer_refs = {}
        if isinstance(snap, dict):
            for node in snap.get("nodes", []):
                if node.get("name") in ("test_source", "test_sink"):
                    mixer_refs[node.get("name")] = node.get("ref")
        source_ref = mixer_refs.get("test_source")
        sink_ref = mixer_refs.get("test_sink")
        check("mixer sees the virtual source and sink",
              bool(source_ref) and bool(sink_ref),
              f"source={source_ref} sink={sink_ref}")
        if source_ref and sink_ref:
            mixer.stdin.write(json.dumps({
                "id": 1, "cmd": "monitorStart",
                "deviceRef": source_ref, "sinkRef": sink_ref,
            }) + "\n")
            mixer.stdin.flush()
            reply = wait_for(
                lambda: next((m for m in list(mixer_messages)
                              if m.get("id") == 1), None),
                timeout=10.0)
            check("mixer monitorStart succeeds",
                  isinstance(reply, dict) and reply.get("ok") is True,
                  json.dumps(reply or {})[:220])
            monitor_links = wait_for(
                lambda: (lambda l: l if len(l) == 2 else None)(
                    source_links(dump(env))),
                timeout=8.0)
            check("monitor links appear for the virtual source and sink",
                  isinstance(monitor_links, list) and len(monitor_links) == 2,
                  f"links={source_links(dump(env))}")
            mixer.stdin.close()
            exited = True
            try:
                mixer.wait(timeout=10)
            except Exception:
                exited = False
                stop(mixer)
            check("mixer backend exits on stdin EOF",
                  exited and mixer.poll() == 0, f"rc={mixer.poll()}")
            gone = wait_for(
                lambda: source_links(dump(env)) == [], timeout=5.0)
            check("monitor links are gone after the mixer exits",
                  bool(gone), f"links={source_links(dump(env))}")
        else:
            stop(mixer)
    finally:
        for proc in reversed(procs):
            stop(proc)


if __name__ == "__main__":
    main()
