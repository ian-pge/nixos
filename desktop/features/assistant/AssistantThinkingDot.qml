import QtQuick
import QtQuick.Controls

// Mode indicator beside the composer: green for the fast mode, red for the
// deep one. A click toggles between the two, like Ctrl+L.
AbstractButton {
  id: root
  objectName: "assistantThinkingDot"
  property color color: "#a6da95"
  property string level: ""
  implicitWidth: 22; implicitHeight: 22
  focusPolicy: Qt.NoFocus
  hoverEnabled: true
  Accessible.name: "Mode: " + level + " · Ctrl+L to switch"
  ToolTip.visible: hovered; ToolTip.delay: 600
  ToolTip.text: "Mode: " + level + " (Ctrl+L)"
  background: null
  contentItem: Item {
    Rectangle {
      anchors.centerIn: parent
      width: root.width * (root.hovered ? 1.1 : 1); height: width; radius: width / 2
      color: root.color
      antialiasing: true
      Behavior on color { ColorAnimation { duration: 160 } }
    }
  }
}
