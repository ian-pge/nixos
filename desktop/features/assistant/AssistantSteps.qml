import QtQuick
import "../../ui"
import "../../ui/Theme.js" as Theme

// What the agent did for one reply: a short line per tool call or comment,
// with a Catppuccin icon by kind. While the agent works the list stays open
// and a last line says what it is doing now; once it answers, everything
// folds into "3 étapes · 6 s". A step opens to show its exact command, and
// the full reasoning sits behind its own fold.
Item {
  id: root
  property var steps: []
  property string thoughtHtml: ""
  property string activity: ""
  property real durationMs: 0
  property bool live: false
  property bool showActivity: false
  property color accent: Theme.usageAccent
  property real textScale: 1
  property real baseSize: 18
  // 0 = auto (open while live), 1 = opened, -1 = folded by the user.
  property int manualState: 0
  property bool thoughtOpen: false
  property int openStep: -1
  readonly property bool expanded: manualState === 1 || (manualState === 0 && live)
  readonly property bool hasContent: steps.length > 0 || thoughtHtml !== "" || showActivity
  readonly property real fontSize: baseSize * 0.78 * textScale
  readonly property real iconBox: Math.round(22 * Math.min(1.2, textScale))
  // One Catppuccin Macchiato accent per kind of tool.
  readonly property var kindStyles: ({
    terminal: { icon: "square-terminal", color: "#a6da95" },               // Green
    read: { icon: "file-search", color: "#eed49f" },                       // Yellow
    edit: { icon: "file-pen-line", color: "#f5a97f" },                     // Peach
    search: { icon: "search", color: "#91d7e3" },                          // Sky
    web: { icon: "globe", color: "#7dc4e4" },                              // Sapphire
    browser: { icon: "app-window", color: "#8bd5ca" },                     // Teal
    image: { icon: "image", color: "#f0c6c6" },                            // Flamingo
    plan: { icon: "list-todo", color: "#b7bdf8" },                         // Lavender
    agent: { icon: "bot", color: "#f4dbd6" },                              // Rosewater
    question: { icon: "message-circle-question-mark", color: "#ed8796" },  // Red
    mail: { icon: "mail", color: "#ee99a0" },                              // Maroon
    calendar: { icon: "calendar", color: "#8aadf4" },                      // Blue
    tasks: { icon: "list-checks", color: "#c6a0f6" },                      // Mauve
    messages: { icon: "messages-square", color: "#f5bde6" },               // Pink
    wait: { icon: "hourglass", color: "#a5adcb" },                         // Subtext 0
    tool: { icon: "wrench", color: "#a5adcb" },                            // Subtext 0
    note: { icon: "message-circle", color: Theme.secondary },
    file: { icon: "file-search", color: "#eed49f" }                        // Older replies
  })

  readonly property var distinctKinds: {
    const seen = [];
    for (const step of steps) if (step.kind !== "note" && seen.indexOf(step.kind) < 0) seen.push(step.kind);
    return seen.slice(0, 5);
  }
  readonly property int toolCount: steps.filter(step => step.kind !== "note").length
  function style(kind) { return kindStyles[kind] || kindStyles.tool; }
  // A retry often repeats the previous summary word for word: number it.
  function attempt(index) {
    let n = 1;
    while (index - n >= 0 && steps[index - n].kind === steps[index].kind && steps[index - n].summary === steps[index].summary) ++n;
    return n;
  }
  function stepLabel(index) {
    const step = steps[index];
    const n = step.kind === "note" ? 1 : attempt(index);
    return (step.summary || "") + (n > 1 ? " · essai " + n : "");
  }
  function summaryLabel() {
    const parts = [];
    if (toolCount > 0) parts.push(toolCount + (toolCount > 1 ? " étapes" : " étape"));
    else parts.push("Réflexion");
    if (durationMs >= 1000) {
      const s = Math.round(durationMs / 1000);
      parts.push(s < 60 ? s + " s" : Math.floor(s / 60) + " min " + (s % 60 ? s % 60 + " s" : ""));
    }
    return parts.join(" · ").trim();
  }
  objectName: "assistantSteps"
  visible: hasContent
  // As wide as the longest visible line, between 260 and 480 px.
  implicitWidth: {
    let wanted = header.visible ? header.implicitWidth : 0;
    for (let i = 0; i < stepRepeater.count; ++i) {
      const item = stepRepeater.itemAt(i);
      if (item) wanted = Math.max(wanted, item.wantedWidth);
    }
    if (activityRow.visible) wanted = Math.max(wanted, iconBox + 8 + activityLabel.implicitWidth);
    return Math.min(480, Math.max(260, wanted));
  }
  implicitHeight: visible ? content.implicitHeight : 0

  Column {
    id: content
    width: parent.width
    spacing: 4

    // Folded summary, once the agent has answered.
    Item {
      id: header
      objectName: "assistantStepsHeader"
      visible: !root.live && (root.steps.length > 0 || root.thoughtHtml !== "")
      width: parent.width
      implicitWidth: chevron.width + 6 + kindIcons.width + 8 + headerLabel.implicitWidth
      height: visible ? Math.max(root.iconBox, headerLabel.implicitHeight) : 0
      Icon {
        id: chevron
        anchors.verticalCenter: parent.verticalCenter
        name: root.expanded ? "chevron-down" : "chevron-right"
        size: Math.round(14 * root.textScale)
        color: Theme.inactive
      }
      Row {
        id: kindIcons
        anchors.left: chevron.right
        anchors.leftMargin: 6
        anchors.verticalCenter: parent.verticalCenter
        spacing: 2
        Repeater {
          model: root.distinctKinds.length ? root.distinctKinds : ["thought"]
          Rectangle {
            required property string modelData
            readonly property color tint: modelData === "thought" ? Theme.pink : root.style(modelData).color
            width: Math.round(root.iconBox * 0.9); height: width; radius: width / 2
            color: Qt.tint(Theme.surface, Qt.alpha(tint, 0.22))
            border { width: 1.5; color: Theme.surface }
            Icon {
              anchors.centerIn: parent
              name: parent.modelData === "thought" ? "brain" : root.style(parent.modelData).icon
              size: parent.width * 0.58
              color: parent.tint
            }
          }
        }
      }
      Text {
        id: headerLabel
        objectName: "assistantStepsSummary"
        anchors.left: kindIcons.right
        anchors.leftMargin: 8
        anchors.verticalCenter: parent.verticalCenter
        text: root.summaryLabel()
        textFormat: Text.PlainText
        color: Theme.secondary
        font { family: "Ubuntu Nerd Font"; pixelSize: root.fontSize; weight: Font.Medium }
      }
      MouseArea {
        objectName: "assistantStepsToggle"
        anchors.fill: parent
        cursorShape: Qt.PointingHandCursor
        onClicked: root.manualState = root.expanded ? -1 : 1
      }
    }

    Repeater {
      id: stepRepeater
      model: root.expanded ? root.steps : []
      Column {
        id: stepItem
        required property var modelData
        required property int index
        readonly property var stepStyle: root.style(modelData.kind)
        readonly property bool note: modelData.kind === "note"
        readonly property bool running: root.live && modelData.status === "running"
        readonly property bool open: root.openStep === index && (modelData.detail || "") !== ""
        readonly property real wantedWidth: root.iconBox + 8 + stepLabel.implicitWidth + 6 + status.width
        objectName: "assistantStep"
        width: content.width
        spacing: 3
        Item {
          width: parent.width
          height: Math.max(root.iconBox, stepLabel.implicitHeight)
          Rectangle {
            id: stepIcon
            anchors.verticalCenter: parent.verticalCenter
            width: root.iconBox; height: width; radius: 6
            color: Qt.alpha(stepItem.stepStyle.color, stepItem.note ? 0.10 : 0.18)
            Icon {
              anchors.centerIn: parent
              name: stepItem.stepStyle.icon
              size: parent.width * 0.62
              color: stepItem.stepStyle.color
            }
          }
          Text {
            id: stepLabel
            objectName: "assistantStepLabel"
            anchors.left: stepIcon.right
            anchors.leftMargin: 8
            anchors.right: status.left
            anchors.rightMargin: 6
            anchors.verticalCenter: parent.verticalCenter
            text: root.stepLabel(stepItem.index)
            textFormat: Text.PlainText
            elide: Text.ElideRight
            color: stepItem.note ? Theme.secondary
              : stepItem.modelData.status === "failed" ? Theme.error
              : stepItem.running ? Theme.foreground : Qt.tint(Theme.foreground, Qt.alpha(Theme.background, 0.18))
            font { family: "Ubuntu Nerd Font"; pixelSize: root.fontSize; italic: stepItem.note }
          }
          Icon {
            id: status
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            visible: !stepItem.note
            size: Math.round(14 * root.textScale)
            spinning: stepItem.running
            name: stepItem.running ? "loader-circle"
              : stepItem.modelData.status === "failed" ? "x"
              : stepItem.modelData.status === "done" ? "check" : "minus"
            color: stepItem.running ? stepItem.stepStyle.color
              : stepItem.modelData.status === "failed" ? Theme.error
              : stepItem.modelData.status === "done" ? Qt.alpha("#a6da95", 0.8) : Theme.inactive
          }
          MouseArea {
            anchors.fill: parent
            enabled: (stepItem.modelData.detail || "") !== ""
            cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
            onClicked: root.openStep = root.openStep === stepItem.index ? -1 : stepItem.index
          }
        }
        // The exact command or arguments, on demand.
        Rectangle {
          visible: stepItem.open
          x: root.iconBox + 8
          width: parent.width - x
          height: visible ? detailText.implicitHeight + 10 : 0
          radius: 6
          color: Theme.background
          border { width: 1; color: Qt.alpha(stepItem.stepStyle.color, 0.35) }
          Text {
            id: detailText
            objectName: "assistantStepDetail"
            x: 8; y: 5
            width: parent.width - 16
            text: stepItem.modelData.detail || ""
            textFormat: Text.PlainText
            wrapMode: Text.WrapAnywhere
            color: Theme.secondary
            font { family: "JetBrainsMono Nerd Font"; pixelSize: root.fontSize * 0.92 }
          }
        }
      }
    }

    // The full reasoning, behind its own fold.
    Item {
      objectName: "assistantStepsThought"
      visible: root.expanded && !root.live && root.thoughtHtml !== ""
      width: parent.width
      height: visible ? Math.max(root.iconBox, thoughtLabel.implicitHeight) : 0
      Rectangle {
        id: thoughtIcon
        anchors.verticalCenter: parent.verticalCenter
        width: root.iconBox; height: width; radius: 6
        color: Qt.alpha(Theme.pink, 0.16)
        Icon { anchors.centerIn: parent; name: "brain"; size: parent.width * 0.62; color: Theme.pink }
      }
      Text {
        id: thoughtLabel
        anchors.left: thoughtIcon.right
        anchors.leftMargin: 8
        anchors.verticalCenter: parent.verticalCenter
        text: "Réflexion"
        textFormat: Text.PlainText
        color: Theme.secondary
        font { family: "Ubuntu Nerd Font"; pixelSize: root.fontSize }
      }
      Icon {
        anchors.left: thoughtLabel.right
        anchors.leftMargin: 4
        anchors.verticalCenter: parent.verticalCenter
        name: root.thoughtOpen ? "chevron-down" : "chevron-right"
        size: Math.round(13 * root.textScale)
        color: Theme.inactive
      }
      MouseArea {
        objectName: "assistantStepsThoughtToggle"
        anchors.fill: parent
        cursorShape: Qt.PointingHandCursor
        onClicked: root.thoughtOpen = !root.thoughtOpen
      }
    }
    Flickable {
      id: thoughtScroll
      visible: root.expanded && !root.live && root.thoughtOpen && root.thoughtHtml !== ""
      x: root.iconBox + 8
      width: parent.width - x
      height: visible ? Math.min(thoughtBody.implicitHeight, 260) : 0
      contentWidth: width
      contentHeight: thoughtBody.implicitHeight
      clip: true
      boundsBehavior: Flickable.StopAtBounds
      flickableDirection: Flickable.VerticalFlick
      Text {
        id: thoughtBody
        objectName: "assistantStepsThoughtBody"
        width: thoughtScroll.width
        text: "<style>p { margin-top: 2px; margin-bottom: 4px; line-height: 120%; }</style>" + root.thoughtHtml
        textFormat: Text.RichText
        wrapMode: Text.Wrap
        color: Theme.secondary
        font { family: "Ubuntu Nerd Font"; pixelSize: root.fontSize * 0.98 }
      }
    }

    // What the agent does right now, between tool calls.
    Item {
      id: activityRow
      objectName: "assistantActivity"
      visible: root.showActivity
      width: parent.width
      height: visible ? Math.max(root.iconBox, activityLabel.implicitHeight) : 0
      property real time: 0
      FrameAnimation { running: activityRow.visible; onTriggered: activityRow.time += frameTime }
      Item {
        id: activityIcon
        anchors.verticalCenter: parent.verticalCenter
        width: root.iconBox; height: width
        Icon {
          anchors.centerIn: parent
          name: "sparkles"
          size: parent.width * 0.7
          color: root.accent
        }
      }
      Text {
        id: activityLabel
        objectName: "assistantActivityLabel"
        anchors.left: activityIcon.right
        anchors.leftMargin: 8
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        text: root.activity || "Réflexion…"
        textFormat: Text.PlainText
        elide: Text.ElideRight
        color: Qt.tint(Theme.secondary, Qt.alpha(root.accent, 0.35 + 0.3 * Math.sin(activityRow.time * Math.PI * 1.25)))
        font { family: "Ubuntu Nerd Font"; pixelSize: root.fontSize; weight: Font.Medium }
      }
    }
  }
}
