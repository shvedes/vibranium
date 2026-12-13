// Probe: the File Manager NETWORKS sidebar and saved-drive dialog. The probe
// uses an offscreen window and injects the backend inventory, so it never opens
// a real mount or asks for a password.
import QtQuick
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 1180
  height: 760

  property var fm: null
  property int ticks: 0
  property bool checkedEmptyPlaceholder: false

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function findNamed(node, name) {
    if (!node) return null
    if (node.objectName === name) return node
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = findNamed(kids[i], name)
      if (hit) return hit
    }
    return null
  }

  function findAllNamed(node, name, out) {
    const found = out || []
    if (!node) return found
    if (node.objectName === name) found.push(node)
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) findAllNamed(kids[i], name, found)
    return found
  }

  function fail(where, error) {
    probe.kv("probe.error", where + ": " + (error && error.message ? error.message : error))
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    try {
      probe.fm = fmComp.createObject(probe, {})
      FileManagerApp.setPref("sidebarOpen", true)
      FileManagerApp.setPref("networks", [{
        id: "work",
        label: "Work",
        uri: "sftp://alice@example.test/work",
        username: "alice"
      }])
      probe.fm.networkAvailable = true
      probe.fm.networkLoaded = true
      probe.fm.networkSchemes = ["ftp", "mtp", "sftp", "ssh", "smb"]
      probe.fm.networkConnected = [{
        label: "Alice on example",
        uri: "sftp://alice@example.test/work",
        scheme: "sftp",
        username: "alice",
        mounted: true
      }, {
        label: "SMB share",
        uri: "smb://server/share",
        scheme: "smb",
        username: "",
        mounted: true
      }]
      probe.fm.dir = "sftp://alice@example.test/work"
      probe.fm.window.visible = true
    } catch (e) {
      probe.fail("construct", e)
      console.log("##DONE##")
      return
    }
    tickTimer.start()
  }

  Timer {
    id: tickTimer
    interval: 60
    repeat: true
    running: false
    onTriggered: {
      probe.ticks++
      try {
        const fm = probe.fm
        const content = fm.window?.contentItem
        if (probe.ticks === 1) {
          const section = probe.findNamed(content, "fileManagerNetworks")
          const header = probe.findNamed(content, "fileManagerNetworksHeader")
          const rows = probe.findAllNamed(content, "fileManagerNetworkRow")
          probe.kv("networkSection", section !== null && header !== null)
          probe.kv("networkRowCount", rows.length)
          probe.kv("networkRowIcons", rows.length === 2
            && rows.every(row => row.iconName === "link"))
          probe.kv("networkRowTooltipsAbove", rows.length === 2
            && rows.every(row => row.tipSide === "top"))
          probe.kv("networkRowsMergeLiveAndPinned", fm.networkRows.length === 2
            && fm.networkRows[0].label === "Work"
            && fm.networkRows[0].pinned === true
            && fm.networkRows[0].mounted === true
            && fm.networkRows[1].pinned === false)
          probe.kv("networkSchemeList", fm.networkSchemes.join(",")
            === "ftp,mtp,sftp,ssh,smb")
          const phoneUri = "mtp://[usb:001,042]/"
          fm.networkDiscovered = [{ uri: phoneUri, label: "Fixture Android", mounted: false }]
          const phone = fm.networkRows.find(row => row.uri === phoneUri)
          fm._openNetworkMenu(phone, { x: 40, y: 120 })
          probe.kv("phoneAdvertisedUnmounted", phone?.mounted === false
            && fm._menuEntries[0]?.label === "Connect")
          fm._closeMenus()
          fm.networkDiscovered = []
          const remoteFolder = { path: "ftp://server/folder", isDir: true, uid: 0,
            readable: false, executable: false }
          probe.kv("networkFolderPermissionIsServerOwned",
            !fm._restrictedFolder(remoteFolder, false) && !fm._restrictedFolder(remoteFolder, true))

          const pathIcon = probe.findNamed(content, "fileManagerPathNetworkIcon")
          probe.kv("pathUsesNetworkIcon", pathIcon !== null && pathIcon.visible
            && pathIcon.name === "file-network")
          // The backend classifies an MTP/AFC row as a smartphone; both the
          // sidebar glyph helper and the path bar read that one field.
          const priorDir = fm.dir
          const priorConnected = fm.networkConnected
          const smartphoneUri = "mtp://[usb:001,042]/"
          fm.networkConnected = priorConnected.concat([{
            label: "Fixture Phone", uri: smartphoneUri, scheme: "mtp",
            smartphone: true, icon: "smartphone", mounted: true
          }])
          fm.dir = smartphoneUri
          const phoneRow = fm._deviceRowForLocation(smartphoneUri)
          probe.kv("smartphoneUsesPhoneGlyph", phoneRow?.smartphone === true
            && fm._networkRowIcon(phoneRow) === "smartphone"
            && fm._remotePathIcon(smartphoneUri) === "smartphone"
            && pathIcon.name === "smartphone")
          probe.kv("cameraAndShareKeepTheirOwnGlyphs",
            fm._networkRowIcon({ icon: "camera" }) === "camera"
            && fm._networkRowIcon({ icon: "file-network" }) === "link")
          fm.networkConnected = priorConnected
          fm.dir = priorDir

          // The section heading itself is the add action: hovering fades the
          // caps label into a regular accent title, with no context menu.
          const capsTitle = probe.findNamed(content, "fileManagerNetworksLabel")
          const addTitle = probe.findNamed(content, "fileManagerNetworksAction")
          const addHover = probe.findNamed(content, "fileManagerNetworksAdd")
          probe.kv("networkHeaderDynamicTitle", capsTitle !== null
            && capsTitle.text === "NETWORKS"
            && addTitle !== null && addTitle.text === "Add network drive"
            && addTitle.font.bold === false && addTitle.font.letterSpacing === 0
            && Qt.colorEqual(addTitle.color, Ui.solid("accent")))
          probe.kv("networkHeaderHoverAction", addHover !== null
            && addHover.hoverEnabled === true
            && addHover.acceptedButtons === Qt.LeftButton
            && typeof fm._openNetworkHeaderMenu === "undefined")
          probe.kv("networkHeaderUndimmedAction", header.opacity === 1
            && capsTitle !== null && Math.abs(capsTitle.opacity - 0.6) < 0.01)
          fm._openNetworkAdd()
          probe.kv("networkHeaderOpensAdd", fm.networkDialogOpen === true
            && fm.networkDialogMode === "add")
          fm._closeNetworkDialog()

          // Every network row edits, whether the drive is saved, live or both.
          // Connected rows can disconnect; Properties is always available and
          // the saved-row action is the short Unpin.
          fm._openNetworkMenu(fm.networkRows[0], { x: 8, y: 8 })
          probe.kv("networkMenuEditsSaved", fm._menuEntries.some(entry =>
            entry.label === "Edit" && entry.payload === "networkEdit")
            && fm._menuEntries.some(entry => entry.label === "Unpin"
              && entry.payload === "networkUnpin"))
          probe.kv("networkMenuEditsConnected", fm._menuEntries.some(entry =>
            entry.label === "Disconnect" && entry.payload === "networkDisconnect")
            && fm._menuEntries.some(entry => entry.label === "Properties"
              && entry.payload === "networkProperties"))
          probe.kv("networkMenuDisconnectIcon", fm._menuEntries.some(entry =>
            entry.payload === "networkDisconnect" && entry.icon === "link-off"))
          fm._closeMenus()
          fm._openNetworkMenu(fm.networkRows[1], { x: 8, y: 8 })
          probe.kv("networkMenuActionsConnected", fm._menuEntries.some(entry =>
            entry.label === "Disconnect" && entry.payload === "networkDisconnect")
            && fm._menuEntries.some(entry => entry.label === "Pin to sidebar"
              && entry.payload === "networkPin"))
          fm._closeMenus()
          fm._openNetworkMenu({ label: "Saved", uri: "sftp://example.test/old",
            scheme: "sftp", pinned: true, mounted: false }, { x: 8, y: 8 })
          probe.kv("networkMenuHidesDisconnectWhenOffline",
            !fm._menuEntries.some(entry => entry.payload === "networkDisconnect"))
          fm._closeMenus()

          // Properties is a read-back card, and a password embedded in the
          // address is never echoed into it.
          fm._showNetworkProperties(fm.networkRows[0])
          const propertyLabels = (fm.prompt.lines ?? []).map(line => line.label)
          probe.kv("networkPropertiesPopup", fm.promptOpen === true
            && fm.prompt.kind === "networkProperties"
            && fm.prompt.title === "Properties" && fm.prompt.accept === "Close"
            && propertyLabels.indexOf("Address") >= 0
            && propertyLabels.indexOf("Protocol") >= 0
            && propertyLabels.indexOf("Host") >= 0
            && propertyLabels.indexOf("Username") >= 0
            && propertyLabels.indexOf("Status") >= 0)
          fm._closePrompt()
          fm._showNetworkProperties({ label: "Secret",
            uri: "sftp://alice:hunter2@example.test/work", scheme: "sftp",
            username: "alice", mounted: true, pinned: true })
          const addressLine = (fm.prompt.lines ?? []).find(line =>
            line.label === "Address")
          probe.kv("networkPropertiesRedactsPassword", addressLine !== undefined
            && String(addressLine.value).indexOf("hunter2") < 0
            && String(addressLine.value).indexOf("alice@example.test") >= 0)
          fm._closePrompt()

          const statusDirIcon = probe.findNamed(content,
            "fileManagerStatusDirIcon")
          probe.kv("networkStatusLinkIcon", statusDirIcon !== null
            && statusDirIcon.name === "link")

          // A click on one member of a multi-selection collapses to it.
          fm.dir = "/tmp/network-selection"
          probe.kv("networkStatusLinkOnlyHere", statusDirIcon !== null
            && statusDirIcon.name === "file-folder")
          fm.baseEntries = [
            { name: "a.txt", path: "/tmp/network-selection/a.txt", isDir: false,
              size: 1, modified: 1, hidden: false, kind: "text" },
            { name: "b.txt", path: "/tmp/network-selection/b.txt", isDir: false,
              size: 1, modified: 1, hidden: false, kind: "text" },
            { name: "c.txt", path: "/tmp/network-selection/c.txt", isDir: false,
              size: 1, modified: 1, hidden: false, kind: "text" }
          ]
          fm._rebuild()
          fm.selectedPaths = fm.rows.map(row => row.path)
          probe.kv("selectionStartedAsGroup", fm.selectedPaths.length === 3)
          fm._collapseSelectionTo(1)
          probe.kv("selectionCollapsedToOne", fm.selectedPaths.length === 1
            && fm.selectedPaths[0] === fm.rows[1].path
            && fm.selectedPath === fm.rows[1].path)

          // The add dialog carries every credential field and never binds a
          // saved password into the prefs object.
          fm._openNetworkDialog("add", null, "main")
          const dialog = probe.findNamed(content, "fileManagerNetworkDialog")
          const address = probe.findNamed(content, "fileManagerNetworkAddress")
          const name = probe.findNamed(content, "fileManagerNetworkName")
          const user = probe.findNamed(content, "fileManagerNetworkUsername")
          const password = probe.findNamed(content, "fileManagerNetworkPassword")
          const accept = probe.findNamed(content, "fileManagerNetworkAccept")
          probe.kv("networkDialogFields", dialog !== null && address !== null
            && name !== null && user !== null && password !== null
            && accept !== null && accept.label === "Connect"
            && name.leadingIcon === "pencil"
            && user.leadingIcon === "user-artist")
          probe.kv("networkDialogMasksPassword", password !== null
            && password.sensitive === true && password.echoMode === TextInput.Password)
          // The address example rotates on its own timer, from the protocol
          // table, without touching what the user typed.
          const firstExample = address.placeholder
          fm.networkDraftUri = "sftp://alice@example.test/work"
          fm._networkExampleIndex = 1
          probe.kv("networkPlaceholderRotates",
            fm.networkExampleTimer.interval === 2000
            && firstExample !== "" && address.placeholder !== firstExample
            && fm.networkDraftUri === "sftp://alice@example.test/work")
          probe.kv("networkPlaceholderCalmSwap",
            address.ghostSwapDuration === Ui.slowMs)
          fm._closeNetworkDialog()
          probe.kv("networkPlaceholderStopsWhenClosed",
            fm.networkExampleTimer.running === false)
          fm._openNetworkDialog("add", null, "main")

          // The address field validates live: a half-typed scheme stays
          // neutral, unknown protocols and missing authorities turn red, and
          // a supported complete URI clears the error again.
          const addressInvalid = (value) => fm._networkAddressInvalid(value)
          probe.kv("networkAddressSyntaxRules", !addressInvalid("")
            && !addressInvalid("s") && !addressInvalid("sf")
            && !addressInvalid("sftp") && !addressInvalid("sftp:")
            && !addressInvalid("sftp:/")
            && !addressInvalid("sftp://alice@example.test/work")
            && addressInvalid("sftpppp")
            && addressInvalid("sftp://")
            && addressInvalid("sftp:/example.test")
            && addressInvalid("sftp://alice@")
            && addressInvalid("sftp://example test/home")
            && addressInvalid("sftp://[::1/home"))
          probe.kv("networkAddressRejectsUnknownProtocol",
            addressInvalid("http://example.test")
            && addressInvalid("file:///tmp/work"))
          const motionForce = MotionPolicy.debugForceOn
          const motionDisabled = MotionPolicy.debugDisabled
          MotionPolicy.debugForceOn = false
          MotionPolicy.debugDisabled = true
          fm.networkDraftUri = "sftpppp"
          probe.kv("networkAddressMarksDivergedScheme", address.invalid === true
            && Qt.colorEqual(address.border.color, Ui.solid("red")))
          fm.networkDraftUri = "http://example.test"
          probe.kv("networkAddressMarksInvalid", address.invalid === true
            && Qt.colorEqual(address.border.color, Ui.solid("red")))
          MotionPolicy.debugDisabled = motionDisabled
          MotionPolicy.debugForceOn = motionForce
          fm.networkDraftUri = "sftp://"
          probe.kv("networkAddressMarksMissingHost", address.invalid === true)
          fm.networkDraftUri = "sftp://alice@example.test/work"
          probe.kv("networkAddressClearsWhenValid", address.invalid === false)
          fm._closeNetworkDialog()

          // Editing opens the normal dialog with every known field filled and
          // the Edit title, for a saved row and for a live-only row.
          fm._openNetworkDialog("edit", fm.networkRows[0])
          let dialogTitle = probe.findNamed(content,
            "fileManagerNetworkDialogTitle")
          probe.kv("networkEditPrefillSaved", fm.networkDialogMode === "edit"
            && dialogTitle !== null && dialogTitle.text === "Edit"
            && fm.networkDraftLabel === "Work"
            && fm.networkDraftUri === "sftp://alice@example.test/work"
            && fm.networkDraftUsername === "alice")
          fm._closeNetworkDialog()
          fm._openNetworkDialog("edit", fm.networkRows[1])
          dialogTitle = probe.findNamed(content,
            "fileManagerNetworkDialogTitle")
          probe.kv("networkEditPrefillLive", dialogTitle !== null
            && dialogTitle.text === "Edit"
            && fm.networkDraftLabel === "SMB share"
            && fm.networkDraftUri === "smb://server/share")
          // Saving an edit of a live-only drive pins it; it does not connect.
          fm.networkDraftLabel = "SMB Office"
          fm._submitNetworkDialog()
          probe.kv("networkEditPinsConnected",
            FileManagerApp.prefs.networks.length === 2
            && FileManagerApp.prefs.networks.some(item =>
              item.label === "SMB Office" && item.uri === "smb://server/share")
            && fm.networkDialogOpen === false)
          fm._unpinNetwork({ uri: "smb://server/share" })

          // Editing a saved row changes the label without connecting.
          fm._openNetworkDialog("edit", fm.networkRows[0])
          fm.networkDraftLabel = "Office SFTP"
          fm._submitNetworkDialog()
          probe.kv("networkEditRenamesPinnedRow",
            FileManagerApp.prefs.networks.length === 1
            && FileManagerApp.prefs.networks[0].label === "Office SFTP"
            && fm.networkDialogOpen === false)

          // SSH auth reuses the same dialog and targets the focused pane.
          fm._promptRemoteAuth("sftp://alice@example.test/work", "split",
            "alice", "Password required")
          const authAddress = probe.findNamed(content, "fileManagerNetworkAddress")
          probe.kv("networkAuthDialog", fm.networkDialogOpen === true
            && fm._networkAuthPane === "split"
            && fm.networkDialogMode === "auth"
            && fm.networkDraftUsername === "alice"
            && fm.networkDialogError === "Password required"
            && authAddress !== null && authAddress.visible === false)
          fm._closeNetworkDialog()
        } else if (probe.ticks === 2) {
          // A live connection can be pinned, and a saved drive can be unpinned.
          fm._pinNetwork({ label: "SMB share", uri: "smb://server/share" })
          probe.kv("networkPinAddsSavedDrive",
            FileManagerApp.prefs.networks.length === 2)
          fm._unpinNetwork({ uri: "sftp://alice@example.test/work" })
          probe.kv("networkUnpinRemovesSavedDrive",
            FileManagerApp.prefs.networks.length === 1
            && FileManagerApp.prefs.networks[0].uri === "smb://server/share")
          probe.kv("networkDisablesWithMissingGvfs", (() => {
            fm.networkAvailable = false
            const disabled = fm.networkRows.every(row => row.network === true)
            fm.networkAvailable = true
            return disabled
          })())
          FileManagerApp.setPref("networks", [])
          fm.networkConnected = []
        } else if (probe.ticks >= 3 && !probe.checkedEmptyPlaceholder) {
          const ghost = probe.findNamed(probe.fm.window?.contentItem,
            "fileManagerNetworkEmpty")
          // Wait for the row's height animation to settle before measuring it.
          if (probe.ticks < 15 && Number(ghost?.height ?? 0) < 30) return
          // Before the inventory answers, the section already holds its one
          // informational row: no blank gap that later grows a row.
          fm.networkLoaded = false
          probe.kv("networkNoticeWhileReading", ghost !== null && ghost.visible
            && ghost.label === "Reading networks..." && ghost.height === 30)
          fm.networkLoaded = true
          probe.kv("networkNoticeAfterLoad", ghost !== null
            && ghost.label === "No known networks")
          probe.kv("networkEmptyPlaceholder", ghost !== null && ghost.visible
            && ghost.label === "No known networks" && ghost.iconName === "ghost")
          probe.kv("networkEmptyPlaceholderSized", ghost !== null && ghost.height === 30)
          probe.checkedEmptyPlaceholder = true
          probe.ticks = 3
          probe.fm.networkConnected = [{
            label: "SMB share",
            uri: "smb://server/share",
            scheme: "smb",
            mounted: true
          }]
        } else if (probe.ticks === 7) {
          const ghost = probe.findNamed(probe.fm.window?.contentItem,
            "fileManagerNetworkEmpty")
          probe.kv("networkPlaceholderRemoved", ghost === null
            || ghost.visible === false)
          console.log("##DONE##")
          tickTimer.stop()
        }
      } catch (e) {
        probe.fail("tick" + probe.ticks, e)
        console.log("##DONE##")
        tickTimer.stop()
      }
    }
  }
}
