#!/bin/bash
# Suite: yt-music-transport - owner/presentation socket transport:
# stale-socket cleanup after winning the D-Bus name, 0700/0600 modes,
# a losing second owner leaving the socket untouched, second-client
# fencing, malformed/oversize line errors, and disconnect cancellation.
# Also runs the C++ pressure-hysteresis/framing transport checks.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/nativebuild.sh"

t_init "yt-music-transport" "owner socket transport: stale cleanup, modes, fencing, errors, pressure, disconnect cancellation"

require_tools bash python3 grep sed awk timeout dbus-daemon busctl stat make

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-yt-music-transport.XXXXXX")"
OWN_PIDS=()
cleanup_pids() {
  local pid
  for pid in "${OWN_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
  for pid in "${OWN_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && wait "$pid" 2>/dev/null || true
  done
}
trap_add 'cleanup_pids; chmod -R u+w "$TMP" 2>/dev/null || true; rm -rf "$TMP"'

t_section "the app artifact"
APP_BIN=""
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  APP_BIN="${VB_YT_MUSIC_APP_BIN:-}"
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    ROOT="${VB_TEST_ARTIFACT_YT_MUSIC:-}"
    [[ -n "$ROOT" && -x "$ROOT/bin/vb-app-yt-music" ]] && APP_BIN="$ROOT/bin/vb-app-yt-music"
  fi
  if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    t_block "YT Music app artifact unset under runner (VB_YT_MUSIC_APP_BIN=$APP_BIN)"
  fi
  t_ok "the app artifact is prepared" "$APP_BIN"
else
  DEST="$TMP/appbuild"
  if native_build "$VIBRANIUM_DIR/src/apps/yt-music" "$DEST" >/dev/null 2>&1 &&
    [[ -x "$DEST/bin/vb-app-yt-music" ]]; then
    APP_BIN="$DEST/bin/vb-app-yt-music"
    t_ok "the app artifact is prepared" "native_build"
  else
    APP_BIN="$VIBRANIUM_DIR/src/apps/yt-music/build/bin/vb-app-yt-music"
    if [[ -x "$APP_BIN" ]]; then
      t_ok "the app artifact is prepared" "in-tree build"
    else
      t_no "the app artifact is prepared" "native_build failed and no in-tree binary"
      t_summary
      exit 1
    fi
  fi
fi

t_section "C++ transport checks: framing, line limits, pressure hysteresis"
NATIVE="$VIBRANIUM_DIR/src/apps/yt-music"
TBUILD="$TMP/tbuild"
make -s -C "$NATIVE" BUILD_DIR="$TBUILD" "$TBUILD/tests/yt-transport" \
  >"$TMP/tbuild.log" 2>&1
TRC=$?
t_eq "transport test binary builds" "0" "$TRC"
if [[ -x "$TBUILD/tests/yt-transport" ]]; then
  "$TBUILD/tests/yt-transport" >"$TMP/transport.log" 2>&1
  t_eq "transport unit checks pass" "0" "$?"
  t_contains "transport checks cover pressure hysteresis" "pressure hysteresis" \
    "$(<"$TMP/transport.log")"
  t_contains "transport checks report zero failures" "0 failures" \
    "$(<"$TMP/transport.log")"
else
  t_no "transport unit checks pass" "$(tail -5 "$TMP/tbuild.log")"
fi

t_section "owner socket: stale cleanup, modes, second owner"
W="$TMP/world"
mkdir -p "$W/home" "$W/config/vibranium" "$W/run/vibranium" \
  "$W/state" "$W/cache" "$W/data"
chmod 700 "$W/run" "$W/run/vibranium"
printf '{}\n' > "$W/config/vibranium/settings.json"
export HOME="$W/home"
export XDG_CONFIG_HOME="$W/config"
export XDG_CACHE_HOME="$W/cache"
export XDG_DATA_HOME="$W/data"
export XDG_RUNTIME_DIR="$W/run"
export VIBRANIUM_RUNTIME="$W/run/vibranium"
export VIBRANIUM_STATE="$W/state"
export VIBRANIUM_CACHE="$W/cache"
export QT_QPA_PLATFORM=offscreen
export QT_FORCE_STDERR_LOGGING=1
export VB_YT_MUSIC_NO_TRAY=1
export VB_YT_MUSIC_AUDIO=null
export VB_YT_MUSIC_PROVIDER=fixture
export VB_YT_MUSIC_TRACK_CACHE_MIB=0
export VB_YT_MUSIC_IDLE_MS=60000
unset WAYLAND_DISPLAY VIBRANIUM_YT_MUSIC_BACKEND

