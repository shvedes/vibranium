#!/usr/bin/env python3
"""Fixtures for cli/audio-coordinator.

Subcommands:
  write-state <path> <true|false> <output>
  write-publication <pubdir> <true|false>
  write-torn <pubdir> <true|false>       (settings.pub.json only, stale manifest)
  write-publication-series <pubdir> <count>  (alternating publications in one process)
  remove-publication <pubdir> <manifest|settings>
  snapshot <dir>
  parse-getstate            (reads busctl --json=short output on stdin)
  check-state <output> <enabled> <live> <loopback>  (reads state JSON on stdin)
  check-loopback <true|false>  (reads state JSON on stdin)
  check-observed <desired> <live> <links>  (reads state JSON on stdin)
  check-writer <self|other>  (reads state JSON on stdin)
  check-eq <band4> <limiter> <preamp> <enabled> <output>  (reads state JSON on stdin)
  check-saved <path> <band4> <limiter> <preamp> <enabled> <output>
  eq-request <band4> <limiter> <preamp> <enabled> <output>  (prints a 32-band eqUpdate request)
  check-envelope <ok|error-code>  (reads reply envelope on stdin)
  result-field <field>  (reads reply envelope on stdin)
  hold-lock <path> <readyfile>
  check-statechanged <log>
  check-introspect          (reads busctl introspect output on stdin)
"""

import fcntl
import hashlib
import json
import os
import sys
import tempfile
import time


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


def write_state(path, enabled, output):
    state = {
        "bands": [1.0, 0.0, 0.0, 0.0, 0.0],
        "frequencies": [60, 230, 910, 3600, 14000],
        "qualities": [1, 1, 1, 1, 1],
        "limiter": 0,
        "preamp": 0,
        "active": "test-preset",
        "favorites": ["test-preset"],
        "output": output,
        "outputLabel": "Test Output",
        "enabled": enabled,
    }
    atomic_write(path, (json.dumps(state, indent=2) + "\n").encode())


def _publication_body(loopback):
    return {
        "revision": 1,
        "epoch": "test-epoch",
        "values": {"shell.audio.loopback": loopback},
        "raw": {},
        "idle": {},
        "fault": "",
    }


def write_publication(pubdir, loopback):
    raw = json.dumps(_publication_body(loopback), separators=(",", ":")).encode()
    atomic_write(os.path.join(pubdir, "settings.pub.json"), raw)
    manifest = {
        "revision": 1,
        "epoch": "test-epoch",
        "files": {"settings.pub.json": hashlib.sha256(raw).hexdigest()},
    }
    atomic_write(os.path.join(pubdir, "manifest.json"),
                 json.dumps(manifest, separators=(",", ":")).encode())


def write_publication_series(pubdir, count):
    for i in range(int(count)):
        write_publication(pubdir, i % 2 == 1)


def write_torn(pubdir, loopback):
    # New settings bytes without the matching manifest: the verifier must
    # refuse this set and keep the last coherent intent.
    raw = json.dumps(_publication_body(loopback), separators=(",", ":")).encode()
    atomic_write(os.path.join(pubdir, "settings.pub.json"), raw)


def snapshot(root):
    if not os.path.isdir(root):
        print("MISSING")
        return
    for base, dirs, files in os.walk(root):
        dirs.sort()
        files.sort()
        for name in files:
            if name == ".writer.lock":
                continue
            path = os.path.join(base, name)
            st = os.stat(path)
            with open(path, "rb") as fh:
                digest = hashlib.sha256(fh.read()).hexdigest()
            print(f"{os.path.relpath(path, root)}\t{st.st_size}\t{st.st_mtime_ns}\t{digest}")


def parse_getstate():
    doc = json.load(sys.stdin)
    data = doc.get("data")
    if not isinstance(data, list) or not data or not isinstance(data[0], str):
        raise SystemExit("GetState reply has no string body")
    print(data[0])


