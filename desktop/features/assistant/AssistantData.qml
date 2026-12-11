import QtQuick
import Quickshell
import Quickshell.Io
import "./AssistantFormat.js" as Format

// One instance serves every monitor for the bottom notch's conversations
// (Gemini, Qwen 4; Ctrl+Tab switches, the backend remembers which), and shares
// the spelling correction bridge with Beeper/Chrome.
Scope {
  id: root
  property list<string> command: ["quickshell-assistant"]
  property bool enabled: true
  // The shown conversation; the backend's selection replaces it at start.
  property string conversation: Format.conversations[0]
  readonly property var info: Format.conversationInfo[conversation] || Format.conversationInfo.gemini
  readonly property string title: info.title
  readonly property string modelLabel: info.modes[thinkingLevel]?.label || title
  readonly property color accent: info.accent
  readonly property var thinkingLevels: info.thinkingLevels
  readonly property string defaultThinking: info.defaultThinking
  readonly property bool available: backend.running
  // Saved by the backend; the default shows until it answers.
  property string savedThinkingLevel: ""
  property int thinkingRequests: 0
  readonly property string thinkingLevel: thinkingLevels.indexOf(savedThinkingLevel) >= 0 ? savedThinkingLevel : defaultThinking
  readonly property int thinkingIndex: thinkingLevels.indexOf(thinkingLevel)
  readonly property color thinkingColor: Format.thinkingColor(thinkingIndex, thinkingLevels.length)
  readonly property string thinkingName: info.modes[thinkingLevel]?.name || thinkingLevel
  property var messages: []
  property real revision: -1
  property real resetRevision: 0
  property bool generating: false
  property bool resetting: false
  readonly property bool busy: resetting
  property bool sending: false
  property bool loadingMessages: false
  property bool hasOlderMessages: false
  property string oldestCursor: ""
  property bool paginationBlocked: false
  // Rejects pages and replies from before a reset or a restart.
  property int generation: 0
  property string draftText: ""
  property bool restoringDraft: false
  property int draftRevision: 0
  property string lastError: ""
  // Images pasted with Ctrl+V, sent with the next message: [{path, url}].
  property var pendingImages: []
  // Draft sent while a reply runs: {text, images}, sent when the turn ends.
  property var queued: null
  property bool pastingImage: false
  readonly property int maxImages: 8
  property var correction: null
  property string presentedCorrectionID: ""
  property string dismissedCorrectionID: ""
  property var correctionCalls: ({})
  property int correctionSequence: 0
  signal correctionPresented()
  signal correctionClosed(string reportID)
  function resolveCorrection(id, decision) {
    const call = correctionCalls[id];
    if (!call) return;
    call.decision = decision;
    if (decision === "reject" || call.result) {
      delete correctionCalls[id];
      call.callback(decision === "reject" ? {reportId:id, cancelled:true} : call.result, null);
    }
  }
  function decideCorrection(accept) {
    if (!correction) return;
    if (accept && correction.state === "running") return;
    if (!["running", "ready"].includes(correction.state)) { correctionClosed(correction.id); return; }
    request("decideCorrection", {reportId:correction.id, status:accept ? "accept" : "reject"}, null, true);
  }
  function dismissCorrection() {
    if (correction && ["running", "ready"].includes(correction.state)) {
      request("decideCorrection", {reportId:correction.id, status:"reject"}, null, true);
      resolveCorrection(correction.id, "reject");
    }
    dismissedCorrectionID = correction?.id || presentedCorrectionID;
    correction = null;
  }
  property var pending: ({})
  property int sequence: 0
  property alias textSize: preferences.textSize
  readonly property alias mathRenderer: mathRenderer
  signal messagesUpdating()
  signal messagesLoaded(bool older)
  signal messageSent()
  signal conversationReset()

  AssistantMath { id: mathRenderer }
  PersistentProperties {
    id: preferences
    reloadableId: "assistantPreferences"
    property int textSize: 18
  }
  function setTextSize(size) { textSize = Math.max(12, Math.min(32, Math.round(size))); }

  function request(method, params, callback, quiet) {
    if (!backend.running) {
      if (callback) Qt.callLater(() => callback(null, {message: "The assistant service is unavailable."}));
      return;
    }
    const id = ++sequence;
    pending[id] = {callback: callback, quiet: quiet === true};
    backend.write(JSON.stringify({id: id, method: method, params: params || {}}) + "\n");
  }
  function acceptLine(line) {
    let response;
    try { response = JSON.parse(line); } catch (_) { lastError = "Could not read the assistant service response."; return; }
    if (response.event) {
      if (response.event === "correctionChanged") {
        const state = response.data?.state;
        if (state === "accepted" || state === "dismissed")
          resolveCorrection(response.data.id, state === "accepted" ? "accept" : "reject");
        if (response.data?.id === dismissedCorrectionID) return;
        const firstUpdate = response.data?.id !== presentedCorrectionID;
        correction = response.data;
        if (state === "accepted" || state === "dismissed") { correctionClosed(correction.id); return; }
        if (firstUpdate) { presentedCorrectionID = correction.id; correctionPresented(); }
        return;
      }
      if (response.event === "changed") applySnapshot(response.data);
      else if (response.event === "warning") lastError = response.data?.message || "An assistant action failed.";
      return;
    }
    const operation = pending[response.id];
    if (!operation) return;
    delete pending[response.id];
    if (response.error && !operation.quiet) lastError = response.error.message || "The action failed.";
    if (operation.callback) operation.callback(response.result, response.error || null);
  }
  // Snapshots are revisioned: an older stream chunk never replaces a newer one.
  function applySnapshot(result) {
    if (!result || typeof result.revision !== "number" || result.revision < revision) return;
    if ((result.conversation || "gemini") !== conversation) return;
    const reset = (result.resetRevision || 0) > resetRevision;
    resetRevision = result.resetRevision || 0;
    revision = result.revision;
    generating = result.generating === true;
    if (typeof result.thinkingLevel === "string" && !thinkingRequests) savedThinkingLevel = result.thinkingLevel;
    if (!Array.isArray(result.items)) return;
    messagesUpdating();
    if (reset) {
      ++generation;
      loadingMessages = false; paginationBlocked = false;
      hasOlderMessages = false; oldestCursor = "";
    }
    messages = Format.mergeMessages(reset ? [] : messages, result.items);
    if (typeof result.oldestCursor === "string" && (reset || !oldestCursor)) {
      oldestCursor = result.oldestCursor;
      hasOlderMessages = !!result.hasMore && !!oldestCursor;
    }
    // A message queued for the old conversation returns to the composer.
    if (reset) { editQueued(); conversationReset(); }
    messagesLoaded(false);
  }
  // Without a conversation, "status" answers with the selected one.
  function initialize() { load("status", {}); }
  // Ctrl+Tab: the next conversation. A queued message goes back into the
  // composer and the draft stays with its conversation; the next one's draft
  // comes back. Replies keep running in the background.
  function cycleConversation(delta) {
    const keys = Format.conversations;
    const next = keys[(keys.indexOf(conversation) + delta + keys.length) % keys.length];
    editQueued();
    flushDraft();
    lastError = "";
    load("select", {conversation: next});
    return next;
  }
  function load(method, params) {
    const loadGeneration = ++generation, draftGeneration = draftRevision;
    loadingMessages = false;
    request(method, params, (result, error) => {
      if (error || !result || loadGeneration !== generation) return;
      if (result.conversation !== conversation) {
        conversation = result.conversation;
        savedThinkingLevel = ""; thinkingRequests = 0;
        generating = false; sending = false;
      }
      messagesUpdating();
      messages = [];
      oldestCursor = ""; hasOlderMessages = false; paginationBlocked = false;
      revision = -1; resetRevision = 0;
      applySnapshot(result);
      // A draft typed while the backend started wins over the saved one.
      if (draftGeneration === draftRevision) {
        restoringDraft = true; draftText = result.draft || ""; restoringDraft = false;
      }
    }, true);
  }
  function loadOlderMessages() {
    if (loadingMessages || !hasOlderMessages || !oldestCursor || paginationBlocked) return;
    const pageGeneration = generation, cursor = oldestCursor;
    loadingMessages = true;
    request("messages", {conversation: conversation, cursor: cursor}, (result, error) => {
      if (pageGeneration !== generation) return;
      loadingMessages = false;
      if (error || !result) { paginationBlocked = true; return; }
      if ((result.resetRevision || 0) < resetRevision) return;
      messagesUpdating();
      // Pages never replace a newer streamed snapshot of the same message.
      const present = new Set(messages.map(message => message.id));
      messages = Format.mergeMessages(messages, (result.items || []).filter(message => !present.has(message.id)));
      oldestCursor = result.oldestCursor || "";
      hasOlderMessages = !!result.hasMore && !!oldestCursor && oldestCursor !== cursor;
      messagesLoaded(true);
    }, true);
  }
  // Enter while the model works queues the draft; Enter again on an empty composer
  // stops the reply, and the queue leaves as soon as the turn ends.
  function sendMessage() {
    const text = draftText, images = pendingImages;
    if (busy) return false;
    if (!text.trim() && !images.length) {
      if (!queued || !generating) return false;
      stopReply();
      return true;
    }
    if (!sending && !generating && !queued) { takeDraft(); dispatch(text, images); return true; }
    const queuedImages = queued ? queued.images : [];
    if (queuedImages.length + images.length > maxImages) { lastError = "Attach at most " + maxImages + " images to a message."; return false; }
    takeDraft();
    queued = {text: [queued?.text || "", text].filter(part => part.trim()).join("\n\n"), images: queuedImages.concat(images)};
    return true;
  }
  // The queued message goes back into the composer, before any new draft.
  function editQueued() {
    if (!queued) return;
    const message = queued;
    queued = null;
    draftText = [message.text, draftText].filter(part => part.trim()).join("\n\n");
    pendingImages = message.images.concat(pendingImages).slice(0, maxImages);
  }
  function flushQueue() {
    if (!queued || sending || generating || busy) return;
    const message = queued;
    queued = null;
    dispatch(message.text, message.images);
  }
  onGeneratingChanged: Qt.callLater(flushQueue)
  onSendingChanged: Qt.callLater(flushQueue)
  onBusyChanged: Qt.callLater(flushQueue)
  // Clear synchronously; the sent text and images return if the backend refuses them.
  function takeDraft() {
    restoringDraft = true; draftText = ""; restoringDraft = false;
    pendingImages = [];
    ++draftRevision; flushDraft();
  }
  function dispatch(text, images) {
    const sendGeneration = generation;
    sending = true; lastError = "";
    request("send", {conversation: conversation, text: text, images: images.map(image => image.path)}, (result, error) => {
      sending = false;
      if (error) {
        lastError = error.message || "Could not send the message.";
        // Restore only into an empty composer; never overwrite a new draft.
        if (!draftText) draftText = text;
        if (!pendingImages.length) pendingImages = images;
        return;
      }
      if (sendGeneration === generation) messageSent();
    }, true);
  }
  // Ctrl+L steps through thinking levels (Gemini's dot) and wraps around.
  function cycleThinking(delta) {
    if (thinkingLevels.length < 2) return thinkingLevel;
    const before = thinkingLevel;
    const level = thinkingLevels[(thinkingIndex + delta + thinkingLevels.length) % thinkingLevels.length];
    savedThinkingLevel = level; ++thinkingRequests;
    request("setThinking", {conversation: conversation, level: level}, (result, error) => {
      thinkingRequests = Math.max(0, thinkingRequests - 1);
      if (error && savedThinkingLevel === level) savedThinkingLevel = before;
    });
    return level;
  }
  // Ctrl+V with an image on the clipboard: the backend saves it with wl-paste.
  function pasteImage() {
    if (pastingImage) return;
    if (pendingImages.length >= maxImages) { lastError = "Attach at most " + maxImages + " images to a message."; return; }
    pastingImage = true;
    request("pasteImage", {conversation: conversation}, (result, error) => {
      pastingImage = false;
      if (!error && result?.path) pendingImages = pendingImages.concat([{path: result.path, url: result.url}]);
    });
  }
  function removePendingImage(index) {
    const next = pendingImages.slice();
    next.splice(index, 1);
    pendingImages = next;
  }
  function stopReply() { if (generating) request("cancel", {conversation: conversation}); }
  function respondPermission(requestId, optionId) {
    if (!requestId || !optionId) return;
    request("respondPermission", {conversation: conversation, requestId: requestId, optionId: optionId});
  }
  function resetConversation() {
    if (busy || sending) return;
    resetting = true;
    request("reset", {conversation: conversation}, (result, error) => {
      resetting = false;
      if (!error) applySnapshot(result);
    });
  }
  // The result stays staged until Enter accepts the preview. Escape resolves
  // the source callback without edits, including while the model is running.
  function correctText(text, callback, provider = "qwen") {
    const id = "qml-" + Date.now() + "-" + (++correctionSequence);
    correctionCalls[id] = {callback:callback, result:null, decision:""};
    request("correctText", {text:text, conversation:provider, reportId:id, review:true}, (result,error) => {
      const call = correctionCalls[id];
      if (!call) return;
      if (error) { delete correctionCalls[id]; callback(null,error); return; }
      if (result?.cancelled) { resolveCorrection(id,"reject"); return; }
      call.result = result;
      if (call.decision) resolveCorrection(id,call.decision);
    }, true);
    return id;
  }
  function finishCorrection(result, state, message = "") {
    if (result?.reportId) request("finishCorrection", {reportId: result.reportId, status: state, text: message}, null, true);
  }
  function search(query, callback) { request("search", {conversation: conversation, query: query}, callback, true); }
  function flushDraft() {
    draftTimer.stop();
    request("saveDraft", {conversation: conversation, text: draftText}, null, true);
  }
  onDraftTextChanged: {
    if (restoringDraft) return;
    ++draftRevision;
    draftTimer.restart();
  }
  Component.onDestruction: if (draftTimer.running) flushDraft()

  Timer { id: draftTimer; interval: 300; onTriggered: root.flushDraft() }
  Timer { id: restartTimer; interval: 3000; onTriggered: if (root.enabled) backend.running = true }
  Process {
    id: backend
    command: root.command
    running: root.enabled
    stdinEnabled: true
    onStarted: {
      root.revision = -1; root.resetRevision = 0;
      root.generating = false; root.resetting = false;
      root.initialize();
    }
    stdout: SplitParser { onRead: data => root.acceptLine(data) }
    onExited: {
      root.generating = false; root.sending = false;
      const callbacks = root.pending; root.pending = ({});
      for (const id in callbacks) if (callbacks[id].callback) callbacks[id].callback(null, {message: "The assistant service restarted. Check the conversation before sending again."});
      if (root.enabled) restartTimer.restart();
    }
  }
}
