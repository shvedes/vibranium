#!/bin/bash
# Suite: the File Manager Settings card - sidebar/preview toggles, the startup
# folder policy, thumbnail categories and the Diagnostics card.
#
# Split from file-manager-ui: one probe, one isolated cache/state/config pair,
# and no dependency on the tab or list fixtures.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-settings" "File Manager Settings toggles, startup policy and Diagnostics"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
OLD_STATE="${VIBRANIUM_STATE-}"
OLD_CONFIG="${XDG_CONFIG_HOME-}"
SETTINGS_DIR=""
SETTINGS_STATE=""
SETTINGS_CONFIG=""
trap_add 'rm -rf "${SETTINGS_DIR:-}" "${SETTINGS_STATE:-}" "${SETTINGS_CONFIG:-}"; qp_teardown'

# Settings owns the sidebar toggle and the startup-folder policy.
SETTINGS_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-settings.XXXXXX")"
SETTINGS_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-settings-state.XXXXXX")"
SETTINGS_CONFIG="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-settings-config.XXXXXX")"
OLD_CACHE="${VIBRANIUM_CACHE-}"
export VIBRANIUM_CACHE="$SETTINGS_DIR/cache"
mkdir -p "$VIBRANIUM_CACHE/file-manager/thumbs-v1/z0/00"
printf 'thumb' > "$VIBRANIUM_CACHE/file-manager/thumbs-v1/z0/00/cache-entry.png"
mkdir -p "$SETTINGS_DIR/valid" "$SETTINGS_DIR/last" "$SETTINGS_STATE"
mkdir -p "$SETTINGS_CONFIG/gtk-3.0"
printf 'x' > "$SETTINGS_DIR/valid/inside.txt"
printf 'x' > "$SETTINGS_DIR/last/inside.txt"
export VIBRANIUM_STATE="$SETTINGS_STATE"
export XDG_CONFIG_HOME="$SETTINGS_CONFIG"
export VB_FM_SETTINGS_DIR="$SETTINGS_DIR"
if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-settings.qml" 25; then
  t_no "the settings probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -40)")"
