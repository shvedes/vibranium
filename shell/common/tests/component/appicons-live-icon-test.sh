#!/bin/bash
# Suite: common/theme/AppIcons - a mid-session install resolves its icon live.
#
# Qt caches its icon theme's file list at first use, so an icon written
# after startup is invisible to Quickshell.iconPath until restart (the
# reported launcher bug: new app detected live, icon shows Qt's purple
# checkerboard from the unchecked image://icon URL). AppIcons' filesystem
# leg must settle the name after the applicationsChanged edge, and a name
# with no icon anywhere must answer "" rather than a checker URL. The probe
# installs a fixture app (desktop entry + icon, written after startup)
# under a throwaway XDG_DATA_HOME; Qt's own checked lookup is asserted to
# stay empty, pinning that the file:// answer came from the live leg.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/qmlprobe.sh"

t_init "appicons-live-icon" "AppIcons: mid-session installed icon resolves live, missing stays empty"

require_qs
trap_add qp_teardown

FIXTURE_XDG="$(mktemp -d "${TMPDIR:-/tmp}/vb-shell-appicons.XXXXXX")" || { t_no "mktemp fixture" "mktemp failed"; t_summary; exit $?; }
trap_add "rm -rf \"$FIXTURE_XDG\""
mkdir -p "$FIXTURE_XDG/applications" "$FIXTURE_XDG/icons/hicolor/scalable/apps"
cat > "$FIXTURE_XDG/icons/hicolor/index.theme" <<'EOF'
[Icon Theme]
Name=Hicolor
Directories=scalable/apps
[scalable/apps]
Size=48
MinSize=16
MaxSize=256
Type=Scalable
EOF
export XDG_DATA_HOME="$FIXTURE_XDG"

if ! qp_run "$TESTS_SHELL_DIR/fixtures/qml/probes/appicons-live.qml" 90; then
  t_no "the probe reached ##DONE##" "$(printf 'the probe did not finish.\n%s' "$(qp_out)")"
  t_summary
  exit $?
fi

t_eq "the probe ran without throwing" "" "$(qp_get probe.error)"
t_eq "before the install the name resolves to nothing" "" "$(qp_get before.url)"
t_eq "Qt's checked lookup misses before the install" "" "$(qp_get before.qtChecked)"
t_eq "after the live install the name resolves to a file URL" "true" "$(qp_get after.urlIsFile)"
t_eq "a binding over url() picks the icon up on the map swap" "true" "$(qp_get after.boundIsFile)"
t_eq "a fallback caller gets the real icon, not the generic fallback" "true" "$(qp_get after.fallbackIsFile)"
t_eq "Qt's checked lookup still misses after it (stale theme list)" "" "$(qp_get after.qtChecked)"
t_eq "a name with no icon anywhere answers empty, not a checker URL" "" "$(qp_get missing.url)"
t_eq "the resolved file decodes as an image" "true" "$(qp_get image.ready)"
t_eq "the decoded icon has its authored width" "48" "$(qp_get image.width)"

t_summary
