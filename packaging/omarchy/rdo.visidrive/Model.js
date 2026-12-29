var IMAGE_EXTENSIONS = {
  jpg: true, jpeg: true, png: true, gif: true, webp: true, avif: true, heic: true,
  svg: true, bmp: true, tif: true, tiff: true
}

var VIDEO_EXTENSIONS = {
  mp4: true, mov: true, mkv: true, webm: true, avi: true, m4v: true, mpg: true,
  mpeg: true, wmv: true
}

var DOCUMENT_EXTENSIONS = {
  pdf: true, txt: true, md: true, doc: true, docx: true, xls: true, xlsx: true,
  ppt: true, pptx: true, odt: true, ods: true, odp: true, rtf: true, csv: true,
  pages: true, numbers: true, key: true
}

var MAX_FILES = 30
var MAX_STR_LEN = 260

function sanitizeText(value, maxLen) {
  var limit = maxLen || MAX_STR_LEN
  var s = String(value === undefined || value === null ? "" : value)
    .replace(/[\r\n\t]+/g, " ")
    .replace(/</g, "\u2039")
    .replace(/>/g, "\u203A")
    .trim()
  return s.length > limit ? s.substring(0, limit - 1) + "…" : s
}

function formatter(fmt) {
  return typeof fmt === "function" ? fmt : function(v, d) {
    return d === undefined ? String(v) : Number(v).toFixed(d)
  }
}

function defaultStatus() {
  return {
    ok: true,
    installed: false,
    running: false,
    authenticated: false,
    paused: false,
    syncing: false,
    bulkDeletePaused: "",
    statusText: "Unavailable",
    deviceName: "",
    syncDir: "",
    trackedCount: 0,
    conflictCount: 0,
    usedBytes: 0,
    quotaBytes: 0,
    usagePercent: 0,
    quotaKnown: false,
    files: []
  }
}

function clampNonNeg(n) {
  var v = Number(n || 0)
  return isFinite(v) && v > 0 ? v : 0
}

function parseStatus(raw) {
  var text = String(raw || "").trim()
  if (text === "" || text.length > 256000) return defaultStatus()
  try {
    var parsed = JSON.parse(text)
    if (!parsed || typeof parsed !== "object") return defaultStatus()
    var rawFiles = Array.isArray(parsed.files) ? parsed.files : []
    var bounded = []
    var count = Math.min(rawFiles.length, MAX_FILES)
    for (var i = 0; i < count; i++) {
      var item = rawFiles[i]
      if (!item || typeof item !== "object") continue
      var p = String(item.path || "")
      if (p === "" || p.length > 1024) continue
      bounded.push({
        name: sanitizeText(item.name || "Untitled", 180),
        path: p,
        folder: sanitizeText(item.folder || "/", 180),
        modifiedTs: clampNonNeg(item.modifiedTs),
        sizeBytes: clampNonNeg(item.sizeBytes)
      })
    }
    return {
      ok: parsed.ok !== false,
      statusOnly: parsed.statusOnly === true,
      installed: parsed.installed === true,
      running: parsed.running === true,
      authenticated: parsed.authenticated === true,
      paused: parsed.paused === true,
      syncing: parsed.syncing === true,
      bulkDeletePaused: sanitizeText(parsed.bulkDeletePaused || "", 200),
      statusText: sanitizeText(parsed.statusText || "", 120),
      deviceName: sanitizeText(parsed.deviceName || "", 100),
      syncDir: String(parsed.syncDir || "").substring(0, 512),
      trackedCount: Math.floor(clampNonNeg(parsed.trackedCount)),
      conflictCount: Math.floor(clampNonNeg(parsed.conflictCount)),
      usedBytes: clampNonNeg(parsed.usedBytes),
      quotaBytes: clampNonNeg(parsed.quotaBytes),
      usagePercent: Math.min(100, clampNonNeg(parsed.usagePercent)),
      quotaKnown: parsed.quotaKnown === true,
      files: bounded
    }
  } catch (e) {
    var failed = defaultStatus()
    failed.ok = false
    return failed
  }
}

function fileExtension(name) {
  var value = String(name || "").toLowerCase()
  var index = value.lastIndexOf(".")
  return index >= 0 ? value.substring(index + 1) : ""
}

function fileKind(name) {
  var ext = fileExtension(name)
  if (IMAGE_EXTENSIONS[ext]) return "image"
  if (VIDEO_EXTENSIONS[ext]) return "video"
  if (DOCUMENT_EXTENSIONS[ext]) return "document"
  return "misc"
}

function fileGlyph(name) {
  var kind = fileKind(name)
  if (kind === "image") return "󰋩"
  if (kind === "video") return "󰈫"
  if (kind === "document") return "󰈙"
  return "󰈔"
}

function formatBytes(bytes, fmt) {
  var f = formatter(fmt)
  var value = clampNonNeg(bytes)
  if (value <= 0) return f(0) + " B"
  var units = ["B", "KB", "MB", "GB", "TB"]
  var index = 0
  while (value >= 1000 && index < units.length - 1) {
    value = value / 1000
    index++
  }
  var decimals = value >= 100 || index === 0 ? 0 : (value >= 10 ? 1 : 2)
  return f(Number(value.toFixed(decimals))) + " " + units[index]
}

function usageText(usedBytes, quotaBytes, quotaKnown, tr, fmt) {
  var t = typeof tr === "function" ? tr : function(k) { return "%1 of %2" }
  if (quotaKnown && clampNonNeg(quotaBytes) > 0) {
    return t("usedOfQuota").replace("%1", formatBytes(usedBytes, fmt)).replace("%2", formatBytes(quotaBytes, fmt))
  }
  return formatBytes(usedBytes, fmt)
}

function relativeTime(timestampSec, nowMs, tr, fmt) {
  var t = typeof tr === "function" ? tr : function(k) { return k }
  var f = formatter(fmt)
  var ts = clampNonNeg(timestampSec)
  if (ts <= 0) return t("unknownTime")
  var nowSec = Math.floor((nowMs === undefined ? Date.now() : nowMs) / 1000)
  var diff = Math.max(0, nowSec - ts)
  if (diff < 60) return t("justNow")
  if (diff < 3600) return t("minutesAgo").replace("%1", f(Math.floor(diff / 60)))
  if (diff < 86400) return t("hoursAgo").replace("%1", f(Math.floor(diff / 3600)))
  return t("daysAgo").replace("%1", f(Math.floor(diff / 86400)))
}

function fileMeta(file, nowMs, tr, fmt) {
  if (!file) return ""
  var when = relativeTime(file.modifiedTs, nowMs, tr, fmt)
  var folder = sanitizeText(file.folder || "/", 120)
  return folder === "/" ? when : when + " · " + folder
}
