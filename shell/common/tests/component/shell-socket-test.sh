#!/bin/bash
# Suite: shell-socket - the Vibranium-owned shell command socket in a live
# offscreen Quickshell. The probe registers a small owner on the real
# IpcRouter; the Python half drives hello, requests, paging, progress,
# cancellation, limits, stale-socket recovery and second-shell refusal.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/qmlprobe.sh"

t_init "shell-socket" "hello, v1 requests, paging, progress, cancel, limits, stale socket and modes"
require_qs
require_tools python3 grep sed env stat

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-shell-socket.XXXXXX")"
RUNTIME="$WORK/runtime"
OUT="$WORK/shell.out"
OBS="$WORK/observations.json"
CFG="$(qp_setup)"
cp "$TESTS_SHELL_DIR/fixtures/qml/probes/shell-socket.qml" "$CFG/__realprobe.qml"

cleanup() {
  for pid in ${PIDS:-}; do
    kill -TERM "-$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  qp_teardown
  rm -rf "$WORK"
}
trap_add cleanup

launch_shell() {
  local runtime="$1" out="$2"
  local env_args=(
    env -u DISPLAY -u WAYLAND_DISPLAY -u QS_CONFIG_PATH -u QS_CONFIG_NAME -u QS_MANIFEST
    XDG_RUNTIME_DIR="$WORK/xdg" QT_QPA_PLATFORM=offscreen
    VIBRANIUM="$VIBRANIUM_DIR" VIBRANIUM_RUNTIME="$runtime"
    QML_IMPORT_PATH="$VIBRANIUM_DIR/src/ui-kit"
  )
  setsid "${env_args[@]}" qs --no-color -p "$CFG/__realprobe.qml" >"$out" 2>&1 &
  LAST_PID=$!
  PIDS="${PIDS:-} $LAST_PID"
}

wait_ready() {
  local out="$1" pid="$2"
  for _ in $(seq 1 200); do
    grep -q '##READY##' "$out" 2>/dev/null && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.05
  done
  return 1
}

wait_socket() {
  local path="$1" pid="$2"
  for _ in $(seq 1 200); do
    [[ -S "$path" && "$(stat -c %a "$path" 2>/dev/null)" == "600" ]] && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.05
  done
  return 1
}

mkdir -p "$WORK/xdg"
launch_shell "$RUNTIME" "$OUT"
PID="$LAST_PID"
if ! wait_ready "$OUT" "$PID" || ! wait_socket "$RUNTIME/shell.sock" "$PID"; then
  t_no "the shell socket probe became ready" "$(cat "$OUT")"
  t_summary
  exit $?
fi
t_ok "the shell socket probe became ready"

python3 - "$RUNTIME/shell.sock" "$OUT" "$OBS" <<'PY'
import json
import os
import socket
import sys
import time

sock_path, probe_out, obs_path = sys.argv[1:4]
obs = {}


class Conn:
    def __init__(self):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.settimeout(10)
        self.s.connect(sock_path)
        self.buf = b""

    def send_raw(self, data):
        self.s.sendall(data)

    def readline(self, timeout=10):
        self.s.settimeout(timeout)
        while b"\n" not in self.buf:
            chunk = self.s.recv(65536)
            if not chunk:
                raise EOFError
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return line + b"\n"

    def hello(self):
        self.send_raw(b'{"hello":1,"client":"test"}\n')
        return json.loads(self.readline())

    def send(self, rid, obj):
        obj = {"id": rid, **obj}
        self.send_raw(
            ("v1:" + json.dumps(obj, ensure_ascii=True, separators=(",", ":")) + "\n").encode()
        )

    def read_final(self, rid):
        progress = []
        while True:
            line = self.readline()
            if line.startswith(b"v1:"):
                frame = json.loads(line[3:])
                assert frame.get("id") == rid, (frame, rid)
                return frame, progress, line
            frame = json.loads(line)
            assert frame.get("id") == rid, (frame, rid)
            progress.append(frame.get("progress"))

    def close(self):
        self.s.close()


