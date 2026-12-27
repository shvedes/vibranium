#!/bin/bash
# Headless Quickshell probe runner.
#
# A QML singleton cannot be unit-tested from node, but it can be *observed*
# from a live Quickshell: build a throwaway config that mirrors the shell
# tree, evaluate a probe that imports the real `qs.*` modules, print the
# values under test, and kill the process as soon as the probe says it is
# finished.
#
# The protocol a probe follows:
#
# console.log("##KV## " + key + "=" + value) // one per assertion
# console.log("##DONE##") // exactly one, last
#
# Records are structural, not substrings. Raw qs output prefixes a
# console.log line with " DEBUG qml: "; the record is the line with that
# prefix stripped when present, else the whole line, with a trailing CR
# stripped. Then:
#
# DONE the record is exactly "##DONE##" - "##DONE##x" is not DONE,
# and a value that merely contains "##DONE##" is not DONE.
# KV the record matches "##KV## <key>=<value>" where the key is
# nonempty and contains no whitespace or "=". Any record
# starting "##KV##" that does not match (empty key, no "=",
# whitespace in the key, no space after the token) is malformed.
# ERROR the record is exactly "##ERROR##" or starts "##ERROR## "
# ("##ERROR##" followed by a space or end of record).
# "##ERROR##x" is not an ERROR record.
#
# `qp_run` returns 0 only when the completion record validates: exactly
# one structural DONE, no malformed KV records, no KV record after the
# first structural DONE, and no structural ERROR record. That
# distinguishes contractual completion from a probe that died during
# construction, timed out, or printed DONE from an error path. Whether
# the *required* observations are present is enforced per key by
# qp_assert/qp_get: a missing key reads back as a sentinel that
# satisfies no assertion, never as an empty string.
# Distinguish present-but-empty from absent with qp_probe_ran.
# Probes that fail midway should additionally emit
# `console.log("##ERROR##...")` before DONE.
#
# One-pass observations: when qp_run completes, the output stream is
# parsed exactly once (pure bash, no subprocess) into associative
# arrays keyed by observation key, last emission wins - the same
# structural record rules the awk completion validation above uses.
# qp_get/qp_probe_ran then read from memory: no external process per
# lookup. Values are stored as data only (never eval'd, never
# written as shell code), so arbitrary value text is safe.
# A completion record (started/keys/outcome) is written by the harness
# to "<output>.meta" next to the raw probe output.
#
# Why a sentinel instead of Qt.quit: `Qt.quit` emits a signal with no
# receiver in this configuration, and `Qt.exit` is not hooked up either, so
# the process runs until it is killed. Waiting for the sentinel and then
# killing the process group takes ~110ms instead of a timeout.
#
# Offscreen is required: without it the engine tries to open a window on a
# display this test run has no business touching.

require_qs() {
  require_tools qs
  if platform_mismatch="$(platform_mismatch)"; then
    t_block "$platform_mismatch"
  fi
}

# _qp_ensure_cfg creates the mirror once and sets _QP_CFG as a real global.
#
# This is split out from qp_setup because a function whose last statement is
# an assignment to a global cannot be called in a command substitution: the
# assignment happens in the subshell and is discarded, so the caller keeps an
# empty _QP_CFG, the mirror is rebuilt on every qp_run, and qp_teardown has
# nothing to remove. Callers that want the path still use qp_setup, which
# echoes it.
_QP_CFG=""

# _qp_cleanup_all removes everything this library created. Registered with
# trap_add the first time a mirror exists, so a suite that forgets qp_teardown
# (or replaces its own EXIT trap) still leaves no mirror and no probe output
# behind.
_QP_PID=""

_qp_cleanup_all() {
  # A suite killed mid-probe (timeout/OOM of the outer script) must not
  # leave a headless qs behind: it loads the full shell graph, including
  # the file picker socket client, and would steal portal presentation
  # from the real shell.
  if [[ -n "${_QP_PID:-}" ]]; then
    kill -TERM -"$_QP_PID" 2>/dev/null || true
    _QP_PID=""
  fi
  if [[ -n $_QP_CFG && -d $_QP_CFG ]]; then
    rm -rf "$_QP_CFG"
    _QP_CFG=""
  fi
  _QP_TRAP_SET=""
  qp_cleanup_out
}

