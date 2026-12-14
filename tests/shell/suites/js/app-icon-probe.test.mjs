#!/usr/bin/env node
// Suite: common/theme/AppIconProbe.js - the filesystem fallback AppIcons
// uses for icons installed after the shell started (Qt's per-process icon
// index never sees them).
//
// The argv builder is driven end to end: the generated bash script runs
// against a private icon tree, so the precedence rules (scalable over PNG,
// largest PNG, user data over system, hicolor over pixmaps, first candidate
// wins) are checked on real files rather than on the script text.

import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { execFileSync } from 'node:child_process'
import { loadLib } from '../../lib/qmlloader.mjs'
import { suite, section, eq, finish } from '../../lib/assert.mjs'

const SHELL = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../../../../shell')
const P = loadLib(path.join(SHELL, 'common/theme/AppIconProbe.js'))

suite('app-icon-probe', 'AppIconProbe filesystem fallback')

section('roots')
eq('XDG defaults, user first', P.roots('', '', '/h'), {
  icons: ['/h/.local/share/icons', '/h/.icons', '/usr/local/share/icons', '/usr/share/icons'],
  pixmaps: ['/usr/local/share/pixmaps', '/usr/share/pixmaps'],
})
eq('explicit dirs, empty segments skipped', P.roots('/d', '/a::/b', '/h'), {
  icons: ['/d/icons', '/h/.icons', '/a/icons', '/b/icons'],
  pixmaps: ['/a/pixmaps', '/b/pixmaps'],
})

section('probeable')
eq('plain name', P.probeable('EpicGamesLauncher'), true)
eq('reverse-DNS name', P.probeable('org.app.Name'), true)
eq('leading dot refused', !P.probeable('../etc'), true)
eq('separator refused', !P.probeable('a/b'), true)
eq('empty refused', !P.probeable(''), true)
eq('control character refused', !P.probeable('a\nb'), true)

section('argv')
eq('empty batch starts nothing', P.argv(P.roots('', '', '/h'), []), null)
eq('unsafe key dropped', P.argv(P.roots('', '', '/h'), [{ key: 'a\tb', cands: ['x'] }]), null)
eq('no probeable candidate', P.argv(P.roots('', '', '/h'), [{ key: 'k', cands: ['../x'] }]), null)

section('parseLine')
eq('hit', P.parseLine('k\t/p/x.png'), { key: 'k', url: 'file:///p/x.png' })
eq('miss', P.parseLine('k\t'), { key: 'k', url: '' })
eq('not a record', P.parseLine('garbage'), null)

section('probe on a real tree')
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'app-icon-probe-'))
const put = rel => {
  const f = path.join(tmp, rel)
  fs.mkdirSync(path.dirname(f), { recursive: true })
  fs.writeFileSync(f, '')
}
put('sys/icons/hicolor/32x32/apps/Png.png')
put('sys/icons/hicolor/256x256/apps/Png.png')
put('sys/icons/hicolor/128x128/apps/Png.png')
put('sys/icons/hicolor/scalable/apps/Both.svg')
put('sys/icons/hicolor/512x512/apps/Both.png')
put('home/icons/hicolor/16x16/apps/User.png')
put('sys/icons/hicolor/256x256/apps/User.png')
put('sys/pixmaps/Pix.png')
put('sys/icons/hicolor/48x48/apps/second.png')

const roots = P.roots(path.join(tmp, 'home'), path.join(tmp, 'sys'), path.join(tmp, 'nohome'))
const argv = P.argv(roots, [
  { key: 'png', cands: ['Png'] },
  { key: 'both', cands: ['Both'] },
  { key: 'user', cands: ['User'] },
  { key: 'pix', cands: ['Pix'] },
  { key: 'cand', cands: ['first', 'second'] },
  { key: 'none', cands: ['Nothing'] },
  { key: 'evil', cands: ['../../../etc/passwd', 'Png'] },
])
const out = execFileSync(argv[0], argv.slice(1), { encoding: 'utf8' })
const got = Object.fromEntries(out.trim().split('\n').map(P.parseLine).map(r => [r.key, r.url]))
const u = rel => 'file://' + path.join(tmp, rel)
eq('largest PNG wins', got.png, u('sys/icons/hicolor/256x256/apps/Png.png'))
eq('scalable beats any PNG', got.both, u('sys/icons/hicolor/scalable/apps/Both.svg'))
eq('largest PNG across roots', got.user, u('sys/icons/hicolor/256x256/apps/User.png'))
eq('pixmaps when hicolor has none', got.pix, u('sys/pixmaps/Pix.png'))
eq('later candidate when earlier misses', got.cand, u('sys/icons/hicolor/48x48/apps/second.png'))
eq('miss is reported, not omitted', got.none, '')
eq('traversal candidate skipped', got.evil, u('sys/icons/hicolor/256x256/apps/Png.png'))
fs.rmSync(tmp, { recursive: true, force: true })

finish()
