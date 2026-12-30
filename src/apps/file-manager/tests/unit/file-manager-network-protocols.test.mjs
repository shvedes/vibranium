#!/usr/bin/env node
// Suite: src/apps/file-manager/qml/FileManager/FileManagerNetworkProtocols.js -
// the single protocol table the network dialog and placeholder rotation read.
// GVfs performs the mount, so these cases can verify URI construction and
// metadata but cannot claim a live server was reached.

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, is, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const NP = loadLib(path.join(SHELL_DIR, '../src/apps/file-manager/qml/FileManager/FileManagerNetworkProtocols.js'))

suite('file-manager-network-protocols', 'Network protocol definitions and address examples')

section('required protocols are present once')
group('the table covers every advertised connection', () => {
  const required = ['sftp', 'smb', 'ftp', 'ftps', 'dav', 'davs', 'dav+sd',
    'davs+sd', 'dns-sd', 'nfs', 'ssh', 'webdav', 'ftpis', 'afp', 's3',
    'mtp', 'gphoto2', 'afc']
  for (const scheme of required)
    eq(`defines ${scheme}`, NP.schemes().includes(scheme), true)
  const unique = new Set(NP.schemes())
  eq('every scheme is unique', unique.size, NP.schemes().length)
})

section('examples are valid URIs for their own protocol')
group('scheme, authority and shape', () => {
  for (const item of NP.protocols()) {
    // GVfs accepts bracketed USB tags such as mtp://[usb:001,004]/, which the
    // WHATWG URL parser reads as an IPv6 host. Validate the URI shape the
    // backend will parse instead of forcing it through that host grammar.
    const match = item.example.match(/^([A-Za-z][A-Za-z0-9+.-]*):\/\/(.*)$/)
    eq(`${item.scheme} example uses its scheme`, match?.[1], item.scheme)
    eq(`${item.scheme} example has an authority`,
      String(match?.[2] ?? '').split('/')[0] !== '', true)
  }
  eq('the Nextcloud address names the DAV files endpoint',
    NP.protocols().find(item => item.scheme === 'davs').example
      .includes('/remote.php/dav/files/'), true)
})

section('protocolFor - dispatch by URI prefix')
group('known, alias and unknown schemes', () => {
  eq('sftp resolves', NP.protocolFor('sftp://alice@example.test/work')?.scheme, 'sftp')
  eq('dav resolves', NP.protocolFor('dav://nas/remote.php/dav')?.scheme, 'dav')
  eq('webdav alias resolves', NP.protocolFor('webdav://cloud/remote.php/dav')?.scheme, 'webdav')
  eq('dns-sd resolves', NP.protocolFor('dns-sd://local/')?.scheme, 'dns-sd')
  eq('case is ignored', NP.protocolFor('SFTP://host/')?.scheme, 'sftp')
  eq('http is not a network-drive protocol', NP.protocolFor('http://example.test'), null)
  eq('a path is not a URI', NP.protocolFor('/home/alice'), null)
})

section('exampleAt - bounded rotation')
group('wraps and tolerates non-finite input', () => {
  eq('zero starts at the first example', NP.exampleAt(0), NP.protocols()[0].example)
  eq('wraps past the end', NP.exampleAt(NP.protocols().length), NP.protocols()[0].example)
  // The helper takes the magnitude, so -1 is the second entry rather than
  // Python-style indexing from the end.
  eq('negative indexes wrap by magnitude', NP.exampleAt(-1),
    NP.protocols()[1].example)
  eq('NaN falls back to the first', NP.exampleAt(Number.NaN), NP.protocols()[0].example)
  eq('undefined falls back to the first', NP.exampleAt(undefined), NP.protocols()[0].example)
})

section('presentation metadata')
group('auth and TLS are explicit', () => {
  const allowed = new Set(['password', 'key-or-password', 'guest'])
  is('every auth mode is one the dialog understands',
    NP.protocols(), items => items.every(item => allowed.has(item.auth)),
    'known auth values only')
  is('every protocol has a non-empty label',
    NP.protocols(), items => items.every(item => String(item.label ?? '') !== ''),
    'non-empty labels')
  is('secure flags are booleans',
    NP.protocols(), items => items.every(item => typeof item.secure === 'boolean'),
    'boolean secure flags')
  is('SFTP and FTPS are secure',
    NP.protocols().filter(item => ['sftp', 'ftps'].includes(item.scheme)),
    items => items.every(item => item.secure === true), 'TLS-only protocols')
  is('SMB and FTP are not marked secure',
    NP.protocols().filter(item => ['smb', 'ftp'].includes(item.scheme)),
    items => items.every(item => item.secure === false), 'plaintext protocols')
})

finish()