_QP_TRAP_SET=""

# _qp_register_cleanup installs the exit cleanup once per process. It must not
# be called from inside a command substitution: `cfg="$(qp_setup)"` is the
# documented way to learn the mirror's path, and a trap registered there fires
# when the substitution subshell exits, deleting the mirror the caller just
# asked for. qp_run registers it in the real shell instead.
_qp_register_cleanup() {
  [[ -n $_QP_TRAP_SET ]] && return 0
  _QP_TRAP_SET=1
  trap_add _qp_cleanup_all
}

_qp_ensure_cfg() {
  [[ -n $_QP_CFG && -d $_QP_CFG ]] && return 0
  local cfg entry
  cfg="$(mktemp -d "${TMPDIR:-/tmp}/vb-shell-qml.XXXXXX")" || return 1
  for entry in "$SHELL_DIR"/*; do
    [[ -e $entry ]] || continue
    ln -s "$entry" "$cfg/$(basename "$entry")"
  done
  # Shared modules live outside shell/ now; mirror them too so probes
  # can read their sources cfg-relatively (read("qml/Vibranium/...")).
  [[ -e "$cfg/qml" ]] || ln -s "$VIBRANIUM_DIR/qml" "$cfg/qml"
  _QP_CFG="$cfg"
  (( ${BASH_SUBSHELL:-0} == 0 )) && _qp_register_cleanup
  return 0
}

# qp_setup echoes the mirror's path, creating it if needed.
qp_setup() {
  _qp_ensure_cfg
  printf '%s' "$_QP_CFG"
}

qp_teardown() {
  _qp_cleanup_all
}

# qp_run <probe-file> [timeout-seconds] [offscreen-screen-config]
#
# Copies the probe into the mirror, runs it, and writes everything the probe
# printed to the file named by _QP_OUT. Returns 0 when ##DONE## arrived, 1
# when a probe never finished.
#
# _QP_OUT is replaced on every call, so a suite that runs the probe more than
# once must copy the output it needs out of it before the next run.
_QP_OUT=""
_QP_META=""
_QP_MALFORMED=0
declare -A _QP_VALS=()
declare -A _QP_PRESENT=()
_QP_PARSED_FOR=""

qp_cleanup_out() {
  if [[ -n $_QP_OUT && -f $_QP_OUT ]]; then
    rm -f "$_QP_OUT"
    _QP_OUT=""
  fi
  if [[ -n ${_QP_META:-} && -f $_QP_META ]]; then
    rm -f "$_QP_META"
    _QP_META=""
  fi
  _QP_VALS=()
  _QP_PRESENT=()
  _QP_PARSED_FOR=""
}

# _qp_parse_out - parse the completed observation stream ONCE into
# _QP_VALS/_QP_PRESENT (last emission wins), using the same structural
# record rules as the completion validation in qp_run: strip the
# optional qs " DEBUG qml: " prefix and a trailing CR, then accept
# only records of the exact form "##KV## <key>=<value>" with a
# nonempty key containing no whitespace or "=", and only records
# before the first structural DONE. Pure bash: reads the file
# in-process, launches nothing, and stores values as data.
_qp_parse_out() {
  _QP_VALS=()
  _QP_PRESENT=()
  _QP_PARSED_FOR=""
  [[ -n ${_QP_OUT:-} && -f $_QP_OUT ]] || return 1
  local line rec rest key
  while IFS= read -r line || [[ -n $line ]]; do
    rec=${line%$'\r'}
    if [[ $rec == ' '* && $rec =~ ^\ [A-Z]+\ qml:\ (.*)$ ]]; then
      rec=${BASH_REMATCH[1]}
    fi
    # The first structural DONE ends the observation stream; records
    # after it are malformed (the validation pass flags them) and
    # never enter the map, so they cannot override pre-DONE values.
    [[ $rec == '##DONE##' ]] && break
    [[ $rec == '##KV## '* ]] || continue
    rest=${rec#'##KV## '}
    [[ $rest == *"="* ]] || continue
    key=${rest%%=*}
    [[ -n $key && $key != *[[:space:]=]* ]] || continue
    _QP_VALS[$key]=${rest#*=}
    _QP_PRESENT[$key]=1
  done <"$_QP_OUT"
  _QP_PARSED_FOR="$_QP_OUT"
  return 0
}

# _qp_ensure_parsed - parse lazily when a lookup arrives for an
# output stream qp_run did not already parse (defensive; qp_run
# always parses, this covers hand-built _QP_OUT files in harness
# regressions). Keyed on the output path, which qp_run replaces via
# mktemp on every run.
_qp_ensure_parsed() {
  if [[ -n ${_QP_OUT:-} && ${_QP_PARSED_FOR:-} == "$_QP_OUT" ]]; then
    return 0
  fi
  _qp_parse_out
}

# _qp_probe_root_type <probe-file> - print the probe's root element
# type (the first object type in the file, after pragma/import lines
# and comments), or nothing when no root object can be read.
#
# A QML document is pragmas, imports, then exactly one root object,
# so the first "Type {" outside comments is the root type; string
# literals cannot precede it (they occur only on import lines, which
# are dropped before comment stripping). Pure awk over the file
# bytes: deterministic, no engine round-trip. A root type split
# across lines ("Window\n{") is recognised via a pending identifier.
_qp_probe_root_type() {
  awk '
    BEGIN { inblock = 0; pending = "" }
    {
      raw = $0
      if (!inblock && raw ~ /^[[:space:]]*(pragma|import)([[:space:]]|$)/) next
      # Strip /* */ block comments, honouring state across lines.
      line = ""
      rest = raw
      while (length(rest) > 0) {
        if (inblock) {
          e = index(rest, "*/")
          if (e == 0) { rest = ""; break }
          rest = substr(rest, e + 2); inblock = 0; continue
        }
        s = index(rest, "/*")
        if (s == 0) { line = line rest; rest = ""; break }
        line = line substr(rest, 1, s - 1)
        rest = substr(rest, s + 2)
        e = index(rest, "*/")
        if (e == 0) { inblock = 1; rest = ""; break }
        rest = substr(rest, e + 2)
      }
      c = index(line, "//")
      if (c > 0) line = substr(line, 1, c - 1)
      if (line ~ /^[[:space:]]*(pragma|import)([[:space:]]|$)/) next
      if (line ~ /^[[:space:]]*$/) next
      if (pending != "" && line ~ /^[[:space:]]*[{]/) { print pending; exit }
      pending = ""
      if (match(line, /[A-Za-z_][A-Za-z0-9_.]*[[:space:]]*[{]/)) {
        t = substr(line, RSTART, RLENGTH)
        sub(/[[:space:]]*[{].*/, "", t)
        print t
        exit
      }
      if (match(line, /[A-Za-z_][A-Za-z0-9_.]*/)) {
        cand = substr(line, RSTART, RLENGTH)
        trimmed = line
        sub(/^[[:space:]]*/, "", trimmed)
        sub(/[[:space:]]*$/, "", trimmed)
        if (trimmed == cand) pending = cand
      }
    }
  ' "$1" 2>/dev/null
}

qp_run() {
  local probe="$1" timeout="${2:-20}" platform=offscreen
  if [[ -n ${3:-} ]]; then platform+=":configfile=$3"; fi
  qp_cleanup_out
  _qp_ensure_cfg || return 2
  _qp_register_cleanup
  local cfg="$_QP_CFG"

  cp "$probe" "$cfg/__realprobe.qml"
  # Wrapper root choice. Quickshell puts an Item config root in a
  # proxy window scene, which Item-rooted probes need (a ListView's
  # delegates are only polished in a live scene), and puts a
  # ShellRoot config root in no window at all. A ShellRoot-rooted
  # probe declares its own Windows; with the proxy window present
  # those Windows never activate offscreen and forceActiveFocus
  # inside them is dropped (yt-music-browse-shelves' credits/search
  # focus). A global ShellRoot wrapper would starve Item probes of
  # a scene instead, so the wrapper follows the probe's declared
  # root type: ShellRoot probes get a ShellRoot wrap, every
  # other root (Item, Window, QtObject, Rectangle, undetected)
  # keeps the Item wrapper unchanged - Window-rooted probes create
  # and activate their own window under it. Detection is the static
  # _qp_probe_root_type scan; QP_WRAPPER_ROOT=item|shellroot|auto
  # overrides it (default auto) for a probe whose root cannot be
  # read statically.
  local probe_root_type wrapper_root
  probe_root_type="$(_qp_probe_root_type "$probe")"
  wrapper_root="${QP_WRAPPER_ROOT:-auto}"
  case "$wrapper_root" in
    shellroot|ShellRoot|SHELLROOT) wrapper_root=shellroot ;;
    item|Item|ITEM) wrapper_root=item ;;
    auto|"")
      case "$probe_root_type" in
        ShellRoot|*.ShellRoot) wrapper_root=shellroot ;;
        *) wrapper_root=item ;;
      esac
      ;;
    *) wrapper_root=item ;;
  esac
  # Bind the shared-library context before the probe loads, exactly as
  # the boot root does: probes import qs.common directly and never
  # construct Boot, so without this the Vibranium.Common consumers a
  # probe builds would read the unbound VbContext defaults (the stub
  # theme palette happens to match the fallbacks, but the stub icons
  # answer every lookup with an empty URL). ContextBinding lives in
  # qs.boot; the probe object is only created once the binding has
  # run, so no probe object is ever built against the stubs. (A
  # Loader would do, but it resizes its item to the loader's own
  # 1x1 area and probes that declare their surface size on their
  # root item would measure against that instead.) A probe that
  # loads Boot itself binds a second time, which assigns the same
  # shell singletons again.
  if [[ $wrapper_root == shellroot ]]; then
    cat >"$cfg/__probe.qml" <<'QML_EOF'