c = Conn()
hello = c.hello()
obs["hello.ok"] = hello.get("hello") == 1 and isinstance(hello.get("shell"), str) and bool(hello["shell"])
obs["hello.ascii"] = str(hello.get("shell", "")).isascii()

c.send(1, {"v": 1, "kind": "call", "argv": ["watch", "ping"], "literalFrom": None})
frame, _, _ = c.read_final(1)
obs["ping.ok"] = frame.get("ok") is True
obs["ping.data"] = frame.get("data")
obs["ping.id"] = frame.get("id")

c.send(2, {"v": 1, "kind": "call", "argv": ["watch", "status"], "literalFrom": None})
frame, _, _ = c.read_final(2)
obs["status.state"] = (frame.get("data") or {}).get("state")

c.send(3, {"v": 1, "kind": "call", "argv": ["watch", "status"], "literalFrom": None})
frame, progress, _ = c.read_final(3)
obs["progress.values"] = progress
obs["pending.final.state"] = (frame.get("data") or {}).get("state")

c.send(4, {"v": 1, "kind": "call", "argv": ["watch", "status"], "literalFrom": None})
frame, _, raw = c.read_final(4)
obs["huge.first.items"] = len((frame.get("data") or {}).get("items") or [])
obs["huge.first.next"] = isinstance(frame.get("next"), dict) and isinstance(frame["next"].get("cursor"), str)
obs["huge.first.bytes"] = len(raw)
obs["huge.first.meta"] = ((frame.get("data") or {}).get("meta") or {}).get("marker")
cursor = frame["next"]["cursor"]
c.send(5, {"v": 1, "kind": "next", "cursor": cursor})
frame2, _, raw2 = c.read_final(5)
obs["huge.second.items"] = len((frame2.get("data") or {}).get("items") or [])
obs["huge.second.next"] = frame2.get("next") is not None
obs["huge.second.bytes"] = len(raw2)
obs["huge.total"] = obs["huge.first.items"] + obs["huge.second.items"]

c.send(8, {"v": 1, "kind": "call", "argv": ["watch", "ping"], "literalFrom": None})
frame, _, _ = c.read_final(8)
obs["oversize.code"] = (frame.get("error") or {}).get("code")

c.send(6, {"v": 1, "kind": "index"})
frame, _, _ = c.read_final(6)
obs["index.items"] = len((frame.get("data") or {}).get("items") or [])
obs["index.next"] = isinstance(frame.get("next"), dict) and isinstance(frame["next"].get("cursor"), str)
if obs["index.next"]:
    c.send(7, {"v": 1, "kind": "next", "cursor": frame["next"]["cursor"]})
    frame2, _, _ = c.read_final(7)
    obs["index.second.items"] = len((frame2.get("data") or {}).get("items") or [])
c.close()

# A pending picker-like operation is cancelled when its connection closes.
c2 = Conn()
c2.hello()
c2.send(1, {"v": 1, "kind": "call", "argv": ["watch", "status"], "literalFrom": None})
line = c2.readline()
obs["cancel.pending"] = json.loads(line).get("progress") == {"state": "pending"}
c2.close()
deadline = time.time() + 3
obs["cancel.observed"] = False
while time.time() < deadline:
    try:
        text = open(probe_out, encoding="utf-8", errors="replace").read()
    except OSError:
        text = ""
    if "##KV## cancel.count=1" in text:
        obs["cancel.observed"] = True
        break
    time.sleep(0.05)

# 64 outstanding requests are accepted; the 65th is busy.
time.sleep(0.2)
c3 = Conn()
c3.hello()
for i in range(1, 65):
    c3.send(i, {"v": 1, "kind": "call", "argv": ["watch", "status"], "literalFrom": None})
for i in range(1, 65):
    line = c3.readline()
    frame = json.loads(line)
    assert frame.get("id") == i and frame.get("progress") == {"state": "pending"}, (i, frame)
