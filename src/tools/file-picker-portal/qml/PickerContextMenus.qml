pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Context menus and their dismiss scrim for the portal file picker.
//
// Extracted from FilePickerWindow.qml. Menu entries and activation live in
// PickerMenusController; the window aliases this component's open state so
// compact-layout overlay blocking and the shared escape path keep one owner.
// Object names stay intact for probe geometry checks.
Item {
  id: root

  required property var picker
  required property real filterMinWidth

  anchors.fill: parent

  readonly property bool anyOpen: folderMenu.open || filterMenu.open
    || sortMenu.open || choiceMenu.open
  readonly property var folderMenuObj: folderMenu
  readonly property var filterMenuObj: filterMenu
  readonly property var sortMenuObj: sortMenu
  readonly property var choiceMenuObj: choiceMenu

  function closeAll() {
    if (folderMenu.open) folderMenu.open = false
    if (filterMenu.open) filterMenu.open = false
    if (sortMenu.open) sortMenu.open = false
    if (choiceMenu.open) choiceMenu.open = false
  }

  function openFolderMenuAt(x, y) { folderMenu.openAt(x, y) }
  function openFilterMenuFor(rect, entries, minWidth) {
    filterMenu.entries = entries
    filterMenu.minWidth = minWidth
    filterMenu.openFor(rect)
  }
  function closeFilterMenu() { filterMenu.close() }
  function openSortMenuFor(rect, entries) {
    sortMenu.entries = entries
    sortMenu.openFor(rect)
  }
  function openChoiceMenuFor(rect, entries, minWidth) {
    choiceMenu.entries = entries
    choiceMenu.minWidth = minWidth
    choiceMenu.openFor(rect)
  }

  MouseArea {
    visible: folderMenu.open || filterMenu.open || sortMenu.open || choiceMenu.open
    anchors.fill: parent
    z: 40
    onClicked: picker._closeMenus()
    onWheel: (wheel) => wheel.accepted = true
  }

  ContextMenu {
    id: folderMenu
    objectName: "filePickerFolderMenu"
    entries: picker._menuEntries
    boundWidth: picker.contentItem.width
    boundHeight: picker.contentItem.height
    z: 41
    onActivated: (entry) => picker._menuActivated(entry)
  }

  ContextMenu {
    id: filterMenu
    objectName: "filePickerFilterMenu"
    entries: []
    minWidth: root.filterMinWidth
    boundWidth: picker.contentItem.width
    boundHeight: picker.contentItem.height
    preferred: "top"
    align: "right"
    gap: 4
    z: 41
    onActivated: (entry) => picker._setFilter(Number(entry.payload))
  }

  ContextMenu {
    id: sortMenu
    objectName: "filePickerSortMenu"
    entries: []
    boundWidth: picker.contentItem.width
    boundHeight: picker.contentItem.height
    z: 41
    onActivated: (entry) => {
      if (entry.payload === "direction") {
        picker._svc.setPref("sortDescending", picker._svc.prefs.sortDescending !== true)
      } else if (entry.payload === "hiddenLast") {
        picker._svc.setPref("hiddenLast", picker._svc.prefs.hiddenLast !== true)
      } else if (entry.payload === "foldersFirst") {
        picker._svc.setPref("foldersFirst", picker._svc.prefs.foldersFirst === false)
      } else {
        picker._setSort(String(entry.payload))
      }
    }
  }

  ContextMenu {
    id: choiceMenu
    objectName: "filePickerChoiceMenu"
    entries: []
    boundWidth: picker.contentItem.width
    boundHeight: picker.contentItem.height
    preferred: "top"
    gap: 4
    z: 41
    onActivated: (entry) => picker._choiceMenuActivated(entry)
  }
}
