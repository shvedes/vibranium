#!/bin/bash
# Suite: no-workarounds - the native code policy.
#
# Scans non-test C++ under src/ (excluding build/ and moc_*) and app QML
# under src/*/*/qml/ for the six workaround rules. Every current match has one
# allowlist entry in tests/shell/fixtures/no-workarounds.allow, in the form
# <path>:<rule>:<tag>. One entry covers one site: one matching C++ line, or
# one QML file for qml-vbprocess. The forbidden value of a match is reported
# with its file, line, rule and policy class.
#
# The allowlist is a ratchet. A match without an entry fails, and an entry
# without a match fails too, so every fix must remove the workaround and
# its entry together.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "no-workarounds" "native workaround policy: exact allowlist, no new matches, no stale entries"

require_tools awk find grep rg sort

ROOT="$VIBRANIUM_DIR"
ALLOW="$VIBRANIUM_DIR/tests/shell/fixtures/no-workarounds.allow"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-no-workarounds.XXXXXX")"
trap_add 'rm -rf "$WORK"'

# POSIX exec family only: a broad \bexecv?p?e?\( pattern also matched every
# exec() method, including each app's QGuiApplication::exec().
rule_pattern() {
  case "$1" in
    shell-out)
      printf '%s' 'setProgram\(QStringLiteral\("|start(Detached)?\(QStringLiteral\("|posix_spawnp?\(|\bexec(?:v|vp|vpe|ve|l|lp|le)\(|"(hyprctl|gsettings|udisksctl|lsblk|findmnt|gio|xdg-open|awk|git|mediainfo|ffmpeg|systemctl|systemd-run|xrdb|vb-shell|notify-send|wl-copy)"'
      ;;
    runtime-loading)
      printf '%s' 'dlopen\(|dlsym\(|QLibrary(?!Info)'
      ;;
    checkout-discovery)
      # A catalog literal passed to vb::paths::asset names a generation
      # asset, not checkout discovery; every other catalog.jsonc still matches.
      printf '%s' 'probeVibraniumHome|(?<!vb::paths::asset\("shell/common/settings/)catalog\.jsonc|shell/assets|\.local/share/vibranium'
      ;;
    sleep)
      printf '%s' 'msleep\(|usleep\(|sleep_for\(|sleepMs\('
      ;;
    self-env)
      printf '%s' 'qputenv\("VB_|setenv\("VB_'
      ;;
    *)
      return 1
      ;;
  esac
}

rule_policy() {
  case "$1" in
    shell-out) printf 'C1,C6' ;;
    runtime-loading) printf 'C2' ;;
    checkout-discovery) printf 'C3' ;;
    sleep) printf 'C4' ;;
    self-env) printf 'C7' ;;
    qml-vbprocess) printf 'C6' ;;
    *) return 1 ;;
  esac
}

rule_known() {
  case "$1" in
    shell-out|runtime-loading|checkout-discovery|sleep|self-env|qml-vbprocess) return 0 ;;
    *) return 1 ;;
  esac
}

list_cpp_files() {
  local root="$1"
  (cd "$root" && find src -type f \
    \( -name '*.c' -o -name '*.cc' -o -name '*.cpp' -o -name '*.cxx' \
       -o -name '*.h' -o -name '*.hpp' \) \
    | awk '$0 !~ /(^|\/)build\// && $0 !~ /(^|\/)tests\// && $0 !~ /(^|\/)moc_[^\/]*$/ { print }' \
    | LC_ALL=C sort)
}

list_qml_files() {
  local root="$1"
  (cd "$root" && find src -type f -name '*.qml' \
    | awk -F/ '$1 == "src" && NF >= 5 && $4 == "qml" { print }' \
    | LC_ALL=C sort)
}

