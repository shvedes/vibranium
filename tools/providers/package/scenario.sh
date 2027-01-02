#!/bin/bash
# Executed inside the disposable package container by container.sh.
set -euo pipefail

pkgs=(/packages/*.pkg.tar.zst)
[[ -e "${pkgs[0]}" ]] || { echo "no packages mounted" >&2; exit 1; }
names=()
for p in "${pkgs[@]}"; do
  n=$(bsdtar -xOf "$p" .PKGINFO | sed -n "s/^pkgname = //p" | head -n1)
  [[ -n "$n" ]] || { echo "cannot read package name: $p" >&2; exit 1; }
  names+=("$n")
done

install_all() { pacman -U --noconfirm "${pkgs[@]}"; }

verify_installed() {
  for n in "${names[@]}"; do pacman -Q "$n" >/dev/null; done
  pacman -Qkk "${names[@]}" >/dev/null
  test -x /usr/bin/vb-setup
  test -f /usr/share/vibranium/default/uwsm/env
  test -f /usr/share/vibranium/version
  test -f /usr/share/licenses/vibranium/LICENSE
  test -f /usr/lib/vibranium/qml/Vibranium/Common/Core/qmldir
  test -f /usr/share/vibranium/qml-cache-key.vibranium-core
  test -x /usr/libexec/vibranium/vb-pkg-snapshot
  test -x /usr/libexec/vibranium/vb-sys
  test -x /usr/libexec/vibranium/vibranium-refresh-databases
  test -f /usr/lib/udev/rules.d/99-backlight.rules
  test -f /usr/lib/systemd/user/vibranium-shell.service
  test -f /usr/lib/systemd/user-preset/00-vibranium.preset
  test -f /usr/share/libalpm/hooks/vibranium-desktop.hook
  test -f /usr/share/libalpm/hooks/vibranium-rollback.hook
  grep -q '^ExecStart=/usr/bin/vb-session-launch$' /usr/lib/systemd/user/vibranium-shell.service
  grep -q '^ExecStart=/usr/bin/vb-session-launch --exec vibranium --daemon$' /usr/lib/systemd/user/vibranium.service
  test ! -e /usr/local/bin/su-bridge
  test ! -e /usr/share/polkit-1/actions/io.github.shvedes.vibranium.su-bridge.policy
  test ! -e /usr/share/libalpm/hooks/70-spotify.hook
  test ! -e /usr/share/libalpm/hooks/80-spotify.hook
  test ! -e /usr/share/libalpm/hooks/80-discord.hook
  test ! -e /usr/bin/vb-libalpm-patch-spotify
  test ! -e /usr/bin/vb-libalpm-patch-discord
  # Each app owns only its own binaries, QML, activation files and units.
  pacman -Q vibranium-text-editor >/dev/null 2>&1
  test -x /usr/bin/vb-app-text-editor
  test -f /usr/lib/vibranium/qml/TextEditor/TextEditorController.qml
  test -f /usr/share/applications/org.vibranium.TextEditor.desktop
  grep -q '^Exec=/usr/bin/vb-session-launch --exec vb-app-text-editor' \
    /usr/share/applications/org.vibranium.TextEditor.desktop
  test -f /usr/lib/systemd/user/app-org.vibranium.TextEditor.service
  test -f /usr/share/vibranium/qml-cache-key.vibranium-text-editor

  pacman -Q vibranium-document-viewer >/dev/null 2>&1
  test -x /usr/bin/vb-app-document-viewer
  test -f /usr/libexec/document-viewer/libvb-document-viewer-engine.so
  test -f /usr/lib/vibranium/qml/DocumentViewer/DocumentViewerController.qml
  test -f /usr/lib/systemd/user/app-org.vibranium.DocumentViewer.service

  pacman -Q vibranium-file-manager >/dev/null 2>&1
  test -x /usr/bin/vb-app-file-manager
  test -x /usr/bin/vb-core-file-picker-portal
  test -x /usr/bin/vb-portal-choose
  test -f /usr/lib/vibranium/qml/PickerHost.qml
  test -f /usr/lib/vibranium/qml/PickerService.qml
  test -f /usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.vibranium.service
  test -f /usr/share/xdg-desktop-portal/portals/vibranium.portal
  test -f /usr/lib/systemd/user/app-org.vibranium.FileManager.service
  test -f /usr/share/vibranium/qml-cache-key.vibranium-file-manager

  pacman -Q vibranium-audio-settings >/dev/null 2>&1
  test -x /usr/bin/vb-app-audio-settings
  test -x /usr/bin/vb-audio-coordinator
  test -f /usr/lib/systemd/user/vibranium-audio.service
  test -f /usr/lib/systemd/user/vibranium-audio.path
  test -f /usr/lib/systemd/user/vibranium-equalizer.service

  for app in canvas media-player mpd-player paint yt-music; do
    pacman -Q "vibranium-$app" >/dev/null 2>&1
    test -x "/usr/bin/vb-app-$app"
    test -f "/usr/share/vibranium/qml-cache-key.vibranium-$app"
  done

  pacman -Q vibranium-core >/dev/null 2>&1
  test -x /usr/bin/vibranium
  test -x /usr/bin/vb-core-clipboard
  test -x /usr/bin/vb-core-screenshot
  test -f /usr/share/applications/org.vibranium.Screenshot.desktop
  test -f /usr/share/vibranium/shell/shell.qml
  test -f /usr/lib/vibranium/qml/Vibranium/Common/Core/qmldir
  test -f /usr/lib/vibranium/qml-host/Vibranium/Host/qmldir
  test -f /usr/lib/systemd/user/vibranium.service
  test -f /usr/lib/systemd/user/vibranium-clipboard.service
  test -f /usr/lib/systemd/user/vibranium-shell.service
  test -x /usr/bin/vb-update-packages
  test -x /usr/bin/vb-switch-to-packages
  test -x /usr/bin/vb-session-ready
  test -x /usr/bin/vb-pkg-confirm
}

run_as_tester() {
  runuser -u tester -- env -i \
    PATH=/usr/bin:/bin HOME=/home/tester LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    XDG_CONFIG_HOME=/home/tester/.config XDG_DATA_HOME=/home/tester/.local/share \
    XDG_STATE_HOME=/home/tester/.local/state XDG_CACHE_HOME=/home/tester/.cache \
    XDG_RUNTIME_DIR=/tmp/vb-tester-run "$@"
}

prepare_tester_home() {
  mkdir -p /tmp/vb-tester-run /home/tester/.config /home/tester/.local/share \
    /home/tester/.local/state /home/tester/.cache
  chmod 700 /tmp/vb-tester-run
  chown -R tester:tester /home/tester /tmp/vb-tester-run
}

case "${VB_SCENARIO:?}" in
  fresh)
    install_all
    verify_installed
    ;;
  from-generation)
    mkdir -p /home/tester/.local/bin /home/tester/.local/lib/vibranium/current/bin \
      /home/tester/.local/share/applications /home/tester/.config/systemd/user
    ln -sfn /nonexistent /home/tester/.local/bin/vibranium
    ln -sfn /nonexistent /home/tester/.local/share/applications/org.vibranium.TextEditor.desktop
    printf 'Exec=/old/checkout/vb-app-text-editor %%F\n' \
      > /home/tester/.local/share/applications/org.vibranium.TextEditor.desktop
    chown -R tester:tester /home/tester
    install_all
    verify_installed
    ;;
  upgrade)
    expected_previous=""
    if [[ -d /packages/previous ]]; then
      previous_core=($(compgen -G '/packages/previous/vibranium-core-*.pkg.tar.zst'))
      test -f "${previous_core[0]}"
      expected_previous=$(bsdtar -xOf "${previous_core[0]}" .PKGINFO |
        sed -n 's/^pkgver = //p' | head -n1)
      test -n "$expected_previous"
      pacman -U --noconfirm --needed /packages/previous/*.pkg.tar.zst
    else
      install_all
    fi
    install_all
    verify_installed
    test -d /var/lib/vibranium/previous
    test -f /var/lib/vibranium/previous/snapshot.json
    test -f /var/lib/vibranium/previous/usr/bin/vb-setup
    python3 - "$expected_previous" <<'PY'
import json, sys
expected = sys.argv[1]
data = json.load(open('/var/lib/vibranium/previous/snapshot.json', encoding='utf-8'))
summary = {k: data.get(k) for k in ('schema', 'version', 'packages')}
assert data.get('schema') == 1, summary
assert data.get('version'), summary
if expected:
    assert data.get('packages', {}).get('vibranium-core') == expected, summary
assert 'vibranium-core' in data.get('packages', {}), summary
assert any(p.startswith('usr/bin/vb-setup') for p in data.get('files', [])), summary
PY
    ;;
  remove)
    install_all
    verify_installed
    prepare_tester_home
    mkdir -p /home/tester/.config/uwsm /home/tester/.config/vibranium
    printf '# user env\n' > /home/tester/.config/uwsm/env
    printf '{}\n' > /home/tester/.config/vibranium/settings.json
    printf 'private\n' > /home/tester/.local/share/user-data.txt
    chown -R tester:tester /home/tester
    pacman -R --noconfirm "${names[@]}"
    for n in "${names[@]}"; do
      if pacman -Q "$n" >/dev/null 2>&1; then
        echo "package remained installed: $n" >&2
        exit 1
      fi
    done
    test ! -e /usr/bin/vb-setup
    test ! -e /usr/lib/systemd/user/vibranium-shell.service
    test ! -e /usr/share/vibranium/version
    test -f /home/tester/.config/uwsm/env
    test -f /home/tester/.config/vibranium/settings.json
    test -f /home/tester/.local/share/user-data.txt
    ;;
  migrate)
    install_all
    verify_installed
    prepare_tester_home
    run_as_tester VB_SETUP_SKIP_SYSTEMD=1 \
      XDG_CONFIG_HOME=/home/tester/.config \
      VIBRANIUM=/usr/share/vibranium \
      VIBRANIUM_STATE=/home/tester/.local/state/vibranium \
      /usr/bin/vb-update-migrate --seed
    test -f /home/tester/.local/state/vibranium/migrations/1800000001.sh
    test -f /home/tester/.local/state/vibranium/migrations/.hashes/1800000001.sh
    rm -f /home/tester/.local/state/vibranium/migrations/1800000001.sh \
      /home/tester/.local/state/vibranium/migrations/.hashes/1800000001.sh \
      /home/tester/.local/state/vibranium/migrations/skipped/1800000001.sh
    run_as_tester XDG_CONFIG_HOME=/home/tester/.config \
      VIBRANIUM=/usr/share/vibranium \
      VIBRANIUM_STATE=/home/tester/.local/state/vibranium \
      VB_MIGRATION_TIMEOUT=30 /usr/bin/vb-update-migrate
    test -f /home/tester/.local/state/vibranium/migrations/1800000001.sh
    test -f /home/tester/.local/state/vibranium/migrations/.hashes/1800000001.sh
    grep -q '"side_effects": \["mime-defaults", "unit-enable"\]' \
      /home/tester/.local/state/vibranium/migrations/history.jsonl
    test -L /home/tester/.config/systemd/user/graphical-session.target.wants/vibranium-shell.service
    # Idempotent second run does not add history records.
    before=$(wc -l < /home/tester/.local/state/vibranium/migrations/history.jsonl)
    run_as_tester XDG_CONFIG_HOME=/home/tester/.config \
      VIBRANIUM=/usr/share/vibranium \
      VIBRANIUM_STATE=/home/tester/.local/state/vibranium \
      VB_MIGRATION_TIMEOUT=30 /usr/bin/vb-update-migrate
    after=$(wc -l < /home/tester/.local/state/vibranium/migrations/history.jsonl)
    test "$before" = "$after"

    # Failure restores backed-up files, marks nothing done, and leaves a
    # non-interactive failure record; timeout kills the process group.
    mkdir -p /home/tester/migroot/migrations
    cat > /home/tester/migroot/migrations/100-restore.sh <<'EOF'
#!/bin/bash
# vb-side-effects: state-files
# vb-backup: ~/.config/restore-check
printf 'corrupted\n' > "$HOME/.config/restore-check/file"
exit 1
EOF
    cat > /home/tester/migroot/migrations/110-timeout.sh <<'EOF'
#!/bin/bash
sleep 30
EOF
    chmod +x /home/tester/migroot/migrations/*.sh
    mkdir -p /home/tester/.config/restore-check
    printf 'original\n' > /home/tester/.config/restore-check/file
    chown -R tester:tester /home/tester
    set +e
    run_as_tester HOME=/home/tester \
      XDG_CONFIG_HOME=/home/tester/.config \
      VIBRANIUM=/home/tester/migroot \
      VIBRANIUM_STATE=/home/tester/.local/state/vibranium-failtest \
      /usr/bin/vb-update-migrate --timeout 5
    rc=$?
    set -e
    test "$rc" -ne 0
    test "$(cat /home/tester/.config/restore-check/file)" = original
    test ! -e /home/tester/.local/state/vibranium-failtest/migrations/100-restore.sh
    test -f /home/tester/.local/state/vibranium-failtest/migrations/migration-failure.json
    grep -q '"status": "failed"' /home/tester/.local/state/vibranium-failtest/migrations/history.jsonl
    # Run only the timeout migration in a fresh state with a short deadline.
    rm -f /home/tester/migroot/migrations/100-restore.sh
    start=$(date +%s)
    set +e
    run_as_tester HOME=/home/tester \
      XDG_CONFIG_HOME=/home/tester/.config \
      VIBRANIUM=/home/tester/migroot \
      VIBRANIUM_STATE=/home/tester/.local/state/vibranium-timeouttest \
      /usr/bin/vb-update-migrate --timeout 1
    rc=$?
    set -e
    elapsed=$(( $(date +%s) - start ))
    test "$rc" -ne 0
    test "$elapsed" -lt 15
    grep -q 'timed out' /home/tester/.local/state/vibranium-timeouttest/migrations/migration-failure.json
    ;;
  first-login)
    install_all
    verify_installed
    prepare_tester_home
    run_as_tester VB_SETUP_SKIP_SYSTEMD=1 /usr/bin/vb-setup install
    test -f /home/tester/.config/uwsm/env
    grep -q '/usr/share/vibranium' /home/tester/.config/uwsm/env
    test -f /home/tester/.config/vibranium/environment
    test -f /home/tester/.local/share/applications/foot.desktop
    test -f /home/tester/.local/share/applications/chromium.desktop
    test -f /home/tester/.local/state/vibranium/migrations/1800000001.sh
    test -f /home/tester/.local/state/vibranium/migrations/.hashes/1800000001.sh
    test -f /home/tester/.local/state/vibranium/first-run

    # Updates never overwrite user edits; .vbnew comes from the stored
    # pristine template while a theme-rendered symlink is ignored.
    printf 'user edit\n' >> /home/tester/.config/vibranium/environment
    printf '\n# packaged update line\n' >> /usr/share/vibranium/config/vibranium/environment
    mkdir -p /home/tester/.local/state/vibranium/theme
    printf 'theme-rendered\n' > /home/tester/.local/state/vibranium/theme/rendered
    rm -f /home/tester/.config/vibranium/hooks/theme/example.sh
    ln -sfn /home/tester/.local/state/vibranium/theme/rendered \
      /home/tester/.config/vibranium/hooks/theme/example.sh
    chown -R tester:tester /home/tester
    run_as_tester VB_SETUP_SKIP_SYSTEMD=1 /usr/bin/vb-setup install
    grep -q 'user edit' /home/tester/.config/vibranium/environment
    test -f /home/tester/.config/vibranium/environment.vbnew
    grep -q '# packaged update line' /home/tester/.config/vibranium/environment.vbnew
    test -L /home/tester/.config/vibranium/hooks/theme/example.sh
    test ! -e /home/tester/.config/vibranium/hooks/theme/example.sh.vbnew

    # Per-hook markers: a failed hook keeps only its own marker; later hooks
    # still run, and a retry executes only the failed hook.
    mkdir -p /home/tester/firstrun-root/install/first-run
    cat > /home/tester/firstrun-root/install/first-run/10-ok.sh <<'EOF'
#!/bin/bash
echo ok >> "$HOME/firstrun-count"
EOF
    cat > /home/tester/firstrun-root/install/first-run/20-fail.sh <<'EOF'
#!/bin/bash
echo fail >> "$HOME/firstrun-count"
[[ ! -f "$HOME/firstrun-fixed" ]] && exit 1
exit 0
EOF
    cat > /home/tester/firstrun-root/install/first-run/30-ok.sh <<'EOF'
#!/bin/bash
echo ok2 >> "$HOME/firstrun-count"
EOF
    chmod +x /home/tester/firstrun-root/install/first-run/*.sh
    mkdir -p /home/tester/.local/state/vibranium-firstrun
    : > /home/tester/.local/state/vibranium-firstrun/first-run
    chown -R tester:tester /home/tester
    set +e
    run_as_tester HOME=/home/tester XDG_STATE_HOME=/home/tester/.local/state \
      VIBRANIUM=/home/tester/firstrun-root \
      VIBRANIUM_STATE=/home/tester/.local/state/vibranium-firstrun \
      /usr/bin/vb-util-first-run
    set -e
    test -f /home/tester/.local/state/vibranium-firstrun/first-run.d/10-ok.sh.done
    test -f /home/tester/.local/state/vibranium-firstrun/first-run.d/20-fail.sh.failed
    test -f /home/tester/.local/state/vibranium-firstrun/first-run.d/30-ok.sh.done
    test -f /home/tester/.local/state/vibranium-firstrun/first-run
    touch /home/tester/firstrun-fixed
    chown tester:tester /home/tester/firstrun-fixed
    wc_before=$(grep -c '^fail$' /home/tester/firstrun-count)
    run_as_tester HOME=/home/tester XDG_STATE_HOME=/home/tester/.local/state \
      VIBRANIUM=/home/tester/firstrun-root \
      VIBRANIUM_STATE=/home/tester/.local/state/vibranium-firstrun \
      /usr/bin/vb-util-first-run
    test "$(grep -c '^fail$' /home/tester/firstrun-count)" -eq $((wc_before + 1))
    test ! -e /home/tester/.local/state/vibranium-firstrun/first-run
    ;;
  rollback)
    install_all
    verify_installed
    prepare_tester_home
    /usr/libexec/vibranium/vibranium-refresh-databases
    build_id="$(cat /usr/share/vibranium/build-id)"
    version="$(cat /usr/share/vibranium/version)"
    test -d /var/lib/vibranium/confirmed.d
    state=/home/tester/.local/state/vibranium
    run_as_tester /usr/bin/vb-pkg-confirm
    test -f "/var/lib/vibranium/confirmed.d/$build_id"

    # Snapshot the confirmed runtime as the ALPM PreTransaction does before
    # an upgrade replaces it.
    /usr/libexec/vibranium/vb-pkg-snapshot >/dev/null
    test -d /var/lib/vibranium/previous
    test -f /var/lib/vibranium/previous/snapshot.json
    test -f /var/lib/vibranium/previous/usr/bin/vb-session-launch
    python3 - "$build_id" "$version" <<'PY'
import json, sys
build_id, version = sys.argv[1:3]
data = json.load(open('/var/lib/vibranium/previous/snapshot.json', encoding='utf-8'))
assert data.get('confirmed') is True, data
assert data.get('build_id') == build_id, data
assert data.get('version') == version, data
PY

    # Simulate installing a new build with the same version: its build id
    # differs, so the next start must enter a trial and roll back after three
    # failed starts. Confirm and trial use the same user state dir.
    printf '%s\n' "$build_id-next" > /usr/share/vibranium/build-id
    mkdir -p /tmp/fakebin
    printf '#!/bin/bash\nexit 1\n' > /tmp/fakebin/qs
    chmod +x /tmp/fakebin/qs
    for _ in 1 2 3; do
      set +e
      run_as_tester PATH=/tmp/fakebin:/usr/bin:/bin \
        VIBRANIUM_STATE="$state" \
        VB_TRIAL_WINDOW=0.2 VB_TRIAL_FAILURE_LIMIT=3 /usr/bin/vb-session-launch
      set -e
    done
    selected=$(run_as_tester VIBRANIUM_STATE="$state" \
      /usr/bin/vb-session-launch --print-root)
    test "$selected" = /var/lib/vibranium/previous
    run_as_tester VIBRANIUM_STATE="$state" \
      /usr/bin/vb-session-launch --exec vb-version --quiet | grep -qx "$version"

    # A fixed rebuild with the same version but a new build id is tried again.
    printf '%s\n' "$build_id-fixed" > /usr/share/vibranium/build-id
    selected=$(run_as_tester VIBRANIUM_STATE="$state" \
      /usr/bin/vb-session-launch --print-root)
    test "$selected" = /
    ;;
esac
