#!/usr/bin/env bash
# Proof runner for the vb-layer-shell plugin. Unregistered on purpose (the
# suite catalog belongs to another round); run it by hand:
#
# src/lib/layershell/tests/run.sh
#
# Lanes, in order:
# build clean build of library, plugin and proof app (clang)
# nested overlay-only run inside nested Hyprland: get_layer_surface
# at layer 3, no get_toplevel, destroy on close, exit 0
# esc same, with real key input through wtype (h, i, Escape):
# text reaches the field, Esc dismisses before the env timer
# plain overlay plus a plain second window in the same process:
# layer surface and xdg toplevel side by side
# noplugin plugin disabled: the overlay window is a plain toplevel
# gamescope headless gamescope run: layer surface when the compositor
# advertises zwlr_layer_shell_v1, degraded toplevel otherwise
#
# Nested Hyprland runs on the host session when a host Wayland socket is
# available (WAYLAND_DISPLAY set), otherwise with the headless aquamarine
# backend. Its XDG_RUNTIME_DIR sits behind a short symlink under /tmp
# because Hyprland's IPC socket path must stay under the 108 byte sun_path
# limit; the long scratch path alone is too long. All scratch output
# (logs, traces) stays under /tmp/opencode/layershell-proof. Only PIDs
# started by this script are signalled, by PID, never by name.

set -u

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
LIB_DIR=$(cd -- "$TEST_DIR/.." && pwd)
BUILD_DIR="$TEST_DIR/build"
PROOF_BIN="$BUILD_DIR/tests/vb-layer-shell-proof"
PLUGIN_PATH="$BUILD_DIR/obj/plugins"
SCRATCH_BASE="/tmp/opencode/layershell-proof"
RUN_DIR=$(mktemp -d "$SCRATCH_BASE/run.XXXXXX") || exit 1
SHORT_DIR=$(mktemp -d /tmp/lsp.XXXXXX) || exit 1
RUNTIME_DIR="$RUN_DIR/runtime"
mkdir -p "$RUNTIME_DIR"
chmod 700 "$RUNTIME_DIR"
ln -s "$RUNTIME_DIR" "$SHORT_DIR/r"
HYPR_RUNTIME="$SHORT_DIR/r"

PASS=0
FAIL=0
SKIP=0
HYPR_PID=""
APP_PID=""

note() { printf '%s\n' "$*"; }
pass() { PASS=$((PASS + 1)); note "PASS: $*"; }
fail() { FAIL=$((FAIL + 1)); note "FAIL: $*"; }
skip() { SKIP=$((SKIP + 1)); note "SKIP: $*"; }
check() { # check <description> <grep -q args...>
    local desc=$1
    shift
    if "$@" > /dev/null 2>&1; then
        pass "$desc"
    else
        fail "$desc"
    fi
}

cleanup() {
    if [ -n "$APP_PID" ] && kill -0 "$APP_PID" 2> /dev/null; then
        kill "$APP_PID" 2> /dev/null
        wait "$APP_PID" 2> /dev/null
    fi
    if [ -n "$HYPR_PID" ] && kill -0 "$HYPR_PID" 2> /dev/null; then
        kill "$HYPR_PID" 2> /dev/null
        for _ in 1 2 3 4 5; do
            kill -0 "$HYPR_PID" 2> /dev/null || break
            sleep 1
        done
        kill -KILL "$HYPR_PID" 2> /dev/null
        wait "$HYPR_PID" 2> /dev/null
    fi
    rm -rf "$SHORT_DIR"
}
trap cleanup EXIT