c3.send(65, {"v": 1, "kind": "call", "argv": ["watch", "status"], "literalFrom": None})
line = c3.readline()
frame = json.loads(line[3:] if line.startswith(b"v1:") else line)
obs["limit.busy"] = (frame.get("error") or {}).get("code") if isinstance(frame.get("error"), dict) else frame.get("error")
obs["limit.id"] = frame.get("id")
c3.close()

# Two clients can use the socket at the same time.
time.sleep(0.2)
a = Conn()
b = Conn()
a.hello()
b.hello()
a.send(1, {"v": 1, "kind": "call", "argv": ["watch", "ping"], "literalFrom": None})
b.send(1, {"v": 1, "kind": "call", "argv": ["watch", "ping"], "literalFrom": None})
fa, _, _ = a.read_final(1)
fb, _, _ = b.read_final(1)
obs["two.a"] = fa.get("data")
obs["two.b"] = fb.get("data")
a.close()
b.close()

# Sixteen connections are accepted; the seventeenth gets one busy line.
time.sleep(0.2)
conns = []
for _ in range(16):
    x = Conn()
    h = x.hello()
    assert h.get("hello") == 1, h
    conns.append(x)
x17 = Conn()
line = x17.readline()
frame = json.loads(line)
obs["conn.limit"] = frame.get("error")
obs["conn.limit.message"] = frame.get("message")
x17.close()
for x in conns:
    x.close()

# A malformed hello closes the connection without a reply.
time.sleep(0.2)
bad = Conn()
bad.send_raw(b'{"hello":2,"client":"x"}\n')
try:
    line = bad.readline(timeout=2)
    obs["hello.invalid.closed"] = line == b""
except (EOFError, ConnectionResetError, BrokenPipeError):
    obs["hello.invalid.closed"] = True
bad.close()

obs["mode.dir"] = oct(os.stat(os.path.dirname(sock_path)).st_mode & 0o777)
obs["mode.socket"] = oct(os.stat(sock_path).st_mode & 0o777)

with open(obs_path, "w", encoding="utf-8") as fh:
    json.dump(obs, fh, ensure_ascii=True, sort_keys=True)
PY
PY_RC=$?
t_eq "the protocol client completed" "0" "$PY_RC"
if [[ $PY_RC -ne 0 ]]; then
  t_no "protocol observations were written" "$(cat "$OUT")"
  t_summary
  exit $?
fi

get() {
  python3 - "$OBS" "$1" <<'PY'
import json, sys
v = json.load(open(sys.argv[1], encoding="utf-8"))[sys.argv[2]]
print(json.dumps(v, ensure_ascii=True, separators=(",", ":")) if not isinstance(v, str) else v)
PY
}

t_section "hello and v1 request"
t_eq "hello answers with the shell boot id" "true" "$(get hello.ok)"
t_eq "the shell id is ASCII" "true" "$(get hello.ascii)"
t_eq "ping reaches the owner" "pong" "$(get ping.data)"
t_eq "the final reply carries the request id" "1" "$(get ping.id)"
t_eq "status is a typed record" "ready" "$(get status.state)"

t_section "progress and final"
t_eq "pending sends the pending progress then the custom progress" \
  '[{"state":"pending"},{"step":1}]' "$(get progress.values)"
t_eq "the settled final carries the outcome" "settled" "$(get pending.final.state)"

t_section "pagination and the 4 MiB socket cap"
t_true "the first huge page has at least one item" test "$(get huge.first.items)" -ge 1
t_eq "the first huge page has a next cursor" "true" "$(get huge.first.next)"
t_true "the first huge page fits the 4 MiB cap" test "$(get huge.first.bytes)" -le 4194304
t_eq "the second huge page has the remaining items" "2" "$(get huge.second.items)"
t_eq "the second huge page has no next cursor" "false" "$(get huge.second.next)"
t_true "the second huge page fits the 4 MiB cap" test "$(get huge.second.bytes)" -le 4194304
t_eq "every huge item is delivered once" "5" "$(get huge.total)"
t_eq "the page keeps its meta" "huge" "$(get huge.first.meta)"
t_eq "a >4 MiB reply without items is oversize" "oversize" "$(get oversize.code)"
t_true "the index is paged" test "$(get index.items)" -ge 1
t_eq "the index has a next cursor" "true" "$(get index.next)"
t_true "the second index page has items" test "$(get index.second.items)" -ge 1

