#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Operations = loadLib(path.join(SHELL_DIR,
  '../src/apps/file-manager/qml/FileManager/FileManagerOperations.js'))

suite('file-manager-operations', 'File Manager operation notice copy and progress text')

section('operation title')
eq('a running archive compression is rich',
  Operations.titleRich({ running: true, kind: 'archiveCompress', archiveName: 'a.zip' }), true)
eq('settled, other and unnamed tasks are plain',
  [
    Operations.titleRich({ running: false, kind: 'archiveCompress', archiveName: 'a.zip' }),
    Operations.titleRich({ running: true, kind: 'copy', archiveName: 'a.zip' }),
    Operations.titleRich({ running: true, kind: 'archiveCompress', archiveName: '' }),
    Operations.titleRich(null)
  ],
  [false, false, false, false])

eq('an archive compression title carries the accent and escaped name',
  Operations.title({ running: true, kind: 'archiveCompress', archiveName: 'a<b>.zip' }, '#abc'),
  'Compressing <font color="#abc">a&lt;b&gt;.zip</font>')
eq('cancelling archive uses a single ellipsis and files three dots',
  [
    Operations.title({ cancelling: true, slot: 'archive' }, '#abc'),
    Operations.title({ cancelling: true, slot: 'files' }, '#abc')
  ],
  ['Cancelling…', 'Cancelling...'])
eq('a preparing task says preparing, otherwise the label is the title',
  [
    Operations.title({ phase: 'preparing', label: 'Copying' }, '#abc'),
    Operations.title({ label: 'Copying' }, '#abc'),
    Operations.title(null, '#abc')
  ],
  ['Preparing…', 'Copying', ''])
eq('a settled compression title falls back to its plain result label',
  Operations.title({ running: false, kind: 'archiveCompress', archiveName: 'a.zip', label: 'Archive created' }, '#abc'),
  'Archive created')

section('operation fraction')
eq('no progress total means no progress bar', Operations.fraction(null), -1)
eq('zero total means no progress bar', Operations.fraction({ progress: { total: 0 } }), -1)
eq('a finished non-failed task is complete',
  Operations.fraction({ progress: { total: 10, done: 4 } }), 1)
eq('a failed task without a kept summary keeps its partial fraction',
  Operations.fraction({ failed: true, progress: { total: 10, done: 4 } }), 0.4)
eq('a failed task with a kept summary still completes',
  Operations.fraction({ failed: true, keepSummary: true, progress: { total: 10, done: 4 } }), 1)
eq('a cancelled task keeps its partial fraction',
  Operations.fraction({ cancelled: true, progress: { total: 10, done: 4 } }), 0.4)
eq('progress clamps into the visible range',
  [
    Operations.fraction({ running: true, progress: { total: 10, done: 25 } }),
    Operations.fraction({ running: true, progress: { total: 10, done: -2 } })
  ],
  [1, 0])

section('operation stats')
eq('idle and hidden counts produce no stats',
  [
    Operations.stats(null),
    Operations.stats({ running: false, progress: { total: 4, done: 1 } }),
    Operations.stats({ running: true, hideCounts: true, progress: { total: 4, done: 1 } })
  ],
  ['', '', ''])
eq('a running copy reports bandwidth and file/folder totals',
  Operations.stats({
    running: true,
    progress: {
      bytesPerSecond: 2048,
      filesDone: 3, filesTotal: 10,
      foldersDone: 1, foldersTotal: 2
    }
  }),
  '2.0 KiB/s • 3/10 files • 1/2 folders')
eq('unknown counts name the singular and plural units',
  Operations.stats({
    running: true,
    unknownCounts: true,
    progress: { filesDone: 1, filesTotal: 0, foldersDone: 2, foldersTotal: 0 }
  }),
  '1 file • 2 folders')
eq('a files slot falls back to generic items when no counts were reported',
  Operations.stats({ running: true, slot: 'files', progress: { total: 9, done: 4 } }),
  '4/9 items')
eq('a cancelled files task keeps the counts it reported',
  Operations.stats({
    cancelled: true,
    slot: 'files',
    progress: { bytesPerSecond: 2048, filesDone: 2, filesTotal: 5 }
  }),
  '2/5 files')
eq('a cancelled archive task reports no counts', Operations.stats({
  cancelled: true,
  slot: 'archive',
  progress: { filesDone: 2, filesTotal: 5 }
}), '')

section('operation summary')
eq('a missing or failed unkept task has no summary',
  [Operations.summary(null), Operations.summary({ failed: true, summaryText: 'x' })], ['', ''])
eq('summaryText wins over the result summary',
  Operations.summary({ summaryText: 'Done • 1 file', summary: { files: 9 } }),
  'Done • 1 file')
eq('hidden counts drop only the file and folder count segments',
  Operations.summary({
    hideCounts: true,
    summaryText: '1 file • 2 folders • /tmp/destination',
  }),
  '/tmp/destination')
eq('a result summary formats the operation counts',
  Operations.summary({
    summary: { files: 1, folders: 2, bytes: 2048, durationMs: 1200, averageBytesPerSecond: 4096 }
  }),
  '1 file • 2 folders • 2.0 KiB • 1.2 s • 4.0 KiB/s avg')
eq('zero and missing result fields stay out of the summary',
  [Operations.summaryLine({ summary: { files: 0, folders: 0, bytes: 0 } }, 'Stopped'),
    Operations.summaryLine(null, 'Stopped')],
  ['Stopped', 'Stopped'])
eq('the summary line falls back to its label', Operations.summaryLine({}, 'Copied'), 'Copied')

section('accent counts')
eq('empty text stays empty', Operations.accentCounts('', '#abc'), '')
eq('file and folder counts carry the accent on the amount only',
  Operations.accentCounts('3 files • 1 folder • 2.0 KiB', '#abc'),
  '<font color="#abc">3</font> files • <font color="#abc">1</font> folder • 2.0 KiB')
eq('a done/total count is one accented amount',
  Operations.accentCounts('4/9 items and 2 folders', '#abc'),
  '4/9 items and <font color="#abc">2</font> folders')
eq('quotes in the accent color are stripped', Operations.accentCounts('2 files', '#abc"'),
  '<font color="#abc">2</font> files')

finish()