host_wayland_socket() {
    local display=${WAYLAND_DISPLAY:-}
    local runtime=${XDG_RUNTIME_DIR:-}
    if [ -z "$display" ] || [ -z "$runtime" ]; then
        return 1
    fi
    case "$display" in
        */*) printf '%s\n' "$display" ;;
        *) printf '%s/%s\n' "$runtime" "$display" ;;
    esac
}

write_hypr_config() {
    cat > "$RUN_DIR/hyprland.conf" <<'EOF'
monitor = , 1280x800@60, 0x0, 1
animations { enabled = false }
misc {
    disable_hyprland_logo = true
    disable_splash_rendering = true
}
input { kb_layout = us }
EOF
}

hypr_ready() {
    [ -S "$HYPR_RUNTIME/wayland-1" ] && [ -n "$HYPR_PID" ] && kill -0 "$HYPR_PID" 2> /dev/null
}

wait_for_hyprland() {
    local tries=0
    while [ $tries -lt 24 ]; do
        if hypr_ready; then
            return 0
        fi
        if [ -n "$HYPR_PID" ] && ! kill -0 "$HYPR_PID" 2> /dev/null; then
            return 1
        fi
        sleep 0.5
        tries=$((tries + 1))
    done
    hypr_ready
}

start_hyprland() {
    write_hypr_config
    local host_socket
    host_socket=$(host_wayland_socket) || host_socket=""
    if [ -n "$host_socket" ] && [ -S "$host_socket" ]; then
        note "nested Hyprland: on host session socket $host_socket"
        env -u AQ_BACKEND XDG_RUNTIME_DIR="$HYPR_RUNTIME" WAYLAND_DISPLAY="$host_socket" \
            Hyprland --config "$RUN_DIR/hyprland.conf" > "$RUN_DIR/hyprland.log" 2>&1 &
        HYPR_PID=$!
        if wait_for_hyprland; then
            return 0
        fi
        note "nested Hyprland on host session failed; log tail:"
        tail -n 5 "$RUN_DIR/hyprland.log" 2> /dev/null || true
        kill -KILL "$HYPR_PID" 2> /dev/null
        wait "$HYPR_PID" 2> /dev/null
        HYPR_PID=""
    else
        note "nested Hyprland: no host Wayland socket in ambient env, trying headless backend"
    fi
    env AQ_BACKEND=headless XDG_RUNTIME_DIR="$HYPR_RUNTIME" Hyprland \
        --config "$RUN_DIR/hyprland.conf" > "$RUN_DIR/hyprland-headless.log" 2>&1 &
    HYPR_PID=$!
    if wait_for_hyprland; then
        note "nested Hyprland: headless backend up"
        return 0
    fi
    note "nested Hyprland headless failed; log tail:"
    tail -n 5 "$RUN_DIR/hyprland-headless.log" 2> /dev/null || true
    kill -KILL "$HYPR_PID" 2> /dev/null
    wait "$HYPR_PID" 2> /dev/null
    HYPR_PID=""
    return 1
}

hypr_instance() {
    local entry
    for entry in "$HYPR_RUNTIME"/hypr/*/; do
        [ -d "$entry" ] || continue
        basename "$entry"
        return 0
    done
    return 1
}

# run_proof <name> <logfile> [extra env assignments...]
# Runs the proof app in the foreground with a hard timeout; APP_EXIT holds
# the exit code. WAYLAND_DEBUG=client trace lands in the same logfile.
run_proof() {
    local name=$1 log=$2
    shift 2
    timeout 25 env XDG_RUNTIME_DIR="$HYPR_RUNTIME" WAYLAND_DISPLAY=wayland-1 \
        QT_PLUGIN_PATH="$PLUGIN_PATH" QT_WAYLAND_SHELL_INTEGRATION=vb-layer-shell \
        QT_FORCE_STDERR_LOGGING=1 WAYLAND_DEBUG=client \
        "$@" "$PROOF_BIN" > "$log" 2>&1
    APP_EXIT_CODE=$?
}

# run_proof_esc <logfile>: background run, real keys via wtype, Esc dismiss.
run_proof_esc() {
    local log=$1
    env XDG_RUNTIME_DIR="$HYPR_RUNTIME" WAYLAND_DISPLAY=wayland-1 \
        QT_PLUGIN_PATH="$PLUGIN_PATH" QT_WAYLAND_SHELL_INTEGRATION=vb-layer-shell \
        QT_FORCE_STDERR_LOGGING=1 WAYLAND_DEBUG=client \
        VB_PROOF_CLOSE_AFTER_MS=12000 \
        "$PROOF_BIN" > "$log" 2>&1 &
    APP_PID=$!
    local tries=0
    while [ $tries -lt 20 ]; do
        grep -q "PROOF_LAYER_APPLIED" "$log" 2> /dev/null && break
        kill -0 "$APP_PID" 2> /dev/null || break
        sleep 0.25
        tries=$((tries + 1))
    done
    # The proof QML requests text-field focus on a 400 ms timer after the
    # window maps; give it time before typing.
    sleep 1
    if kill -0 "$APP_PID" 2> /dev/null; then
        env XDG_RUNTIME_DIR="$HYPR_RUNTIME" WAYLAND_DISPLAY=wayland-1 wtype -k h 2> /dev/null
        sleep 0.3
        env XDG_RUNTIME_DIR="$HYPR_RUNTIME" WAYLAND_DISPLAY=wayland-1 wtype -k i 2> /dev/null
        sleep 0.3
        env XDG_RUNTIME_DIR="$HYPR_RUNTIME" WAYLAND_DISPLAY=wayland-1 wtype -k Escape 2> /dev/null
    fi
    tries=0
    while kill -0 "$APP_PID" 2> /dev/null && [ $tries -lt 40 ]; do
        sleep 0.25
        tries=$((tries + 1))
    done
    if kill -0 "$APP_PID" 2> /dev/null; then
        kill "$APP_PID" 2> /dev/null
    fi
    wait "$APP_PID" 2> /dev/null
    APP_EXIT_CODE=$?
    APP_PID=""
}

