import QtQuick
import QtQuick.Shapes
import QtQuick.Controls as Controls
import Local.LiquidGlass
import "../ui"
import "../ui/Theme.js" as Theme

// The filled portion starts at noon and grows clockwise with the value.
// With `dualRing`, a thinner inner ring shows `innerValue` (a second quota
// window) and the logo shrinks to stay clear of it.
Item {
  id: root
  property string iconName: ""
  property url logoSource: ""
  property string badgeText: ""
  property string label: ""
  property string actionHint: ""
  property string tooltipOverride: ""
  property var value: null
  property color accent: Theme.foreground
  property bool interactive: false
  property bool forceHovered: false
  property bool dimmed: false
  property bool muted: false
  property bool charging: false
  property bool attention: false
  readonly property bool hovered: forceHovered || (interactive && pointer.containsMouse)
  readonly property bool known: typeof value === "number" && isFinite(value)
  readonly property real fraction: known ? Math.max(0, Math.min(100, value)) / 100 : 0
  readonly property string tooltipText: tooltipOverride || ((known ? Math.round(value) + "%" : "—")
    + (actionHint ? "\n" + actionHint : ""))
  property string accessibleText: label + " · "
    + (known ? Math.round(value) + "%" : "Unavailable")
    + (charging ? " · Charging" : muted ? " · Muted" : "")
  readonly property color indicatorColor: dimmed ? Qt.alpha(accent, Theme.barDimmedOpacity)
    : (known || charging || attention) && !muted ? accent : Theme.inactive
  property real displayedFraction: fraction
  Behavior on displayedFraction {
    enabled: root.known
    NumberAnimation { duration: 180; easing.type: Easing.OutCubic }
  }
  property bool dualRing: false
  property var innerValue: null
  property color innerAccent: accent
  readonly property bool innerKnown: typeof innerValue === "number" && isFinite(innerValue)
  readonly property real innerFraction: innerKnown ? Math.max(0, Math.min(100, innerValue)) / 100 : 0
  readonly property color innerColor: innerKnown && !muted ? innerAccent : Theme.inactive
  property real displayedInnerFraction: innerFraction
  Behavior on displayedInnerFraction {
    enabled: root.innerKnown
    NumberAnimation { duration: 180; easing.type: Easing.OutCubic }
  }
  readonly property real logoSize: dualRing ? Theme.barSize(13) : Theme.barIconSize

  implicitWidth: Theme.barSize(32)
  implicitHeight: Theme.barSize(32)
  Accessible.role: interactive ? Accessible.Button : Accessible.Indicator
  Accessible.name: accessibleText
  Accessible.description: actionHint
  signal leftClicked()
  signal rightClicked()
  signal wheelUp()
  signal wheelDown()

  Rectangle {
    objectName: "dialHighlight"
    anchors.fill: parent
    radius: width / 2
    color: root.hovered
      ? Qt.alpha(root.accent, Theme.barSelectionOpacity) : "transparent"
    Behavior on color { ColorAnimation { duration: 160 } }
  }
  Shape {
    anchors.fill: parent
    preferredRendererType: Shape.CurveRenderer
    ShapePath {
      fillColor: "transparent"
      strokeColor: Qt.alpha(root.indicatorColor, Theme.barTrackOpacity)
      strokeWidth: 2 * Theme.barScale
      strokeStyle: root.known ? ShapePath.SolidLine : ShapePath.DashLine
      dashPattern: [1, 2]
      PathAngleArc {
        centerX: root.width / 2; centerY: root.height / 2
        radiusX: 13 * Theme.barScale; radiusY: 13 * Theme.barScale
        startAngle: -90; sweepAngle: 360
      }
    }
    ShapePath {
      fillColor: "transparent"
      strokeColor: root.known && root.displayedFraction > 0 ? root.indicatorColor : "transparent"
      strokeWidth: 2 * Theme.barScale
      capStyle: ShapePath.FlatCap
      PathAngleArc {
        objectName: "dialLevelArc"
        centerX: root.width / 2; centerY: root.height / 2
        radiusX: 13 * Theme.barScale; radiusY: 13 * Theme.barScale
        startAngle: -90
        sweepAngle: 360 * root.displayedFraction
      }
    }
    ShapePath {
      fillColor: "transparent"
      strokeColor: root.dualRing ? Qt.alpha(root.innerColor, 0.22) : "transparent"
      strokeWidth: 1.5 * Theme.barScale
      strokeStyle: root.innerKnown ? ShapePath.SolidLine : ShapePath.DashLine
      dashPattern: [1, 2]
      PathAngleArc {
        centerX: root.width / 2; centerY: root.height / 2
        radiusX: 10 * Theme.barScale; radiusY: 10 * Theme.barScale
        startAngle: -90; sweepAngle: 360
      }
    }
    ShapePath {
      fillColor: "transparent"
      strokeColor: root.dualRing && root.innerKnown && root.displayedInnerFraction > 0 ? root.innerColor : "transparent"
      strokeWidth: 1.5 * Theme.barScale
      capStyle: ShapePath.FlatCap
      PathAngleArc {
        objectName: "dialInnerLevelArc"
        centerX: root.width / 2; centerY: root.height / 2
        radiusX: 10 * Theme.barScale; radiusY: 10 * Theme.barScale
        startAngle: -90
        sweepAngle: 360 * root.displayedInnerFraction
      }
    }
  }
  Icon {
    objectName: "dialIcon"
    x: (root.width - width) / 2
    y: (root.height - height) / 2 - (root.badgeText !== "" ? Theme.barSize(3) : 0)
    visible: root.logoSource.toString() === ""
    name: root.iconName
    color: root.charging ? root.accent : root.indicatorColor
    size: Theme.barIconSize
  }
  Image {
    objectName: "dialLogo"
    x: (root.width - width) / 2
    y: (root.height - height) / 2 - (root.badgeText !== "" ? Theme.barSize(3) : 0)
    visible: root.logoSource.toString() !== ""
    width: root.logoSize; height: width
    source: root.logoSource
    sourceSize: Qt.size(width * Screen.devicePixelRatio, height * Screen.devicePixelRatio)
    fillMode: Image.PreserveAspectFit
    opacity: root.known ? 1 : 0.5
  }
  Text {
    objectName: "dialBadge"
    anchors.horizontalCenter: parent.horizontalCenter
    y: Theme.barSize(20)
    visible: root.badgeText !== ""
    text: root.badgeText
    color: root.indicatorColor
    font.family: "Ubuntu"
    font.pixelSize: Theme.barSize(8)
    font.bold: true
  }
  MouseArea {
    id: pointer
    objectName: "dialPointer"
    anchors.fill: parent
    hoverEnabled: true
    acceptedButtons: root.interactive ? Qt.LeftButton | Qt.RightButton : Qt.NoButton
    cursorShape: root.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor
    onClicked: mouse => {
      if (mouse.button === Qt.RightButton) root.rightClicked();
      else root.leftClicked();
    }
    onWheel: wheel => {
      if (!root.interactive) { wheel.accepted = false; return; }
      if (wheel.angleDelta.y > 0) root.wheelUp();
      else if (wheel.angleDelta.y < 0) root.wheelDown();
    }
  }
  Controls.ToolTip {
    objectName: "dialTooltip"
    parent: root
    visible: pointer.containsMouse
    delay: 400
    x: (root.width - width) / 2
    y: root.height + 8
    text: root.tooltipText
    contentItem: Text {
      text: root.tooltipText
      color: Theme.foreground
      font.family: "Ubuntu Nerd Font"
      font.pixelSize: Theme.barSize(13)
    }
    background: Rectangle {
      color: Theme.surfaceRaised; radius: 8
      // The compositor only paints registered glass regions on this surface.
      // ToolTip lives outside the bar's capsules, so it needs its own region.
      GlassShape {
        objectName: "dialTooltipGlassShape"
        anchors.fill: parent; radius: parent.radius
        enabled: GlassState.enabled
      }
    }
  }
}
