#!/bin/bash
# Suite: the print context entries and the per-printer preference store.
#
# The backend's IPP reads are covered by the contract suite. This probe never
# contacts CUPS: it supplies a printer snapshot and checks the window-side
# gating (local regular files, format support, default-printer fallback) plus
# the normalization applied to stored Print as... values.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-print" "Print menu gating and Print as preference normalization"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
# The probe writes printOptions/printPrinter. Keep that write inside a
# throwaway state directory instead of the user's shell.jsonc.
PRINT_STATE="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-print-state.XXXXXX")"
export VIBRANIUM_STATE="$PRINT_STATE"
trap_add 'rm -rf "${PRINT_STATE:-}"; qp_teardown'

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-print.qml" 25; then
  t_no "the print menu probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -30)")"
else
  t_eq "the print menu probe ran without throwing" "" "$(qp_get error)"
  qp_assert "the last Print as printer is stored trimmed" printerPref P2
  qp_assert "stored values drop unknown keys" storedOptions \
    '{"P1":{"collate":true,"media":"a4"}}'
  qp_assert "copies are never stored" storedHasCopies false
  qp_assert "page ranges are never stored" storedHasPageRanges false
  qp_assert "a default printer that accepts both types offers both entries" \
    both "Print|Print as…"
  qp_assert "a PDF default offers Print and Print as" pdfDefault "Print|Print as…"
  qp_assert "a selection no queue accepts has no entries" photoUnsupported "null"
  qp_assert "the split pane gates on its own rows" split "Print|Print as…"
  qp_assert "when the default cannot accept the selection only Print as appears" \
    pdfNoDefault "Print as…"
  qp_assert "a raw queue accepts an otherwise unsupported type" rawQueue "Print|Print as…"
  qp_assert "a wildcard format covers the selection" wildcard "Print|Print as…"
  qp_assert "folders have no print entry" folderRow "null"
  qp_assert "device nodes have no print entry" deviceRow "null"
  qp_assert "entries without a MIME type have no print entry" untypedRow "null"
  qp_assert "broken entries have no print entry" brokenRow "null"
  qp_assert "relative paths have no print entry" relativeRow "null"
  qp_assert "/dev paths have no print entry" devRow "null"
  qp_assert "an empty selection has no print entry" emptySelection "null"
  qp_assert "an unavailable CUPS has no print entry" unavailable "null"
  qp_assert "a remote split pane has no print entry" remoteSplit "null"
  qp_assert "a local split pane offers the entries" localSplit "Print|Print as…"
  qp_assert "the window creates the print popup" dialogFound true
  qp_assert "Print as opens the popup" dialogOpen true
  qp_assert "the popup captures the item count" dialogLabel "2 items"
  qp_assert "the popup captures every selected path" dialogPaths 2
  qp_assert "the popup captures keyed identities, not display text" dialogKeyed true
  qp_assert "the Pages field explains its range syntax on hover" pagesHelp true
  qp_assert "the configuration shows a skeleton while capabilities load" skeletonShown true
  qp_assert "the skeleton represents the configuration rows" skeletonRows 7
  qp_assert "skeleton rows match the real heading and control heights" \
    skeletonMatchesRows true
  qp_assert "the skeleton leaves once the reply is valid" skeletonHidden true
  qp_assert "the real configuration controls fade in from readiness" controlsVisible true
  qp_assert "every configuration heading carries an explanation" fieldHelps 10
  qp_assert "every explanation is a shared tooltip on its heading glyph" fieldHelpTips true
  qp_assert "the popup blocks window input while open" modalWhileOpen true
  qp_assert "the popup selects the last Print as printer" dialogPrinter P2
  qp_assert "a stale printer reply leaves the chosen queue alone" stalePrinter P2
  qp_assert "previewed capabilities enable submission" dialogCanSubmit true
  qp_assert "the preview is held back until capabilities resolve" \
    previewHiddenBeforeCapabilities true
  qp_assert "the preview appears once values are resolved" \
    previewShownWithCapabilities true
  qp_assert "the printer status shares the printer row" printerStatusInline true
  qp_assert "a short printer name leaves the status its own width" printerNameHugsDetail true
  qp_assert "the footer uses compact buttons" footerCompact true
  qp_assert "the footer buttons carry their icons" footerIcons true
  qp_assert "the queue cannot change while a job is in flight" printerDuringSubmit P2
  qp_assert "a normal page range is valid" rangeValid true
  qp_assert "a reversed page range is refused" rangeReversed false
  qp_assert "page zero is refused" rangeZero false
  qp_assert "empty range segments are refused" rangeGarbage false
  qp_assert_contains "the popup title names the selection" dialogTitle "2 items"
  qp_assert "a choice row opens the option chooser" chooserOpen true
  qp_assert "the chooser is anchored to its row control" chooserAnchored true
  qp_assert "the trigger hit area is only the visible control" fieldHitArea true
  qp_assert "the chooser is drawn inside the dialog surface" chooserInSurface true
  qp_assert "the chooser unfolds below its control" chooserBelowAnchor true
  qp_assert "the chooser names the option" chooserTitle "Paper size"
  qp_assert "the chooser lists every supported value" chooserCount 2
  qp_assert "choosing a value closes the chooser" chooserClosed true
  qp_assert "dismissing the chooser restores the card" chooserDismissed true
  qp_assert "choosing a value updates the option" chosenMedia Letter
  qp_assert "a media change applies its source constraint" constrainedSource "Tray 2"
  qp_assert "the printer chooser lists every queue" printerChoices 3
  qp_assert "printer entries carry their status inline" printerEntryStatusInline true
  qp_assert "a queue that cannot accept the selection is disabled" \
    unsupportedPrinterDisabled true
  qp_assert "every advertised option shares one visible list" optionRows 8
  qp_assert "choice rows use the dialog width" optionRowsWide true
  qp_assert "labels sit above full-width controls" optionRowsTall true
  qp_assert "there is no More settings grouping" singleList true
  qp_assert "less frequent options are visible with the rest" advancedRowsVisible true
  qp_assert "the card keeps its geometry with every option listed" cardStable true
  qp_assert "the options area has scrollable content" optionsScroll true
  qp_assert "the header has no dedicated close action" headerClose false
  qp_assert "the footer stays fixed inside the card" fixedChrome true
  qp_assert "the footer carries the configuration summary" summaryShown true
  qp_assert "the preview pane takes 45 percent of the content" splitRatio true
  qp_assert "a PDF selection uses the PDF skeleton" previewKind pdf
  qp_assert "the PDF skeleton is a document with a figure and caption" pdfStructure true
  qp_assert "a text selection uses the text skeleton" textPreviewKind true
  qp_assert "the text preview is a structured document" textDocument true
  qp_assert "its lines vary in length" textLineVariety true
  qp_assert "monochrome printing desaturates the preview" previewMonochrome true
  qp_assert "choosing Color reactively recolors the preview" previewColorized true
  qp_assert "choosing Monochrome restores the gray preview" previewDesaturated true
  qp_assert "the preview blocks follow the global rounding" previewRounding true
  qp_assert "Fill page grows the skeleton past the sheet" scalingFillCovers true
  qp_assert "Fit to page insets the skeleton inside the sheet" scalingFitInsets true
  qp_assert "Actual size keeps the skeleton at 1:1" scalingActualSize true
  qp_assert "the preview follows the scaling choice live" scalingChoiceReactive true
  qp_assert "Automatic fit also insets the skeleton" scalingAutoFit true
  qp_assert "the image skeleton follows the scaling choice too" scalingImageFit true
  qp_assert "an image selection follows landscape orientation" imageLandscapePreview true
  qp_assert "the preview keeps the paper's portrait ratio" previewPortraitPaper true
  qp_assert "the preview follows the chosen paper size" previewLetterPaper true
  qp_assert "orientation flips the preview" previewLandscape true
  qp_assert "the landscape preview keeps the paper ratio" previewLandscapePaper true
  qp_assert "an image selection uses the image skeleton" imagePreviewKind true
  qp_assert "pages are disabled for a single image" imagePagesDisabled true
  qp_assert "two-sided is disabled for a single image" imageSidesDisabled true
  qp_assert "disabled image options are not submitted" imageDropsRanges true
  qp_assert "the first landscape frame is already landscape" initialLandscapeReady true
  qp_assert "the preview is not presented before the orientation resolves" \
    initialPreviewHeld true
  qp_assert "the printer chooser lists three queues" printerChoices 3
  qp_assert "a queue that cannot accept the selection is disabled" \
    unsupportedPrinterDisabled true
  qp_assert "every printer row wears the printer icon" printerIcons 3
  qp_assert "the printer rows use printer.svg" printerIconsArePrinters true
  qp_assert "the default printer is painted in the accent color" defaultPrinterAccent 1
  qp_assert "the copies field accepts mouse selection" copiesSelectable true
  qp_assert "the copies field can take focus" copiesFocused true
  qp_assert "empty popup space releases field focus" copiesReleased true
  qp_assert "the copies field owns a wheel handler" copiesWheelBound true
  qp_assert "scrolling over copies steps its value" copiesWheelSteps true
  qp_assert "copies and page ranges reach the job" jobValuesBeforeClose true
  qp_assert "closing never writes the copy count into preferences" \
    closeDoesNotStoreCopies true
  qp_assert "opening again starts without the previous job values" \
    reopenStartsClean true
  qp_assert "reopening uses the queue's copy default" reopenCopiesDefault true
  qp_assert "a chooser takes exclusive input from the dialog" choicesExclusive true
  qp_assert "a chooser receives keyboard focus" chooserFocus true
  qp_assert "closing a chooser returns input to the dialog" overlayRestoresCard true
  qp_assert "the printer chooser takes exclusive input" printerOverlayExclusive true
  qp_assert "the queue is a nested surface" queueOpen true
  qp_assert "an open queue leaves the form inert to the pointer" queueBlocksFormHover true
  qp_assert "opening the queue lands its reveal" queueRevealOpen true
  qp_assert "closing the queue ends its reveal" queueRevealClosed true
  qp_assert "the queue takes exclusive input" queueExclusive true
  qp_assert "the queue receives keyboard focus" queueFocus true
  qp_assert "the queue surface renders its jobs" queueShowsJobs true
  qp_assert "jobs are not part of the configuration pane" queueOutsideConfig true
  qp_assert "closing the queue returns input to the dialog" queueClosed true
  qp_assert "a list near the bottom edge unfolds upward" edgeSide top
  qp_assert "the upward list never covers its trigger" edgeClear true
  qp_assert "a list with room below unfolds downward" downSide bottom
  qp_assert "the downward list starts clear of its trigger" downClear true
  qp_assert "a short surface flips the list above" shortSide top
  qp_assert "a short surface caps the list, not the trigger" shortClear true
  qp_assert "the capped list fits the room it was given" shortCapped true
fi

t_summary
