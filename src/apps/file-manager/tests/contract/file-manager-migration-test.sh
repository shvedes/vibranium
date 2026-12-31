#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: file-manager-migration - the File Manager section of migration 1798900000 in simulated installs:
# default repair only, valid user defaults preserved, dangling defaults
# repaired, missing utilities tolerated, existing generation links left
# untouched, and re-runs. Stubbed systemctl/gdbus/xdg-mime keep every case
# inside its sandbox HOME; nothing touches the host session, bus or MIME
# configuration.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "file-manager-migration" "File Manager desktop registration migration in simulated installs"

require_tools bash grep sed

MIG="$VIBRANIUM_DIR/migrations/1798900000.sh"
t_file "the migration exists" "$MIG"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-mig.XXXXXX")"
trap_add 'rm -rf "$ROOT"'

# Stubs: systemctl logs calls and reports the bus active; gdbus lists
# activatable names from a per-case file; xdg-mime reads/writes the
# sandbox mimeapps.list.
setup() {
  local base="$1"
  rm -rf "$base"
  mkdir -p "$base/home/bin" "$base/home/.local/lib/vibranium/current/bin" \
    "$base/home/.local/share/applications" "$base/home/.config"
  printf '#!/bin/bash\necho "$@" >> "%s/systemctl.log"\n[[ "$*" == *reload* ]] && touch "$HOME/.fm1-active"\nexit 0\n' "$base" \
    > "$base/home/bin/systemctl"
  cat > "$base/home/bin/gdbus" <<'STUB'
#!/bin/bash
if [[ -f "$HOME/.fm1-active" ]]; then
  echo "(['org.freedesktop.FileManager1'])"
else
  echo "(['org.freedesktop.portal.Desktop'])"
fi
STUB
  cat > "$base/home/bin/xdg-mime" <<'STUB'
#!/bin/bash
apps="${XDG_CONFIG_HOME:-$HOME/.config}/mimeapps.list"
if [[ "$1 $2" == "query default" ]]; then
  sed -n '/^\[Default Applications\]/,/^\[/{s/^inode\/directory=//p}' "$apps" 2>/dev/null | head -n1 | cut -d';' -f1
  exit 0
fi
if [[ "$1" == "default" ]]; then
  mkdir -p "$(dirname "$apps")"
  touch "$apps"
  sed -i '/^inode\/directory=/d' "$apps"
  grep -q '^\[Default Applications\]' "$apps" || printf '[Default Applications]\n' >> "$apps"
  sed -i "s/^\[Default Applications\]$/[Default Applications]\ninode\/directory=$2;/" "$apps"
  exit 0
fi
exit 0
STUB
  chmod +x "$base/home/bin/systemctl" "$base/home/bin/gdbus" \
    "$base/home/bin/xdg-mime"
  # Simulate the generation link vb-native installs for the File Manager entry.
  printf '[Desktop Entry]\nType=Application\nName=File Manager\nMimeType=inode/directory;\n' \
    > "$base/home/.local/share/applications/org.vibranium.FileManager.desktop"
  printf '#!/bin/sh\nexit 0\n' > "$base/home/.local/lib/vibranium/current/bin/vb-app-file-manager"
  chmod +x "$base/home/.local/lib/vibranium/current/bin/vb-app-file-manager"
}

runmig() {
  local base="$1"; shift
  env -i HOME="$base/home" PATH="$base/home/bin:/usr/bin:/bin" \
    VIBRANIUM="$VIBRANIUM_DIR" XDG_CURRENT_DESKTOP="Hyprland" \
    XDG_DATA_DIRS="/usr/share" "$@" \
    bash "$MIG" file-manager > "$base/out.txt" 2>&1
}

line_in() { grep -qxF "$2" "$1" 2>/dev/null; }
default_is() { grep -qxF "inode/directory=$2;" "$1" 2>/dev/null; }
APPS() { echo "$1/home/.local/share/applications"; }
SVC() { echo "$1/home/.local/share/dbus-1/services/org.freedesktop.FileManager1.service"; }
MIMEAPPS() { echo "$1/home/.config/mimeapps.list"; }

#: fresh install repairs the missing default and writes no activation files.
B="$ROOT/s1"; setup "$B"
runmig "$B"
rc=$?
if [[ $rc -eq 0 ]] \
  && default_is "$(MIMEAPPS "$B")" "org.vibranium.FileManager.desktop" \
  && [[ ! -e "$(APPS "$B")/file-manager.desktop" ]] \
  && [[ ! -e "$(SVC "$B")" ]] \
  && [[ ! -e "$(APPS "$B")/mimeinfo.cache" ]]; then
  t_ok "fresh install repairs the default and leaves activation files to the generation"
else
  t_no "fresh install repairs the default and leaves activation files to the generation" \
    "$(cat "$B/out.txt" 2>/dev/null; ls -R "$B/home/.local/share" "$B/home/.config" 2>/dev/null)"
fi

# rerun: byte-identical default, no activation writes, exit 0.
cp "$(MIMEAPPS "$B")" "$B/mimeapps.before"
runmig "$B"
if [[ $? -eq 0 ]] && cmp -s "$B/mimeapps.before" "$(MIMEAPPS "$B")" \
  && [[ ! -e "$(APPS "$B")/file-manager.desktop" ]] \
  && [[ ! -e "$(SVC "$B")" ]]; then
  t_ok "re-run is idempotent"
