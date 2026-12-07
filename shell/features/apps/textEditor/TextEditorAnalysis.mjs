import { readFileSync } from "node:fs"
import { countWords, lineDiff } from "./TextEditorModel.mjs"

// The header delimits the strings in UTF-16 offsets. Text goes over stdin,
// so it can contain arbitrary newlines and never appears in process arguments.
const input = readFileSync(0, "utf8")
const newline = input.indexOf("\n")
const { length, count, diff } = JSON.parse(input.slice(0, newline))
const end = newline + 1 + length
const text = input.slice(newline + 1, end)
const saved = input.slice(end)
const marks = []
if (diff) {
  const lines = lineDiff(saved, text)
  let start = 0
  for (let i = 1; i <= lines.length; i++) {
    if (lines[i] === lines[start]) continue
    if (lines[start] !== "") marks.push([start, i, lines[start]])
    start = i
  }
}
process.stdout.write(JSON.stringify({ words: count ? countWords(text) : null, marks }))