import QtQuick
import Quickshell
import qs.boot

ShellRoot {
  id: root

  property var probeItem: null

  function finishProbe(comp) {
    root.probeItem = comp.createObject(root)
  }

  function loadProbe() {
    const comp = Qt.createComponent(Qt.resolvedUrl("__realprobe.qml"))
    if (comp.status === Component.Ready) {
      root.finishProbe(comp)
    } else {
      comp.statusChanged.connect(() => {
        if (comp.status === Component.Ready) root.finishProbe(comp)
      })
    }
  }

  ContextBinding {
    Component.onCompleted: root.loadProbe()
  }
}
QML_EOF
  else
    cat >"$cfg/__probe.qml" <<'QML_EOF'
import QtQuick
import qs.boot

Item {
  id: root

  property Item probeItem: null

  width: root.probeItem ? root.probeItem.width : 1
  height: root.probeItem ? root.probeItem.height : 1

  function finishProbe(comp) {
    root.probeItem = comp.createObject(root)
  }

  function loadProbe() {
    const comp = Qt.createComponent(Qt.resolvedUrl("__realprobe.qml"))
    if (comp.status === Component.Ready) {
      root.finishProbe(comp)
    } else {
      comp.statusChanged.connect(() => {
        if (comp.status === Component.Ready) root.finishProbe(comp)
      })
    }
  }

  ContextBinding {
    Component.onCompleted: root.loadProbe()
  }
}
QML_EOF
  fi
  _QP_OUT="$(mktemp "${TMPDIR:-/tmp}/vb-shell-probe.XXXXXX")"
  _QP_META="${_QP_OUT}.meta"
  _QP_MALFORMED=0
  printf 'state=started\nprobe=%s\nprobe_root_type=%s\nwrapper_root=%s\n' \
    "$probe" "$probe_root_type" "$wrapper_root" >"$_QP_META"

  # The shell's Hyprland store has no values until a daemon publishes them,
  # and MotionPolicy then reads animations as off. Probes run without a
  # daemon, so give them the catalog defaults. Only inside the runner, where
  # VIBRANIUM_RUNTIME is private to the target: a direct run may point at the
  # live desktop. A suite that seeds its own publication keeps it.
  if [[ -n ${VB_TEST_RUN_ID:-} && -n ${VIBRANIUM_RUNTIME:-}
      && ! -e $VIBRANIUM_RUNTIME/pub/manifest.json ]]; then
    python3 -B "$TESTS_SHELL_DIR/fixtures/daemon/publish-hypr-defaults.py" \
      "$SHELL_DIR/common/settings/catalog.jsonc" "$VIBRANIUM_RUNTIME/pub" || return 2
  fi

  # setsid so the whole process group can be killed: qs spawns a render
  # thread and children that outlive a plain kill of the parent.
  setsid env QT_QPA_PLATFORM="$platform" QML_IMPORT_PATH="$VIBRANIUM_DIR/qml" \
    qs --no-color -p "$cfg/__probe.qml" >"$_QP_OUT" 2>&1 &
  local pid=$!
  _QP_PID="$pid"

  local waited=0
  local limit=$((timeout * 20))
  local outcome="timeout"
  # Structural DONE only: a bare record or the qs-prefixed record, and
  # nothing after the token but an optional CR. A value containing the
  # literal token, or a "##DONE##x" line, must not end the wait early:
  # killing the probe then would truncate a still-running probe and
  # misread its outcome.
  local done_re='(^| [A-Z]+ qml: )##DONE##'$'\r''?$'
  while ((waited < limit)); do
    if grep -Eq "$done_re" "$_QP_OUT" 2>/dev/null; then
      outcome="done"
      break
    fi
    # A probe that dies during construction never prints the sentinel. qs
    # stays alive in that case, so poll for a dead pid too rather than
    # burning the whole timeout.
    if ! kill -0 "$pid" 2>/dev/null; then
      outcome="exited"
      break
    fi
    sleep 0.05
    ((waited++))
  done

  # Intentional harness termination of a completed probe; bounded
  # escalation so a probe ignoring SIGTERM cannot stall the suite.
  kill -TERM -"$pid" 2>/dev/null
  local term_wait=0
  while ((term_wait < 40)) && kill -0 "$pid" 2>/dev/null; do
    sleep 0.05
    ((term_wait++))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL -"$pid" 2>/dev/null
  fi
  wait "$pid" 2>/dev/null
  _QP_PID=""

  # Validate the completion record structurally, in one pass (see the
  # protocol note at the top): exactly one DONE, no ERROR record, no
  # malformed KV record, and no valid KV record after the first DONE.
  # kv_count counts valid KV records; malformed KV records are counted
  # separately and never as valid observations.
  local rc=0 done_count=0 kv_count=0 error_count=0 malformed=0 kv_after_done=0
  local counts=""
  counts="$(awk '
    BEGIN { tab = sprintf("%c", 9); ws = " " tab sprintf("%c", 11) sprintf("%c", 12) sprintf("%c", 13); kv_re = "^##KV## [^" ws "=]+=" }
    {
      rec = $0
      sub(/\r$/, "", rec)
      if (rec ~ /^ [A-Z]+ qml: /) sub(/^ [A-Z]+ qml: /, "", rec)
      if (rec == "##DONE##") {
        done++
        if (!first_done) first_done = NR
        next
      }
      if (rec ~ /^##ERROR##($| )/) { err++; next }
      if (substr(rec, 1, 6) == "##KV##") {
        if (rec ~ kv_re) {
          kv++
          if (first_done && NR > first_done) after++
        } else {
          malformed++
        }
      }
    }
    END { printf "%d %d %d %d %d", done + 0, kv + 0, err + 0, malformed + 0, after + 0 }
  ' "$_QP_OUT" 2>/dev/null)" || true
  read -r done_count kv_count error_count malformed kv_after_done <<<"$counts"
  done_count="${done_count:-0}"
  kv_count="${kv_count:-0}"
  error_count="${error_count:-0}"
  malformed="${malformed:-0}"
  kv_after_done="${kv_after_done:-0}"
  if ((error_count > 0)); then rc=1; outcome="probe-error"; _QP_MALFORMED=1; fi
  if ((done_count != 1)); then
    rc=1
    # A duplicate DONE is a malformed completion record; zero DONE
    # (timeout/exited) is an unfinished probe, not a malformed one.
    if ((done_count > 1)); then _QP_MALFORMED=1; fi
    [[ $outcome == "done" ]] && outcome="malformed"
  fi
  if ((malformed > 0)); then rc=1; outcome="malformed"; _QP_MALFORMED=1; fi
  if ((kv_after_done > 0)); then rc=1; outcome="malformed"; _QP_MALFORMED=1; fi
  {
    printf 'state=finished\n'
    printf 'outcome=%s\n' "$outcome"
    printf 'done_count=%s\n' "$done_count"
    printf 'kv_count=%s\n' "$kv_count"
    printf 'error_count=%s\n' "$error_count"
    printf 'malformed_kv=%s\n' "$malformed"
    printf 'kv_after_done=%s\n' "$kv_after_done"
    printf 'valid=%s\n' "$([[ $rc == 0 ]] && echo true || echo false)"
  } >>"$_QP_META"
  # One-pass parse for in-memory lookups (see the protocol note).
  _qp_parse_out
  return $rc
}

