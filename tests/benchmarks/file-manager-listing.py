#!/usr/bin/env python3
"""Reproducible File Manager latency harness.

    tests/benchmarks/file-manager-listing.py BINARY DIRECTORY [SAMPLES]

DIRECTORY should contain the fixture to list. Suggested fixtures on tmpfs:

    mkdir -p /tmp/fm-bench10k
    python3 -c 'import os; [open(f"/tmp/fm-bench10k/e{i:05d}.txt","w").close() for i in range(10000)]'

The harness reports submission-to-terminal values measured at the consumer:
ready handshake, idle ping, streamed listing first/terminal times, ping p99 while
a parsing consumer is busy, streamed search first/total (500-row cap) and stat
with and without an explicit child count. Isolate data with the environment
variables below; no user state is read or written.
"""

import json
import os
import queue
import statistics
import subprocess
import sys
import threading
import time

binary = sys.argv[1]
directory = sys.argv[2]
samples = int(sys.argv[3]) if len(sys.argv) > 3 else 5

env = dict(os.environ)
env.update({
    "XDG_DATA_HOME": env.get("FM_BENCH_DATA", "/tmp/fm-bench-data"),
    "VIBRANIUM_CACHE": env.get("FM_BENCH_CACHE", "/tmp/fm-bench-cache"),
    "VIBRANIUM_RUNTIME": env.get("FM_BENCH_RUNTIME", "/tmp/fm-bench-run"),
})
for key in ("XDG_DATA_HOME", "VIBRANIUM_CACHE", "VIBRANIUM_RUNTIME"):
    os.makedirs(env[key], exist_ok=True)


def run_once():
    proc = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
    replies = queue.Queue()
    started = time.monotonic()

    def read():
        for line in proc.stdout:
            replies.put((time.monotonic(), line))

    threading.Thread(target=read, daemon=True).start()

    def send(message):
        proc.stdin.write((json.dumps(message) + "\n").encode())
        proc.stdin.flush()

    def await_id(ident, limit=60):
        deadline = time.monotonic() + limit
        while time.monotonic() < deadline:
            try:
                stamp, line = replies.get(timeout=max(0.001, deadline - time.monotonic()))
            except queue.Empty:
                return None, None
            reply = json.loads(line)
            if reply.get("id") == ident and "event" not in reply:
                return stamp, reply
        return None, None

    while True:
        stamp, line = replies.get(timeout=10)
        if json.loads(line).get("event") == "ready":
            break
    ready = (time.monotonic() - started) * 1000

    idle = []
    for index in range(20):
        begin = time.monotonic()
        send({"id": 5000 + index, "cmd": "ping"})
        stamp, _ = await_id(5000 + index, 5)
        idle.append((stamp - begin) * 1000)

    send({"id": 1, "cmd": "list", "path": directory, "showHidden": True, "stream": True})
    begin = time.monotonic()
    first = None
    pings = []
    pending = {}
    next_ping = 0.0
    ping_id = 100
    terminal = None
    while True:
        now = time.monotonic()
        if now - next_ping > 0.005:
            next_ping = now
            send({"id": ping_id, "cmd": "ping"})
            pending[ping_id] = now
            ping_id += 1
        try:
            stamp, line = replies.get(timeout=0.005)
        except queue.Empty:
            continue
        reply = json.loads(line)
        ident = reply.get("id")
        if ident in pending and "event" not in reply:
            pings.append((stamp - pending.pop(ident)) * 1000)
        if ident == 1:
            if reply.get("event") == "entries" and first is None:
                first = (stamp - begin) * 1000
            elif "event" not in reply:
                terminal = (stamp - begin) * 1000
                break

    send({"id": 2, "cmd": "search", "root": directory, "query": "e", "stream": True})
    begin = time.monotonic()
    search_first = None
    while True:
        stamp, line = replies.get(timeout=60)
        reply = json.loads(line)
        if reply.get("id") != 2:
            continue
        if "event" in reply:
            if search_first is None:
                search_first = (stamp - begin) * 1000
        else:
            search_total = (stamp - begin) * 1000
            break

    begin = time.monotonic()
    send({"id": 3, "cmd": "stat", "path": directory})
    stamp, _ = await_id(3, 60)
    stat_plain = (stamp - begin) * 1000
    begin = time.monotonic()
    send({"id": 4, "cmd": "stat", "path": directory, "countChildren": True})
    stamp, _ = await_id(4, 60)
    stat_counted = (stamp - begin) * 1000

    proc.stdin.close()
    proc.wait(timeout=20)
    pings.sort()
    return {
        "ready": ready,
        "idle": statistics.median(idle),
        "first": first,
        "terminal": terminal,
        "ping_p99": pings[int(len(pings) * 0.99)] if pings else 0.0,
        "search_first": search_first,
        "search_total": search_total,
        "stat_plain": stat_plain,
        "stat_counted": stat_counted,
    }


rows = [run_once() for _ in range(samples)]
for key in rows[0]:
    # A search that matches nothing streams no entries, so its first-batch
    # sample is absent rather than zero. Report it as unmeasured instead of
    # failing the whole run on a comparison with None.
    values = sorted(row[key] for row in rows if row[key] is not None)
    if not values:
        print(f"{key:14s} n/a (no sample)")
        continue
    print(f"{key:14s} median {statistics.median(values):8.2f} ms  max {max(values):8.2f} ms")
