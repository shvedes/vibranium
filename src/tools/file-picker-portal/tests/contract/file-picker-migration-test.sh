#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: file-picker-migration - the portal section of migration 1798900000 in simulated installs:
# fresh (seeded from the system default), customized user configs,
# desktop-specific configs, already-configured systems, missing system
# defaults, missing executables, generation-path overrides and re-runs.
# A stub systemctl records restart calls; nothing touches the host session.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "file-picker-migration" "portal backend registration migration in simulated installs"

require_tools bash grep sed

MIG="$VIBRANIUM_DIR/migrations/1798900000.sh"
t_file "the migration exists" "$MIG"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-portal-mig.XXXXXX")"
trap_add 'rm -rf "$ROOT"'

setup() {
  local base="$1" active="${2:-1}"
  rm -rf "$base"
  mkdir -p "$base/home/bin" "$base/home/.local/lib/vibranium/current/bin"
  printf '#!/bin/bash\necho "$@" >> "%s/systemctl.log"\nif [[ "$*" == *"is-active"* ]]; then exit %s; fi\nexit 0\n' \
    "$base" "$active" > "$base/home/bin/systemctl"
  chmod +x "$base/home/bin/systemctl"
  cat > "$base/home/bin/gdbus" <<'STUB'
#!/bin/bash
echo "(['org.freedesktop.portal.Desktop', 'org.freedesktop.impl.portal.desktop.vibranium'])"
STUB
  chmod +x "$base/home/bin/gdbus"
  printf '#!/bin/sh\nexit 0\n' > "$base/home/.local/lib/vibranium/current/bin/vb-core-file-picker-portal"
  chmod +x "$base/home/.local/lib/vibranium/current/bin/vb-core-file-picker-portal"
}

runmig() {
  local base="$1"; shift
  env -i HOME="$base/home" PATH="$base/home/bin:/usr/bin:/bin" \
    VIBRANIUM="$VIBRANIUM_DIR" XDG_CURRENT_DESKTOP="${DESK:-Hyprland}" \
    XDG_DATA_DIRS="${DATADIRS:-/usr/share}" "$@" \
    bash "$MIG" portal > "$base/out.txt" 2>&1
}

line_in() { grep -qxF "$2" "$1" 2>/dev/null; }

#: no user config (seeds from the system hyprland default), rerun-safe.
B="$ROOT/s1"; setup "$B" 0
runmig "$B"
C="$B/home/.config/xdg-desktop-portal/portals.conf"
if line_in "$C" "default=hyprland;gtk" && line_in "$C" "org.freedesktop.impl.portal.FileChooser=vibranium;gtk"; then
  t_ok "system default seeded and FileChooser registered"
else
  t_no "system default seeded and FileChooser registered" "$(cat "$C" 2>/dev/null)"
fi
if [[ ! -e "$B/home/.local/share/xdg-desktop-portal/portals/vibranium.portal" \
  && ! -e "$B/home/.local/share/dbus-1/services/org.freedesktop.impl.portal.desktop.vibranium.service" ]]; then
  t_ok "migration leaves descriptor and service to the generation"
else
  t_no "migration leaves descriptor and service to the generation" "$(find "$B/home/.local/share" -type f 2>/dev/null)"
fi
if [[ -f "$VIBRANIUM_DIR/src/tools/file-picker-portal/share/vibranium.portal" \
  && -f "$VIBRANIUM_DIR/src/tools/file-picker-portal/share/org.freedesktop.impl.portal.desktop.vibranium.service" ]]; then
  t_ok "the portal backend share carries descriptor and service"
else
  t_no "the portal backend share carries descriptor and service" ""
fi
n_restart="$(grep -c restart "$B/systemctl.log" || true)"
runmig "$B"
if [[ "$(grep -c restart "$B/systemctl.log" || true)" == "$n_restart" \
  && "$(grep -c '^org.freedesktop.impl.portal.FileChooser=' "$C")" == "1" ]]; then
  t_ok "re-run is a no-op (no extra restart, one FileChooser line)"
else
  t_no "re-run is a no-op" "restarts=$n_restart -> $(grep -c restart "$B/systemctl.log" || true)"
fi

#: existing custom portals.conf is preserved, vibranium prepended.
B="$ROOT/s2"; setup "$B" 1
mkdir -p "$B/home/.config/xdg-desktop-portal"
printf '[preferred]\ndefault=gtk\norg.freedesktop.impl.portal.ScreenCast=gnome\norg.freedesktop.impl.portal.FileChooser=lxqt;gtk\n' \
  > "$B/home/.config/xdg-desktop-portal/portals.conf"
runmig "$B"
C="$B/home/.config/xdg-desktop-portal/portals.conf"
if line_in "$C" "default=gtk" && line_in "$C" "org.freedesktop.impl.portal.ScreenCast=gnome" \
  && line_in "$C" "org.freedesktop.impl.portal.FileChooser=vibranium;lxqt;gtk"; then
  t_ok "custom preferences preserved, fallbacks kept"
else
  t_no "custom preferences preserved, fallbacks kept" "$(cat "$C")"
fi
if [[ "$(grep -c restart "$B/systemctl.log" || true)" == "0" ]]; then
  t_ok "no frontend restart while inactive"
else
  t_no "no frontend restart while inactive" "$(cat "$B/systemctl.log")"
fi