APP_EXIT_CODE=0

note "scratch: $RUN_DIR"
note "== build =="
BUILD_LOG="$RUN_DIR/build.log"
if make -C "$TEST_DIR" clean > /dev/null 2>&1 && make -C "$TEST_DIR" > "$BUILD_LOG" 2>&1; then
    pass "build library, plugin and proof app"
else
    fail "build library, plugin and proof app (see $BUILD_LOG)"
    tail -n 30 "$BUILD_LOG"
fi
OWN_WARNINGS=$(grep "warning:" "$BUILD_LOG" 2> /dev/null | grep -c "$LIB_DIR" || true)
QT_WARNINGS=$(grep -c "warning:" "$BUILD_LOG" 2> /dev/null | head -n 1 || true)
note "warnings: $QT_WARNINGS total in build log, $OWN_WARNINGS pointing at src/lib/layershell"
if [ -x "$PROOF_BIN" ] && [ -f "$PLUGIN_PATH/wayland-shell-integration/libvb-layer-shell.so" ]; then
    pass "plugin .so and proof binary present"
else
    fail "plugin .so or proof binary missing"
fi
if [ "$OWN_WARNINGS" -gt 0 ] 2> /dev/null; then
    fail "zero warnings in own code ($OWN_WARNINGS found, see build log)"
else
    pass "zero warnings in own code (Qt header pedantic noise excluded: $QT_WARNINGS)"
fi

NESTED_OK=0
if command -v Hyprland > /dev/null 2>&1; then
    if start_hyprland; then
        NESTED_OK=1
        HIS=$(hypr_instance || true)
        if [ -n "$HIS" ]; then
            note "nested Hyprland instance: $HIS"
            XDG_RUNTIME_DIR="$HYPR_RUNTIME" HYPRLAND_INSTANCE_SIGNATURE="$HIS" \
                hyprctl monitors > "$RUN_DIR/monitors.txt" 2>&1 || true
            head -n 5 "$RUN_DIR/monitors.txt" || true
        fi
        note "socket path length: ${#HYPR_RUNTIME}/hypr/$HIS/.socket.sock (limit 108)"
    else
        skip "nested Hyprland unavailable (see $RUN_DIR/hyprland.log)"
    fi
else
    skip "Hyprland not installed"
fi