def check_state(output, enabled, live, loopback):
    state = json.load(sys.stdin)
    desired = state.get("desired", {})
    problems = []
    if desired.get("output") != output:
        problems.append(f"output={desired.get('output')!r}")
    if desired.get("enabled") is not enabled:
        problems.append(f"enabled={desired.get('enabled')!r}")
    if desired.get("limiter") != 0 or desired.get("preamp") != 0:
        problems.append(f"limiter={desired.get('limiter')!r} preamp={desired.get('preamp')!r}")
    if desired.get("bands") != [1, 0, 0, 0, 0]:
        problems.append(f"bands={desired.get('bands')!r}")
    if desired.get("frequencies") != [60, 230, 910, 3600, 14000]:
        problems.append(f"frequencies={desired.get('frequencies')!r}")
    if desired.get("activePreset") != "test-preset":
        problems.append(f"activePreset={desired.get('activePreset')!r}")
    if state.get("live") is not live:
        problems.append(f"live={state.get('live')!r}")
    if state.get("loopback") is not loopback:
        problems.append(f"loopback={state.get('loopback')!r}")
    if state.get("loopbackLive") is not False:
        problems.append(f"loopbackLive={state.get('loopbackLive')!r}")
    if state.get("loopbackLinks") != 0:
        problems.append(f"loopbackLinks={state.get('loopbackLinks')!r}")
    if not isinstance(state.get("loopbackError"), str):
        problems.append(f"loopbackError={state.get('loopbackError')!r}")
    if state.get("writer") != "self":
        problems.append(f"writer={state.get('writer')!r}")
    if problems:
        print("; ".join(problems), file=sys.stderr)
        raise SystemExit(1)


def check_loopback(expected):
    state = json.load(sys.stdin)
    if state.get("loopback") is not expected:
        raise SystemExit(f"loopback={state.get('loopback')!r}")


def check_observed(desired, live, links):
    state = json.load(sys.stdin)
    problems = []
    if state.get("loopback") is not desired:
        problems.append(f"loopback={state.get('loopback')!r}")
    if state.get("loopbackLive") is not live:
        problems.append(f"loopbackLive={state.get('loopbackLive')!r}")
    if state.get("loopbackLinks") != links:
        problems.append(f"loopbackLinks={state.get('loopbackLinks')!r}")
    if not isinstance(state.get("loopbackError"), str):
        problems.append(f"loopbackError={state.get('loopbackError')!r}")
    if problems:
        print("; ".join(problems), file=sys.stderr)
        raise SystemExit(1)


def check_writer(expected):
    state = json.load(sys.stdin)
    if state.get("writer") != expected:
        raise SystemExit(f"writer={state.get('writer')!r} expected={expected!r}")


def check_eq(band4, limiter, preamp, enabled, output):
    state = json.load(sys.stdin)
    desired = state.get("desired", {})
    bands = desired.get("bands")
    problems = []
    if not isinstance(bands, list) or len(bands) <= 4 or abs(float(bands[4]) - band4) >= 0.001:
        problems.append(f"bands={bands!r}")
    if abs(float(desired.get("limiter", 999)) - limiter) >= 0.001:
        problems.append(f"limiter={desired.get('limiter')!r}")
    if abs(float(desired.get("preamp", 999)) - preamp) >= 0.001:
        problems.append(f"preamp={desired.get('preamp')!r}")
    if desired.get("enabled") is not enabled:
        problems.append(f"enabled={desired.get('enabled')!r}")
    if desired.get("output") != output:
        problems.append(f"output={desired.get('output')!r}")
    if problems:
        print("; ".join(problems), file=sys.stderr)
        raise SystemExit(1)


def check_saved(path, band4, limiter, preamp, enabled, output):
    with open(path, encoding="utf-8") as fh:
        state = json.load(fh)
    bands = state.get("bands")
    problems = []
    if not isinstance(bands, list) or len(bands) <= 4 or abs(float(bands[4]) - band4) >= 0.001:
        problems.append(f"bands={bands!r}")
    if abs(float(state.get("limiter", 999)) - limiter) >= 0.001:
        problems.append(f"limiter={state.get('limiter')!r}")
    if abs(float(state.get("preamp", 999)) - preamp) >= 0.001:
        problems.append(f"preamp={state.get('preamp')!r}")
    if state.get("enabled") is not enabled:
        problems.append(f"enabled={state.get('enabled')!r}")
    if state.get("output") != output:
        problems.append(f"output={state.get('output')!r}")
    if problems:
        print("; ".join(problems), file=sys.stderr)
        raise SystemExit(1)


def check_envelope(expected):
    doc = json.load(sys.stdin)
    if expected == "ok":
        if doc.get("ok") is not True:
            raise SystemExit(f"envelope is not ok: {doc}")
        return
    error = doc.get("error", {})
    if doc.get("ok") is not False or error.get("code") != expected:
        raise SystemExit(f"envelope error={error!r} expected={expected!r}")


