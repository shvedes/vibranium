#!/usr/bin/env node
import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Places = loadLib(path.join(SHELL_DIR,
  '../src/tools/file-picker-portal/qml/PickerPlacesLogic.js'))
const Drives = loadLib(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Ui/NetworkDrives.js'))
const portable = row => Drives.portableRow(row)

suite('picker-places-logic', 'portal picker places, portable devices and network rows')

section('merged network rows preserve portable phones and cameras')
const merged = Drives.mergeRows([], [
  { uri: 'mtp://phone', label: 'Phone', icon: 'smartphone', smartphone: true,
    scheme: 'mtp', mounted: true },
  { uri: 'smb://server/share', label: 'Share', scheme: 'smb', mounted: true }
], [], () => '')
eq('two merged rows arrive', merged.length, 2)
eq('the phone is classified portable through the shared rule',
  Places.portableRows(merged, portable).length, 1)
eq('only the SMB share remains in network rows',
  Places.networkOnlyRows(merged, portable).length, 1)
eq('the network row is the share',
  Places.networkOnlyRows(merged, portable)[0].uri, 'smb://server/share')
eq('a camera icon is portable too',
  Places.portableRows(Drives.mergeRows([], [
    { uri: 'gphoto2://cam', label: 'Camera', icon: 'camera', scheme: 'gphoto2' }
  ], [], () => ''), portable).length, 1)

finish()