#: a desktop-specific user conf is the one edited.
B="$ROOT/s3"; setup "$B" 1
mkdir -p "$B/home/.config/xdg-desktop-portal"
printf '[preferred]\ndefault=hyprland;gtk\n' > "$B/home/.config/xdg-desktop-portal/hyprland-portals.conf"
printf '[preferred]\ndefault=gtk\n' > "$B/home/.config/xdg-desktop-portal/portals.conf"
runmig "$B"
if line_in "$B/home/.config/xdg-desktop-portal/hyprland-portals.conf" "org.freedesktop.impl.portal.FileChooser=vibranium;gtk" \
  && [[ "$(grep -c FileChooser "$B/home/.config/xdg-desktop-portal/portals.conf" || true)" == "0" ]]; then
  t_ok "desktop-specific config edited, generic untouched"
else
  t_no "desktop-specific config edited, generic untouched" ""
fi

#: already configured (descriptor/service install still counts as change).
B="$ROOT/s4"; setup "$B" 0
mkdir -p "$B/home/.config/xdg-desktop-portal"
printf '[preferred]\ndefault=hyprland;gtk\norg.freedesktop.impl.portal.FileChooser=vibranium;gtk\n' \
  > "$B/home/.config/xdg-desktop-portal/portals.conf"
runmig "$B"
if [[ "$(grep -c 'not installed yet' "$B/out.txt" || true)" == "0" \
  && "$(grep -c '^org.freedesktop.impl.portal.FileChooser=' "$B/home/.config/xdg-desktop-portal/portals.conf")" == "1" ]]; then
  t_ok "already-configured system stays configured"
else
  t_no "already-configured system stays configured" "$(cat "$B/out.txt")"
fi

#: no system conf found -> known Vibranium default fallback.
B="$ROOT/s5"; setup "$B" 1
mkdir -p "$B/emptydata"
DATADIRS="$B/emptydata" runmig "$B"
C="$B/home/.config/xdg-desktop-portal/portals.conf"
if line_in "$C" "default=hyprland;gtk" && line_in "$C" "org.freedesktop.impl.portal.FileChooser=vibranium;gtk"; then
  t_ok "fallback default written when no system conf exists"
else
  t_no "fallback default written when no system conf exists" "$(cat "$C" 2>/dev/null)"
fi

#: missing executable still registers (fallback covers until install).
B="$ROOT/s6"; setup "$B" 1
rm -f "$B/home/.local/lib/vibranium/current/bin/vb-core-file-picker-portal"
runmig "$B"
if line_in "$B/home/.config/xdg-desktop-portal/portals.conf" "org.freedesktop.impl.portal.FileChooser=vibranium;gtk" \
  && grep -q 'not installed yet' "$B/out.txt"; then
  t_ok "missing executable registers with a note (gtk fallback intact)"
else
  t_no "missing executable registers with a note" "$(cat "$B/out.txt")"
fi

#: multi-desktop names and a native-root override.
B="$ROOT/s7"; setup "$B" 1
DESK="Hyprland:GNOME" runmig "$B" VIBRANIUM_NATIVE_ROOT="$B/custom-root"
if line_in "$B/home/.config/xdg-desktop-portal/portals.conf" "default=hyprland;gtk" \
  && [[ ! -e "$B/home/.local/share/dbus-1/services/org.freedesktop.impl.portal.desktop.vibranium.service" ]]; then
  t_ok "first desktop seeds config, migration leaves service links to vb-native"
else
  t_no "first desktop seeds config, migration leaves service links to vb-native" ""
fi

#: broker running but reload does not register the service -> the
# migration must fail loudly instead of reporting success.
B="$ROOT/s8"; setup "$B" 0
cat > "$B/home/bin/gdbus" <<'STUB'
#!/bin/bash
echo "(['org.freedesktop.portal.Desktop'])"
STUB
chmod +x "$B/home/bin/gdbus"
runmig "$B"; rc=$?
if [[ $rc -ne 0 ]] && grep -q "still cannot activate" "$B/out.txt" \
  && grep -q "reload dbus-broker" "$B/systemctl.log"; then
  t_ok "unregistered service fails the migration after a reload attempt"
else
  t_no "unregistered service fails the migration after a reload attempt" "rc=$rc out=$(cat "$B/out.txt")"
fi

#: descriptors already installed by a previous run, but the broker
# never registered the name. Re-running reloads the broker (even though
# no file changes) and then verifies.
B="$ROOT/s9"; setup "$B" 0
runmig "$B"
cp "$B/systemctl.log" "$B/systemctl.first.log"
cat > "$B/home/bin/gdbus" <<STUB
#!/bin/bash
if [[ -f "$B/broker-fixed" ]]; then
  echo "(['org.freedesktop.portal.Desktop', 'org.freedesktop.impl.portal.desktop.vibranium'])"
else
  echo "(['org.freedesktop.portal.Desktop'])"
fi
STUB
printf '#!/bin/bash\necho "$@" >> "%s/systemctl.log"\nif [[ "$*" == *"reload"* ]]; then touch "%s/broker-fixed"; fi\nif [[ "$*" == *"is-active"* ]]; then exit 0; fi\nexit 0\n' "$B" "$B" > "$B/home/bin/systemctl"
chmod +x "$B/home/bin/gdbus" "$B/home/bin/systemctl"
runmig "$B"; rc=$?
n_reloads="$(grep -c 'reload dbus-broker' "$B/systemctl.log" || true)"
if [[ $rc -eq 0 && -f "$B/broker-fixed" && "$n_reloads" -ge 1 ]]; then
  t_ok "pre-installed but unregistered service is fixed by reload on re-run"
else
  t_no "pre-installed but unregistered service is fixed by reload on re-run" "rc=$rc reloads=$n_reloads out=$(cat "$B/out.txt")"
fi

t_summary
