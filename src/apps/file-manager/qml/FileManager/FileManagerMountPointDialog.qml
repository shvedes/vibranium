pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0

FocusScope {
  id: dialog
  objectName: "fileManagerMountPointDialog"

  property bool opened: false
  property bool busy: false
  property bool cancelling: false
  property string error: ""
  property var device: ({})
  property string targetPath: ""
  property bool readOnly: false
  property bool executable: true
  property bool suid: false
  property bool deviceNodes: false
  property bool startup: false
  property bool allowUserMount: false
  property string options: ""
  property int _pickerId: 0
  readonly property bool supportsMaskOptions: ["vfat", "exfat", "ntfs", "ntfs3"].includes(device.fstype)
  readonly property string destination: targetPath.trim().replace(/\/+$/, "")
  // Top-level directories reserved by the Linux Filesystem Hierarchy Standard.
  // /mnt and /media are handled separately: their children are valid mount
  // points, but the roots themselves are not targets.
  readonly property var _reservedRoots: ["bin", "boot", "dev", "etc", "home", "lib",
    "lib32", "lib64", "libx32", "lost+found", "opt", "proc", "root", "run",
    "sbin", "snap", "srv", "sys", "tmp", "usr", "var"]
  readonly property bool validPath: dialog._validDestination(dialog.targetPath)
  readonly property var optionsCheck: dialog._validateOptions(dialog.options)
  readonly property bool optionsValid: optionsCheck.valid === true
  readonly property string deviceName: String(dialog.device.label ?? "").trim() !== ""
    ? String(dialog.device.label).trim()
    : String(dialog.device.device ?? "").trim()
  readonly property string filesystem: String(dialog.device.fstype ?? "").trim()
  readonly property string filesystemColorKey: dialog._filesystemColorKey(dialog.filesystem)
  readonly property string titleText: "Mount point of "
    + (dialog.deviceName !== "" ? dialog.deviceName : "disk")
    + (dialog.filesystem !== "" ? " · " + dialog.filesystem : "")
  readonly property string titleMarkup: "Mount point of "
    + dialog._escaped(dialog.deviceName !== "" ? dialog.deviceName : "disk")
    + (dialog.filesystem !== ""
      ? " · <font color=\"" + String(Ui.solid(dialog.filesystemColorKey)) + "\">"
        + dialog._escaped(dialog.filesystem) + "</font>"
      : "")
  readonly property string footerMessage: dialog.error

  signal submitted(var request)
  signal cancelRequested()
  signal closed()

  visible: dialog.opened || mountCard.reveal > 0.001
  focus: visible
  Keys.onEscapePressed: event => {
    event.accepted = true
    dialog.close()
  }

  function _validDestination(raw) {
    const path = String(raw ?? "").trim().replace(/\/+$/, "")
    if (path === "" || path.length > 1024 || path.charAt(0) !== "/")
      return false
    const parts = path.split("/").slice(1)
    if (parts.length === 0) return false
    for (const part of parts) {
      if (!/^[A-Za-z0-9._ -]+$/.test(part) || part !== part.trim()
          || part === "." || part === "..")
        return false
    }
    const root = parts[0]
    if (root === "mnt" || root === "media") return parts.length >= 2
    return !dialog._reservedRoots.includes(root)
  }

  function _filesystemColorKey(type) {
    const key = String(type ?? "").toLowerCase()
    if (key === "ext2" || key === "ext3" || key === "ext4") return "blue"
    if (key === "btrfs") return "green"
    if (key === "xfs") return "orange"
    if (key === "f2fs") return "purple"
    if (key === "ntfs" || key === "ntfs3") return "cyan"
    if (key === "vfat" || key === "exfat") return "yellow"
    if (key === "iso9660" || key === "udf") return "pink"
    return "foreground_1"
  }

  function _escaped(text) {
    return String(text ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;")
  }

  function _currentFolder() {
    const dest = dialog.destination
    if (dest.startsWith("/") && dest.length > 1) {
      const slash = dest.lastIndexOf("/")
      if (slash >= 0) return slash === 0 ? "/" : dest.slice(0, slash)
    }
    return "/mnt"
  }

  function _validateOptions(raw) {
    const text = String(raw ?? "").trim()
    if (text === "") return { valid: true, error: "" }
    if (text.length > 512)
      return { valid: false, error: "Mount options are too long." }
    const maskFs = dialog.supportsMaskOptions
    const reserved = ["ro", "rw", "exec", "noexec", "suid", "nosuid", "dev", "nodev",
      "auto", "noauto", "nofail", "fail", "defaults", "user", "users", "owner",
      "group", "nouser", "noowner", "nogrp", "bind", "rbind", "move", "remount",
      "loop", "offset", "sizelimit", "source", "target", "x-vibranium-managed"]
    const seen = {}
    let sawUmask = false
    let sawDmask = false
    let sawFmask = false
    for (const part of text.split(/[,;]/)) {
      const entry = part.trim()
      if (entry === "") return { valid: false, error: "Invalid mount options." }
      const eq = entry.indexOf("=")
      const key = eq >= 0 ? entry.slice(0, eq) : entry
      const value = eq >= 0 ? entry.slice(eq + 1) : ""
      if (!/^[A-Za-z0-9_][A-Za-z0-9_.-]*$/.test(key)
          || (eq >= 0 && !/^[A-Za-z0-9._:@+/-]+$/.test(value))
          || reserved.includes(key) || key.startsWith("x-systemd."))
        return { valid: false, error: "Unsupported or conflicting option: " + entry }
      if (key === "uid" || key === "gid" || key === "umask" || key === "dmask"
          || key === "fmask") {
        if (!maskFs)
          return { valid: false, error: "This filesystem does not support uid, gid or mask options." }
        let valid = false
        if (eq >= 0 && (key === "uid" || key === "gid"))
          valid = /^[0-9]{1,10}$/.test(value) && Number(value) < 4294967295
        else if (eq >= 0)
          valid = /^[0-7]{3,4}$/.test(value)
        if (!valid)
          return { valid: false, error: "Unsupported or conflicting option: " + entry }
        if (key === "umask") sawUmask = true
        if (key === "dmask") sawDmask = true
        if (key === "fmask") sawFmask = true
      }
      if (seen[key] === true)
        return { valid: false, error: "Unsupported or conflicting option: " + entry }
      seen[key] = true
    }
    if (sawUmask && (sawDmask || sawFmask))
      return { valid: false, error: "Use umask or explicit file and directory masks." }
    return { valid: true, error: "" }
  }

  function open(volume, saved) {
    dialog.device = volume
    const data = saved && saved.ok === true ? saved : {}
    const candidate = String(data.target ?? "")
    const fallback = dialog._validDestination(String(volume.path ?? ""))
      ? String(volume.path) : ""
    dialog.targetPath = candidate !== "" ? candidate : fallback
    dialog.readOnly = data.readOnly === true
    dialog.executable = data.executable !== false
    dialog.suid = data.suid === true
    dialog.deviceNodes = data.deviceNodes === true
    dialog.startup = data.startup === true
    dialog.allowUserMount = data.allowUserMount === true
    dialog.options = data.options !== undefined && data.options !== null
      ? String(data.options) : ""
    dialog.error = ""
    dialog.busy = false
    dialog.cancelling = false
    mountCard.resetScroll()
    dialog.opened = true
    Qt.callLater(() => { if (dialog.opened) pathField.grabFocus() })
  }

  function close(force) {
    if (!dialog.opened) return
    if (dialog.busy && !dialog.cancelling) {
      dialog.cancelling = true
      dialog.cancelRequested()
    }
    if (!dialog.busy || force === true) {
      dialog.opened = false
      const id = dialog._pickerId
      dialog._pickerId = 0
      if (id > 0) folderPicker.cancel(id)
      dialog.closed()
    }
  }

  function settle(message) {
    dialog.busy = false
    dialog.cancelling = false
    dialog.error = message
  }

  function submit() {
    if (dialog.busy || !dialog.validPath || !dialog.optionsValid) return
    dialog.error = ""
    dialog.busy = true
    dialog.submitted({
      operation: "save",
      device: String(dialog.device.device ?? ""),
      target: dialog.destination,
      readOnly: dialog.readOnly,
      executable: dialog.executable,
      suid: dialog.suid,
      deviceNodes: dialog.deviceNodes,
      startup: dialog.startup,
      allowUserMount: dialog.allowUserMount,
      options: dialog.options.trim()
    })
  }

  Chooser {
    id: folderPicker
    parentWindow: dialog.Window.window
    onFinished: (id, result) => {
      if (id !== dialog._pickerId) return
      dialog._pickerId = 0
      if (result?.response === 0 && result.paths?.length > 0)
        dialog.targetPath = String(result.paths[0])
      pathField.grabFocus()
    }
  }

  component Label: Text {
    width: parent ? parent.width : 0
    color: Ui.solid("foreground_0")
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
    wrapMode: Text.Wrap
    textFormat: Text.PlainText
  }

  // Checkbox row: the shared CheckBox paints the box and the whole row owns
  // the click, so the owner property stays the single source of truth for the
  // checked state (a self-toggling CheckBox would break the binding).
  component CheckRow: Rectangle {
    id: checkRow

    property alias label: title.text
    property alias checked: box.checked
    signal toggled(bool value)

    width: parent ? parent.width : 0
    height: 28
    radius: RoundingPolicy.radius
    color: "transparent"

    Accessible.role: Accessible.CheckBox
    Accessible.checked: checkRow.checked
    Accessible.onPressAction: checkRow.toggled(!checkRow.checked)

    MouseArea {
      anchors.fill: parent
      enabled: checkRow.enabled
      cursorShape: Qt.ArrowCursor
      onClicked: checkRow.toggled(!checkRow.checked)
    }

    CheckBox {
      id: box
      anchors.left: parent.left
      anchors.leftMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      size: 16
    }

    Label {
      id: title
      anchors.left: box.right
      anchors.leftMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      width: parent.width - x - Ui.s
      wrapMode: Text.NoWrap
      elide: Text.ElideRight
    }
  }

  component MountTitle: Text {
    objectName: "fileManagerMountPointTitle"
    width: parent ? parent.width : implicitWidth
    text: dialog.titleMarkup
    textFormat: Text.StyledText
    color: Ui.solid("foreground_0")
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontM
    font.bold: true
    wrapMode: Text.NoWrap
    elide: Text.ElideRight
  }

  // Measures the footer message so the shared card can reserve exactly the
  // rows the error text needs above the action buttons.
  Text {
    id: footerMeasure
    visible: false
    width: Math.max(120, mountCard.width - 2 * Ui.l)
    text: dialog.footerMessage
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
    wrapMode: Text.Wrap
    maximumLineCount: 6
    elide: Text.ElideRight
    textFormat: Text.PlainText
  }

  SettingsCard {
    id: mountCard
    anchors.fill: parent
    opened: dialog.opened
    titleText: dialog.titleText
    titleComponent: Component { MountTitle {} }
    scrimObjectName: "fileManagerMountPointScrim"
    cardObjectName: "fileManagerMountPointFrame"
    scrollObjectName: "fileManagerMountPointSettings"
    maxCardWidth: 510
    bodySpacing: Ui.m
    footerHeight: Math.max(30, 30 + (dialog.footerMessage !== ""
      ? Ui.s + footerMeasure.implicitHeight : 0))
    onCloseRequested: dialog.close()
    footerComponent: Component {
      Item {
        anchors.fill: parent

        ColumnLayout {
          anchors.fill: parent
          spacing: Ui.s

          Label {
            objectName: "fileManagerMountPointError"
            Layout.fillWidth: true
            visible: dialog.footerMessage !== ""
            color: dialog.error !== "" ? Ui.solid("red") : Ui.tint("foreground_1", 0.65)
            text: dialog.footerMessage
            maximumLineCount: 6
            elide: Text.ElideRight
          }

          RowLayout {
            Layout.fillWidth: true
            spacing: Ui.s

            Item { Layout.fillWidth: true }
            Button {
              objectName: "fileManagerMountPointCancel"
              height: 30
              label: "Cancel"
              variant: "outline"
              enabled: !dialog.cancelling
              tabStop: true
              onClicked: dialog.close()
            }
            Button {
              objectName: "fileManagerMountPointSave"
              height: 30
              label: "Save mount point"
              variant: "primary"
              enabled: dialog.validPath && dialog.optionsValid && !dialog.busy
              tabStop: true
              onClicked: dialog.submit()
            }
          }
        }
      }
    }

    Column {
      id: fields
      width: parent.width
      spacing: 0
      enabled: !dialog.busy

      Row {
        width: parent.width
        spacing: Ui.s

        InputField {
          id: pathField
          objectName: "fileManagerMountPointPath"
          width: parent.width - browseButton.width - parent.spacing
          height: 34
          placeholder: "/mnt/data"
          value: dialog.targetPath
          invalid: dialog.targetPath.trim() !== "" && !dialog.validPath
          onEdited: value => { dialog.targetPath = value }
          onAccepted: dialog.submit()
          onEscaped: dialog.close()
        }
        IconButton {
          id: browseButton
          objectName: "fileManagerMountPointBrowse"
          name: "file-folder"
          slotSize: 34
          iconSize: 17
          tipText: "Choose a folder"
          enabled: dialog._pickerId === 0
          onClicked: {
            dialog._pickerId = folderPicker.open({
              mode: "folder", title: "Choose mount directory",
              currentFolder: dialog._currentFolder()
            })
            if (dialog._pickerId === 0)
              dialog.error = "Close the other file picker before choosing a directory."
          }
        }
      }

      SettingsSection {
        objectName: "fileManagerMountPointSectionFilesystemHeader"
        labelObjectName: "fileManagerMountPointSectionFilesystem"
        ruleObjectName: "fileManagerMountPointSectionFilesystemRule"
        text: "FILESYSTEM OPTIONS"
      }

      Grid {
        id: optionChecks
        width: parent.width
        columns: 2
        columnSpacing: Ui.m
        rowSpacing: 0

        CheckRow {
          objectName: "fileManagerMountPointReadOnly"
          width: (optionChecks.width - optionChecks.columnSpacing) / 2
          label: "Read-only"
          checked: dialog.readOnly
          onToggled: value => { dialog.readOnly = value }
        }
        CheckRow {
          objectName: "fileManagerMountPointExecutable"
          width: (optionChecks.width - optionChecks.columnSpacing) / 2
          label: "Allow executing programs"
          checked: dialog.executable
          onToggled: value => { dialog.executable = value }
        }
        CheckRow {
          objectName: "fileManagerMountPointSuid"
          width: (optionChecks.width - optionChecks.columnSpacing) / 2
          label: "Allow setuid and setgid"
          checked: dialog.suid
          onToggled: value => { dialog.suid = value }
        }
        CheckRow {
          objectName: "fileManagerMountPointDeviceNodes"
          width: (optionChecks.width - optionChecks.columnSpacing) / 2
          label: "Allow device nodes"
          checked: dialog.deviceNodes
          onToggled: value => { dialog.deviceNodes = value }
        }
        CheckRow {
          objectName: "fileManagerMountPointAllowUserMount"
          width: (optionChecks.width - optionChecks.columnSpacing) / 2
          label: "Allow normal users to mount"
          checked: dialog.allowUserMount
          onToggled: value => { dialog.allowUserMount = value }
        }
        CheckRow {
          objectName: "fileManagerMountPointStartupRow"
          width: (optionChecks.width - optionChecks.columnSpacing) / 2
          label: "Mount at startup"
          checked: dialog.startup
          onToggled: value => { dialog.startup = value }
        }
      }

      Item {
        width: 1
        height: Ui.s
      }
      InputField {
        objectName: "fileManagerMountPointOptions"
        width: parent.width
        height: 34
        placeholder: "Mount options"
        value: dialog.options
        invalid: !dialog.optionsValid
        onEdited: value => { dialog.options = value }
        onAccepted: dialog.submit()
        onEscaped: dialog.close()
      }
    }
  }
}
