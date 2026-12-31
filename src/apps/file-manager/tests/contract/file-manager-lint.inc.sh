t_section "the split components lint clean"
# qmllint resolves imports by file location, so stage the module with the
# shared Vibranium/Common sibling it is built beside rather than linting the
# source tree in place. A split file that reads a root id from another file
# fails here as an unqualified access.
if [[ -x $QMLLINT_BIN ]]; then
  FM_LINT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-lint.XXXXXX")"
  trap_add "rm -rf '$FM_LINT_DIR'"
  cp -a "$FM" "$FM_LINT_DIR/FileManager"
  mkdir -p "$FM_LINT_DIR/Vibranium"
  ln -s "$VIBRANIUM_DIR/src/ui-kit/Vibranium/Common" "$FM_LINT_DIR/Vibranium/Common"
  FM_SPLIT_FILES=(
    FileManagerBookmarkEditor.qml
    FileManagerDiagnosticsDialog.qml
    FileManagerDialogs.qml
    FileManagerDragFeedback.qml
    FileManagerDragRouting.qml
    FileManagerHeader.qml
    FileManagerNetworkDialog.qml
    FileManagerNoticePile.qml
    FileManagerPaneTabBar.qml
    FileManagerPreviewPane.qml
    FileManagerPromptCard.qml
    FileManagerRootWarningBanner.qml
    FileManagerSidebar.qml
    FileManagerSettingsDialog.qml
    FileManagerStatusBar.qml
    FileManagerToolbarButton.qml
    FileManagerToolbarSeparator.qml
  )
  FM_LINT_ARGS=()
  for lint_file in "${FM_SPLIT_FILES[@]}"; do
    FM_LINT_ARGS+=("$FM_LINT_DIR/FileManager/$lint_file")
  done
  FM_LINT_OUT="$FM_LINT_DIR/qmllint.txt"
  FM_LINT_RC=0
  "$QMLLINT_BIN" -I "$FM_LINT_DIR" "${FM_LINT_ARGS[@]}" >"$FM_LINT_OUT" 2>&1 || FM_LINT_RC=$?
  t_eq "qmllint accepts the split File Manager components" "0" "$FM_LINT_RC"
  t_empty "the split components have no unqualified accesses" \
    "$(grep 'Unqualified access' "$FM_LINT_OUT" || true)"
else
  t_skip "the split components lint clean" "qmllint is not executable at $QMLLINT_BIN"
fi
