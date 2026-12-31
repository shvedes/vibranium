#!/bin/bash
# Offscreen keyboard-routing check for MenuPanelKeyRoute.
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/qmlprobe.sh"

t_init "menu-key-route" "MenuPanelKeyRoute handles a key and field edit offscreen"
require_qs
qp_setup >/dev/null
cfg="$_QP_CFG"
rm -rf "$cfg/features"
mkdir -p "$cfg/features"
for d in "$SHELL_DIR"/features/*; do
  [[ -e $d ]] && ln -s "$d" "$cfg/features/$(basename "$d")"
done
rm -rf "$cfg/features/menu"
mkdir -p "$cfg/features/menu"
for f in "$SHELL_DIR"/features/menu/*; do
  [[ -e $f ]] && ln -s "$f" "$cfg/features/menu/$(basename "$f")"
done
rm -f "$cfg/features/menu/MenuView.qml"
cat > "$cfg/features/menu/MenuView.qml" <<'QML'
import QtQuick
Item { width: 1; height: 1 }
QML
if ! qp_run "$VIBRANIUM_DIR/tests/shell/fixtures/qml/probes/menu-key-route.qml" 30; then
  t_no "key route probe reached ##DONE##" "$(qp_out)"
  t_summary
  exit 1
fi
t_eq "the key route raises no error" "" "$(qp_get error)"
t_eq "Escape reaches the panel" "true" "$(qp_get escaped)"
t_eq "field editing raises no error" "false" "$(qp_get editError)"
t_summary
