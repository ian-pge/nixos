import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import "../../ui"
import "../../ui/Theme.js" as Theme
import "./BeeperFormat.js" as Format

Rectangle {
  id: root
  objectName: "beeperMessageSearchBar"
  required property var controller
  property bool locating: false
  property color accent: Theme.secondary
  readonly property bool browsing: resultKeys.activeFocus
  readonly property bool editing: field.activeFocus || browsing
  readonly property bool compact: width < 300
  readonly property string briefCounter: controller.errorText || !controller.query.trim() ? ""
    : locating || controller.loading ? "…"
    : (controller.index >= 0 ? (controller.index + 1) + "/" : "") + controller.results.length + (controller.hasMore ? "+" : "")
  property alias input: field
  signal acceptRequested()
  signal closeRequested()
  implicitHeight: column.implicitHeight + 8
  visible: controller.opened
  z: 1
  color: Theme.surface; radius: 18
  function edit() { field.forceActiveFocus(); field.selectAll(); }
  function browse(delta = 0) {
    if (!controller.query.trim() || field.inputMethodComposing) return;
    if (!controller.results.length && !controller.searching) return;
    resultKeys.forceActiveFocus();
    if (!controller.results.length) controller.search();
    else if (delta) controller.move(delta, false);
  }
  Connections {
    target: root.controller
    function onLoadingChanged() {
      if (root.browsing && !root.controller.loading && !root.controller.results.length)
        field.forceActiveFocus();
    }
  }
  function handleKeys(event, inList) {
    if (field.inputMethodComposing || event.modifiers & (Qt.MetaModifier | Qt.AltModifier)) return;
    const key = event.key, ctrl = event.modifiers & Qt.ControlModifier;
    if (key === Qt.Key_Escape) root.closeRequested();
    else if (key === Qt.Key_Tab || key === Qt.Key_Backtab) {
      if (inList) field.forceActiveFocus();
      else browse();
    } else if (key === Qt.Key_Down || key === Qt.Key_Up || ((inList || ctrl) && (key === Qt.Key_J || key === Qt.Key_K))) {
      browse(key === Qt.Key_Down || key === Qt.Key_J ? 1 : -1);
    } else if (!inList || ctrl) return;
    else if (key === Qt.Key_Enter || key === Qt.Key_Return) {
      if (!event.isAutoRepeat) root.acceptRequested();
    } else if (key === Qt.Key_Slash) edit();
    event.accepted = true;
  }
  // Keep the keyboard target alive across page loads and empty results.
  Item { id: resultKeys; Keys.onPressed: event => root.handleKeys(event, true) }
  ColumnLayout {
    id: column
    anchors { left: parent.left; right: parent.right; top: parent.top; margins: 4 }
    spacing: 4
    RowLayout {
      Layout.fillWidth: true; spacing: 8
      TextField {
        id: field
        objectName: "beeperMessageSearchInput"
        Layout.fillWidth: true; Layout.minimumWidth: 0
        implicitHeight: 40
        text: root.controller.query
        placeholderText: root.compact ? "Search…" : "Search in this conversation…"
        color: Theme.foreground; placeholderTextColor: Theme.inactive
        selectionColor: Qt.alpha(root.accent, 0.4); selectedTextColor: Theme.foreground
        font { family: "Ubuntu Nerd Font"; pixelSize: Theme.beeperFont.control }
        leftPadding: 38; selectByMouse: true; background: null
        Icon {
          anchors { left: parent.left; leftMargin: 12; verticalCenter: parent.verticalCenter }
          name: "search"; size: 17; color: field.activeFocus ? root.accent : Theme.secondary
        }
        onTextEdited: root.controller.query = text
        onAccepted: if (!inputMethodComposing) root.acceptRequested()
        Keys.onPressed: event => root.handleKeys(event, false)
      }
      Text {
        objectName: "beeperMessageSearchCounter"
        text: root.compact ? root.briefCounter : root.locating ? "Loading history…" : root.controller.counter
        color: Theme.secondary
        font { family: "Ubuntu Nerd Font"; pixelSize: Theme.beeperFont.caption }
      }
      BeeperButton {
        iconName: "x"; accent: root.accent
        implicitWidth: 32; implicitHeight: 32
        Accessible.name: "Close conversation search"
        onClicked: root.closeRequested()
      }
    }
    Text {
      Layout.fillWidth: true; Layout.leftMargin: 12; Layout.rightMargin: 12
      visible: !!root.controller.errorText
      text: root.controller.errorText; color: Theme.error; wrapMode: Text.Wrap
      font { family: "Ubuntu Nerd Font"; pixelSize: Theme.beeperFont.caption }
    }
  }

  // A sibling of the input inside the panel's own layer surface. The popup
  // follows the opening animation without displacing the history or its anchor.
  Loader {
    id: popup
    active: root.visible && root.editing && root.controller.results.length > 0
    anchors { left: parent.left; right: parent.right; top: parent.bottom; topMargin: 8 }
    sourceComponent: Rectangle {
      id: sheet
      objectName: "beeperSearchPopup"
      readonly property int rowHeight: 82
      readonly property int maxRows: Math.max(1, Math.min(5, Math.floor((root.parent.height * 0.65 - 52) / rowHeight)))
      readonly property bool more: root.controller.hasMore
      readonly property int selected: root.controller.index
      implicitHeight: Math.min(Math.max(0, root.parent.height - root.height - 18),
        Math.min(maxRows, matches.count) * rowHeight + (more && matches.count < maxRows ? 40 : 0) + 52)
      radius: 18; color: Theme.surface
      clip: true
      MouseArea { anchors.fill: parent }
      function reveal() {
        if (selected < 0 || selected >= matches.count) return;
        wheel.reset(); matches.cancelFlick();
        matches.positionViewAtIndex(selected, ListView.Contain);
      }
      Timer { id: revealTimer; interval: 0; running: true; onTriggered: sheet.reveal() }
      onSelectedChanged: revealTimer.restart()
      onHeightChanged: revealTimer.restart()
      ListView {
        id: matches
        objectName: "beeperSearchResults"
        anchors { fill: parent; margins: 8; bottomMargin: 44 }
        clip: true; reuseItems: true
        model: root.controller.results.length
        currentIndex: -1; keyNavigationEnabled: false
        boundsBehavior: Flickable.StopAtBounds
        acceptedButtons: Qt.NoButton
        ScrollBar.vertical: ScrollBar { id: scrollBar; policy: ScrollBar.AsNeeded }
        AcceleratedScroll { id: wheel; flickable: matches }
        onContentYChanged: {
          if (sheet.more && !root.controller.errorText && (moving || wheel.driving || scrollBar.pressed)
              && contentY + height >= originY + contentHeight - sheet.rowHeight)
            root.controller.search(true);
        }
        delegate: Rectangle {
          id: hit
          required property int index
          readonly property var message: root.controller.results[index]
          readonly property bool selected: sheet.selected === index
          objectName: "beeperSearchHit-" + index
          width: matches.width - 6; height: sheet.rowHeight
          radius: 12
          color: selected ? Qt.alpha(root.accent, 0.18) : pointer.containsMouse ? Theme.surfaceRaised : "transparent"
          Rectangle {
            anchors { left: parent.left; verticalCenter: parent.verticalCenter; leftMargin: 5 }
            visible: hit.selected
            width: 3; height: 48; radius: 2; color: root.accent
          }
          Text {
            id: author
            anchors { left: parent.left; right: date.left; top: parent.top; leftMargin: 18; rightMargin: 8 }
            anchors.topMargin: Math.max(6, Math.round((hit.height - height - excerpt.height - 5) / 2))
            text: hit.message?.isSender ? "You" : hit.message?.senderName || root.controller.beeperData.currentChat?.title || "Contact"
            color: root.accent; textFormat: Text.PlainText; elide: Text.ElideRight
            font { family: "Ubuntu Nerd Font"; pixelSize: Theme.beeperFont.secondary; weight: Font.DemiBold }
          }
          Text {
            id: date
            objectName: "beeperSearchDate"
            anchors { right: parent.right; rightMargin: 14; baseline: author.baseline }
            text: {
              const stamp = hit.message?.timestamp;
              if (!stamp) return "";
              const time = new Date(typeof stamp === "number" && stamp < 100000000000 ? stamp * 1000 : stamp);
              return isNaN(time.getTime()) ? "" : Qt.formatDateTime(time, "dd MMM yyyy  HH:mm");
            }
            color: hit.selected ? Theme.foreground : Theme.secondary
            font { family: "Ubuntu Nerd Font"; pixelSize: Theme.beeperFont.caption }
          }
          Text {
            id: excerpt
            objectName: "beeperSearchExcerpt"
            anchors { left: author.left; right: date.right; top: author.bottom; topMargin: 5 }
            text: Format.searchExcerpt(hit.message, root.controller.query, Math.max(32, Math.floor(width / 4.5)))
            textFormat: Text.StyledText; wrapMode: Text.Wrap
            maximumLineCount: 2; elide: Text.ElideRight
            color: hit.selected ? Theme.selectedForeground : Theme.foreground
            font { family: "Ubuntu Nerd Font"; pixelSize: Theme.beeperFont.control }
          }
          MouseArea {
            id: pointer
            anchors.fill: parent; hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.controller.select(hit.index)
          }
        }
        footer: BeeperButton {
          objectName: "beeperSearchMore"
          visible: sheet.more; enabled: !root.controller.loading
          width: matches.width; height: visible ? 40 : 0
          focusPolicy: Qt.NoFocus
          text: root.controller.loading ? "Loading…" : root.controller.failedPage ? "Retry" : "Load older matches"
          onClicked: root.controller.search(true)
        }
      }
      Text {
        anchors { left: parent.left; right: parent.right; bottom: parent.bottom; margins: 14 }
        text: root.compact ? "Tab   ·   j / k   ·   Enter"
          : root.browsing ? "j / k  Move     Enter  Open     Tab  Edit" : "Tab  Browse     ↑ ↓  Move     Enter  Open"
        horizontalAlignment: Text.AlignHCenter; color: Theme.secondary
        font { family: "Ubuntu Nerd Font"; pixelSize: Theme.beeperFont.caption }
      }
    }
  }
}
