import QtQuick
import QtQuick.Controls
import "../../ui"
import "../../ui/Theme.js" as Theme
import "./AssistantFormat.js" as Format

// One conversation bubble, in the messenger's visual language. Both roles use
// the backend's HTML in one selectable rich-text view: Markdown for replies,
// escaped literal text for the user's own messages.
Item {
  id: root
  required property var message
  property var mathRenderer: null
  property bool selected: false
  property real textScale: 1
  property real baseSize: 18
  property color accent: Theme.usageAccent
  property string assistantName: "Gemini"
  property string modelKey: "gemini"
  property string searchQuery: ""
  property bool currentMatch: false
  property real arrivalProgress: 1
  readonly property bool outgoing: !!message.isSender
  readonly property bool streaming: message.state === "generating"
  readonly property var permission: !outgoing && streaming ? (message.permission || null) : null
  readonly property var steps: !outgoing ? (message.steps || []) : []
  readonly property string messageID: message?.id || ""
  onMessageIDChanged: { stepsBox.manualState = 0; stepsBox.thoughtOpen = false; stepsBox.openStep = -1; }
  // The agent works but no reply text streams yet: before the first word and
  // during tool calls. The avatar breathes and the activity line pulses.
  readonly property bool thinking: !outgoing && streaming && !permission && message.thinking === true
  readonly property bool hasSteps: stepsBox.hasContent
  readonly property var images: message.images || []
  readonly property bool hasImages: images.length > 0
  // An empty reply only shows its steps or the permission prompt, not "…";
  // an image sent without text has no text line.
  readonly property bool hideBody: (thinking || !!permission || hasSteps) && (message.text || "") === "…"
    || outgoing && hasImages && !(message.text || "").trim()
  property real thinkingTime: 0
  FrameAnimation { running: root.thinking && root.visible; onTriggered: root.thinkingTime += frameTime }
  onThinkingChanged: if (!thinking) thinkingTime = 0
  readonly property string selectedText: body.copyText
  readonly property var links: outgoing ? [] : Format.links(message.html)
  signal selectedRequested()
  signal textSelectionStarted()
  signal openRequested(string url)
  signal imageRequested(string url)
  function clearTextSelection() { body.clearTextSelection(); }
  function playArrival() { arrival.stop(); arrivalProgress = 0; arrival.start(); }
  implicitHeight: column.implicitHeight + 4
  opacity: arrivalProgress
  transform: Translate { y: (1 - root.arrivalProgress) * 8 }
  NumberAnimation { id: arrival; target: root; property: "arrivalProgress"; to: 1; duration: 140; easing.type: Easing.OutCubic }

  MouseArea { anchors.fill: parent; onClicked: root.selectedRequested() }
  Rectangle {
    id: avatar
    objectName: "assistantAvatar"
    visible: !root.outgoing
    width: Math.round(36 * Math.min(1.2, root.textScale)); height: width; radius: width / 2
    x: 12
    y: column.y + bubble.height - height
    color: Theme.surface
    antialiasing: true
    scale: root.thinking ? 1 + 0.06 * Math.sin(root.thinkingTime * Math.PI * 1.25) : 1
    Image {
      anchors { fill: parent; margins: parent.width * 0.2 }
      source: Format.modelIcon(root.modelKey, root.accent)
      sourceSize: Qt.size(Math.ceil(parent.width * Screen.devicePixelRatio), Math.ceil(parent.width * Screen.devicePixelRatio))
      fillMode: Image.PreserveAspectFit
      smooth: true
    }
  }
  Column {
    id: column
    width: Math.max(0, Math.min(parent.width - (root.outgoing ? 0 : avatar.width + 8) - 34, root.outgoing ? 640 : 760))
    x: root.outgoing ? root.width - width - 10 : avatar.x + avatar.width + 14
    y: 2
    Item {
      id: bubble
      objectName: "assistantBubble"
      readonly property real stepsTop: header.y + header.height + 6
      // Your images come before your text; the agent's follow its reply.
      readonly property real contentTop: header.y + header.height + 6
      readonly property real bodyTop: root.hasSteps ? stepsTop + stepsBox.height + 8
        : root.outgoing && root.hasImages ? contentTop + imagesBox.height + 8
        : header.y + header.height + 2
      readonly property real imagesTop: root.outgoing ? contentTop
        : root.hideBody ? bodyTop : bodyTop + body.height + 8
      width: Math.min(parent.width, Math.max(96, Math.max(
        root.hideBody ? 0 : body.implicitWidth,
        header.implicitWidth,
        root.hasImages ? imagesBox.width : 0,
        root.hasSteps ? stepsBox.implicitWidth : 0) + 28))
      height: header.height
        + (root.hasSteps ? stepsBox.height + 8 : 0)
        + (root.hasImages ? imagesBox.height + 8 : 0)
        + (root.hideBody ? 0 : body.height)
        + 18
      anchors.right: root.outgoing ? parent.right : undefined
      MessageBubbleShape {
        objectName: "assistantBubbleShape"
        anchors.fill: parent
        outgoing: root.outgoing
        fillColor: root.outgoing ? root.accent : Theme.surface
        strokeWidth: root.currentMatch ? 2 : 0
        strokeColor: root.currentMatch ? Theme.yellow : "transparent"
      }
      Item {
        id: header
        x: 14; y: 7
        width: bubble.width - 28
        implicitWidth: name.implicitWidth + 12 + time.implicitWidth
        height: Math.max(name.implicitHeight, time.implicitHeight)
        Text {
          id: name
          text: root.outgoing ? "You" : root.assistantName
          textFormat: Text.PlainText
          color: root.outgoing ? Theme.background : root.accent
          font { family: "Ubuntu Nerd Font"; pixelSize: root.baseSize * 0.85 * root.textScale; weight: Font.DemiBold }
        }
        Text {
          id: time
          objectName: "assistantMessageTime"
          anchors.right: parent.right
          anchors.verticalCenter: name.verticalCenter
          text: root.permission ? "Permission…" : root.thinking ? "" : root.streaming ? "Writing…" : Format.time(root.message.timestamp)
          textFormat: Text.PlainText
          color: root.outgoing ? Theme.background : root.permission ? root.accent : Theme.inactive
          font { family: "Ubuntu Nerd Font"; pixelSize: root.baseSize * 0.7 * root.textScale }
        }
      }
      AssistantSteps {
        id: stepsBox
        x: 14; y: bubble.stepsTop
        width: bubble.width - 28
        steps: root.steps
        thoughtHtml: !root.outgoing ? (root.message.thoughtHtml || "") : ""
        activity: root.message.activity || ""
        durationMs: root.message.durationMs || 0
        live: root.thinking || !!root.permission
        showActivity: root.thinking && !(root.steps.length && root.steps[root.steps.length - 1].status === "running")
        accent: root.accent
        textScale: root.textScale
        baseSize: root.baseSize
      }
      AssistantImages {
        id: imagesBox
        x: root.outgoing ? bubble.width - 14 - width : 14
        y: bubble.imagesTop
        urls: root.images
        maxWidth: Math.max(0, column.width - 28)
        accent: root.outgoing ? Theme.background : root.accent
        onOpenRequested: url => root.imageRequested(url)
      }
      AssistantMarkdown {
        id: body
        objectName: "assistantMessageBody"
        x: 14; y: bubble.bodyTop
        width: bubble.width - 28
        maxWidth: Math.max(0, column.width - 28)
        height: implicitHeight
        visible: !root.hideBody
        html: root.message.html || ""
        mathRenderer: root.outgoing ? null : root.mathRenderer
        searchQuery: root.searchQuery
        textScale: root.textScale
        baseSize: root.baseSize
        accent: root.outgoing ? Theme.background : root.accent
        textColor: root.outgoing ? Theme.background : Theme.foreground
        selectedTextColor: root.outgoing ? root.accent : Theme.background
        onSelectedRequested: root.selectedRequested()
        onTextSelectionStarted: root.textSelectionStarted()
        onOpenRequested: url => root.openRequested(url)
      }
      Rectangle {
        objectName: "assistantMessageSelection"
        visible: root.selected
        x: root.outgoing ? -width - 6 : parent.width + 6
        anchors.verticalCenter: parent.verticalCenter
        width: 12; height: 12; radius: 6
        color: root.accent
      }
    }
  }
}
