pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0

// The application chooser behind "Open with...". The picker owns its target
// and its filtered rows, so navigating or re-selecting in the file manager
// while it is up cannot change what will be launched. The host owns backend
// access: opening asks for the inventory with a generation, and a reply for a
// retired generation is ignored.
//
// Rows live in one ListModel whose membership is synced incrementally by
// desktop id, sectioned into the applications the target can already open and
// the rest. Typing therefore moves, inserts and removes rows instead of
// resetting the model, so the delegates (and their decoded icons) survive a
// keystroke and a metadata refresh.
FocusScope {
  id: picker

  objectName: "fileManagerOpenWithPicker"

  // Paths and the human-readable target captured at open. Never derived from
  // the listing's live selection.
  property var targetPaths: []
  property string targetLabel: ""

  property bool opened: false
  property real reveal: 0
  property string query: ""
  // Installed applications as the host last published them:
  // [{ id, name, icon, default }].
  property var apps: []
  // Desktop ids the target's MIME types already open with, in association
  // order. Snapshot at open; the host refreshes it if the first answer was
  // still in flight.
  property var recommended: []
  property bool loading: false
  property string loadError: ""
  // The row under the keyboard cursor. -1 when nothing matches.
  property int currentIndex: -1
  // True once a click selected the current row. A click on an auto-selected
  // first row therefore selects instead of launching; only a second click on
  // the row the user selected confirms.
  property bool _clickSelected: false

  // Bumped for every open. A setApps reply for any other generation belongs
  // to a retired open and is dropped.
  property int _generation: 0
  property var _shownApps: []
  // The focus bar is the only selection cursor. It reads the application
  // ordinal through the model, so headings never take it and a re-filter
  // keeps the bar on the same application. _rowRevision makes the projection
  // re-evaluate when a same-count filter reorders the rows.
  property int _rowRevision: 0
  property bool _focusMotionReady: false

  readonly property int rowCount: picker._appCount
  readonly property bool hasQuery: picker.query.trim() !== ""
  readonly property bool empty: picker._appCount === 0
  // Applications in the model. Headings are ordinary rows too, but they are
  // not applications and never take the cursor.
  property int _appCount: 0
  // The desktop id under the cursor, for the status bar. Read from the model
  // rather than copied, so a filtered or reordered row cannot go stale.
  readonly property string currentAppId: {
    const ordinal = picker.currentIndex
    if (ordinal < 0) return ""
    for (let i = 0; i < appModel.count; i++) {
      const row = appModel.get(i)
      if (row.header !== true && row.appIndex === ordinal) return String(row.appId)
    }
    return ""
  }
  readonly property int currentRowIndex: {
    const revision = picker._rowRevision
    const ordinal = picker.currentIndex
    if (ordinal < 0 || revision < 0) return -1
    for (let i = 0; i < appModel.count; i++) {
      const row = appModel.get(i)
      if (row.header !== true && Number(row.appIndex) === ordinal) return i
    }
    return -1
  }
  // The scrollbar's own column: its width plus one spacing unit. Reserved
  // even while the thumb is faded out, so row widths never change with
  // scrollability.
  readonly property real scrollGutter: listScroll.width + Ui.s
  // Row icons rasterize at the window's scale factor so a scale switch does
  // not stretch a stale bitmap.
  readonly property real _dpr: {
    const dpr = Window.window ? Window.window.devicePixelRatio : 0
    return typeof dpr === "number" && isFinite(dpr) && dpr > 0 ? dpr : 1
  }

  // A new generation per open: the host answers this generation only.
  signal inventoryRequested(int generation)
  signal launchRequested(var paths, string appId, string appName)
  signal closed()

  visible: picker.opened || picker.reveal > 0.001
  // The scope holds the keyboard while the card is up, so Escape lands here
  // even when the field does not own focus.
  focus: picker.visible

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  function open(spec) {
    const paths = Array.isArray(spec?.paths) ? spec.paths.slice() : []
    if (paths.length === 0) return false
    picker.targetPaths = paths
    picker.targetLabel = String(spec?.label ?? "")
    picker.recommended = Array.isArray(spec?.recommended) ? spec.recommended.slice() : []
    picker.query = ""
    picker.currentIndex = -1
    picker._clickSelected = false
    picker._focusMotionReady = false
    picker.loadError = ""
    picker.loading = picker.apps.length === 0
    picker.opened = true
    picker.reveal = 1
    picker._generation += 1
    picker.inventoryRequested(picker._generation)
    // The list owns the keyboard on open. The search field takes it only when
    // the first character is typed, so Escape and the arrows work immediately.
    Qt.callLater(picker.grabListFocus)
    return true
  }

  function close() {
    if (!picker.opened) return
    picker.opened = false
    picker.reveal = 0
    picker.closed()
  }

  // A fresh inventory from the host. Rows are reconciled by desktop id, so a
  // refresh that only renames an application or arrives while a query is
  // typed leaves every surviving delegate in place.
  function setApps(generation, apps) {
    if (generation !== picker._generation) return
    const list = Array.isArray(apps) ? apps : []
    picker.loading = false
    picker.loadError = ""
    picker.apps = list
    picker._filter()
  }

  function setError(generation, message) {
    if (generation !== picker._generation) return
    picker.loading = false
    picker.loadError = String(message ?? "")
    picker._filter()
  }

  // The host resolved the association list after the card was already open.
  // Re-sectioning keeps the current row by id, so an early click does not jump.
  function setRecommended(ids) {
    picker.recommended = Array.isArray(ids) ? ids.slice() : []
    picker._filter()
  }

  function focusField() {
    if (!picker.opened) return
    searchField.grabFocus()
    searchField.input.selectAll()
  }

  function grabListFocus() {
    if (!picker.opened) return
    picker.forceActiveFocus()
    // The opening seat is already on the first application. Motion starts
    // with the first user move from there, never on open.
    picker._focusMotionReady = true
  }

  // Type-to-search: the first printable character is applied through the
  // field's own pipeline before the field takes the caret, so the character
  // that summoned the field is not lost to the focus change. Modifier
  // shortcuts and control keys never reach this path.
  function _typeAhead(text) {
    const value = String(text ?? "")
    if (!picker.opened || value.length !== 1) return false
    const code = value.charCodeAt(0)
    if (code < 32 || code === 127) return false
    searchField.type(searchField.text + value)
    searchField.grabFocus()
    if (searchField.input)
      searchField.input.cursorPosition = searchField.input.text.length
    return true
  }

  function _matches(app, needle) {
    if (needle === "") return true
    return String(app.name ?? "").toLowerCase().indexOf(needle) >= 0
      || String(app.id ?? "").toLowerCase().indexOf(needle) >= 0
  }

  // Reconcile the visible rows against the filtered set. Surviving ids are
  // moved rather than re-inserted; only rows that actually disappear leave the
  // model and only new matches are inserted. The recommended applications come
  // first in association order, the rest follow in inventory order.
  // The id under the cursor before a filter. The cursor is an application
  // ordinal (headings never take it), so resolve it through the model.
  function _selectedAppId() {
    const ordinal = picker.currentIndex
    if (ordinal < 0) return ""
    for (let i = 0; i < appModel.count; i++) {
      const row = appModel.get(i)
      if (row.header !== true && row.appIndex === ordinal) return String(row.appId)
    }
    return ""
  }

  function _filter() {
    const needle = picker.query.trim().toLowerCase()
    const source = Array.isArray(picker.apps) ? picker.apps : []
    const recommended = Object.create(null)
    if (Array.isArray(picker.recommended)) {
      for (const id of picker.recommended) {
        const key = String(id ?? "")
        if (key !== "") recommended[key] = true
      }
    }
    // The recommended group keeps the association order the menu shows (the
    // default application first); only the remaining group follows inventory
    // order. An application recommended for this target never reappears below,
    // even when the query filters it out of the first group.
    const byId = Object.create(null)
    for (let i = 0; i < source.length; i++) {
      const id = String(source[i]?.id ?? "")
      if (id !== "") byId[id] = source[i]
    }
    const recRows = []
    const restRows = []
    const placed = Object.create(null)
    if (Array.isArray(picker.recommended)) {
      for (const value of picker.recommended) {
        const id = String(value ?? "")
        if (id === "" || placed[id] === true) continue
        placed[id] = true
        const app = byId[id]
        if (!app || !picker._matches(app, needle)) continue
        recRows.push({ appId: id, name: String(app.name ?? id),
          icon: String(app.icon ?? "") })
      }
    }
    for (let i = 0; i < source.length; i++) {
      const app = source[i]
      const id = String(app?.id ?? "")
      if (id === "" || placed[id] === true || !picker._matches(app, needle)) continue
      restRows.push({ appId: id, name: String(app.name ?? id),
        icon: String(app.icon ?? "") })
    }

    // Headings are ordinary rows in the same model, at the same height as an
    // application. Qt's section delegates keep their own estimate of the
    // content height, separate from the item rows, and that estimate moves as
    // sections are realized. The moving height re-clamps contentY and
    // interrupts motion near the list ends. Uniform ordinary rows keep
    // contentHeight exact from the first frame.
    const rows = []
    let ordinal = 0
    const header = label => ({ appId: "__header:" + label, header: true,
      name: label, icon: "", group: label, appIndex: -1 })
    const appRow = (row, group) => {
      row.header = false
      row.group = group
      row.appIndex = ordinal
      ordinal += 1
      rows.push(row)
    }
    if (recRows.length > 0) {
      rows.push(header("Recommended"))
      for (const row of recRows) appRow(row, "Recommended")
    }
    if (restRows.length > 0) {
      rows.push(header("All applications"))
      for (const row of restRows) appRow(row, "All applications")
    }
    picker._appCount = ordinal

    // Keep the cursor on the same application across a filter: it moves with
    // the row, and an application that no longer matches leaves the cursor on
    // the first result.
    const currentId = picker._selectedAppId()

    const wanted = Object.create(null)
    for (let i = 0; i < rows.length; i++) wanted[rows[i].appId] = true
    for (let i = appModel.count - 1; i >= 0; i--) {
      if (wanted[String(appModel.get(i).appId)] !== true) appModel.remove(i)
    }
    const fields = ["name", "icon", "group", "header", "appIndex"]
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i]
      let at = -1
      for (let j = i; j < appModel.count; j++) {
        if (appModel.get(j).appId === row.appId) { at = j; break }
      }
      if (at < 0) {
        appModel.insert(i, row)
        continue
      }
      if (at !== i) appModel.move(at, i, 1)
      const live = appModel.get(i)
      for (let f = 0; f < fields.length; f++) {
        if (live[fields[f]] !== row[fields[f]])
          appModel.setProperty(i, fields[f], row[fields[f]])
      }
    }

    picker._rowRevision += 1
    if (picker._appCount === 0) {
      picker.currentIndex = -1
      picker._clickSelected = false
      return
    }
    let kept = -1
    if (currentId !== "") {
      for (let i = 0; i < appModel.count; i++) {
        const row = appModel.get(i)
        if (row.header !== true && String(row.appId) === currentId) {
          kept = row.appIndex
          break
        }
      }
    }
    if (kept >= 0) {
      picker.currentIndex = kept
    } else {
      picker.currentIndex = 0
      list.positionViewAtBeginning()
    }
    picker._clickSelected = false
  }

  function _move(delta, wrap) {
    if (picker._appCount === 0) return
    let next = picker.currentIndex + delta
    next = wrap
      ? ((next % picker._appCount) + picker._appCount) % picker._appCount
      : Math.max(0, Math.min(picker._appCount - 1, next))
    if (next === picker.currentIndex) return
    picker.currentIndex = next
    for (let i = 0; i < appModel.count; i++) {
      const row = appModel.get(i)
      if (row.header !== true && row.appIndex === next) {
        list.positionViewAtIndex(i, ListView.Contain)
        break
      }
    }
  }

  // One click selects, a second click on the same row confirms. Selection
  // alone never launches, and keyboard Enter keeps working unchanged.
  function _click(index) {
    if (index < 0 || index >= appModel.count) return
    const row = appModel.get(index)
    if (row.header === true) return
    const ordinal = row.appIndex
    if (picker.currentIndex === ordinal && picker._clickSelected) {
      picker._confirm()
      return
    }
    picker.currentIndex = ordinal
    picker._clickSelected = true
  }

  function _confirm() {
    if (picker._appCount === 0 || picker.currentIndex < 0
        || picker.currentIndex >= picker._appCount) return
    let row = null
    for (let i = 0; i < appModel.count; i++) {
      const candidate = appModel.get(i)
      if (candidate.header !== true && candidate.appIndex === picker.currentIndex) {
        row = candidate
        break
      }
    }
    if (row === null) return
    const paths = picker.targetPaths.slice()
    // Close first: the launch reply belongs to the window, which reports a
    // failure as a notice over the listing.
    picker.close()
    picker.launchRequested(paths, String(row.appId), String(row.name))
  }

  function _keyPressed(event) {
    const text = String(event.text ?? "")
    const shortcuts = event.modifiers
      & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)
    if (shortcuts === 0 && text.length === 1
        && text.charCodeAt(0) >= 32 && text.charCodeAt(0) !== 127) {
      event.accepted = true
      picker._typeAhead(text)
      return
    }
    if (event.key === Qt.Key_Escape) {
      event.accepted = true
      picker.close()
    } else if (event.key === Qt.Key_Tab
        && (event.modifiers & Qt.ShiftModifier) === 0) {
      event.accepted = true
      picker._move(1, true)
    } else if (event.key === Qt.Key_Backtab
        || (event.key === Qt.Key_Tab
          && (event.modifiers & Qt.ShiftModifier) !== 0)) {
      event.accepted = true
      picker._move(-1, true)
    } else if (event.key === Qt.Key_Down) {
      event.accepted = true
      picker._move(1)
    } else if (event.key === Qt.Key_Up) {
      event.accepted = true
      picker._move(-1)
    } else if (event.key === Qt.Key_PageDown) {
      event.accepted = true
      picker._move(6)
    } else if (event.key === Qt.Key_PageUp) {
      event.accepted = true
      picker._move(-6)
    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      event.accepted = true
      picker._confirm()
    }
  }

  Keys.onPressed: event => picker._keyPressed(event)

  ListModel { id: appModel }

  Rectangle {
    anchors.fill: parent
    opacity: picker.reveal
    color: "#7A000000"

    MouseArea {
      anchors.fill: parent
      enabled: picker.opened
      acceptedButtons: Qt.AllButtons
      onClicked: picker.close()
      onWheel: wheel => { wheel.accepted = true }
    }
  }

  Rectangle {
    id: card

    objectName: "fileManagerOpenWithCard"
    opacity: picker.reveal
    scale: 0.97 + 0.03 * picker.reveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - picker.reveal) }
    anchors.centerIn: parent
    width: Math.min(520, parent.width - 32)
    height: Math.min(560, parent.height - 64)
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onClicked: picker.focusField()
      onWheel: wheel => { wheel.accepted = true }
    }

    // The target is part of the title, and it is the only accented word. Three
    // texts in a row let a long filename elide in the middle while "Open" and
    // "with…" keep their shape.
    Row {
      id: titleRow

      objectName: "fileManagerOpenWithTitleRow"
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.leftMargin: Ui.l
      anchors.rightMargin: Ui.l
      anchors.topMargin: Ui.l
      spacing: 0

      Text {
        id: titleLead

        objectName: "fileManagerOpenWithTitle"
        text: "Open "
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        textFormat: Text.PlainText
      }

      Text {
        id: titleTarget

        objectName: "fileManagerOpenWithTarget"
        text: picker.targetLabel
        color: Ui.solid("accent")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        elide: Text.ElideMiddle
        textFormat: Text.PlainText
        width: Math.min(implicitWidth,
          Math.max(0, titleRow.width - titleLead.width - titleTail.width))
      }

      Text {
        id: titleTail

        objectName: "fileManagerOpenWithSuffix"
        text: " with…"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        textFormat: Text.PlainText
      }
    }

    InputField {
      id: searchField

      objectName: "fileManagerOpenWithSearch"
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: titleRow.bottom
      // The list's own horizontal geometry: the same side inset and the same
      // reserved scrollbar column. The field and every application row share
      // one set of boundaries instead of two independent calculations.
      anchors.leftMargin: Ui.s
      anchors.rightMargin: Ui.s + picker.scrollGutter
      // The dialog's title-to-field gap, not the tighter in-field spacing.
      anchors.topMargin: Ui.m
      height: 34
      placeholder: "Search applications"
      leadingIcon: "search"
      fieldColor: Ui.solid("background_0")
      forwardNavigation: true
      value: picker.query
      onEdited: text => {
        picker.query = text
        picker._filter()
      }
      onAccepted: picker._confirm()
      onEscaped: picker.close()
      onNavigationRequested: (key, modifiers) => {
        if (key === Qt.Key_Tab) picker._move(1, true)
        else if (key === Qt.Key_Backtab) picker._move(-1, true)
        else if (key === Qt.Key_Down) picker._move(1)
        else if (key === Qt.Key_Up) picker._move(-1)
      }
    }

    Item {
      id: listRegion

      objectName: "fileManagerOpenWithListRegion"
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: searchField.bottom
      anchors.bottom: statusBar.top
      anchors.leftMargin: Ui.s
      anchors.rightMargin: Ui.s
      anchors.topMargin: Ui.s
      clip: true

      ListView {
        id: list

        objectName: "fileManagerOpenWithList"
        anchors.fill: parent
        // The scrollbar gets its own reserved column; the list width is the
        // same whether or not the thumb is showing.
        anchors.rightMargin: picker.scrollGutter
        model: appModel
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        // The keyboard cursor is the picker's action state; the view owns no
        // second cursor and never repositions itself. The single focus bar
        // glides to the selected row, the same contract the shared List uses
        // for MenuLib.
        highlightFollowsCurrentItem: false
        highlight: Rectangle {
          objectName: "fileManagerOpenWithFocus"
          x: 1
          y: picker.currentRowIndex * 40 + 1
          width: Math.max(0, list.width - 2)
          height: 38
          radius: RoundingPolicy.radius
          color: Ui.tint("foreground_0", 0.07)
          border.width: 1
          border.color: Ui.solid("background_3")
          visible: picker.currentIndex >= 0 && picker.currentRowIndex >= 0

          Behavior on y {
            enabled: MotionPolicy.enabled && picker._focusMotionReady
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
        }

        delegate: Item {
          id: rowItem

          required property var modelData
          required property int index

                    readonly property bool isHeader: rowItem.modelData.header === true
          // The heading label, read by the host probes off this name.
          readonly property string section: rowItem.isHeader
            ? String(rowItem.modelData.group ?? "") : ""

          objectName: rowItem.isHeader
            ? "fileManagerOpenWithSection" : "fileManagerOpenWithRow"
          width: list.width
          // One row height for headings and applications alike. A uniform row
          // set keeps contentHeight exact, so motion never fights a moving
          // estimate of mixed delegate sizes.
          height: 40

          readonly property string iconUrl: {
            const name = String(rowItem.modelData.icon ?? "")
            return name !== "" ? AppIcons.url(name, "package-open") : Icons.url("package-open")
          }
          readonly property bool current: !rowItem.isHeader
            && picker.currentIndex === rowItem.modelData.appIndex

          Item {
            anchors.fill: parent
            anchors.leftMargin: Ui.m
            visible: rowItem.isHeader

            // The settings heading is the only heading pattern: same label,
            // rule and spacing, not a second visual implementation.
            SettingsSection {
              objectName: "fileManagerSettingsSectionHeader"
              labelObjectName: "fileManagerSettingsSectionTitle"
              ruleObjectName: "fileManagerSettingsSectionRule"
              width: parent.width
              anchors.verticalCenter: parent.verticalCenter
              text: rowItem.section
            }
          }

          Item {
            anchors.fill: parent
            visible: !rowItem.isHeader

            Rectangle {
              anchors.fill: parent
              anchors.margins: 1
              radius: RoundingPolicy.radius
              color: Ui.tint("foreground_0", 0.07)
              border.width: 1
              border.color: Ui.solid("background_3")
              // The sliding focus bar owns the current row's fill. This
              // local rectangle is hover only, so moving the cursor never
              // paints a second, independently animated highlight.
              visible: rowMouse.containsMouse && !rowItem.current
              opacity: visible ? 1 : 0
            }

            Image {
              id: rowIcon

              anchors.left: parent.left
              anchors.leftMargin: Ui.m
              anchors.verticalCenter: parent.verticalCenter
              width: 20
              height: 20
              source: rowItem.iconUrl
              fillMode: Image.PreserveAspectFit
              sourceSize: Qt.size(Math.ceil(20 * picker._dpr), Math.ceil(20 * picker._dpr))
              asynchronous: true
              retainWhileLoading: true
              smooth: true
            }

            Text {
              anchors.left: rowIcon.right
              anchors.right: parent.right
              anchors.leftMargin: 10
              anchors.rightMargin: Ui.m
              anchors.verticalCenter: parent.verticalCenter
              text: String(rowItem.modelData.name ?? "")
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontM
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }

            MouseArea {
              id: rowMouse

              anchors.fill: parent
              hoverEnabled: true
              onClicked: picker._click(rowItem.index)
            }
          }
        }
      }

      // The bar sits in the column the list reserves for it, never over a row.
      ScrollBar {
        id: listScroll

        objectName: "fileManagerOpenWithScroll"
        flickable: list
        anchors.right: parent.right
        anchors.rightMargin: 1
        anchors.top: list.top
        anchors.topMargin: Ui.s
        anchors.bottom: list.bottom
        anchors.bottomMargin: Ui.s
      }

      Text {
        id: stateText

        objectName: "fileManagerOpenWithState"
        anchors.fill: parent
        horizontalAlignment: Text.AlignHCenter
        verticalAlignment: Text.AlignVCenter
        visible: picker.empty || picker.loading || picker.loadError !== ""
        text: {
          if (picker.loadError !== "") return picker.loadError
          if (picker.loading) return "Loading applications…"
          if (picker.apps.length === 0) return "No applications are available"
          return picker.hasQuery ? "No applications match this search" : "No applications are available"
        }
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        wrapMode: Text.WordWrap
        textFormat: Text.PlainText
      }
    }

    Item {
      id: statusBar

      objectName: "fileManagerOpenWithStatus"
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 26

      Divider {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        color: Ui.tint("foreground_1", 0.10)
      }

      Text {
        id: statusInfo

        objectName: "fileManagerOpenWithStatusInfo"
        anchors.left: parent.left
        anchors.leftMargin: Ui.m
        anchors.right: statusCount.left
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        // A status readout, not a hint: the selected desktop id.
        text: picker.currentAppId !== "" ? picker.currentAppId : "No application selected"
        color: Ui.tint("foreground_1", 0.42)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }

      Text {
        id: statusCount

        objectName: "fileManagerOpenWithStatusCount"
        anchors.right: parent.right
        anchors.rightMargin: Ui.m
        anchors.verticalCenter: parent.verticalCenter
        text: picker.rowCount + (picker.rowCount === 1 ? " application" : " applications")
        color: Ui.tint("foreground_1", 0.32)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        textFormat: Text.PlainText
      }
    }
  }

  Component.onCompleted: picker._filter()
}