# scan_pattern <root> <rule> <pattern> <policy> <prefix>
scan_pattern() {
  local root="$1" rule="$2" pattern="$3" policy="$4" prefix="$5"
  local -a files=()
  mapfile -t files < <(list_cpp_files "$root")
  ((${#files[@]} > 0)) || return 0
  local raw="" status=0
  raw="$(cd "$root" && rg -H -n --no-heading --color never -P -e "$pattern" -- "${files[@]}")" || status=$?
  ((status <= 1)) || {
    printf 'scan failed for rule %s (rg exit %d)\n' "$rule" "$status" >>"$prefix.invalid"
    return 0
  }
  [[ -n $raw ]] || return 0
  local rec path rest line text
  while IFS= read -r rec; do
    [[ -n $rec ]] || continue
    path="${rec%%:*}"
    rest="${rec#*:}"
    line="${rest%%:*}"
    text="${rest#*:}"
    if [[ ! $line =~ ^[0-9]+$ ]]; then
      printf 'unexpected scan record: %s\n' "$rec" >>"$prefix.invalid"
      continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$path" "$line" "$rule" "$policy" "$text" >>"$prefix.matches"
  done <<<"$raw"
}

# scan_qml <root> <prefix> - one site per file containing VbProcess.
scan_qml() {
  local root="$1" prefix="$2"
  local -a files=()
  mapfile -t files < <(list_qml_files "$root")
  ((${#files[@]} > 0)) || return 0
  local raw="" status=0
  raw="$(cd "$root" && rg -H -n --no-heading --color never -F -e 'VbProcess' -- "${files[@]}")" || status=$?
  ((status <= 1)) || {
    printf 'scan failed for rule qml-vbprocess (rg exit %d)\n' "$status" >>"$prefix.invalid"
    return 0
  }
  [[ -n $raw ]] || return 0
  local -A seen=()
  local rec path rest line text
  while IFS= read -r rec; do
    [[ -n $rec ]] || continue
    path="${rec%%:*}"
    rest="${rec#*:}"
    line="${rest%%:*}"
    text="${rest#*:}"
    if [[ -n ${seen[$path]:-} ]]; then
      continue
    fi
    seen[$path]=1
    if [[ ! $line =~ ^[0-9]+$ ]]; then
      printf 'unexpected scan record: %s\n' "$rec" >>"$prefix.invalid"
      continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$path" "$line" "qml-vbprocess" "C6" "$text" >>"$prefix.matches"
  done <<<"$raw"
}

# evaluate_tree <root> <allowlist> <prefix>
# Writes matches/violations/stale/invalid TSV or text files and returns 1
# when any of violations, stale or invalid is non-empty.
evaluate_tree() {
  local root="$1" allow="$2" prefix="$3"
  : >"$prefix.matches"
  : >"$prefix.violations"
  : >"$prefix.stale"
  : >"$prefix.invalid"

  local rule pattern policy
  for rule in shell-out runtime-loading checkout-discovery sleep self-env; do
    pattern="$(rule_pattern "$rule")" || continue
    policy="$(rule_policy "$rule")" || continue
    scan_pattern "$root" "$rule" "$pattern" "$policy" "$prefix"
  done
  scan_qml "$root" "$prefix"

  local -A allow_count=()
  local -A allow_records=()
  local n=0 raw trimmed path rest rule2 tag key record
  if [[ ! -r $allow ]]; then
    printf 'allowlist is not readable: %s\n' "$allow" >>"$prefix.invalid"
  else
    while IFS= read -r raw || [[ -n $raw ]]; do
      n=$((n + 1))
      trimmed="${raw%$'\r'}"
      [[ -z $trimmed || $trimmed == \#* ]] && continue
      if [[ $trimmed != *:*:* ]]; then
        printf 'allowlist line %d is not <path>:<rule>:<tag>: %s\n' "$n" "$trimmed" >>"$prefix.invalid"
        continue
      fi
      path="${trimmed%%:*}"
      rest="${trimmed#*:}"
      rule2="${rest%%:*}"
      tag="${rest#*:}"
      if ! rule_known "$rule2"; then
        printf 'allowlist line %d names an unknown rule: %s\n' "$n" "$rule2" >>"$prefix.invalid"
        continue
      fi
      if [[ ! $tag =~ ^W-[0-9]{2}$ && ! $tag =~ ^permanent:[a-z0-9-]+$ ]]; then
        printf 'allowlist line %d has an invalid tag: %s\n' "$n" "$tag" >>"$prefix.invalid"
        continue
      fi
      if [[ $path != src/* ]]; then
        printf 'allowlist line %d path is outside src/: %s\n' "$n" "$path" >>"$prefix.invalid"
        continue
      fi
      key="$path:$rule2"
      allow_count[$key]=$(( ${allow_count[$key]:-0} + 1 ))
      record="$n|$tag"
      if [[ -n ${allow_records[$key]:-} ]]; then
        allow_records[$key]+=$'\n'
      fi
      allow_records[$key]+="$record"
    done <"$allow"
  fi

  local -A match_count=()
  local -A match_msgs=()
  local -a match_keys=()
  local mpath mline mrule mpolicy mtext vkey msg
  while IFS=$'\t' read -r mpath mline mrule mpolicy mtext; do
    [[ -n $mpath ]] || continue
    vkey="$mpath:$mrule"
    if [[ -z ${match_count[$vkey]:-} ]]; then
      match_keys+=("$vkey")
      match_msgs[$vkey]=""
    fi
    match_count[$vkey]=$(( ${match_count[$vkey]:-0} + 1 ))
    msg="$(printf '%s:%s: [%s] policy %s: %s' "$mpath" "$mline" "$mrule" "$mpolicy" "$mtext")"
    if [[ -n ${match_msgs[$vkey]:-} ]]; then
      match_msgs[$vkey]+=$'\n'
    fi
    match_msgs[$vkey]+="$msg"
  done <"$prefix.matches"

  local m a excess idx rec_ln rec_tag
  for key in "${match_keys[@]}"; do
    m=${match_count[$key]}
    a=${allow_count[$key]:-0}
    if ((a < m)); then
      printf '%s\n' "${match_msgs[$key]}" >>"$prefix.violations"
    fi
  done
  for key in "${!allow_count[@]}"; do
    a=${allow_count[$key]}
    m=${match_count[$key]:-0}
    if ((a > m)); then
      excess=$((a - m))
      idx=0
      while IFS='|' read -r rec_ln rec_tag; do
        idx=$((idx + 1))
        ((idx <= excess)) || break
        printf 'allowlist line %s: %s:%s has no match\n' "$rec_ln" "$key" "$rec_tag" >>"$prefix.stale"
      done <<<"${allow_records[$key]}"
    fi
  done

  if [[ -s $prefix.violations || -s $prefix.stale || -s $prefix.invalid ]]; then
    return 1
  fi
  return 0
}

t_section "the seeded tree"
t_file "the allowlist fixture exists" "$ALLOW"
REAL_STATUS=0
evaluate_tree "$ROOT" "$ALLOW" "$WORK/real" || REAL_STATUS=$?
VIOLATIONS="$(<"$WORK/real.violations")"
STALE="$(<"$WORK/real.stale")"
INVALID="$(<"$WORK/real.invalid")"
t_eq "the real-tree scan succeeds" "0" "$REAL_STATUS"
t_empty "the allowlist is well formed" "$INVALID"
t_empty "no unallowlisted workaround matches exist" "$VIOLATIONS"
t_empty "no allowlist entry is stale" "$STALE"
ALLOW_ENTRIES="$(grep -cve '^[[:space:]]*\(#.*\)\?$' "$ALLOW" || true)"
MATCH_SITES="$(grep -c . "$WORK/real.matches" || true)"
SOURCE_FILES="$(list_cpp_files "$ROOT" | grep -c . || true)"
QML_FILES="$(list_qml_files "$ROOT" | grep -c . || true)"
t_ne "the allowlist is seeded" "0" "$ALLOW_ENTRIES"
t_ne "the scan finds the seeded sites" "0" "$MATCH_SITES"
t_eq "the seed has one entry per matching site" "$MATCH_SITES" "$ALLOW_ENTRIES"
t_note "scanned $SOURCE_FILES C++ files and $QML_FILES QML files; $ALLOW_ENTRIES allowlist entries cover $MATCH_SITES sites"

t_section "the scanner's controls"
PROBE="$WORK/probe"
mkdir -p "$PROBE/src/apps/probe/src" "$PROBE/src/apps/probe/qml" \
  "$PROBE/src/apps/probe/tests" "$PROBE/src/apps/probe/build"
cat >"$PROBE/src/apps/probe/src/main.cpp" <<'CPP'
#include <QProcess>

void probe()
{
  QProcess p;
  p.setProgram(QStringLiteral("hyprctl"));
  void *handle = dlopen("libfoo.so", RTLD_NOW);
  const QString home = probeVibraniumHome();
  QThread::msleep(10);
  qputenv("VB_PROBE", "1");
}
CPP
cat >"$PROBE/src/apps/probe/qml/Probe.qml" <<'QML'
import QtQml

Item {
  property VbProcess proc: VbProcess {}
}
QML
cat >"$PROBE/src/apps/probe/src/ok.cpp" <<'CPP'
void run()
{
  QGuiApplication::exec();
  const QString path = QLibraryInfo::path(QLibraryInfo::BinariesPath);
}
CPP
for excluded in src/apps/probe/tests/test.cpp src/apps/probe/build/gen.cpp \
  src/apps/probe/src/moc_probe.cpp; do
  cat >"$PROBE/$excluded" <<'CPP'
void child() { QProcess p; p.setProgram(QStringLiteral("hyprctl")); }
CPP
done
: >"$WORK/empty.allow"

EMPTY_STATUS=0
evaluate_tree "$PROBE" "$WORK/empty.allow" "$WORK/probe-empty" || EMPTY_STATUS=$?
EMPTY_VIOL="$(<"$WORK/probe-empty.violations")"
t_eq "an unallowlisted tree fails" "1" "$EMPTY_STATUS"
t_eq "the empty allowlist is not malformed" "" "$(<"$WORK/probe-empty.invalid")"
t_eq "six unallowlisted sites are reported" "6" "$(grep -c . "$WORK/probe-empty.violations" || true)"
t_contains "shell-out reports file, line and policy C1,C6" \
  "src/apps/probe/src/main.cpp:6: [shell-out] policy C1,C6:" "$EMPTY_VIOL"
t_contains "runtime loading reports policy C2" \
  "src/apps/probe/src/main.cpp:7: [runtime-loading] policy C2:" "$EMPTY_VIOL"
t_contains "checkout discovery reports policy C3" \
  "src/apps/probe/src/main.cpp:8: [checkout-discovery] policy C3:" "$EMPTY_VIOL"
t_contains "sleep reports policy C4" \
  "src/apps/probe/src/main.cpp:9: [sleep] policy C4:" "$EMPTY_VIOL"
t_contains "self-set environment reports policy C7" \
  "src/apps/probe/src/main.cpp:10: [self-env] policy C7:" "$EMPTY_VIOL"
t_contains "app QML VbProcess reports policy C6" \
  "src/apps/probe/qml/Probe.qml:4: [qml-vbprocess] policy C6:" "$EMPTY_VIOL"
t_not_contains "test sources are excluded" "tests/test.cpp" "$EMPTY_VIOL"
t_not_contains "build output is excluded" "build/gen.cpp" "$EMPTY_VIOL"
t_not_contains "moc sources are excluded" "moc_probe.cpp" "$EMPTY_VIOL"
t_not_contains "QGuiApplication::exec and QLibraryInfo are not matches" "ok.cpp" "$EMPTY_VIOL"

cat >"$WORK/probe.allow" <<'ALLOW'
src/apps/probe/src/main.cpp:shell-out:W-10
src/apps/probe/src/main.cpp:runtime-loading:W-13
src/apps/probe/src/main.cpp:checkout-discovery:W-04
src/apps/probe/src/main.cpp:sleep:W-12
src/apps/probe/src/main.cpp:self-env:W-21
src/apps/probe/qml/Probe.qml:qml-vbprocess:W-07
ALLOW
ALLOWED_STATUS=0
evaluate_tree "$PROBE" "$WORK/probe.allow" "$WORK/probe-allowed" || ALLOWED_STATUS=$?
t_eq "a seeded allowlist passes" "0" "$ALLOWED_STATUS"
t_eq "the seeded fixture has no violations" "" "$(<"$WORK/probe-allowed.violations")"
t_eq "the seeded fixture has no stale entries" "" "$(<"$WORK/probe-allowed.stale")"

printf '  p.setProgram(QStringLiteral("hyprctl"));\n' \
  >>"$PROBE/src/apps/probe/src/main.cpp"
EXTRA_STATUS=0
evaluate_tree "$PROBE" "$WORK/probe.allow" "$WORK/probe-extra" || EXTRA_STATUS=$?
t_eq "a new match in an allowlisted file fails" "1" "$EXTRA_STATUS"
t_contains "the new line is reported with its policy class" \
  "src/apps/probe/src/main.cpp:12: [shell-out] policy C1,C6:" \
  "$(<"$WORK/probe-extra.violations")"
sed -i '$d' "$PROBE/src/apps/probe/src/main.cpp"

sed -i '/QThread::msleep/d' "$PROBE/src/apps/probe/src/main.cpp"
STALE_STATUS=0
evaluate_tree "$PROBE" "$WORK/probe.allow" "$WORK/probe-stale" || STALE_STATUS=$?
t_eq "removing a match makes its allowlist entry fail" "1" "$STALE_STATUS"
t_eq "the stale fixture has no new violations" "" "$(<"$WORK/probe-stale.violations")"
t_contains "the stale entry is reported with path, rule and tag" \
  "src/apps/probe/src/main.cpp:sleep:W-12" "$(<"$WORK/probe-stale.stale")"

printf 'src/apps/probe/src/main.cpp:shell-out\n' >"$WORK/bad.allow"
BAD_STATUS=0
evaluate_tree "$PROBE" "$WORK/bad.allow" "$WORK/probe-bad" || BAD_STATUS=$?
t_eq "a malformed allowlist fails" "1" "$BAD_STATUS"
t_contains "the malformed line is reported" "allowlist line 1 is not <path>:<rule>:<tag>" \
  "$(<"$WORK/probe-bad.invalid")"

t_summary
