import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import "../../ui"
import "../../ui/Theme.js" as Theme
import "./AssistantFormat.js" as Format

// Composer of the messenger, reduced to text: reset on the left, then the
// draft, then one action button (send · stop the reply).
Rectangle {
  id: root
  objectName: "assistantComposerSurface"
  required property var assistantData
  property bool active: false
  property bool expanded: false
  property bool vimEditing: true
  property real textSize: 18
  property color accent: Theme.usageAccent
  property alias input: composer
  readonly property string vimMode: vimEditor.mode
  readonly property bool sendMode: !!composer.text.trim() || assistantData.pendingImages.length > 0
  readonly property bool busy: assistantData.sending || assistantData.busy
  readonly property bool replyPending: assistantData.generating
  readonly property bool canReset: active && !busy && !composer.inputMethodComposing
    && (assistantData.messages.length > 0 || replyPending)
  signal submitRequested()
  signal copyRequested(string text)
  signal openRequested(string url)
  signal imageRequested(string url, var urls)
  implicitHeight: column.implicitHeight + 8
  color: Theme.surface
  // One line: a capsule whose round ends hold the buttons, centered at any text
  // size. Several lines: 24 px corners, the buttons concentric with the bottom ones.
  // Keep horizontal layout margins independent of lineCount/height so wrapping
  // near the end of line 1 can never widen the TextArea and oscillate back to 1 line.
  readonly property bool oneLine: !expanded && composer.lineCount <= 1 && !vimEditor.searching
    && !assistantData.pendingImages.length && !assistantData.pastingImage && !assistantData.queued
  radius: oneLine ? height / 2 : 24
  // Distance from the bottom edge to the buttons' centers, for the thinking dot.
  readonly property real buttonCenter: oneLine ? height / 2 : 24
  readonly property real capInset: oneLine ? Math.max(0, height / 2 - 24) : 0
  readonly property real singleLineInset: Math.max(0, (Math.max(40, Math.ceil(composerMetrics.height) + composer.topPadding + composer.bottomPadding) + 8) / 2 - 24)
  FontMetrics { id: composerMetrics; font: composer.font }

  readonly property bool queuing: replyPending || assistantData.sending
  readonly property bool showSend: sendMode && !assistantData.busy || !busy && !replyPending
  // With a draft: send, or queue it behind the running reply. Without one:
  // stop the reply, which also lets a queued message leave at once.
  function act() {
    if (sendMode) submitRequested();
    else if (replyPending) assistantData.stopReply();
  }

  ColumnLayout {
    id: column
    anchors { fill: parent; margins: 4 }
    spacing: 6
    // The message waiting for the running reply; Enter on an empty composer
    // stops the reply so it leaves now, the pencil takes it back for editing.
    RowLayout {
      objectName: "assistantQueued"
      Layout.fillWidth: true
      Layout.leftMargin: 18; Layout.rightMargin: 8; Layout.topMargin: 6
      Layout.preferredHeight: visible ? implicitHeight : 0
      visible: !!root.assistantData.queued
      spacing: 10
      Icon { name: "clock"; size: 16; color: root.accent }
      Text {
        objectName: "assistantQueuedText"
        Layout.fillWidth: true
        readonly property var message: root.assistantData.queued
        readonly property int imageCount: message?.images?.length || 0
        text: (message?.text || "").replace(/\s+/g, " ").trim()
          + (imageCount ? (message.text.trim() ? " · " : "") + imageCount + (imageCount > 1 ? " images" : " image") : "")
        textFormat: Text.PlainText
        elide: Text.ElideRight
        color: Theme.foreground
        font { family: "JetBrainsMono Nerd Font"; pixelSize: Math.max(12, root.textSize - 3) }
      }
      Button {
        id: editQueuedButton
        objectName: "assistantEditQueued"
        Layout.preferredWidth: 28; Layout.preferredHeight: 28
        focusPolicy: Qt.TabFocus
        Accessible.name: "Edit the queued message"
        ToolTip.visible: hovered; ToolTip.delay: 600
        ToolTip.text: "Edit the queued message"
        onClicked: { root.assistantData.editQueued(); composer.forceActiveFocus(); }
        background: Rectangle {
          radius: width / 2
          color: Qt.alpha(root.accent, editQueuedButton.down ? 0.28 : editQueuedButton.hovered || editQueuedButton.activeFocus ? 0.2 : 0)
        }
        contentItem: Icon { name: "pencil"; size: 15; color: root.accent }
      }
    }
    // Vim's / search line, aligned with the text after the reset button.
    // Pasted images, sent with the next message.
    Row {
      Layout.leftMargin: 14; Layout.rightMargin: 14; Layout.topMargin: 8
      Layout.preferredHeight: visible ? implicitHeight : 0
      visible: root.assistantData.pendingImages.length > 0 || root.assistantData.pastingImage
      spacing: 6
      AssistantImages {
        objectName: "assistantPendingImages"
        urls: root.assistantData.pendingImages.map(image => image.url)
        removable: true
        tileSize: 72
        maxWidth: column.width - 28
        accent: root.accent
        onRemoveRequested: index => root.assistantData.removePendingImage(index)
        onOpenRequested: url => root.imageRequested(url, urls)
      }
      Icon {
        visible: root.assistantData.pastingImage
        anchors.verticalCenter: parent.verticalCenter
        name: "loader-circle"; spinning: true; size: 20; color: root.accent
      }
    }
    VimSearchPrompt {
      vim: vimEditor
      Layout.fillWidth: true
      Layout.leftMargin: 54; Layout.rightMargin: 8; Layout.topMargin: 6
      Layout.preferredHeight: visible ? implicitHeight : 0
    }
    RowLayout {
      Layout.fillWidth: true; Layout.fillHeight: root.expanded; spacing: 4
      Button {
        id: resetButton
        objectName: "assistantReset"
        Layout.preferredWidth: 40; Layout.preferredHeight: 40
        Layout.alignment: root.oneLine ? Qt.AlignVCenter : Qt.AlignBottom
        transform: Translate { x: root.capInset }
        enabled: root.canReset
        focusPolicy: Qt.TabFocus
        Accessible.name: "Reset " + root.assistantData.title + " conversation and context"
        ToolTip.visible: hovered; ToolTip.delay: 600
        ToolTip.text: "Reset conversation (Ctrl+S) · Keep unsent draft"
        onClicked: root.assistantData.resetConversation()
        background: Rectangle {
          radius: width / 2
          color: Qt.alpha(root.accent, resetButton.down ? 0.28 : resetButton.hovered || resetButton.activeFocus ? 0.2 : 0.1)
        }
        contentItem: Icon {
          objectName: "assistantResetIcon"
          name: root.assistantData.resetting ? "loader-circle" : "broom"
          spinning: root.assistantData.resetting
          color: root.accent; size: 23
          opacity: resetButton.enabled || root.assistantData.resetting ? 1 : 0.45
        }
      }
      ScrollView {
        id: scroll
        Layout.fillWidth: true; Layout.preferredHeight: Math.max(40, Math.min(160, composer.implicitHeight))
        Layout.leftMargin: root.singleLineInset; Layout.rightMargin: root.singleLineInset
        Layout.fillHeight: root.expanded
        contentWidth: availableWidth
        ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
        Binding { target: scroll.contentItem; property: "boundsBehavior"; value: Flickable.StopAtBounds }
        Binding { target: scroll.contentItem; property: "flickableDirection"; value: Flickable.VerticalFlick }
        clip: true
        TextArea {
          id: composer
          objectName: "assistantComposer"
          height: Math.max(implicitHeight, scroll.availableHeight)
          text: root.assistantData.draftText
          placeholderText: "Ask " + root.assistantData.title + "…"
          // Outside Vim's insert mode, only Vim commands may edit the text.
          readOnly: !vimEditor.inserting
          leftPadding: 10; rightPadding: 6; topPadding: 7; bottomPadding: 6
          color: Theme.foreground; placeholderTextColor: Theme.inactive
          selectionColor: Qt.alpha(root.accent, 0.4); selectedTextColor: Theme.selectedForeground
          font { family: "JetBrainsMono Nerd Font"; pixelSize: root.textSize }
          wrapMode: TextEdit.Wrap; selectByMouse: true
          background: null
          cursorDelegate: Rectangle {
            id: caret
            objectName: "assistantComposerCursor"
            width: 3; radius: 1; color: Theme.textCursor
            property bool blinkOn: true
            opacity: composer.cursorVisible && !composer.readOnly && blinkOn ? 1 : 0
            // Typing or moving the caret keeps it solid; blinking resumes at rest.
            function restartBlink() { blinkOn = true; if (blink.running) blink.restart(); }
            Timer {
              id: blink
              interval: Math.max(1, Qt.styleHints.cursorFlashTime / 2); repeat: true
              running: composer.activeFocus && composer.cursorVisible && !composer.readOnly && Qt.styleHints.cursorFlashTime > 0
              onTriggered: caret.blinkOn = !caret.blinkOn
              onRunningChanged: caret.blinkOn = true
            }
            Connections {
              target: composer
              function onCursorRectangleChanged() { caret.restartBlink(); }
              function onCursorVisibleChanged() { caret.restartBlink(); }
              function onTextChanged() { caret.restartBlink(); }
            }
          }
          onTextChanged: if (activeFocus && text !== root.assistantData.draftText) root.assistantData.draftText = text
          Keys.onPressed: event => {
            if (vimEditor.handleKeyEvent(event)) return;
            if (Format.shouldSend(event.key, event.modifiers, inputMethodComposing)) {
              if (!event.isAutoRepeat) root.submitRequested();
              event.accepted = true;
            }
            // Ctrl+V pastes an image when the clipboard holds no text, as in the
            // messenger; Ctrl+Shift+V always pastes an image. Normal mode is
            // read-only, so canPaste is false there without meaning "no text".
            else if (event.key === Qt.Key_V && (event.modifiers & Qt.ControlModifier)
                && ((!canPaste && vimEditor.inserting) || (event.modifiers & Qt.ShiftModifier))) {
              root.assistantData.pasteImage();
              event.accepted = true;
            }
          }
        }
      }
      Button {
        id: actionButton
        objectName: "assistantAction"
        Layout.preferredWidth: 40; Layout.preferredHeight: 40
        Layout.alignment: root.oneLine ? Qt.AlignVCenter : Qt.AlignBottom
        transform: Translate { x: -root.capInset }
        enabled: !root.assistantData.busy && (root.sendMode ? !composer.inputMethodComposing : root.replyPending)
        focusPolicy: Qt.TabFocus
        readonly property string label: root.sendMode ? (root.queuing ? "Queue message" : "Send message")
          : root.assistantData.queued ? "Stop and send the queued message" : "Stop the reply"
        Accessible.name: label
        ToolTip.visible: hovered; ToolTip.delay: 600
        ToolTip.text: root.assistantData.busy ? "Please wait…" : label
        onClicked: root.act()
        background: Rectangle {
          radius: width / 2
          color: Qt.alpha(root.accent, actionButton.down ? 0.28 : actionButton.hovered || actionButton.activeFocus ? 0.2 : 0.1)
          Icon {
            objectName: "assistantStopIcon"
            anchors.centerIn: parent
            name: "square"; size: 16; color: root.accent
            visible: root.replyPending && !root.busy && !root.sendMode
          }
        }
        contentItem: Item {
          Icon {
            objectName: "assistantSendIcon"
            anchors.centerIn: parent; name: root.queuing ? "list-end" : "send"; size: 21
            color: root.accent
            opacity: root.showSend ? 1 : 0
          }
          Icon { anchors.centerIn: parent; visible: root.busy && !root.showSend; name: "loader-circle"; spinning: true; color: root.accent; size: 23 }
        }
      }
    }
  }
  AcceleratedScroll { flickable: scroll.contentItem }
  VimEditing {
    id: vimEditor
    objectName: "assistantComposerVim"
    target: composer
    active: root.vimEditing
    onSubmitRequested: root.submitRequested()
    onCopyRequested: text => root.copyRequested(text)
  }
}
