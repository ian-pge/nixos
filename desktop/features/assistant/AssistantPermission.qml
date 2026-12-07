import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import "../../ui"
import "../../ui/Theme.js" as Theme

// Centered confirmation overlay over the blurred chat. Displays only what the
// requested action will do; Enter accepts and Escape rejects (handled in panel).
Item {
  id: root
  objectName: "assistantPermissionOverlay"
  property var permission: null
  property color accent: Theme.usageAccent
  property real textScale: 1
  readonly property bool shown: !!permission
  visible: shown

  readonly property string toolName: permission?.toolName || ""
  readonly property string subtitle: permission?.subtitle || ""
  readonly property string titleText: permission?.title || toolName || "Confirmation"
  readonly property string detailText: permission?.detail || ""
  readonly property string matchKey: (toolName + " " + subtitle).toLowerCase()
  readonly property bool isDestructive: /delete|trash|remove|rm\b/.test(matchKey)
  readonly property bool isCommand: /run_command|bash|terminal/.test(matchKey)
  readonly property color tint: isDestructive ? Theme.error : accent
  readonly property string iconName: isDestructive ? "trash"
    : matchKey.includes("gmail") ? "mail"
    : matchKey.includes("calendar") ? "calendar"
    : matchKey.includes("tasks") ? "square-check"
    : isCommand ? "terminal"
    : /edit|write/.test(matchKey) ? "file-pen"
    : "shield-alert"
  readonly property real maxDetailHeight: Math.max(120, root.height - 200)

  Rectangle {
    anchors.fill: parent
    radius: 18
    color: Qt.alpha("#000000", 0.45)
  }

  MouseArea {
    anchors.fill: parent
    hoverEnabled: true
  }

  Rectangle {
    id: card
    objectName: "assistantPermission"
    anchors.centerIn: parent
    width: Math.min(Math.max(280, parent.width - 72), 560)
    height: Math.min(parent.height - 64, cardLayout.implicitHeight + 44)
    radius: 22
    color: Theme.surfaceRaised
    border.width: 1
    border.color: Qt.alpha(root.tint, 0.38)
    scale: root.shown ? 1 : 0.96
    opacity: root.shown ? 1 : 0
    Behavior on scale { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
    Behavior on opacity { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }

    ColumnLayout {
      id: cardLayout
      anchors { fill: parent; margins: 22 }
      spacing: 14

      RowLayout {
        Layout.fillWidth: true
        spacing: 14

        Rectangle {
          Layout.preferredWidth: 40; Layout.preferredHeight: 40
          Layout.alignment: Qt.AlignTop
          radius: 20
          color: Qt.alpha(root.tint, 0.14)
          Icon {
            anchors.centerIn: parent
            name: root.iconName
            size: 20
            color: root.tint
          }
        }

        ColumnLayout {
          Layout.fillWidth: true
          spacing: 3
          Text {
            objectName: "assistantPermissionTitle"
            Layout.fillWidth: true
            text: root.titleText
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            color: Theme.foreground
            font { family: "Ubuntu Nerd Font"; pixelSize: Math.round(19 * root.textScale); weight: Font.DemiBold }
          }
          Text {
            objectName: "assistantPermissionSubtitle"
            Layout.fillWidth: true
            visible: text !== ""
            text: root.subtitle
            textFormat: Text.PlainText
            elide: Text.ElideRight
            color: Theme.secondary
            font { family: "JetBrainsMono Nerd Font"; pixelSize: Math.round(13 * root.textScale) }
          }
        }
      }

      Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: visible ? Math.min(detailContent.implicitHeight + 24, root.maxDetailHeight) : 0
        Layout.maximumHeight: root.maxDetailHeight
        visible: root.detailText !== ""
        radius: 14
        color: Theme.surface

        Flickable {
          id: detailScroll
          anchors { fill: parent; margins: 12 }
          clip: true
          contentWidth: width
          contentHeight: detailContent.implicitHeight
          boundsBehavior: Flickable.StopAtBounds
          flickableDirection: Flickable.VerticalFlick
          ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

          TextEdit {
            id: detailContent
            objectName: "assistantPermissionDetail"
            width: detailScroll.width
            text: root.detailText
            textFormat: TextEdit.PlainText
            wrapMode: TextEdit.Wrap
            readOnly: true
            selectByMouse: true
            activeFocusOnPress: false
            color: Theme.foreground
            selectionColor: Qt.alpha(root.tint, 0.35)
            selectedTextColor: Theme.foreground
            font {
              family: root.isCommand ? "JetBrainsMono Nerd Font" : "Ubuntu Nerd Font"
              pixelSize: Math.round((root.isCommand ? 15 : 16) * root.textScale)
            }
          }
        }
      }
    }
  }
}
