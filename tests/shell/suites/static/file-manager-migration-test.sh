#!/bin/bash
# Suite: file-manager-migration - migration 1797400000 in simulated installs:
# fresh registration, valid user defaults preserved, dangling defaults
# repaired, missing utilities tolerated, pre-existing service files
# replaced, and re-runs. Stubbed systemctl/gdbus/xdg-mime/
# update-desktop-database keep every case inside its sandbox HOME;
# nothing touches the host session, bus, or MIME configuration.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"

t_init "file-manager-migration" "File Manager desktop registration migration in simulated installs"

require_tools bash grep sed

MIG="$VIBRANIUM_DIR/migrations/1797400000.sh"
t_file "the migration exists" "$MIG"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-mig.XXXXXX")"
trap_add 'rm -rf "$ROOT"'

# Stubs: systemctl logs calls and reports the bus active; gdbus lists
# activatable names from a per-case file; xdg-mime reads/writes the
# sandbox mimeapps.list; update-desktop-database rebuilds the cache
# from MimeType lines exactly where the real tool would put them.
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
  sed -i "s/^\[Default Applications\]$/[Default Applications]\ninode\\/directory=$2;/" "$apps"
  exit 0
fi
exit 0
STUB
  cat > "$base/home/bin/update-desktop-database" <<'STUB'