def result_field(field):
    doc = json.load(sys.stdin)
    if doc.get("ok") is not True:
        raise SystemExit(f"envelope is not ok: {doc}")
    value = doc.get("result", {}).get(field)
    if isinstance(value, str):
        print(value)
    else:
        print(json.dumps(value))


FREQUENCIES32 = [16, 20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315,
                  400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000,
                  6300, 8000, 10000, 12500, 16000, 20000]


def eq_request(band4, limiter, preamp, enabled, output):
    bands = [0.0] * 32
    bands[4] = band4
    doc = {
        "bands": bands,
        "frequencies": FREQUENCIES32,
        "qualities": [1.0] * 32,
        "limiter": limiter,
        "preamp": preamp,
        "enabled": enabled,
        "output": output,
        "outputLabel": "Test Output",
        "activePreset": "test-preset",
        "favorites": ["test-preset"],
    }
    print(json.dumps(doc, separators=(",", ":")))


def hold_lock(path, ready):
    directory = os.path.dirname(path)
    if directory:
        os.makedirs(directory, exist_ok=True)
    handle = open(path, "a+", encoding="utf-8")
    fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    with open(ready, "w", encoding="utf-8") as fh:
        fh.write("ready\n")
    time.sleep(30)


def check_statechanged(log_path):
    with open(log_path, encoding="utf-8", errors="replace") as fh:
        text = fh.read()
    if "member=StateChanged" not in text:
        raise SystemExit("no StateChanged signal")
    if '"desired"' not in text:
        raise SystemExit("StateChanged has no desired payload")
    if '"writer"' not in text:
        raise SystemExit("StateChanged has no writer field")


def check_introspect():
    text = sys.stdin.read()
    needles = ("GetState", "Reconcile", "StateChanged", "SetEq", "SetEqEnabled",
               "SetEqOutput", "RestartEq", "PresetList", "PresetSave",
               "PresetLoad", "PresetDelete", "PresetImport", "PresetExport",
               "Attach", "Detach")
    for needle in needles:
        if needle not in text:
            raise SystemExit(f"introspection lacks {needle}")


def main():
    if len(sys.argv) < 2:
        raise SystemExit("missing subcommand")
    cmd = sys.argv[1]
    if cmd == "write-state":
        write_state(sys.argv[2], sys.argv[3] == "true", sys.argv[4])
    elif cmd == "write-publication":
        write_publication(sys.argv[2], sys.argv[3] == "true")
    elif cmd == "write-publication-series":
        write_publication_series(sys.argv[2], int(sys.argv[3]))
    elif cmd == "write-torn":
        write_torn(sys.argv[2], sys.argv[3] == "true")
    elif cmd == "remove-publication":
        path = os.path.join(sys.argv[2], "manifest.json" if sys.argv[3] == "manifest" else "settings.pub.json")
        if os.path.exists(path):
            os.unlink(path)
    elif cmd == "snapshot":
        snapshot(sys.argv[2])
    elif cmd == "parse-getstate":
        parse_getstate()
    elif cmd == "check-state":
        check_state(sys.argv[2], sys.argv[3] == "true", sys.argv[4] == "true",
                    sys.argv[5] == "true")
    elif cmd == "check-loopback":
        check_loopback(sys.argv[2] == "true")
    elif cmd == "check-observed":
        check_observed(sys.argv[2] == "true", sys.argv[3] == "true", int(sys.argv[4]))
    elif cmd == "check-writer":
        check_writer(sys.argv[2])
    elif cmd == "check-eq":
        check_eq(float(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4]),
                 sys.argv[5] == "true", sys.argv[6])
    elif cmd == "check-saved":
        check_saved(sys.argv[2], float(sys.argv[3]), float(sys.argv[4]),
                    float(sys.argv[5]), sys.argv[6] == "true", sys.argv[7])
    elif cmd == "eq-request":
        eq_request(float(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4]),
                   sys.argv[5] == "true", sys.argv[6])
    elif cmd == "check-envelope":
        check_envelope(sys.argv[2])
    elif cmd == "result-field":
        result_field(sys.argv[2])
    elif cmd == "hold-lock":
        hold_lock(sys.argv[2], sys.argv[3])
    elif cmd == "check-statechanged":
        check_statechanged(sys.argv[2])
    elif cmd == "check-introspect":
        check_introspect()
    else:
        raise SystemExit(f"unknown subcommand: {cmd}")


if __name__ == "__main__":
    main()