if [ "$NESTED_OK" -eq 1 ]; then
    note "== nested: overlay only =="
    LOG="$RUN_DIR/nested-overlay.log"
    run_proof overlay "$LOG" VB_PROOF_CLOSE_AFTER_MS=3000
    [ "$APP_EXIT_CODE" -eq 0 ] && pass "overlay run exits 0" || fail "overlay run exits 0 (got $APP_EXIT_CODE)"
    check "trace shows get_layer_surface at layer 3 with proof namespace" \
        grep -q 'get_layer_surface.*3, "vibranium:proof"' "$LOG"
    check "trace shows set_anchor(15)" grep -q 'set_anchor(15)' "$LOG"
    check "trace shows set_exclusive_zone(-1)" grep -q 'set_exclusive_zone(-1)' "$LOG"
    check "trace shows set_keyboard_interactivity(1)" grep -q 'set_keyboard_interactivity(1)' "$LOG"
    check "trace shows configure and ack_configure" grep -q 'ack_configure' "$LOG"
    if grep -q 'get_toplevel' "$LOG"; then
        fail "no get_toplevel for the proof window"
    else
        pass "no get_toplevel for the proof window"
    fi
    check "layer surface destroyed on close" grep -q 'zwlr_layer_surface_v1#[0-9]*\.destroy()' "$LOG"
    check "keyboard focus reached the text field on map" grep -q 'PROOF_FOCUS active=true' "$LOG"
    check "plugin bound zwlr_layer_shell_v1" grep -q 'zwlr_layer_shell_v1 bound at version' "$LOG"

    note "== nested: Esc via wtype =="
    if command -v wtype > /dev/null 2>&1; then
        LOG="$RUN_DIR/nested-esc.log"
        run_proof_esc "$LOG"
        [ "$APP_EXIT_CODE" -eq 0 ] && pass "Esc run exits 0" || fail "Esc run exits 0 (got $APP_EXIT_CODE)"
        check "typed keys reached the text field" grep -q 'PROOF_TEXT hi' "$LOG"
        check "Esc dismissed the overlay" grep -q 'PROOF_ESC_CLOSE' "$LOG"
        if grep -q 'PROOF_CLOSE env timer' "$LOG"; then
            fail "Esc run closed by Esc, not by env timer"
        else
            pass "Esc run closed by Esc, not by env timer"
        fi
        check "Esc run destroyed the layer surface" grep -q 'zwlr_layer_surface_v1#[0-9]*\.destroy()' "$LOG"
    else
        skip "wtype not installed; Esc injection unavailable (env timer close covered above)"
    fi

    note "== nested: overlay plus plain window =="
    LOG="$RUN_DIR/nested-plain.log"
    run_proof plain "$LOG" VB_PROOF_PLAIN=1 VB_PROOF_CLOSE_AFTER_MS=3500
    [ "$APP_EXIT_CODE" -eq 0 ] && pass "plain-window run exits 0" || fail "plain-window run exits 0 (got $APP_EXIT_CODE)"
    check "overlay is a layer surface beside the plain window" \
        grep -q 'get_layer_surface.*3, "vibranium:proof"' "$LOG"
    check "plain window is an xdg toplevel in the same process" grep -q 'get_toplevel' "$LOG"

    note "== nested: plugin disabled =="
    LOG="$RUN_DIR/nested-noplugin.log"
    timeout 25 env -u QT_WAYLAND_SHELL_INTEGRATION \
        XDG_RUNTIME_DIR="$HYPR_RUNTIME" WAYLAND_DISPLAY=wayland-1 \
        QT_PLUGIN_PATH="$PLUGIN_PATH" QT_FORCE_STDERR_LOGGING=1 WAYLAND_DEBUG=client \
        VB_PROOF_CLOSE_AFTER_MS=2500 "$PROOF_BIN" > "$LOG" 2>&1
    APP_EXIT_CODE=$?
    [ "$APP_EXIT_CODE" -eq 0 ] && pass "plugin-disabled run exits 0" || fail "plugin-disabled run exits 0 (got $APP_EXIT_CODE)"
    check "without the plugin the overlay window is a plain toplevel" grep -q 'get_toplevel' "$LOG"
    if grep -q 'get_layer_surface' "$LOG"; then
        fail "without the plugin no layer surface is created"
    else
        pass "without the plugin no layer surface is created"
    fi
fi

note "== gamescope fallback lane =="
if command -v gamescope > /dev/null 2>&1; then
    LOG="$RUN_DIR/gamescope.log"
    timeout 30 env QT_PLUGIN_PATH="$PLUGIN_PATH" QT_WAYLAND_SHELL_INTEGRATION=vb-layer-shell \
        QT_FORCE_STDERR_LOGGING=1 WAYLAND_DEBUG=client VB_PROOF_CLOSE_AFTER_MS=2500 \
        gamescope --backend headless -W 1280 -H 800 --expose-wayland -- "$PROOF_BIN" > "$LOG" 2>&1
    APP_EXIT_CODE=$?
    [ "$APP_EXIT_CODE" -eq 0 ] && pass "gamescope run exits 0" || fail "gamescope run exits 0 (got $APP_EXIT_CODE)"
    if grep -q '"zwlr_layer_shell_v1"' "$LOG"; then
        note "gamescope advertises zwlr_layer_shell_v1; expecting a layer surface"
        check "gamescope run created a layer surface" grep -q 'get_layer_surface' "$LOG"
    else
        check "degraded log line without zwlr_layer_shell_v1" grep -q 'degraded: no-layer-shell' "$LOG"
        check "degraded run fell back to a toplevel" grep -q 'get_toplevel' "$LOG"
    fi
else
    skip "gamescope not installed"
fi

note "== summary =="
note "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
note "scratch dir: $RUN_DIR"
if [ "$FAIL" -gt 0 ]; then
    note "RESULT: FAIL"
    exit 1
fi
if [ "$NESTED_OK" -eq 0 ]; then
    note "RESULT: PENDING (nested Hyprland lane unavailable; proof incomplete)"
    exit 1
fi
note "RESULT: PASS"
exit 0
