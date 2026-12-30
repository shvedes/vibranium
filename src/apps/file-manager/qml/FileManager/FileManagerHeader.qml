pragma ComponentBehavior: Bound

// Toolbar and dual path/search bars for the File Manager window. The window
// owns every navigation, search, path-edit, sort, view and toolbar fact;
// this component renders the 48px header, breadcrumb strips and toolbar
// controls and routes every intent back through `window`. The four input
// fields and crumb scroller are exposed as a narrow facade so the window's
// keyboard and focus code still drives the authoritative field instances.
import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0

Rectangle {
  id: root

  required property var window
  required property var content

  readonly property alias searchField: searchField
  readonly property alias splitSearchField: splitSearchField
  readonly property alias pathField: pathField
  readonly property alias splitPathField: splitPathField

  function scrollCrumbs() {
    Qt.callLater(function() {
      crumbFlick.contentX = Math.max(0, crumbFlick.contentWidth - crumbFlick.width)
    })
  }

  // The breadcrumb strip. Each pane renders it twice: once visibly and
  // once hidden with the full list, purely to measure what the path needs
  // at the live font. Collapsing on that width (rather than on a segment
  // count) is what keeps a path that fits from being shortened.
  component BreadcrumbStrip: Row {
    id: strip
    property var items: []
    property string pane: "main"
    property string fullPath: ""
    height: 24
    spacing: 2
    Repeater {
      model: strip.items
      delegate: Row {
        id: crumbDelegate
        required property int index
        required property var modelData
        height: strip.height
        spacing: 2
        Icon {
          visible: crumbDelegate.index > 0
          anchors.verticalCenter: parent.verticalCenter
          size: 11
          name: "chevron-right"
          colorKey: "foreground_1"
        }
        Crumb {
          anchors.verticalCenter: parent.verticalCenter
          label: crumbDelegate.modelData.label
          path: crumbDelegate.modelData.path
          fullPath: strip.fullPath
          ellipsis: crumbDelegate.modelData.ellipsis === true
          current: crumbDelegate.index === strip.items.length - 1
          onActivated: {
            if (crumbDelegate.modelData.ellipsis === true || crumbDelegate.modelData.path === "")
              strip.pane === "split" ? root.window._openPathEditor("split")
                : root.window._openPathEditor()
            else if (strip.pane === "split")
              root.window._loadSplitDir(crumbDelegate.modelData.path, true)
            else
              root.window._navigate(crumbDelegate.modelData.path, true)
          }
          onContextMenu: (point) => root.window._openPathCopyMenu(crumbDelegate.modelData.path, point)
        }
      }
    }
  }

  component Crumb: Rectangle {
    id: crumb
    property string label: ""
    property string path: ""
    property string fullPath: ""
    property bool current: false
    property bool ellipsis: false
    signal activated()
    signal contextMenu(point p)
    // No fixed cap: a crumb only elides when the strip itself runs out
    // of room, and the strip scrolls when the whole path cannot fit.
    implicitWidth: crumbLabel.implicitWidth + 14
    height: 24
    radius: RoundingPolicy.radius
    color: "transparent"
    Text {
      id: crumbLabel
      anchors.centerIn: parent
      width: implicitWidth
      text: crumb.ellipsis ? "..." : crumb.label
      color: crumb.current
        ? (crumbHover.containsMouse ? Ui.solid("accent") : Ui.solid("foreground_0"))
        : (crumbHover.containsMouse
          ? Ui.tint("foreground_1", 1.0) : Ui.tint("foreground_1", 0.7))
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      font.bold: crumb.current
      elide: Text.ElideRight
      horizontalAlignment: Text.AlignHCenter
      textFormat: Text.PlainText
      Behavior on color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }
    }
    MouseArea {
      id: crumbHover
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.ArrowCursor
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      onClicked: (mouse) => {
        if (mouse.button === Qt.RightButton)
          crumb.contextMenu(mapToItem(root.window.content, mouse.x, mouse.y))
        else
          crumb.activated()
      }
    }
    ToolTip {
      anchorItem: crumb
      text: crumb.fullPath
      open: crumb.ellipsis && crumb.fullPath !== "" && crumbHover.containsMouse
      suppressed: root.window.menuOpen
      side: "bottom"
      maxWidth: 520
    }
  }


  // ------------------------------------------------------------- header
  Rectangle {
    id: header
    objectName: "fileManagerHeader"

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    height: 48
    color: Ui.solid("background_1")

    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 1
      color: Ui.tint("foreground_1", 0.12)
    }
    MouseArea {
      anchors.fill: parent
      onClicked: root.window._focusView()
    }

    Row {
      id: toolbarLeftRow
      anchors.left: parent.left
      anchors.leftMargin: Ui.m
      anchors.verticalCenter: parent.verticalCenter
      spacing: 2
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        iconName: "chevron-left"
        tip: root.window.splitFocused ? "Back in split pane" : "Back"
        usable: root.window.splitFocused
          ? root.window._splitBack.length > 0 : root.window._back.length > 0
        onClicked: root.window._goBack()
        onFocusRequested: root.window._focusView()
      }
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        iconName: "chevron-right"
        tip: root.window.splitFocused ? "Forward in split pane" : "Forward"
        usable: root.window.splitFocused
          ? root.window._splitForward.length > 0 : root.window._forward.length > 0
        onClicked: root.window._goForward()
        onFocusRequested: root.window._focusView()
      }
      FileManagerToolbarSeparator {}
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        iconName: "arrow"
        tip: root.window.splitFocused ? "Up in split pane" : "Up one folder"
        usable: root.window.splitFocused
          ? root.window.splitDir !== "" && root.window._parentLocation(root.window.splitDir) !== ""
            && root.window._parentLocation(root.window.splitDir) !== root.window.splitDir
          : root.window.dir !== "" && root.window._parentLocation(root.window.dir) !== ""
            && root.window._parentLocation(root.window.dir) !== root.window.dir
        onClicked: root.window._goUp()
        onFocusRequested: root.window._focusView()
      }
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        iconName: "home"
        tip: root.window.splitFocused ? "Home in split pane" : "Home"
        usable: root.window.splitFocused
          ? root.window.splitDir !== Paths.home : root.window.dir !== Paths.home
        middleClickable: true
        middleUsable: true
        onClicked: root.window._goHome()
        onMiddleClicked: root.window._openInNewTab(Paths.home, false)
        onFocusRequested: root.window._focusView()
      }
    }

    Item {
      id: pathsArea

      // The left cluster owns the space it needs; the path field starts
      // one gap after it. A fixed offset broke as soon as a separator and
      // four buttons outgrew it, which is what put the path field under
      // the Home button's edge.
      anchors.left: toolbarLeftRow.right
      anchors.leftMargin: Ui.m
      anchors.right: controls.left
      anchors.rightMargin: Ui.m
      anchors.verticalCenter: parent.verticalCenter
      height: 30

    Rectangle {
      id: pathBar
      objectName: "fileManagerPathBar"

      anchors.left: parent.left
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      // One shared reveal drives both fields: the single field shrinks
      // while the right field grows from the same live edge, so the
      // transformation has no one-frame jump between the two layouts.
      width: Math.max(0, parent.width
        - root.window.splitReveal * (parent.width + 8) / 2)
      radius: RoundingPolicy.radius
      color: Ui.solid("background_0")
      // The search field slides in from the right; the bar owns the clip
      // so no frame of that travel spills into the neighbouring pane.
      clip: true
      border.width: 1
      border.color: root.window.searchOpen || pathBarHoverAny.hovered
        || (root.window.pathEditing && root.window.pathPane === "main")
        ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)
      Behavior on border.color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }
      Item {
        id: pathModeIcon
        visible: root.window.pathModeReveal > 0.001
        anchors.left: parent.left
        anchors.leftMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        width: 15 * root.window.pathModeReveal
        height: 15
        clip: true
        Icon {
          objectName: "fileManagerPathNetworkIcon"
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          size: 15
          name: root.window.trashOpen ? "trash" : root.window._remotePathIcon(root.window.dir)
          colorKey: root.window.trashOpen ? "accent" : "foreground_1"
          opacity: root.window.pathModeReveal
        }
      }
      HoverHandler { id: pathBarHoverAny }
      MouseArea {
        id: pathBarHover
        anchors.fill: parent
        enabled: !(root.window.pathEditing && root.window.pathPane === "main") && !root.window.searchOpen
        hoverEnabled: true
        cursorShape: Qt.ArrowCursor
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        onClicked: (mouse) => {
          if (mouse.button === Qt.RightButton) {
            root.window._openPathCopyMenu(root.window.dir, mapToItem(root.window.content, mouse.x, mouse.y))
            return
          }
          root.window._openPathEditor()
        }
      }
      Flickable {
        id: crumbFlick
        visible: !(root.window.pathEditing && root.window.pathPane === "main")
          && !(root.window.searchOpen && root.window.searchReveal >= 0.999)
        opacity: 1 - root.window.searchReveal
        transform: Translate { x: -8 * root.window.searchReveal }
        anchors.left: parent.left
        anchors.leftMargin: Ui.s + 17 * root.window.pathModeReveal
        anchors.right: pathSearchButton.left
        anchors.rightMargin: 2
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        contentWidth: crumbRow.implicitWidth
        contentHeight: height
        clip: true
        interactive: false
        boundsBehavior: Flickable.StopAtBounds
        onContentWidthChanged: crumbFlick.contentX = Math.max(0, contentWidth - width)
        onWidthChanged: {
          root.window._pathBarWidth = width
          crumbFlick.contentX = Math.max(0, contentWidth - width)
        }
        Component.onCompleted: root.window._pathBarWidth = width
        BreadcrumbStrip {
          id: crumbRow
          objectName: "fileManagerCrumbRow"
          height: crumbFlick.height
          fullPath: root.window._pathBarFullPath
          items: root.window.breadcrumbs
        }
        // Never shown: measures the full path so the field only collapses
        // when the real width cannot hold it. Disabled so its invisible
        // crumbs cannot take hover or clicks.
        BreadcrumbStrip {
          id: crumbMeasure
          width: 1
          height: 1
          opacity: 0
          enabled: false
          items: root.window._fullBreadcrumbs
          onImplicitWidthChanged: root.window._pathBarFullWidth = implicitWidth
        }
      }
      InputField {
        id: pathField
        visible: root.window.pathEditing && root.window.pathPane === "main"
        anchors.fill: parent
        anchors.margins: 1
        anchors.rightMargin: 30
        placeholder: "Type a path or network address"
        leadingIcon: root.window._isRemoteUri(root.window.pathDraft) ? "file-network" : "file-folder"
        fieldColor: Ui.solid("background_0")
        focusColor: "transparent"
        showBorder: false
        pathSegmentKeys: true
        fontSize: Ui.fontS
        clearable: false
        value: root.window.pathDraft
        onEdited: (text) => { root.window.pathDraft = text }
        onAccepted: root.window._acceptPath()
        onEscaped: root.window._closePathEditor()
      }
      InputField {
        id: searchField
        objectName: "fileManagerSearchField"
        // Open makes the field present at once; close keeps it alive
        // until the shared reveal has faded it out.
        visible: (root.window.searchOpen || root.window.searchReveal > 0.001)
          && !(root.window.pathEditing && root.window.pathPane === "main")
        opacity: root.window.searchReveal
        transform: Translate { x: 10 * (1 - root.window.searchReveal) }
        anchors.fill: parent
        anchors.margins: 1
        anchors.rightMargin: 30
        placeholder: (root.window.queryMode === "filter" ? "Filter in " : "Search in ")
          + (root.window.dir === "/" ? "this folder" : FilePickerModel.basename(root.window.dir))
        inputRole: root.window.queryMode === "filter" ? "filter" : "search"
        fieldColor: Ui.solid("background_0")
        focusColor: "transparent"
        showBorder: false
        fontSize: Ui.fontS
        clearable: true
        value: root.window.searchQuery
        onEdited: text => root.window._editQuery(text, false)
        onAccepted: root.window._runSearch()
        // Backspace in an empty search field is the way out of the mode:
        // closing restores the listing and hands it the keyboard. With
        // text present the key is the ordinary edit.
        onBackspaceEmpty: root.window._closeSearch(true)
        onEscaped: root.window._closeSearch(true)
        forwardNavigation: true
        onNavigationRequested: (key, modifiers) => root.window._searchNavKey(key, modifiers, false)
        onCleared: {
          root.window.searchQuery = ""
          root.window._runSearch()
        }
      }
      // One trailing slot carries the pane's query action. Search is the
      // resting state; the filter glyph appears only while that pane is
      // actually filtering, and the slot never changes width, so the field
      // and breadcrumbs do not move when the mode switches.
      IconButton {
        id: pathSearchButton
        objectName: "fileManagerPathSearchButton"
        anchors.right: parent.right
        anchors.rightMargin: 4
        anchors.verticalCenter: parent.verticalCenter
        slotSize: 24
        iconSize: 13
        flat: true
        name: root.window.searchOpen && root.window.queryMode === "filter" ? "filter" : "search"
        tipText: root.window.searchOpen && root.window.queryMode === "filter" ? "Close filter"
          : root.window.searchOpen ? "Close search" : "Search this folder"
        onClicked: {
          root.window._focusPane("main")
          root.window._toggleSearch(root.window.searchOpen && root.window.queryMode === "filter"
            ? "filter" : "search")
        }
      }
    }

    Rectangle {
      id: splitPathBar
      objectName: "fileManagerSplitPathBar"

      // Stay alive through the closing animation: the split field has to
      // collapse with the single field instead of vanishing in one frame.
      visible: root.window.splitReveal > 0.001
      anchors.left: pathBar.right
      anchors.leftMargin: 8
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      radius: RoundingPolicy.radius
      color: Ui.solid("background_0")
      clip: true
      border.width: 1
      border.color: root.window.splitSearchOpen || splitPathBarHoverAny.hovered
        || (root.window.pathEditing && root.window.pathPane === "split")
        ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)
      Behavior on border.color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }
      Icon {
        objectName: "fileManagerSplitPathNetworkIcon"
        visible: root.window._isRemoteUri(root.window.splitDir)
        anchors.left: parent.left
        anchors.leftMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        size: 15
        name: root.window._remotePathIcon(root.window.splitDir)
        colorKey: "foreground_1"
      }
      HoverHandler { id: splitPathBarHoverAny }
      MouseArea {
        id: splitPathBarHover
        anchors.fill: parent
        enabled: !(root.window.pathEditing && root.window.pathPane === "split") && !root.window.splitSearchOpen
        hoverEnabled: true
        cursorShape: Qt.ArrowCursor
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        onClicked: (mouse) => {
          if (mouse.button === Qt.RightButton) {
            root.window._openPathCopyMenu(root.window.splitDir, mapToItem(root.window.content, mouse.x, mouse.y))
            return
          }
          root.window._openPathEditor("split")
        }
      }
      Flickable {
        id: splitCrumbFlick
        visible: !(root.window.pathEditing && root.window.pathPane === "split")
          && !(root.window.splitSearchOpen && root.window.splitSearchReveal >= 0.999)
        opacity: 1 - root.window.splitSearchReveal
        transform: Translate { x: -8 * root.window.splitSearchReveal }
        anchors.left: parent.left
        anchors.leftMargin: root.window._isRemoteUri(root.window.splitDir) ? 25 : Ui.s
        anchors.right: splitPathSearchButton.left
        anchors.rightMargin: 2
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        contentWidth: splitCrumbRow.implicitWidth
        contentHeight: height
        clip: true
        interactive: false
        boundsBehavior: Flickable.StopAtBounds
        onContentWidthChanged: splitCrumbFlick.contentX = Math.max(0,
          contentWidth - width)
        onWidthChanged: {
          root.window._splitPathBarWidth = width
          splitCrumbFlick.contentX = Math.max(0, contentWidth - width)
        }
        Component.onCompleted: root.window._splitPathBarWidth = width
        BreadcrumbStrip {
          id: splitCrumbRow
          objectName: "fileManagerSplitCrumbRow"
          height: splitCrumbFlick.height
          pane: "split"
          fullPath: root.window._splitPathBarFullPath
          items: root.window.splitBreadcrumbs
        }
        // Same measurement pair as the single pane, so a split path that
        // fits its half of the bar is not collapsed either.
        BreadcrumbStrip {
          id: splitCrumbMeasure
          width: 1
          height: 1
          opacity: 0
          enabled: false
          pane: "split"
          items: root.window._splitFullBreadcrumbs
          onImplicitWidthChanged: root.window._splitPathBarFullWidth = implicitWidth
        }
      }
      InputField {
        id: splitPathField
        objectName: "fileManagerSplitPathField"
        visible: root.window.pathEditing && root.window.pathPane === "split"
        anchors.fill: parent
        anchors.margins: 1
        anchors.rightMargin: 30
        placeholder: "Type a path or network address"
        leadingIcon: root.window._isRemoteUri(root.window.pathDraft) ? "file-network" : "file-folder"
        fieldColor: Ui.solid("background_0")
        focusColor: "transparent"
        showBorder: false
        pathSegmentKeys: true
        fontSize: Ui.fontS
        clearable: false
        value: root.window.pathDraft
        onEdited: (text) => { root.window.pathDraft = text }
        onAccepted: root.window._acceptPath()
        onEscaped: root.window._closePathEditor()
      }
      InputField {
        id: splitSearchField
        objectName: "fileManagerSplitSearchField"
        visible: (root.window.splitSearchOpen || root.window.splitSearchReveal > 0.001)
          && !(root.window.pathEditing && root.window.pathPane === "split")
        opacity: root.window.splitSearchReveal
        transform: Translate { x: 10 * (1 - root.window.splitSearchReveal) }
        anchors.fill: parent
        anchors.margins: 1
        anchors.rightMargin: 30
        placeholder: (root.window.splitQueryMode === "filter" ? "Filter in " : "Search in ")
          + (root.window.splitDir === "/" ? "this folder" : FilePickerModel.basename(root.window.splitDir))
        inputRole: root.window.splitQueryMode === "filter" ? "filter" : "search"
        fieldColor: Ui.solid("background_0")
        focusColor: "transparent"
        showBorder: false
        fontSize: Ui.fontS
        clearable: true
        value: root.window.splitSearchQuery
        onEdited: text => root.window._editQuery(text, true)
        onAccepted: root.window._runSearch("split")
        onBackspaceEmpty: root.window._closeSplitSearch(true)
        onEscaped: root.window._closeSplitSearch(true)
        forwardNavigation: true
        onNavigationRequested: (key, modifiers) => root.window._searchNavKey(key, modifiers, true)
        onCleared: {
          root.window.splitSearchQuery = ""
          root.window._runSearch("split")
        }
      }
      IconButton {
        id: splitPathSearchButton
        objectName: "fileManagerSplitPathSearchButton"
        anchors.right: parent.right
        anchors.rightMargin: 4
        anchors.verticalCenter: parent.verticalCenter
        slotSize: 24
        iconSize: 13
        flat: true
        name: root.window.splitSearchOpen && root.window.splitQueryMode === "filter"
          ? "filter" : "search"
        tipText: root.window.splitSearchOpen && root.window.splitQueryMode === "filter"
          ? "Close filter" : root.window.splitSearchOpen ? "Close search"
          : "Search this folder"
        onClicked: {
          root.window._focusPane("split")
          root.window._toggleSearch(root.window.splitSearchOpen && root.window.splitQueryMode === "filter"
            ? "filter" : "search")
        }
      }
    }
    }

    Row {
      id: controls

      anchors.right: parent.right
      // Every button carries its own trailing gap so a collapsing action
      // takes that gap with it instead of leaving a Row spacing hole.
      anchors.rightMargin: Ui.m - 3
      anchors.verticalCenter: parent.verticalCenter
      spacing: 0
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        objectName: "fileManagerTrashRestoreButton"
        present: root.window.trashOpen && root.window.selectedCount > 0
        iconName: "rotate-ccw"
        tip: "Restore selected items"
        onClicked: root.window._restoreSelection()
        onFocusRequested: root.window._focusView()
      }
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        objectName: "fileManagerTrashEmptyButton"
        present: root.window.trashOpen
        usable: root.window.trashHasItems
        iconName: "trash"
        tip: root.window.trashHasItems ? "Empty the Trash" : "The Trash is empty"
        danger: true
        onClicked: root.window._confirmEmptyTrash()
        onFocusRequested: root.window._focusView()
      }
      FileManagerToolbarSeparator { groupEmpty: !root.window.trashOpen }
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        objectName: "fileManagerSplitToggle"
        iconName: "split-mode"
        tip: root.window.splitOpen ? "Close split view" : "Split view"
        active: root.window.splitOpen
        usable: root.window.splitOpen || !root.window.trashOpen
        onClicked: root.window._toggleSplitView()
        onFocusRequested: root.window._focusView()
      }
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        objectName: "fileManagerViewModeButton"
        iconName: root.window._viewIcon(root.window.focusViewMode)
        tip: root.window.focusSearchActive ? "Close search to change the view"
          : "View: " + root.window._viewLabel(root.window.focusViewMode)
        usable: !root.window.focusSearchActive
        onClicked: root.window._cycleView(1)
        onAlternateClicked: root.window._cycleView(-1)
        onFocusRequested: root.window._focusView()
      }
      FileManagerToolbarSeparator {}
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        id: sortButton
        iconName: "sort"
        tip: "Sort: " + root.window._sortKeyLabel(root.window.focusSortKey)
        onClicked: root.window._openSortMenu()
        onFocusRequested: root.window._focusView()
      }
      FileManagerToolbarSeparator {}
      FileManagerToolbarButton {
        menuOpen: root.window.menuOpen
        objectName: "fileManagerSettingsButton"
        iconName: "settings-general"
        tip: "Settings"
        active: root.window.settingsOpen
        onClicked: root.window.settingsOpen ? root.window._closeSettings() : root.window._openSettings()
        onFocusRequested: root.window._focusView()
      }
    }
  }
}