#!/bin/bash
dir="$1"
out="$dir/mimeinfo.cache"
{
  echo "[MIME Cache]"
  for f in "$dir"/*.desktop; do
    [[ -e "$f" ]] || continue
    mime="$(sed -n 's/^MimeType=//p' "$f" | head -n1)"
    IFS=';' read -ra types <<< "$mime"
    for t in "${types[@]}"; do
      [[ -n "$t" ]] && echo "$t=$(basename "$f");"
    done
  done
} > "$out"
STUB
  chmod +x "$base/home/bin/systemctl" "$base/home/bin/gdbus" \
    "$base/home/bin/xdg-mime" "$base/home/bin/update-desktop-database"
  printf '#!/bin/sh\nexit 0\n' > "$base/home/.local/lib/vibranium/current/bin/vb-file-manager"
  chmod +x "$base/home/.local/lib/vibranium/current/bin/vb-file-manager"
}

runmig() {
  local base="$1"; shift
  env -i HOME="$base/home" PATH="$base/home/bin:/usr/bin:/bin" \
    VIBRANIUM="$VIBRANIUM_DIR" XDG_CURRENT_DESKTOP="Hyprland" \
    XDG_DATA_DIRS="/usr/share" "$@" \
    bash "$MIG" > "$base/out.txt" 2>&1
}

line_in() { grep -qxF "$2" "$1" 2>/dev/null; }
default_is() { grep -qxF "inode/directory=$2;" "$1" 2>/dev/null; }
APPS() { echo "$1/home/.local/share/applications"; }
SVC() { echo "$1/home/.local/share/dbus-1/services/org.freedesktop.FileManager1.service"; }
MIMEAPPS() { echo "$1/home/.config/mimeapps.list"; }

# S1: fresh install registers entry, cache, service and default.
B="$ROOT/s1"; setup "$B"
runmig "$B"
rc=$?
if [[ $rc -eq 0 ]] \
  && line_in "$(APPS "$B")/mimeinfo.cache" "inode/directory=file-manager.desktop;" \
  && line_in "$(SVC "$B")" "Exec=$B/home/.local/lib/vibranium/current/bin/vb-file-manager --filemanager1" \
  && default_is "$(MIMEAPPS "$B")" "file-manager.desktop"; then
  t_ok "S1 fresh install registers entry, cache, service and default"
else
  t_no "S1 fresh install registers entry, cache, service and default" \
    "$(cat "$B/out.txt" 2>/dev/null; ls -R "$B/home/.local/share" "$B/home/.config" 2>/dev/null)"
fi

# S1 rerun: byte-identical outputs, exit 0.
cp "$(SVC "$B")" "$B/svc.before"; cp "$(APPS "$B")/file-manager.desktop" "$B/entry.before"
runmig "$B"
if [[ $? -eq 0 ]] && cmp -s "$B/svc.before" "$(SVC "$B")" \
  && cmp -s "$B/entry.before" "$(APPS "$B")/file-manager.desktop" \
  && default_is "$(MIMEAPPS "$B")" "file-manager.desktop"; then
  t_ok "S1 re-run is idempotent"
else
  t_no "S1 re-run is idempotent" "$(cat "$B/out.txt")"
fi

# S2: a valid user-selected default is preserved.
B="$ROOT/s2"; setup "$B"
printf '[Desktop Entry]\nType=Application\nName=Yazi\nMimeType=inode/directory;\nExec=yazi %%F\n' \
  > "$(APPS "$B")/yazi.desktop"
printf '[Default Applications]\ninode/directory=yazi.desktop;\n' > "$(MIMEAPPS "$B")"
runmig "$B"
if [[ $? -eq 0 ]] && default_is "$(MIMEAPPS "$B")" "yazi.desktop" \
  && line_in "$(APPS "$B")/mimeinfo.cache" "inode/directory=file-manager.desktop;"; then
  t_ok "S2 valid user default preserved while registration proceeds"
else
  t_no "S2 valid user default preserved" "$(cat "$B/out.txt"; cat "$(MIMEAPPS "$B")" 2>/dev/null)"
fi

# S3: a dangling recorded default is repaired.
B="$ROOT/s3"; setup "$B"
printf '[Default Applications]\ninode/directory=thunar.desktop;\n' > "$(MIMEAPPS "$B")"
runmig "$B"
if [[ $? -eq 0 ]] && default_is "$(MIMEAPPS "$B")" "file-manager.desktop"; then
  t_ok "S3 dangling default repaired to the native manager"
else
  t_no "S3 dangling default repaired" "$(cat "$B/out.txt"; cat "$(MIMEAPPS "$B")" 2>/dev/null)"
fi

# S4: a stale pre-existing service file is replaced by the template.
B="$ROOT/s4"; setup "$B"
mkdir -p "$B/home/.local/share/dbus-1/services"
printf '[D-BUS Service]\nName=org.freedesktop.FileManager1\nExec=/usr/bin/python3 /old/fm1-publisher.py\n' \
  > "$(SVC "$B")"
runmig "$B"
if [[ $? -eq 0 ]] \
  && line_in "$(SVC "$B")" "Exec=$B/home/.local/lib/vibranium/current/bin/vb-file-manager --filemanager1"; then
  t_ok "S4 stale Python-era service file replaced"
else
  t_no "S4 stale service file replaced" "$(cat "$(SVC "$B")" 2>/dev/null)"
fi

# S5: missing update-desktop-database and xdg-mime are tolerated: the
# entry and service still install and the migration exits 0.
B="$ROOT/s5"; setup "$B"
mkdir -p "$B/minbin"
for tool in bash sed cmp mktemp mkdir cp grep head cut cat dirname touch basename env mv rm; do
  ln -sf "$(command -v $tool)" "$B/minbin/$tool" 2>/dev/null || true
done
cp "$B/home/bin/systemctl" "$B/minbin/systemctl"
cp "$B/home/bin/gdbus" "$B/minbin/gdbus"
chmod +x "$B/minbin/systemctl" "$B/minbin/gdbus"
env -i HOME="$B/home" PATH="$B/minbin" VIBRANIUM="$VIBRANIUM_DIR" \
  XDG_CURRENT_DESKTOP="Hyprland" XDG_DATA_DIRS="/usr/share" \
  bash "$MIG" > "$B/out.txt" 2>&1
rc=$?
if [[ $rc -eq 0 && -f "$(APPS "$B")/file-manager.desktop" && -f "$(SVC "$B")" ]] \
  && grep -q "not indexed yet" "$B/out.txt"; then
  t_ok "S5 missing utilities degrade to unindexed registration"
else
  t_no "S5 missing utilities degrade gracefully" "rc=$rc $(cat "$B/out.txt" 2>/dev/null)"
fi

# S6: when the bus already lists the name activatable, no reload fires.
B="$ROOT/s6"; setup "$B"
cat > "$B/home/bin/gdbus" <<'STUB'
#!/bin/bash
echo "(['org.freedesktop.FileManager1'])"
STUB
chmod +x "$B/home/bin/gdbus"
runmig "$B"
if [[ $? -eq 0 ]] && ! grep -q reload "$B/systemctl.log" 2>/dev/null; then
  t_ok "S6 no bus reload when the name is already activatable"
else
  t_no "S6 no reload when already activatable" "$(cat "$B/systemctl.log" 2>/dev/null)"
fi

# S7: a reload that still cannot activate the name fails loudly (exit 1)
# so the migration runner retries it instead of marking it done; the
# registration itself is already installed.
B="$ROOT/s7"; setup "$B"
printf '#!/bin/bash\necho "$@" >> "%s/systemctl.log"\nexit 0\n' "$B" \
  > "$B/home/bin/systemctl"
chmod +x "$B/home/bin/systemctl"
runmig "$B"
rc=$?
if [[ $rc -eq 1 ]] && grep -q reload "$B/systemctl.log" \
  && line_in "$(SVC "$B")" "Exec=$B/home/.local/lib/vibranium/current/bin/vb-file-manager --filemanager1" \
  && grep -q "still cannot activate org.freedesktop.FileManager1" "$B/out.txt"; then
  t_ok "S7 ineffective bus reload fails loudly for runner retry"
else
  t_no "S7 ineffective bus reload fails loudly" "rc=$rc $(cat "$B/out.txt" 2>/dev/null)"
fi

t_summary