BUS_OUT="$(dbus-daemon --session --fork --print-address=1 --print-pid=1 2>/dev/null || true)"
if [[ -z "$BUS_OUT" ]]; then
  t_no "private bus started" "dbus-daemon failed"
  t_summary
  exit 1
fi
export DBUS_SESSION_BUS_ADDRESS="$(printf '%s\n' "$BUS_OUT" | head -n 1)"
BUS_PID="$(printf '%s\n' "$BUS_OUT" | tail -n 1)"
OWN_PIDS+=("$BUS_PID")
t_ok "private bus started" "pid $BUS_PID"

SOCK="$W/run/vibranium/yt-music.sock"
python3 - "$SOCK" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.close()
PY
STALE_INODE="$(stat -c '%i' "$SOCK" 2>/dev/null || true)"
# Keep the stale inode in use so the filesystem cannot hand the same number
# to the replacement socket.
ln "$SOCK" "$W/stale.sock" 2>/dev/null || true

"$APP_BIN" --dbus-activate < /dev/null > "$W/owner.log" 2>&1 &
OWNER_PID=$!
OWN_PIDS+=("$OWNER_PID")
OWNED=0
for _ in $(seq 1 100); do
  if busctl --user --auto-start=no call org.vibranium.YtMusic \
      /org/vibranium/YtMusic org.vibranium.AppControl1 Status >/dev/null 2>&1; then
    OWNED=1
    break
  fi
  kill -0 "$OWNER_PID" 2>/dev/null || break
  sleep 0.05
done
NEW_INODE="$(stat -c '%i' "$SOCK" 2>/dev/null || true)"
t_eq "hidden owner owns the app name" "1" "$OWNED"
CLEANED=0
if [[ -S "$SOCK" && "$STALE_INODE" != "$NEW_INODE" ]]; then CLEANED=1; fi
t_eq "owner replaces a stale socket after winning the name" "1" "$CLEANED"
t_eq "runtime directory mode is 0700" "700" "$(stat -c '%a' "$W/run/vibranium")"
t_eq "socket mode is 0600" "600" "$(stat -c '%a' "$SOCK")"

INODE1="$(stat -c '%i' "$SOCK")"
timeout 10 "$APP_BIN" --dbus-activate < /dev/null > "$W/loser.log" 2>&1
t_eq "a second owner exits 0 after losing the name" "0" "$?"
t_eq "the losing process leaves the owner socket untouched" "$INODE1" \
  "$(stat -c '%i' "$SOCK" 2>/dev/null || true)"
OWNERS="$(busctl --user --no-pager list --no-legend 2>/dev/null \
  | awk '{print $1}' | grep -cxF "org.vibranium.YtMusic" || true)"
t_eq "one app name remains after a losing launch" "1" "$OWNERS"

t_section "socket protocol: fencing, errors, disconnect cancellation"
python3 - "$SOCK" > "$W/socket.tsv" 2>&1 <<'PY'
import json
import os
import select
import socket
import sys
import time

path = sys.argv[1]


def out(ok, label, detail=""):
    print(("PASS" if ok else "FAIL") + "\t" + label + "\t" + detail, flush=True)


