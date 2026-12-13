import QtQuick
import "./Theme.js" as Theme

Rectangle {
  property bool selected: false
  property color accent: Theme.surfaceRaised
  property color idleColor: "transparent"

  radius: 10
  border.width: 0
  color: selected ? accent : idleColor
  Behavior on color {
    ColorAnimation { duration: 120; easing.type: Easing.OutCubic }
  }
}