t_section "cancellation on disconnect"
t_eq "the pending request reports pending" "true" "$(get cancel.pending)"
t_eq "closing the connection cancels the pending operation" "true" "$(get cancel.observed)"

t_section "limits"
t_eq "the 65th outstanding request is busy" "busy" "$(get limit.busy)"
t_eq "the busy reply keeps the request id" "65" "$(get limit.id)"
t_eq "two clients get independent replies" '["pong","pong"]' \
  "$(python3 - "$OBS" <<'PY'
import json, sys
v = json.load(open(sys.argv[1], encoding="utf-8"))
print(json.dumps([v["two.a"], v["two.b"]], separators=(",", ":")))
PY
)"
t_eq "the 17th connection is refused with busy" "busy" "$(get conn.limit)"
t_eq "the refused connection gets one error line" "too many connections" "$(get conn.limit.message)"
t_eq "a malformed hello closes the connection" "true" "$(get hello.invalid.closed)"

t_section "socket and directory modes"
t_eq "the runtime directory is 0700" "0o700" "$(get mode.dir)"
t_eq "the socket is 0600" "0o600" "$(get mode.socket)"

# --- second-shell refusal ----------------------------------------------------
t_section "second-shell refusal"
SECOND_OUT="$WORK/second.out"
launch_shell "$RUNTIME" "$SECOND_OUT"
SECOND_PID="$LAST_PID"
if wait_ready "$SECOND_OUT" "$SECOND_PID"; then
  t_ok "the second shell starts"
  for _ in $(seq 1 100); do
    grep -q 'another shell owns' "$SECOND_OUT" 2>/dev/null && break
    sleep 0.05
  done
  t_contains "the second shell logs the live owner" "another shell owns" "$(cat "$SECOND_OUT")"
  python3 - "$RUNTIME/shell.sock" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect(sys.argv[1])
s.sendall(b'{"hello":1,"client":"second-check"}\n')
line = s.recv(4096)
assert json.loads(line).get("hello") == 1, line
s.sendall(b'v1:{"id":1,"v":1,"kind":"call","argv":["watch","ping"],"literalFrom":null}\n')
line = s.recv(4096)
assert json.loads(line[3:]).get("data") == "pong", line
s.close()
PY
  t_eq "the first shell still answers after the second starts" "0" "$?"
else
  t_no "the second shell starts" "$(cat "$SECOND_OUT")"
fi

# --- stale socket recovery ---------------------------------------------------
t_section "stale socket recovery"
STALE_RUNTIME="$WORK/stale-runtime"
mkdir -m 700 "$STALE_RUNTIME"
python3 - "$STALE_RUNTIME/shell.sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.close()
PY
STALE_OUT="$WORK/stale.out"
launch_shell "$STALE_RUNTIME" "$STALE_OUT"
STALE_PID="$LAST_PID"
if wait_ready "$STALE_OUT" "$STALE_PID" && wait_socket "$STALE_RUNTIME/shell.sock" "$STALE_PID"; then
  t_ok "the shell binds over a stale socket path"
  python3 - "$STALE_RUNTIME/shell.sock" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect(sys.argv[1])
s.sendall(b'{"hello":1,"client":"stale-check"}\n')
line = s.recv(4096)
assert json.loads(line).get("hello") == 1, line
s.sendall(b'v1:{"id":1,"v":1,"kind":"call","argv":["watch","ping"],"literalFrom":null}\n')
line = s.recv(4096)
assert json.loads(line[3:]).get("data") == "pong", line
s.close()
PY
  t_eq "the recovered socket answers hello and ping" "0" "$?"
  t_eq "the recovered socket is 0600" "600" "$(stat -c %a "$STALE_RUNTIME/shell.sock")"
else
  t_no "the shell binds over a stale socket path" "$(cat "$STALE_OUT")"
fi

t_summary
