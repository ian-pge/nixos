pragma ComponentBehavior: Bound
import QtQuick
import "./Calendar.js" as Calendar
import "../../ui/Theme.js" as Theme
import "../../ui"

// Google Calendar events and Google Tasks of the selected day, above the weather.
Item {
  id: root
  property var items: []
  property string status: ""
  property string error: ""
  property bool loading: false
  property bool hasData: false
  readonly property int rowHeight: 26
  readonly property int maxRows: 5
  readonly property string message: items.length > 0 ? ""
    : status === "auth" && !hasData ? "Agenda Google non connecté · quickshell-agenda login"
    : !hasData && (loading || status === "") ? "Chargement de l’agenda…"
    : !hasData ? (error || "Agenda indisponible")
    : "Rien de prévu"
  // Half a row past the cap shows that the list scrolls.
  implicitHeight: items.length === 0 ? rowHeight
    : items.length > maxRows ? (maxRows + 0.5) * rowHeight : items.length * rowHeight

  onItemsChanged: agendaList.positionViewAtBeginning()

  Text {
    objectName: "agendaMessage"
    width: parent.width; height: root.rowHeight
    visible: root.items.length === 0
    text: root.message
    textFormat: Text.PlainText
    elide: Text.ElideRight
    color: root.status === "auth" && !root.hasData ? Theme.calendarSelected : Theme.secondary
    font.family: "Ubuntu Nerd Font"
    font.pixelSize: 11
    verticalAlignment: Text.AlignVCenter
  }

  ListView {
    id: agendaList
    objectName: "agendaItems"
    width: parent.width; height: parent.height
    visible: root.items.length > 0
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    model: root.items
    delegate: Item {
      id: row
      required property var modelData
      required property int index
      readonly property bool task: modelData.kind === "task"
      readonly property color accent: task ? Calendar.agendaTaskColor : Calendar.agendaColor(modelData.color)
      objectName: "agendaItem" + index
      width: agendaList.width; height: root.rowHeight

      Rectangle {
        visible: !row.task
        x: 5; y: 5; width: 3; height: parent.height - 10
        radius: 1.5
        color: row.accent
      }
      Icon {
        visible: row.task
        x: 0; y: (parent.height - height) / 2
        width: 13; height: 13; size: 11
        name: "circle"
        color: row.modelData.overdue ? Theme.error : row.accent
      }
      Text {
        x: 18; width: 76; height: parent.height
        text: Calendar.agendaTime(row.modelData)
        textFormat: Text.PlainText
        elide: Text.ElideRight
        color: row.modelData.overdue ? Theme.error : Theme.secondary
        font.family: "Ubuntu Nerd Font"
        font.pixelSize: 10
        verticalAlignment: Text.AlignVCenter
      }
      Text {
        x: 96; width: Math.max(0, sourceText.x - x - 8); height: parent.height
        text: row.modelData.title + (row.modelData.location ? "  · " + row.modelData.location : "")
        textFormat: Text.PlainText
        elide: Text.ElideRight
        color: Theme.foreground
        font.family: "Ubuntu Nerd Font"
        font.pixelSize: 12
        verticalAlignment: Text.AlignVCenter
      }
      Text {
        id: sourceText
        anchors.right: parent.right
        anchors.rightMargin: 6
        width: Math.min(implicitWidth, parent.width * 0.26); height: parent.height
        text: row.modelData.source ?? ""
        textFormat: Text.PlainText
        elide: Text.ElideRight
        color: Theme.inactive
        font.family: "Ubuntu Nerd Font"
        font.pixelSize: 9
        horizontalAlignment: Text.AlignRight
        verticalAlignment: Text.AlignVCenter
      }
    }
  }
  Rectangle {
    anchors.right: parent.right
    y: agendaList.visibleArea.yPosition * agendaList.height
    width: 3
    height: agendaList.visibleArea.heightRatio * agendaList.height
    radius: 1.5
    color: Theme.inactive
    visible: root.items.length > root.maxRows
  }
}
