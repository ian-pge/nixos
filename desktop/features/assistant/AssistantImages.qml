import QtQuick
import Quickshell.Widgets
import "../../ui"
import "../../ui/Theme.js" as Theme

// Images of a message, or the pasted images waiting in the composer. One image
// keeps its proportions; several become square tiles. A click asks the
// panel to open an image; in the composer, a cross removes it.
Flow {
  id: root
  property var urls: []
  property real maxWidth: 360
  property real tileSize: 140
  property bool removable: false
  property color accent: Theme.usageAccent
  readonly property bool single: urls.length === 1 && !removable
  signal openRequested(string url)
  signal removeRequested(int index)
  objectName: "assistantImages"
  visible: urls.length > 0
  spacing: 6
  width: Math.min(maxWidth, wantedWidth)
  // Width / height of a single image, known once it has loaded.
  property real singleRatio: 1
  readonly property real singleWidth: Math.min(maxWidth, 260 * Math.max(0.4, singleRatio))
  readonly property real wantedWidth: !urls.length ? 0
    : single ? singleWidth
    : Math.min(maxWidth, urls.length * (tileSize + spacing) - spacing)

  Repeater {
    id: repeater
    model: root.urls
    // ClippingRectangle rounds the picture's corners too, not only the frame.
    ClippingRectangle {
      id: tile
      required property string modelData
      required property int index
      objectName: "assistantImage"
      readonly property real naturalRatio: picture.implicitHeight > 0 ? picture.implicitWidth / picture.implicitHeight : 1
      onNaturalRatioChanged: if (index === 0) root.singleRatio = naturalRatio
      width: root.single ? root.singleWidth : root.tileSize
      height: root.single ? width / Math.max(0.2, root.singleRatio) : root.tileSize
      radius: 12
      color: Theme.surfaceRaised
      Image {
        id: picture
        objectName: "assistantImagePicture"
        anchors.fill: parent
        source: tile.modelData
        asynchronous: true
        cache: true
        fillMode: root.single ? Image.PreserveAspectFit : Image.PreserveAspectCrop
        sourceSize: Qt.size(Math.ceil(parent.width * 2 * Screen.devicePixelRatio), 0)
        smooth: true
      }
      Icon {
        anchors.centerIn: parent
        visible: picture.status !== Image.Ready
        name: picture.status === Image.Error ? "image-off" : "image"
        size: 24
        color: Theme.inactive
      }
      Rectangle {
        anchors.fill: parent
        radius: tile.radius
        color: "transparent"
        border { width: 1; color: Qt.alpha(root.accent, mouse.containsMouse ? 0.6 : 0.18) }
      }
      MouseArea {
        id: mouse
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onClicked: root.openRequested(tile.modelData)
      }
      Rectangle {
        objectName: "assistantImageRemove"
        visible: root.removable
        anchors { top: parent.top; right: parent.right; margins: 4 }
        width: 22; height: 22; radius: 11
        color: Qt.alpha(Theme.background, removeMouse.containsMouse ? 0.95 : 0.8)
        Icon { anchors.centerIn: parent; name: "x"; size: 14; color: Theme.foreground }
        MouseArea {
          id: removeMouse
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onClicked: root.removeRequested(tile.index)
        }
      }
    }
  }
}
