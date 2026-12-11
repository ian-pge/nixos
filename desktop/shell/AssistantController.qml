import QtQuick
import Quickshell
import Quickshell.Hyprland

// Session-wide presentation of the Qwen notch: where and when it is open.
// AssistantData owns the conversation; closing never cancels a reply.
Scope {
  id: root
  required property var assistantData
  property bool blocked: false
  property bool visible: false
  property bool passive: false
  property string targetMonitor: ""
  property int focusSerial: 0
  property string focusedMonitor: Hyprland.focusedMonitor?.name || availableMonitors[0] || ""
  property var monitors: Hyprland.monitors.values
  property var availableMonitors: monitors.map(monitor => monitor.name)
  readonly property var targetMonitorState: monitors.find(monitor => monitor.name === targetMonitor)?.lastIpcObject
  // WorkspaceMonitorSync refreshes this snapshot after compositor events.
  readonly property int targetWorkspaceId: targetMonitorState?.activeWorkspace?.id ?? 0
  readonly property int targetSpecialWorkspaceId: targetMonitorState?.specialWorkspace?.id ?? 0

  // While Gemini drives Chrome, one line above the clock row tells what it
  // does, even with the chat closed, without keyboard nor dimming. An open chat
  // folds into it, unless opened during that reply or a permission needs an
  // answer; Cmd+I switches between the two. When the reply ends, the chat
  // opens on its answer. Nothing of this exists outside such a reply.
  readonly property var liveReply: {
    const messages = assistantData.messages || [];
    const m = messages.length ? messages[messages.length - 1] : null;
    return m && !m.isSender && m.state === "generating" ? m : null;
  }
  readonly property bool drivingChrome: !!liveReply && (liveReply.steps || []).some(step => step.kind === "browser")
  property string expandedReplyID: ""
  readonly property bool compact: drivingChrome && !blocked && !assistantData.correction
    && (!visible || !passive && !liveReply.permission && liveReply.id !== expandedReplyID)
  // Where the line shows: the chat's monitor, else the focused one.
  readonly property string compactMonitor: visible ? targetMonitor : focusedMonitor
  onDrivingChromeChanged: if (!drivingChrome && !visible && !blocked && !assistantData.correction) show(compactMonitor)

  function show(monitor = "") {
    if (blocked) return;
    assistantData.dismissCorrection();
    passive = false;
    // Opened during a reply driving Chrome: it stays open.
    if (liveReply) expandedReplyID = liveReply.id;
    targetMonitor = monitor || focusedMonitor;
    visible = true;
    ++focusSerial;
  }
  function hide() { visible = false; assistantData.dismissCorrection(); }
  function toggle(monitor = "") {
    const target = monitor || focusedMonitor;
    const open = visible && targetMonitor === target;
    if (open && !passive && !compact && drivingChrome && !liveReply.permission) expandedReplyID = "";
    else if (open && !compact) hide();
    else show(target);
  }
  onAvailableMonitorsChanged: if (visible && !availableMonitors.includes(targetMonitor)) hide()
  onFocusedMonitorChanged: if (visible && focusedMonitor && focusedMonitor !== targetMonitor) hide()
  onTargetWorkspaceIdChanged: if (visible) hide()
  onTargetSpecialWorkspaceIdChanged: if (visible) hide()
  Connections {
    target: root.assistantData
    function onCorrectionClosed() { root.hide(); }
    function onCorrectionPresented() {
      if (root.blocked) return;
      if (!root.visible) { root.passive = true; root.targetMonitor = root.focusedMonitor; root.visible = true; }
    }
  }
}
