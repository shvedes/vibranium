#!/bin/bash
# Offscreen open check for the real MenuPanel wiring.
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/qmlprobe.sh"

t_init "menu-panel-open" "the real MenuPanel opens with geometry and shown state"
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
if ! qp_run "$VIBRANIUM_DIR/tests/shell/fixtures/qml/probes/menu-panel-open.qml" 30; then
  t_no "panel open probe reached ##DONE##" "$(qp_out)"
  t_summary
  exit 1
fi
t_eq "the panel open raises no error" "" "$(qp_get error)"
t_eq "the menu is open" "true" "$(qp_get open)"
t_eq "the card reaches its shown edge" "true" "$(qp_get shown)"
t_true "the list box has positive width" test "$(qp_get boxWidth)" -gt 0
t_true "the list box has positive height" test "$(qp_get boxHeight)" -gt 0
if grep -aE "TypeError|ReferenceError|Cannot anchor|Binding loop detected|Unable to assign" "$_QP_OUT" | head -n 5 | grep -q .; then
  t_no "the panel open prints no QML errors" "$(grep -aE 'TypeError|ReferenceError|Cannot anchor|Binding loop detected|Unable to assign' "$_QP_OUT" | head -n 5)"
else
  t_ok "the panel open prints no QML errors" ""
fi
t_summary
