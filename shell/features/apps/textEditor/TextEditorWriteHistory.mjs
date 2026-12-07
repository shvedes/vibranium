import { closeSync, fsyncSync, mkdtempSync, openSync, readFileSync,
  renameSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { diskLimit } from "./TextEditorHistory.mjs"

const path = process.argv[2]
const data = readFileSync(0)
if (!path || data.length > diskLimit) process.exit(1)

// History includes deleted text. Give the temporary file its private mode
// at creation and rename it within the same filesystem.
const directory = dirname(path)
const staging = mkdtempSync(join(directory, ".text-editor-history-"))
try {
  const temp = join(staging, "journal")
  const fd = openSync(temp, "wx", 0o600)
  try {
    writeFileSync(fd, data)
    fsyncSync(fd)
  } finally {
    closeSync(fd)
  }
  renameSync(temp, path)
  const parent = openSync(directory, "r")
  try {
    fsyncSync(parent)
  } finally {
    closeSync(parent)
  }
} finally {
  rmSync(staging, { recursive: true, force: true })
}