else
  t_eq "the settings probe ran without throwing" "" "$(qp_get probe.error)"
  qp_assert "Settings opens its own card" settingsCard true
  qp_assert "the top bar carries a Settings button" settingsButton true
  qp_assert "Settings carries the sidebar toggle" sidebarToggle true
  qp_assert "the search toggle sits beside the path field" searchBesidePath true
  qp_assert "the settings toggle writes the sidebar preference" sidebarToggleWrites true
  qp_assert "the settings toggle restores the sidebar preference" sidebarToggleRestores true
  qp_assert "Settings carries the preview toggle" previewToggle true
  qp_assert "the settings toggle writes the preview preference" previewToggleWrites true
  qp_assert "the settings toggle restores the preview preference" previewToggleRestores true
  qp_assert "the predefined path is disabled for Home" pathDisabledForHome true
  qp_assert "the predefined path is disabled for Last used" pathDisabledForLast true
  qp_assert "the predefined path is enabled for itself" pathEnabledForPath true
  qp_assert "the startup description is concise" startupDescription true
  qp_assert "the startup picker is disabled for Home" pickDisabledForHome true
  qp_assert "the startup picker is disabled for Last used" pickDisabledForLast true
  qp_assert "the startup picker is enabled for a predefined path" pickEnabledForPath true
  qp_assert "the path field has a folder picker" startupPathPick true
  qp_assert "the folder picker opens in folder mode" startupPickMode true
  qp_assert "the picked folder becomes the startup path" startupPickApplied true
  qp_assert "the sidebar sections each have a working switch" sidebarSectionToggles true
  qp_assert "thumbnail view switches gate their own view" thumbnailViewGate true
  qp_assert "GENERAL is the first settings section" settingsGeneralFirst true
  qp_assert "VIEW is the second settings section" settingsViewSecond true
  qp_assert "the tabs-instead-of-windows toggle writes its preference" settingsTabsInstead true
  qp_assert "VIEW carries the hidden-files toggle" settingsHiddenFiles true
  qp_assert "GENERAL carries a Diagnostics entry" diagnosticsRow true
  qp_assert "GENERAL shows the thumbnail cache size" thumbnailCacheRow true
  qp_assert "each thumbnail category has an independent setting" thumbnailToggles true
  qp_assert "clear thumbnail cache updates its size" thumbnailCacheCleared true
  qp_assert "the local thumbnail limit is one numeric MiB field above BY VIEW" \
    localMaxNumericInput true
  qp_assert "250 MiB is still a finite local limit" localMaxCeilingBoundary true
  qp_assert "an unset local limit falls back to 25 MiB" localMaxDefault true
  qp_assert "both MiB fields own the shared wheel gesture" localMaxWheelShared true
  qp_assert "zero is the unlimited local thumbnail budget" localMaxZeroIsUnlimited true
  qp_assert "the local limit carries a yellow warning notice" localThumbnailNotice true
  qp_assert "the local and remote limits are independent" localMaxIndependent true
  qp_assert "the remote thumbnail limit is one numeric MiB field" remoteMaxNumericInput true
  qp_assert "zero is explained as the unlimited remote thumbnail budget" remoteMaxZeroIsUnlimited true
  qp_assert "Diagnostics opens its own card" diagnosticsCard true
  qp_assert "Diagnostics groups checks by functional responsibility" \
    diagnosticsSections "Printing,Filesystem & Devices,Media,Archives"
  qp_assert "Diagnostics lists every backend dependency" diagnosticsRows true
  qp_assert "Diagnostics gives each section heading more air" diagnosticsSectionAir true
  qp_assert "the copied absolute path is shell-quoted" absolutePathQuoted true
  qp_assert "Bulk Rename sits before Split view" toolbarBulkBeforeSplit true
  qp_assert "the path bar has no redundant pencil glyph" pathBarNoPencil true
  qp_assert "Diagnostics summarises the report and its check count" diagnosticsSummary true
  qp_assert "Diagnostics draws a segmented health bar" diagnosticsHealthBar true
  qp_assert "the summary dot follows the global rounding token" diagnosticsSummaryDot true
  qp_assert "the scrollbar has its own reserved gutter" diagnosticsScrollGutter true
  qp_assert "every check has an indented message block" diagnosticsMessageBlocks true
  qp_assert "status labels stay right-aligned and coloured" diagnosticsStatusLabels true
  qp_assert "Copy report and Recheck are present" diagnosticsCopyReport true
  qp_assert "the copied report includes every group" diagnosticsReport true
  qp_assert "Recheck starts a fresh request" diagnosticsRecheckStarted true
  qp_assert "Recheck replaces the report with four groups" diagnosticsRecheck true
  qp_assert "missing, blocked and degraded states have their own colours" diagnosticsStates true
  qp_assert "Diagnostics stacks over Settings" settingsBehindDiagnostics true
  qp_assert "Escape closes Diagnostics first" escapeClosesDiagnostics true
  qp_assert "typing a startup path commits it live" pathLive true
  qp_assert "Enter accepts the path and closes Settings" settingsClosed true
  qp_assert "the typed startup path is committed" pathCommitted true
  qp_assert "Last used opens the remembered folder" lastStartup true
  qp_assert "Home opens the home folder" homeStartup true
  qp_assert "a predefined path opens that folder" pathStartup true
  qp_assert "a missing predefined path falls back to Home" fallbackHome true
  qp_assert "the fallback carries only a short not-found notice" fallbackNotice true
  qp_assert "the notice is just the folder and not found" fallbackExplains true
  qp_assert "Escape closes Settings" escapeClosesSettings true
  qp_assert "Ctrl+, opens Settings" ctrlCommaOpensSettings true
  qp_assert "Ctrl+, closes Settings" ctrlCommaClosesSettings true
fi
unset VB_FM_SETTINGS_DIR
if [[ -n ${OLD_CACHE:-} ]]; then export VIBRANIUM_CACHE="$OLD_CACHE"; else unset VIBRANIUM_CACHE; fi
export VIBRANIUM_STATE="${OLD_STATE:-}"
if [[ -n ${OLD_CONFIG:-} ]]; then export XDG_CONFIG_HOME="$OLD_CONFIG"; else unset XDG_CONFIG_HOME; fi
rm -rf "$SETTINGS_DIR" "$SETTINGS_STATE" "$SETTINGS_CONFIG"
SETTINGS_DIR=""
SETTINGS_STATE=""
SETTINGS_CONFIG=""

t_summary