# qp_malformed - true when the last probe's completion record was invalid.
qp_malformed() {
  [[ ${_QP_MALFORMED:-0} == 1 ]]
}

# qp_get <key> - the value the probe printed for a key.
#
# A key the probe never printed reads back as the sentinel
# __QP_MISSING__:<key>: a missing observation satisfies no assertion
# (not even an empty-string one), while a key printed with an empty
# value still reads back empty. Use qp_probe_ran to test presence.
QP_MISSING_PREFIX="__QP_MISSING__:"
# _qp_kv_last <key> - print the value of the last structural KV record
# for <key>. Reads the one-pass parsed map (see _qp_parse_out), so it
# launches no subprocess. Exits 1 when no such record exists, so
# present-but-empty stays distinguishable from absent.
_qp_kv_last() {
  _qp_ensure_parsed || return 1
  local key="$1"
  [[ -n ${_QP_PRESENT[$key]+x} ]] || return 1
  printf '%s\n' "${_QP_VALS[$key]}"
}
qp_get() {
  local value
  # Last emission wins: probes emit an initial clean error value and
  # overwrite it on failure paths; returning the first would mask
  # every later error behind the initial clean value.
  if value="$(_qp_kv_last "$1")"; then
    # Trailing newline preserved from the sed-based original: at
    # least one suite pipes qp_get into a line count.
    printf '%s\n' "$value"
  else
    printf '%s%s\n' "$QP_MISSING_PREFIX" "$1"
  fi
}

