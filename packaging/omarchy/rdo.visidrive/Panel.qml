import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "rdo.visidrive"
  ipcTarget: "rdo.visidrive"
  manageIpc: false

  readonly property Item panelFlick: panel.loadedContent ? panel.loadedContent.panelFlick : null
  readonly property Item fileColumn: panel.loadedContent ? panel.loadedContent.fileColumn : null

  property string focusSection: "login"
  property int fileIndex: 0
  property bool cursorActive: false

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property bool hasAlert: visidrive.authenticated && (visidrive.bulkDeletePaused !== "" || visidrive.conflictCount > 0)
  readonly property color iconColor: hasAlert ? urgent : (visidrive.authenticated && visidrive.active ? foreground : dim)
  readonly property color barIconColor: hasAlert ? urgent : (visidrive.authenticated && visidrive.active ? barForeground : Qt.darker(barForeground, 1.55))
  readonly property string toggleHint: visidrive.active ? strings.t("pauseSyncing") : strings.t("resumeSyncing")
  readonly property bool headerHasCursor: cursorActive && focusSection === "header" && visidrive.installed

  readonly property string heroMetaText: {
    if (!visidrive.authenticated) return strings.t("notSignedIn")
    if (visidrive.bulkDeletePaused !== "") return strings.t("actionNeeded")
    if (visidrive.syncing) return strings.t("syncing")
    if (visidrive.paused) return strings.t("syncingPaused")
    if (!visidrive.running) return strings.t("notRunning")
    return strings.t("upToDate")
  }

  function ensureCursor() {
    if (!visidrive.authenticated) {
      focusSection = "login"
      fileIndex = 0
      return
    }
    if (visidrive.files.length === 0) {
      focusSection = "header"
      fileIndex = 0
      return
    }
    if (focusSection !== "files" && focusSection !== "header") focusSection = "files"
    if (fileIndex >= visidrive.files.length) fileIndex = Math.max(0, visidrive.files.length - 1)
    if (fileIndex < 0) fileIndex = 0
  }

  function moveCursor(dx, dy) {
    cursorActive = true
    ensureCursor()
    if (dy === 0) return
    if (focusSection === "header") {
      if (dy > 0 && visidrive.files.length > 0) {
        focusSection = "files"
        fileIndex = 0
        scrollCursorIntoView()
      }
      return
    }
    if (focusSection === "files") {
      if (dy < 0 && fileIndex === 0) {
        setHeaderCursor()
        return
      }
      fileIndex = Math.max(0, Math.min(visidrive.files.length - 1, fileIndex + dy))
      scrollCursorIntoView()
    }
  }

  function setHeaderCursor() {
    cursorActive = true
    focusSection = "header"
    if (panelFlick) panelFlick.contentY = 0
  }

  function toggleRunning() {
    if (visidrive.installed && !visidrive.busy) visidrive.toggleRunning()
  }

  function activateCursor() {
    ensureCursor()
    if (focusSection === "login") visidrive.login()
    else if (focusSection === "header") toggleRunning()
    else if (focusSection === "files") visidrive.openFile(selectedFile())
  }

  function selectedFile() {
    if (visidrive.files.length === 0) return null
    return visidrive.files[Math.max(0, Math.min(fileIndex, visidrive.files.length - 1))]
  }

  function setFileCursor(index) {
    cursorActive = true
    focusSection = "files"
    fileIndex = index
    scrollCursorIntoView()
  }

  function scrollItemIntoView(item) {
    if (!panelFlick || !item) return
    Qt.callLater(function() {
      if (!item) return
      var margin = Style.space(6)
      var point = item.mapToItem(panelFlick.contentItem, 0, 0)
      var top = point.y
      var bottom = top + item.height
      var viewTop = panelFlick.contentY
      var viewBottom = viewTop + panelFlick.height
      var maxY = Math.max(0, panelFlick.contentHeight - panelFlick.height)
      if (top < viewTop + margin) panelFlick.contentY = Math.max(0, top - margin)
      else if (bottom > viewBottom - margin) panelFlick.contentY = Math.min(maxY, bottom + margin - panelFlick.height)
    })
  }

  function scrollCursorIntoView() {
    if (focusSection === "files" && fileColumn && fileIndex >= 0 && fileIndex < fileColumn.children.length) {
      scrollItemIntoView(fileColumn.children[fileIndex])
    }
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onOpenedChanged: if (opened) {
    cursorActive = false
    if (panelFlick) panelFlick.contentY = 0
    visidrive.refresh()
    Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
  }
  onFileIndexChanged: scrollCursorIntoView()

  Service {
    id: visidrive
    panelOpen: root.opened
    settings: root.settings
    strings: strings
  }

  Connections {
    target: visidrive
    function onAuthenticatedChanged() { root.ensureCursor() }
    function onFilesChanged() { root.ensureCursor() }
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { visidrive.refresh(); return "ok" }
    function sync(): string { visidrive.syncNow(); return "ok" }
    function status(): string { return visidrive.statusText }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    iconComponent: Component {
      Item {
        VisiDriveIcon {
          x: (parent.width - width) / 2
          y: (parent.height - height) / 2
          iconSize: button.iconSize / aspectRatio
          artworkScale: 1
          color: root.barIconColor
          opacity: visidrive.authenticated && visidrive.active ? 1.0 : 0.65
        }
      }
    }
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) visidrive.refresh()
      else if (buttonCode === Qt.MiddleButton) visidrive.openApp()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(560))

    content: PanelKeyCatcher {
      id: keyCatcher
      property alias panelFlick: panelFlick
      property alias fileColumn: fileColumn
      implicitHeight: column.implicitHeight
      anchors.fill: parent
      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) { root.cursorActive = true; return }
        root.moveCursor(dx, dy)
      }
      onActivateRequested: if (root.cursorActive) root.activateCursor()
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "r" || t === "R") visidrive.refresh()
        else if (t === "s" || t === "S") visidrive.syncNow()
        else if (t === "p" || t === "P") root.toggleRunning()
        else if (t === "o" || t === "O") visidrive.openApp()
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: panelFlick.width
          spacing: Style.space(12)

          Item {
            id: header
            visible: visidrive.authenticated
            width: parent.width
            implicitHeight: hero.implicitHeight
            readonly property bool ringVisible: root.headerHasCursor
            function focusHero() { root.setHeaderCursor() }

            PanelHero {
              id: hero
              width: parent.width
              title: strings.t("title")
              meta: root.heroMetaText
              foreground: root.foreground
              fontFamily: root.fontFamily
              iconOpacity: visidrive.active ? 1.0 : 0.55
              iconComponent: Component {
                VisiDriveIcon {
                  iconSize: Style.font.display
                  color: root.iconColor
                }
              }

              trailingControl: Component {
                ToggleSwitch {
                  id: powerSwitch
                  visible: visidrive.installed
                  checked: visidrive.active
                  busy: visidrive.busy
                  hasCursor: header.ringVisible
                  foreground: hero.foreground
                  onHovered: function(on) { if (on) header.focusHero() }
                  onToggled: root.toggleRunning()

                  PanelToolTip {
                    visible: powerSwitch.containsMouse
                    text: Model.sanitizeText(root.toggleHint, 80)
                    fontFamily: hero.fontFamily
                  }
                }
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: visidrive.bulkDeletePaused !== ""
            width: parent.width
            text: visidrive.bulkDeletePaused
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          Text {
            textFormat: Text.PlainText
            visible: visidrive.authenticated && visidrive.conflictCount > 0
            width: parent.width
            text: strings.tn("conflicts", visidrive.conflictCount).arg(Commons.I18n.formatNumber(visidrive.conflictCount))
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          Text {
            textFormat: Text.PlainText
            visible: visidrive.actionStatus !== "" || visidrive.lastError !== ""
            width: parent.width
            text: visidrive.actionStatus !== "" ? visidrive.actionStatus : visidrive.lastError
            color: visidrive.lastError !== "" && visidrive.actionStatus === "" ? root.urgent : root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          LoginButton {
            visible: !visidrive.authenticated
            width: parent.width
          }

          Column {
            visible: visidrive.authenticated
            width: parent.width
            spacing: Style.space(8)

            InfoPair {
              label: strings.t("stored")
              value: Model.usageText(visidrive.usedBytes, visidrive.quotaBytes, visidrive.quotaKnown, function(k) { return strings.t(k) }, Commons.I18n.formatNumber)
            }

            Rectangle {
              visible: visidrive.quotaKnown && visidrive.quotaBytes > 0
              width: parent.width
              height: Math.max(Style.space(4), 4)
              radius: height / 2
              color: Qt.alpha(root.foreground, 0.14)

              Rectangle {
                width: Math.max(parent.height, parent.width * Math.min(1, visidrive.usagePercent / 100.0))
                height: parent.height
                radius: height / 2
                color: visidrive.usagePercent >= 90 ? root.urgent : root.foreground

                Behavior on width {
                  NumberAnimation { duration: Style.duration(180); easing.type: Easing.Bezier; easing.bezierCurve: Style.easeOut }
                }
              }
            }

            RowLayout {
              width: parent.width
              spacing: Style.space(8)

              QuickButton {
                Layout.fillWidth: true
                label: strings.t("syncNow")
                enabled: !visidrive.busy
                onClicked: visidrive.syncNow()
              }
              QuickButton {
                Layout.fillWidth: true
                label: strings.t("openFolder")
                onClicked: { root.close(); visidrive.openFolder() }
              }
              QuickButton {
                Layout.fillWidth: true
                label: strings.t("openApp")
                onClicked: { root.close(); visidrive.openApp() }
              }
            }
          }

          PanelSeparator {
            visible: visidrive.authenticated
            foreground: root.foreground
          }

          Column {
            visible: visidrive.authenticated
            width: parent.width
            spacing: Style.space(10)

            PanelSectionHeader {
              text: strings.t("recentFiles")
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Text {
              visible: visidrive.files.length === 0
              width: parent.width
              text: strings.t("noFiles")
              textFormat: Text.PlainText
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
            }

            Column {
              id: fileColumn
              visible: visidrive.files.length > 0
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: visidrive.files
                FileRow {
                  required property var modelData
                  required property int index
                  width: fileColumn.width
                  file: modelData
                  rowIndex: index
                }
              }
            }
          }
        }
      }
    }
  }

  component QuickButton: Rectangle {
    id: qb
    property string label: ""
    signal clicked()

    implicitHeight: Style.space(28)
    radius: Style.radius ? Math.min(4, Style.radius) : 4
    color: qbMouse.pressed ? Qt.alpha(root.foreground, 0.18) : (qbMouse.containsMouse ? Qt.alpha(root.foreground, 0.12) : Qt.alpha(root.foreground, 0.06))
    border.width: 1
    border.color: Qt.alpha(root.foreground, 0.14)
    opacity: enabled ? 1.0 : 0.5

    Behavior on color {
      ColorAnimation { duration: Style.duration(120); easing.type: Easing.OutCubic }
    }

    Text {
      anchors.centerIn: parent
      textFormat: Text.PlainText
      text: qb.label
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      elide: Text.ElideRight
    }

    MouseArea {
      id: qbMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: qb.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: if (qb.enabled) qb.clicked()
    }
  }

  component LoginButton: CursorSurface {
    id: loginButton

    hasCursor: root.cursorActive && root.focusSection === "login"
    foreground: root.foreground

    implicitHeight: loginRow.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: visidrive.installed && !visidrive.busy ? Qt.PointingHandCursor : Qt.ArrowCursor
      enabled: visidrive.installed && !visidrive.busy
      onEntered: {
        root.cursorActive = true
        root.focusSection = "login"
      }
      onClicked: { root.close(); visidrive.login() }
    }

    RowLayout {
      id: loginRow
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(10)

      VisiDriveIcon {
        iconSize: Style.font.heading
        color: root.foreground
        Layout.alignment: Qt.AlignVCenter
      }

      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(1)

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: visidrive.installed ? strings.t("login") : strings.t("notInstalled")
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: visidrive.installed ? strings.t("loginHelp") : strings.t("installHelp")
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      PanelActionButton {
        iconText: "󰌋"
        foreground: root.foreground
        fontFamily: root.fontFamily
        enabled: visidrive.installed && !visidrive.busy
        Layout.alignment: Qt.AlignVCenter
        onClicked: { root.close(); visidrive.login() }
      }
    }
  }

  component FileRow: CursorSurface {
    id: fileRow
    property var file: null
    property int rowIndex: 0
    readonly property string fileName: file ? String(file.name || strings.t("untitled")) : strings.t("untitled")

    hasCursor: root.cursorActive && root.focusSection === "files" && root.fileIndex === rowIndex
    foreground: root.foreground

    implicitHeight: fileContent.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: root.setFileCursor(fileRow.rowIndex)
      onClicked: { root.close(); visidrive.openFile(fileRow.file) }
    }

    RowLayout {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(8)

      Text {
        textFormat: Text.PlainText
        text: Model.fileGlyph(fileRow.fileName)
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
        Layout.alignment: Qt.AlignVCenter
      }

      ColumnLayout {
        id: fileContent
        Layout.fillWidth: true
        spacing: Style.space(1)

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: fileRow.fileName
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: Model.fileMeta(fileRow.file, undefined, function(k) { return strings.t(k) }, Commons.I18n.formatNumber)
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }
    }
  }

  component InfoPair: Row {
    property string label: ""
    property string value: ""

    width: parent.width
    spacing: Style.space(8)

    InfoLabel { text: label }
    Item { width: Math.max(0, parent.width - parent.children[0].implicitWidth - parent.children[2].implicitWidth - parent.spacing * 2); height: 1 }
    InfoValue { text: value }
  }

  component InfoLabel: Text {
    textFormat: Text.PlainText
    color: root.foreground
    opacity: 0.6
    font.family: root.fontFamily
    font.pixelSize: Style.font.bodySmall
  }

  component InfoValue: Text {
    textFormat: Text.PlainText
    color: root.foreground
    font.family: root.fontFamily
    font.pixelSize: Style.font.bodySmall
    elide: Text.ElideRight
  }
}
