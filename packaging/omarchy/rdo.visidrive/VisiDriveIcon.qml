import QtQuick
import QtQuick.Shapes
import qs.Commons
import qs.Commons as Commons

Item {
  id: root

  property real iconSize: Style.font.icon
  readonly property real aspectRatio: 1.15
  property real artworkScale: 0.94
  property color color: Commons.Color.foreground

  width: iconSize * aspectRatio
  height: iconSize
  implicitWidth: iconSize * aspectRatio
  implicitHeight: iconSize

  Shape {
    anchors.fill: parent
    antialiasing: true
    layer.enabled: true
    layer.samples: 4
    scale: root.artworkScale

    // Left arm of the VisiDrive "V" mark
    ShapePath {
      fillColor: "transparent"
      strokeColor: root.color
      strokeWidth: Math.max(1.8, root.height * 0.14)
      capStyle: ShapePath.RoundCap
      joinStyle: ShapePath.RoundJoin
      startX: root.width * 0.17
      startY: root.height * 0.16
      PathLine { x: root.width * 0.50; y: root.height * 0.64 }
      PathLine { x: root.width * 0.83; y: root.height * 0.16 }
    }

    // Drive base bar underneath the chevron
    ShapePath {
      fillColor: "transparent"
      strokeColor: root.color
      strokeWidth: Math.max(1.8, root.height * 0.13)
      capStyle: ShapePath.RoundCap
      startX: root.width * 0.22
      startY: root.height * 0.84
      PathLine { x: root.width * 0.78; y: root.height * 0.84 }
    }
  }
}
