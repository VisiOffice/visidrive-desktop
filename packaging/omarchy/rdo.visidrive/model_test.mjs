import assert from 'node:assert/strict'
import fs from 'node:fs'
import vm from 'node:vm'

const src = fs.readFileSync(new URL('./Model.js', import.meta.url), 'utf8')
const ctx = {}
vm.createContext(ctx)
vm.runInContext(src, ctx)

// Sanitization neutralizes HTML/QML rich-text markup in filenames, errors, and tooltips.
const dirty = '<img src="https://example.invalid/tracker">\n<b>bad</b>'
const clean = ctx.sanitizeText(dirty, 80)
assert.ok(!clean.includes('<'), 'angle brackets must be neutralized')
assert.ok(!clean.includes('>'), 'closing angle brackets must be neutralized')
assert.ok(!clean.includes('\n'), 'newlines must be collapsed')

// parseStatus bounds file counts, lengths, and sanitizes untrusted text.
const bigFiles = Array.from({ length: 50 }, (_, i) => ({
  name: `file-${i} <script>alert(1)</script>.pdf`,
  path: `/home/user/VisiDrive/file-${i}.pdf`,
  folder: 'Docs/<b>Team</b>',
  modifiedTs: 1700000000,
  sizeBytes: 4096,
}))
const parsed = ctx.parseStatus(JSON.stringify({
  ok: true,
  installed: true,
  running: true,
  authenticated: true,
  statusText: 'Up to date <i>ok</i>',
  usedBytes: 1_500_000_000,
  quotaBytes: 50_000_000_000,
  quotaKnown: true,
  usagePercent: 3,
  files: bigFiles,
}))
assert.equal(parsed.ok, true)
assert.equal(parsed.files.length, 30, 'file list must be bounded to MAX_FILES')
assert.ok(!parsed.files[0].name.includes('<'), 'file name must be sanitized')
assert.ok(!parsed.files[0].folder.includes('<'), 'folder name must be sanitized')
assert.ok(!parsed.statusText.includes('<'), 'status text must be sanitized')

// Formatters
assert.equal(ctx.formatBytes(1_500_000_000), '1.5 GB')
assert.equal(ctx.usageText(1_500_000_000, 50_000_000_000, true), '1.5 GB of 50 GB')
assert.equal(ctx.fileGlyph('photo.png'), '󰋩')
assert.equal(ctx.fileGlyph('report.pdf'), '󰈙')
assert.equal(ctx.fileGlyph('clip.mp4'), '󰈫')
assert.equal(ctx.relativeTime(1000, 1000_000 + 180_000, (k) => (k === 'minutesAgo' ? '%1m ago' : k)), '3m ago')

console.log('Model.js safety & formatting tests passed.')