else
  t_no "re-run is idempotent" "$(cat "$B/out.txt")"
fi

#: a valid user-selected default is preserved.
B="$ROOT/s2"; setup "$B"
printf '[Desktop Entry]\nType=Application\nName=Yazi\nMimeType=inode/directory;\nExec=yazi %%F\n' \
  > "$(APPS "$B")/yazi.desktop"
printf '[Default Applications]\ninode/directory=yazi.desktop;\n' > "$(MIMEAPPS "$B")"
runmig "$B"
if [[ $? -eq 0 ]] && default_is "$(MIMEAPPS "$B")" "yazi.desktop" \
  && [[ ! -e "$(APPS "$B")/file-manager.desktop" ]] \
  && [[ ! -e "$(APPS "$B")/mimeinfo.cache" ]]; then
  t_ok "valid user default preserved"
else
  t_no "valid user default preserved" "$(cat "$B/out.txt"; cat "$(MIMEAPPS "$B")" 2>/dev/null)"
fi

#: a dangling recorded default is repaired.
B="$ROOT/s3"; setup "$B"
printf '[Default Applications]\ninode/directory=thunar.desktop;\n' > "$(MIMEAPPS "$B")"
runmig "$B"
if [[ $? -eq 0 ]] && default_is "$(MIMEAPPS "$B")" "org.vibranium.FileManager.desktop"; then
  t_ok "dangling default repaired to the native manager"
else
  t_no "dangling default repaired" "$(cat "$B/out.txt"; cat "$(MIMEAPPS "$B")" 2>/dev/null)"
fi

#: a pre-existing service file is user data now; the migration does not replace it.
B="$ROOT/s4"; setup "$B"
mkdir -p "$B/home/.local/share/dbus-1/services"
printf '[D-BUS Service]\nName=org.freedesktop.FileManager1\nExec=/usr/bin/python3 /old/fm1-publisher.py\n' \
  > "$(SVC "$B")"
cp "$(SVC "$B")" "$B/svc.before"
runmig "$B"
if [[ $? -eq 0 ]] && cmp -s "$B/svc.before" "$(SVC "$B")"; then
  t_ok "pre-existing service file is left untouched"
else
  t_no "pre-existing service file is left untouched" "$(cat "$B/out.txt" 2>/dev/null)"
fi

#: missing xdg-mime is tolerated: no default is written and the migration exits 0.
B="$ROOT/s5"; setup "$B"
mkdir -p "$B/minbin"
for tool in bash grep sed head cut cat env touch; do
  ln -sf "$(command -v "$tool")" "$B/minbin/$tool" 2>/dev/null || true
done
cp "$B/home/bin/systemctl" "$B/minbin/systemctl"
cp "$B/home/bin/gdbus" "$B/minbin/gdbus"
chmod +x "$B/minbin/systemctl" "$B/minbin/gdbus"
env -i HOME="$B/home" PATH="$B/minbin" VIBRANIUM="$VIBRANIUM_DIR" \
  XDG_CURRENT_DESKTOP="Hyprland" XDG_DATA_DIRS="/usr/share" \
  bash "$MIG" file-manager > "$B/out.txt" 2>&1
rc=$?
if [[ $rc -eq 0 && ! -e "$(APPS "$B")/file-manager.desktop" && ! -e "$(SVC "$B")" ]]; then
  t_ok "missing xdg-mime degrades without installing activation files"
else
  t_no "missing xdg-mime degrades without installing activation files" "rc=$rc $(cat "$B/out.txt" 2>/dev/null)"
fi

#: when the bus already lists the name activatable, no reload fires.
B="$ROOT/s6"; setup "$B"
cat > "$B/home/bin/gdbus" <<'STUB'
#!/bin/bash
echo "(['org.freedesktop.FileManager1'])"
STUB
chmod +x "$B/home/bin/gdbus"
runmig "$B"
if [[ $? -eq 0 ]] && ! grep -q reload "$B/systemctl.log" 2>/dev/null; then
  t_ok "no bus reload when the name is already activatable"
else
  t_no "no reload when already activatable" "$(cat "$B/systemctl.log" 2>/dev/null)"
fi

#: a reload that still cannot activate the name fails loudly (exit 1)
# so the migration runner retries it instead of marking it done; the
# migration still writes no activation files.
B="$ROOT/s7"; setup "$B"
printf '#!/bin/bash\necho "$@" >> "%s/systemctl.log"\nexit 0\n' "$B" \
  > "$B/home/bin/systemctl"
chmod +x "$B/home/bin/systemctl"
runmig "$B"
rc=$?
if [[ $rc -eq 1 ]] && grep -q reload "$B/systemctl.log" \
  && [[ ! -e "$(SVC "$B")" ]] \
  && grep -q "still cannot activate org.freedesktop.FileManager1" "$B/out.txt"; then
  t_ok "ineffective bus reload fails loudly for runner retry"
else
  t_no "ineffective bus reload fails loudly" "rc=$rc $(cat "$B/out.txt" 2>/dev/null)"
fi

t_summary
