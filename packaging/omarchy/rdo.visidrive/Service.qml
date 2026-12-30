import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import "Model.js" as Model

Item {
  id: root

  property var settings: ({})
  property var strings: null

  property bool installed: false
  property bool running: false
  property bool authenticated: false
  property bool paused: false
  property bool syncing: false
  property string bulkDeletePaused: ""
  property string statusText: "Checking…"
  property string deviceName: ""
  property string syncDir: ""
  property int trackedCount: 0
  property int conflictCount: 0
  property double usedBytes: 0
  property double quotaBytes: 0
  property double usagePercent: 0
  property bool quotaKnown: false
  property var files: []
  property string actionStatus: ""
  property string lastError: ""

  // Optimistic toggle state so the switch reacts immediately on click.
  property int _desired: -1
  readonly property bool active: _desired === -1 ? (running && !paused) : (_desired === 1)
  property bool panelOpen: false
  property bool _fullRefreshPending: false
  property bool refreshing: false

  readonly property int refreshIntervalSec: intSetting("refreshIntervalSec", 30, 10, 3600)
  readonly property bool busy: statusProcess.running || controlProcess.running || syncProcess.running
  readonly property string homeDir: Quickshell.env("HOME") || ""
  readonly property string cliPath: homeDir + "/.local/bin/visidrive"
  readonly property string desktopPath: homeDir + "/.local/bin/visidrive-desktop"
  readonly property string helperPath: {
    var u = String(Qt.resolvedUrl("status.py"))
    return u.indexOf("file://") === 0 ? decodeURIComponent(u.substring(7)) : u
  }

  property string _statusOutput: ""
  property string _statusError: ""
  property string _controlOutput: ""
  property string _controlError: ""
  property string _syncOutput: ""
  property string _syncError: ""

  function tr(key) {
    return strings ? strings.t(key) : key
  }

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  function intSetting(name, fallback, min, max) {
    var n = parseInt(String(setting(name, fallback)), 10)
    if (!isFinite(n)) n = fallback
    if (n < min) n = min
    if (n > max) n = max
    return n
  }

  function refresh(statusOnly) {
    if (statusProcess.running) {
      if (statusOnly !== true) _fullRefreshPending = true
      return
    }
    if (helperPath === "") return
    if (statusOnly !== true) _fullRefreshPending = false
    _statusOutput = ""
    _statusError = ""
    refreshing = true
    statusProcess.command = statusOnly === true
      ? ["python3", helperPath, "25", "--status-only"]
      : ["python3", helperPath, "25"]
    statusProcess.running = true
  }

  function applyStatus(raw) {
    var parsed = Model.parseStatus(raw)
    if (!parsed.ok) {
      lastError = tr("statusParseFailed")
      return
    }
    installed = parsed.installed === true
    running = parsed.running === true
    authenticated = parsed.authenticated === true
    paused = parsed.paused === true
    bulkDeletePaused = parsed.bulkDeletePaused
    var realActive = running && !paused
    if (_desired !== -1 && realActive === (_desired === 1)) _desired = -1
    statusText = parsed.statusText || (installed ? "Stopped" : "Not installed")
    deviceName = parsed.deviceName
    syncDir = parsed.syncDir
    trackedCount = parsed.trackedCount
    conflictCount = parsed.conflictCount
    if (parsed.statusOnly !== true) {
      usedBytes = parsed.usedBytes
      quotaBytes = parsed.quotaBytes
      usagePercent = parsed.usagePercent
      quotaKnown = parsed.quotaKnown === true
      files = parsed.files || []
    }
    lastError = ""
  }

  function login() {
    if (!installed) return
    actionStatus = tr("startingLogin")
    actionStatusTimer.restart()
    Quickshell.execDetached([desktopPath])
  }

  function openApp() {
    if (!installed) return
    Quickshell.execDetached([desktopPath])
  }

  function openFolder() {
    var target = syncDir !== "" ? syncDir : (homeDir + "/VisiDrive")
    Quickshell.execDetached(["uwsm-app", "--", "folio", target])
  }

  function openFile(file) {
    if (!file || !file.path) return
    var p = String(file.path)
    var lower = p.toLowerCase()
    if (lower.endsWith(".sheet") || lower.endsWith(".vwrite")) {
      Quickshell.execDetached([cliPath, "open", p])
      return
    }
    Quickshell.execDetached(["uwsm-app", "--", "folio", p])
  }

  function pause() {
    if (!installed || controlProcess.running) return
    _desired = 0
    _controlOutput = ""
    _controlError = ""
    controlProcess.command = [cliPath, "pause"]
    controlProcess.running = true
  }

  function resume() {
    if (!installed || controlProcess.running) return
    _desired = 1
    _controlOutput = ""
    _controlError = ""
    if (!running) {
      Quickshell.execDetached([desktopPath, "--minimized"])
    }
    controlProcess.command = [cliPath, "resume"]
    controlProcess.running = true
  }

  function toggleRunning() {
    if (active) pause()
    else resume()
  }

  function syncNow() {
    if (!installed || !authenticated || syncProcess.running) return
    syncing = true
    _syncOutput = ""
    _syncError = ""
    actionStatus = tr("syncRequested")
    syncProcess.command = [cliPath, "sync"]
    syncProcess.running = true
  }

  Timer {
    interval: 2500
    repeat: true
    running: root.panelOpen && root.authenticated
    onTriggered: root.refresh(true)
  }

  Timer {
    id: refreshTimer
    interval: root.refreshIntervalSec * 1000
    repeat: true
    running: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    id: delayedRefresh
    interval: 900
    repeat: false
    onTriggered: root.refresh()
  }

  Timer {
    id: actionStatusTimer
    interval: 2400
    repeat: false
    onTriggered: root.actionStatus = ""
  }

  Timer {
    id: settleTimer
    property int ticks: 0
    interval: 1200
    repeat: true
    running: false
    onTriggered: {
      settleTimer.ticks += 1
      root.refresh()
      if (settleTimer.ticks >= 3) {
        settleTimer.ticks = 0
        settleTimer.running = false
        root._desired = -1
      }
    }
  }

  Process {
    id: statusProcess
    running: false
    command: []
    stdout: StdioCollector { id: statusStdout; waitForEnd: true; onStreamFinished: root._statusOutput = text }
    stderr: StdioCollector { id: statusStderr; waitForEnd: true; onStreamFinished: root._statusError = text }
    onExited: function(exitCode) {
      root.refreshing = false
      var stdout = String(statusStdout.text || root._statusOutput || "")
      var stderr = String(statusStderr.text || root._statusError || "")
      if (exitCode === 0) root.applyStatus(stdout)
      else root.lastError = Model.sanitizeText(stderr || stdout || root.tr("statusReadFailed"), 140)
      if (root._fullRefreshPending) root.refresh()
    }
  }

  Process {
    id: controlProcess
    running: false
    command: []
    stdout: StdioCollector { id: controlStdout; waitForEnd: true; onStreamFinished: root._controlOutput = text }
    stderr: StdioCollector { id: controlStderr; waitForEnd: true; onStreamFinished: root._controlError = text }
    onExited: function(exitCode) {
      var stdout = String(controlStdout.text || root._controlOutput || "")
      var stderr = String(controlStderr.text || root._controlError || "")
      if (exitCode !== 0) {
        root._desired = -1
        root.lastError = Model.sanitizeText(stderr || stdout || root.tr("commandFailed"), 140)
        root.actionStatus = root.lastError
      } else {
        root.lastError = ""
        root.actionStatus = ""
      }
      settleTimer.ticks = 0
      settleTimer.restart()
      delayedRefresh.restart()
    }
  }

  Process {
    id: syncProcess
    running: false
    command: []
    stdout: StdioCollector { id: syncStdout; waitForEnd: true; onStreamFinished: root._syncOutput = text }
    stderr: StdioCollector { id: syncStderr; waitForEnd: true; onStreamFinished: root._syncError = text }
    onExited: function(exitCode) {
      root.syncing = false
      var stdout = String(syncStdout.text || root._syncOutput || "")
      var stderr = String(syncStderr.text || root._syncError || "")
      if (exitCode !== 0) {
        root.lastError = Model.sanitizeText(stderr || stdout || root.tr("commandFailed"), 140)
        root.actionStatus = ""
      } else {
        root.lastError = ""
        root.actionStatus = root.tr("syncComplete")
        actionStatusTimer.restart()
      }
      root.refresh()
    }
  }
}
