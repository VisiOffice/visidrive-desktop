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

    // Left skewed bar of the VisiOffice mark (skewX(-13deg), tan(13deg) ~= 0.231)
    ShapePath {
      fillColor: root.color
      strokeColor: "transparent"
      strokeWidth: 0
      startX: root.width * 0.24
      startY: root.height * 0.14
      PathLine { x: root.width * 0.55; y: root.height * 0.14 }
      PathLine { x: root.width * 0.41; y: root.height * 0.86 }
      PathLine { x: root.width * 0.10; y: root.height * 0.86 }
      PathLine { x: root.width * 0.24; y: root.height * 0.14 }
    }

    // Right skewed bar (lighter tone matching the VisiOffice two-bar mark)
    ShapePath {
      fillColor: Qt.alpha(root.color, 0.55)
      strokeColor: "transparent"
      strokeWidth: 0
      startX: root.width * 0.61
      startY: root.height * 0.14
      PathLine { x: root.width * 0.92; y: root.height * 0.14 }
      PathLine { x: root.width * 0.78; y: root.height * 0.86 }
      PathLine { x: root.width * 0.47; y: root.height * 0.86 }
      PathLine { x: root.width * 0.61; y: root.height * 0.14 }
    }
  }
}