# qp_out prints the raw probe output, for diagnosing a failed run.
qp_out() {
  cat "$_QP_OUT" 2>/dev/null
}

# qp_probe_ran <key> - true when the key was printed at all. Distinguishes
# "the value was empty" from "the probe never got that far", which is the
# difference between a wrong value and a broken singleton.
qp_probe_ran() {
  _qp_ensure_parsed || return 1
  [[ -n ${_QP_PRESENT[$1]+x} ]]
}

# qp_assert <label> <key> <expected> - the common case: the probe printed a
# key and it must equal the expected text.
qp_assert() {
  local label="$1" key="$2" expected="$3"
  if ! qp_probe_ran "$key"; then
    t_no "$label" "$(printf 'probe never printed key "%s"\n--- probe output ---\n%s' "$key" "$(qp_out)")"
    return
  fi
  t_eq "$label" "$expected" "$(qp_get "$key")"
}

# qp_assert_contains <label> <key> <needle>
qp_assert_contains() {
  local label="$1" key="$2" needle="$3"
  if ! qp_probe_ran "$key"; then
    t_no "$label" "$(printf 'probe never printed key "%s"' "$key")"
    return
  fi
  t_contains "$label" "$needle" "$(qp_get "$key")"
}

# qp_assert_match <label> <key> <extended-regex>
qp_assert_match() {
  local label="$1" key="$2" regex="$3"
  if ! qp_probe_ran "$key"; then
    t_no "$label" "$(printf 'probe never printed key "%s"' "$key")"
    return
  fi
  t_match "$label" "$regex" "$(qp_get "$key")"
}
