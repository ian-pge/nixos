import QtQuick
import QtQuick.Controls

// Mode indicator beside the composer: green for fast Hydrogen, red for deep
// Neon. A click toggles between the two modes, like Ctrl+Tab.
AbstractButton {
  id: root
  objectName: "assistantThinkingDot"
  property color color: "#a6da95"
  property string level: ""
  implicitWidth: 22; implicitHeight: 22
  focusPolicy: Qt.NoFocus
  hoverEnabled: true
  Accessible.name: "Mode: " + level + " · Ctrl+Tab to switch"
  ToolTip.visible: hovered; ToolTip.delay: 600
  ToolTip.text: "Mode: " + level + " (Ctrl+Tab)"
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