class Client:
    def __init__(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(5)
        self.sock.connect(path)
        self.buf = b""

    def send(self, obj):
        self.sock.sendall((json.dumps(obj, separators=(",", ":")) + "\n").encode())

    def send_raw(self, data):
        self.sock.sendall(data)

    def line(self, timeout=5):
        deadline = time.monotonic() + timeout
        while True:
            idx = self.buf.find(b"\n")
            if idx >= 0:
                line = self.buf[:idx]
                self.buf = self.buf[idx + 1:]
                return json.loads(line.decode())
            remain = deadline - time.monotonic()
            if remain <= 0:
                raise TimeoutError("line timeout")
            r, _, _ = select.select([self.sock], [], [], remain)
            if not r:
                raise TimeoutError("line timeout")
            chunk = self.sock.recv(65536)
            if not chunk:
                return None
            self.buf += chunk

    def wait_id(self, rid, timeout=8):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            msg = self.line(max(0.05, deadline - time.monotonic()))
            if msg is None:
                return None
            if msg.get("id") == rid:
                return msg
        return None

    def wait_ready(self, timeout=8):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            msg = self.line(max(0.05, deadline - time.monotonic()))
            if msg is None:
                return None
            if msg.get("event") == "ready":
                return msg
        return None

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


c1 = None
c2 = None
c3 = None
try:
    c1 = Client()
    ready = c1.wait_ready(8)
    out(ready is not None and ready.get("protocol") == 1
        and "browse" in ready.get("commands", []),
        "ready event carries protocol 1 and commands", str(ready)[:120])
    c1.send({"id": 1, "cmd": "ping"})
    pong = c1.wait_id(1)
    out(pong is not None and pong.get("ok") is True, "first client ping succeeds",
        str(pong)[:120])

    c2 = Client()
    closed = False
    deadline = time.monotonic() + 2
    try:
        while time.monotonic() < deadline:
            r, _, _ = select.select([c2.sock], [], [], 0.1)
            if r:
                data = c2.sock.recv(256)
                if data == b"":
                    closed = True
                    break
            if c2.sock.fileno() < 0:
                closed = True
                break
    except OSError:
        closed = True
    out(closed, "second client is fenced off", "not closed")
    c1.send({"id": 2, "cmd": "ping"})
    pong2 = c1.wait_id(2)
    out(pong2 is not None and pong2.get("ok") is True,
        "first client stays responsive after fencing", str(pong2)[:120])

    c1.send_raw(b"{bad\n")
    err = c1.line(3)
    out(err is not None and err.get("event") == "error"
        and err.get("message") == "Malformed request",
        "malformed JSON returns a protocol error", str(err)[:120])
    c1.send({"id": 3, "cmd": "ping"})
    pong3 = c1.wait_id(3)
    out(pong3 is not None and pong3.get("ok") is True,
        "malformed line does not close the channel", str(pong3)[:120])

    c1.send_raw(b"a" * (8 * 1024 * 1024 + 64) + b"\n")
    bigerr = None
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        msg = c1.line(3)
        if msg is not None and msg.get("event") == "error":
            bigerr = msg
            break
    out(bigerr is not None and bigerr.get("message") == "Request line is too long",
        "line over 8 MiB returns an error", str(bigerr)[:120])
    c1.send({"id": 4, "cmd": "ping"})
    pong4 = c1.wait_id(4)
    out(pong4 is not None and pong4.get("ok") is True,
        "oversize line does not close the channel", str(pong4)[:120])

    # Fill the per-client async pending cap, then drop the connection.
    for i in range(64):
        c1.send({"id": 1000 + i, "cmd": "browse", "kind": "search",
                 "query": "transport-cancel-%d" % i,
                 "replaceKey": "transport-cancel-%d" % i})
    time.sleep(0.02)
    c1.close()
    c1 = None
    time.sleep(0.4)

    c3 = Client()
    ready3 = c3.wait_ready(8)
    out(ready3 is not None and ready3.get("protocol") == 1,
        "disconnect releases the single presentation slot",
        str(ready3)[:120])
    c3.send({"id": 5, "cmd": "browse", "kind": "search",
             "query": "transport-reconnect", "replaceKey": "transport-reconnect"})
    browse = c3.wait_id(5, timeout=10)
    out(browse is not None and browse.get("ok") is True,
        "pending work from the dropped client is cancelled",
        str(browse)[:180])
    c3.send({"id": 6, "cmd": "ping"})
    pong6 = c3.wait_id(6)
    out(pong6 is not None and pong6.get("ok") is True,
        "new client controls the owner after disconnect", str(pong6)[:120])
    c3.send({"id": 7, "cmd": "shutdown"})
    time.sleep(0.2)
    c3.close()
    c3 = None
except Exception as exc:
    out(False, "socket protocol exception", repr(exc))
finally:
    for c in (c1, c2, c3):
        if c is not None:
            c.close()
PY
while IFS=$'\t' read -r status label detail; do
  [[ -z "$status" ]] && continue
  case "$status" in
    PASS) t_ok "$label" "$detail" ;;
    FAIL) t_no "$label" "$detail" ;;
  esac
done < "$W/socket.tsv"
if [[ ! -s "$W/socket.tsv" ]]; then
  t_no "socket protocol driver produced results" "empty output"
fi

OWNER_DONE=0
for _ in $(seq 1 100); do
  if ! kill -0 "$OWNER_PID" 2>/dev/null; then OWNER_DONE=1; break; fi
  sleep 0.05
done
t_eq "owner exits cleanly after protocol shutdown" "1" "$OWNER_DONE"

t_summary
