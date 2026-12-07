import QtQuick
import QtQuick.Controls
import QtQuick.Effects
import QtQuick.Layouts
import Quickshell
import "../../ui"
import "../../ui/Theme.js" as Theme
import "../../ui/Morph.js" as Morph
import "./AssistantFormat.js" as Format

// The assistant conversations inside the expanded bottom notch. Data and requests
// belong to AssistantData; this view owns focus, scrolling and shortcuts.
FocusScope {
  id: root
  required property var assistantData
  property bool active: false
  property bool passive: false
  property bool windowFocused: false
  readonly property bool showingCorrection: !!assistantData.correction
  readonly property var activePermission: {
    for (let i = messages.length - 1; i >= 0; --i) {
      const m = messages[i];
      if (m && !m.isSender && m.state === "generating" && m.permission) return m.permission;
    }
    return null;
  }
  readonly property bool showingPermission: !!activePermission && !showingCorrection
  property string submittedPermissionID: ""
  property bool restoreComposerAfterPermission: false
  readonly property real correctionHeight: correctionReport.implicitHeight
  property bool vimEditing: true
  readonly property color accent: assistantData.accent
  readonly property var messages: assistantData.messages
  property int messageIndex: -1
  readonly property var selectedMessage: messageIndex >= 0 && messageIndex < messages.length ? messages[messageIndex] : null
  property Item textSelectionOwner: null
  readonly property string selectedText: textSelectionOwner?.selectedText ?? ""
  property string notice: ""
  property bool helpOpen: false
  property bool composerExpanded: false
  property real composerExpansion: composerExpanded ? 1 : 0
  Behavior on composerExpansion { enabled: root.active; NumberAnimation { duration: Morph.duration; easing.type: Easing.OutCubic } }
  // Conversation search: matching IDs come from the whole persisted history.
  property bool searchOpen: false
  property var searchMatches: []
  property int searchIndex: -1
  property int searchGeneration: 0
  property string searchError: ""
  property string revealMessageID: ""
  property string searchedQuery: ""
  property int revealPages: 0
  readonly property string activeQuery: searchOpen ? searchField.text : ""
  readonly property string currentMatchID: searchIndex >= 0 ? searchMatches[searchIndex] || "" : ""
  // Spelling correction of the draft, as in the messenger composer.
  property bool correctingSpelling: false
  property int spellingFocusRevision: 0
  property var spellingUndo: null
  property bool pinLatest: true
  property bool programmaticScroll: false
  property var scrollAnchor: null
  property real zoomWheelRemainder: 0
  readonly property real textScale: assistantData.textSize / 18
  property alias composer: composerSurface.input
  // Tests replace the system clipboard and the link opener.
  property var clipboardWriter: text => { Quickshell.clipboardText = text; }
  property var linkOpener: url => Qt.openUrlExternally(url)
  // With a host photo window (the messenger's full-monitor viewer), a clicked
  // image opens there and h / l step through the conversation's images.
  // Without one, it opens in the default viewer.
  property bool externalViewer: false
  property var viewerUrls: []
  property int viewerIndex: -1
  readonly property bool viewerOpen: viewerIndex >= 0 && viewerIndex < viewerUrls.length
  readonly property var viewerAttachment: viewerOpen ? ({
    type: "image", srcURL: viewerUrls[viewerIndex],
    fileName: decodeURIComponent(String(viewerUrls[viewerIndex]).split(/[?#]/)[0].split("/").pop())
  }) : null
  function openImage(url, urls) {
    if (!externalViewer) { linkOpener(url); return; }
    const all = urls || messages.reduce((list, message) => list.concat(message.images || []), []);
    viewerUrls = all.includes(url) ? all : [url];
    viewerIndex = viewerUrls.indexOf(url);
  }
  function stepViewer(delta) {
    if (viewerOpen) viewerIndex = Math.max(0, Math.min(viewerUrls.length - 1, viewerIndex + delta));
  }
  function closeViewer() { viewerIndex = -1; viewerUrls = []; }
  readonly property bool canUseShortcuts: active && windowFocused && !helpOpen && !showingCorrection && !showingPermission
  readonly property bool canUseComposerShortcuts: canUseShortcuts && composer.activeFocus && !composer.inputMethodComposing
  readonly property bool canUseMessageShortcuts: canUseShortcuts && !composer.activeFocus && !searchField.activeFocus
  signal closeRequested()

  function showNotice(text) { notice = text; noticeTimer.restart(); }
  function compose() { if (!active) return; helpOpen = false; clearMessageSelection(); composer.forceActiveFocus(); }
  function focusNavigation() { if (!active) return; navigationFocus.forceActiveFocus(); }
  function clearMessageSelection() { messageIndex = -1; }
  function claimTextSelection(owner) {
    if (textSelectionOwner && textSelectionOwner !== owner) textSelectionOwner.clearTextSelection();
    textSelectionOwner = owner;
  }
  function clearTextSelection() { textSelectionOwner?.clearTextSelection(); textSelectionOwner = null; }
  function copyText(text, confirmation) { clipboardWriter(text); showNotice(confirmation); }
  function decidePermission(allow) {
    const perm = activePermission;
    if (!perm || !perm.requestId || submittedPermissionID === perm.requestId) return;
    const opts = perm.options || [];
    if (!opts.length) return;
    const wantPrefix = allow ? "allow" : "reject";
    const exactKind = allow ? "allow_once" : "reject_once";
    const fallbackId = allow ? "allow" : "deny";
    const chosen = opts.find(o => o.kind === exactKind)
      || opts.find(o => String(o.kind || "").startsWith(wantPrefix))
      || opts.find(o => o.id === fallbackId)
      || (allow ? opts[0] : opts[opts.length - 1]);
    if (!chosen || !chosen.id) return;
    submittedPermissionID = perm.requestId;
    assistantData.respondPermission(perm.requestId, chosen.id);
  }
  function submit() {
    if (correctingSpelling || showingCorrection) { assistantData.decideCorrection(true); return; }
    if (showingPermission) { decidePermission(true); return; }
    if (assistantData.sendMessage()) { composerExpanded = false; clearTextSelection(); clearMessageSelection(); }
  }
  // y: the mouse selection, else the selected message's Markdown source.
  function yank() {
    if (selectedText) { copyText(selectedText, "Selection copied"); clearTextSelection(); return; }
    if (selectedMessage?.text) copyText(selectedMessage.text, "Message copied");
  }
  function openSelectedLink() {
    const links = Format.links(selectedMessage?.html);
    if (!links.length) { showNotice("This message has no link"); return; }
    showNotice(linkOpener(links[0]) === false ? "Could not open this link"
      : links.length > 1 ? "Opened the first of " + links.length + " links" : "Link opened");
  }
  function openSelectedImage() {
    const images = selectedMessage?.images || [];
    if (!images.length) { showNotice("This message has no image"); return; }
    openImage(images[0]);
  }
  function itemFor(index) { return index >= 0 ? rows.itemAt(index) : null; }
  function reveal(index, center) {
    const item = itemFor(index);
    if (!item) return;
    pinLatest = false;
    history.cancelFlick(); wheel.reset();
    const top = item.y, bottom = item.y + item.height;
    let target = history.contentY;
    if (center) target = top + (item.height - history.height) / 2;
    else if (top < history.contentY) target = top;
    else if (bottom > history.contentY + history.height) target = bottom - history.height;
    scrollTo(Math.max(0, Math.min(Math.max(0, history.contentHeight - history.height), target)));
  }
  function moveMessageSelection(delta) {
    if (!messages.length) return;
    clearTextSelection();
    messageIndex = messageIndex < 0 ? messages.length - 1 : Math.max(0, Math.min(messages.length - 1, messageIndex + delta));
    focusNavigation();
    reveal(messageIndex, false);
    if (messageIndex === 0) assistantData.loadOlderMessages();
  }
  function scrollTo(y) { programmaticScroll = true; history.contentY = y; programmaticScroll = false; }
  // Following takes over from a wheel glide still heading for the old end.
  function scrollToEnd() { wheel.reset(); column.forceLayout(); scrollTo(Math.max(0, history.contentHeight - history.height)); }
  function followLatest() { if (active && pinLatest) { wheel.reset(); scrollTo(Math.max(0, history.contentHeight - history.height)); } }
  function changeTextSize(steps) {
    const size = steps === 0 ? 18 : assistantData.textSize + steps * 2;
    const atEnd = pinLatest;
    assistantData.setTextSize(size);
    if (atEnd) Qt.callLater(scrollToEnd);
  }
  function zoomWheel(angleDelta, pixelDelta) {
    zoomWheelRemainder += angleDelta ? angleDelta / 120 : pixelDelta / 60;
    const steps = Math.trunc(zoomWheelRemainder);
    if (steps) { zoomWheelRemainder -= steps; changeTextSize(steps); }
  }
  function openSearch() {
    helpOpen = false; searchOpen = true; searchError = "";
    Qt.callLater(() => { if (searchOpen) { searchField.forceActiveFocus(); searchField.selectAll(); } });
  }
  function closeSearch() {
    ++searchGeneration; searchOpen = false; searchField.text = ""; searchMatches = []; searchIndex = -1;
    searchError = ""; revealMessageID = ""; searchedQuery = ""; focusNavigation();
  }
  function runSearch() {
    const query = searchField.text, generation = ++searchGeneration;
    revealMessageID = ""; searchedQuery = query;
    if (!query.trim()) { searchMatches = []; searchIndex = -1; searchError = ""; return; }
    assistantData.search(query, (result, error) => {
      if (generation !== searchGeneration) return;
      searchMatches = error ? [] : result?.ids || [];
      searchError = error ? error.message || "Search failed" : searchMatches.length ? "" : "No match";
      searchIndex = searchMatches.length - 1;
      revealMatch();
    });
  }
  function moveMatch(delta) {
    if (!searchMatches.length) return;
    searchIndex = (searchIndex + delta + searchMatches.length) % searchMatches.length;
    revealMatch();
  }
  // Load older pages until the match is present; stop at the history's start.
  function revealMatch() {
    const id = currentMatchID;
    if (!id) return;
    const index = messages.findIndex(message => message.id === id);
    if (index >= 0) { revealMessageID = ""; messageIndex = index; Qt.callLater(() => reveal(index, true)); return; }
    revealMessageID = id;
    if (assistantData.hasOlderMessages) assistantData.loadOlderMessages();
    else { revealMessageID = ""; searchError = "This message is no longer in the conversation"; }
  }
  function correctSpelling(undo = false, provider = "qwen") {
    if (!canUseComposerShortcuts) return;
    if (correctingSpelling) { return; }
    if (undo) {
      if (!spellingUndo || assistantData.draftText !== spellingUndo.after) { return; }
      assistantData.draftText = spellingUndo.before;
      composer.cursorPosition = Math.min(spellingUndo.cursor, composer.length);
      assistantData.finishCorrection?.(spellingUndo.report, "undone"); spellingUndo = null; return;
    }
    const original = composer.text, selected = composer.selectionStart !== composer.selectionEnd;
    const start = selected ? composer.selectionStart : 0, end = selected ? composer.selectionEnd : original.length;
    const text = original.slice(start, end);
    if (!text.trim()) { return; }
    const cursor = composer.cursorPosition;
    const selectionStart = composer.selectionStart, selectionEnd = composer.selectionEnd;
    correctingSpelling = true;
    assistantData.correctText(text, (result, error) => {
      try {
        if (error || result?.cancelled) { return; }
        // Apply only to the exact draft, caret and focus that were corrected.
        if (composer.text !== original
            || composer.cursorPosition !== cursor || composer.selectionStart !== selectionStart || composer.selectionEnd !== selectionEnd) {
          assistantData.finishCorrection?.(result, "cancelled"); return;
        }
        if (!result?.edits?.length) { assistantData.finishCorrection?.(result, "unchanged"); return; }
        const corrected = original.slice(0, start) + result.text + original.slice(end);
        spellingUndo = {before: original, after: corrected, cursor: cursor, report: result};
        assistantData.draftText = corrected;
        composer.cursorPosition = Math.max(0, Math.min(corrected.length, cursor + result.text.length - text.length));
        assistantData.finishCorrection?.(result, "applied");
      } finally { correctingSpelling = false; }
    }, provider);
  }
  // Ctrl+Tab toggles between fast Hydrogen and deep Neon modes.
  function cycleThinking(delta) {
    if (!active) return;
    root.assistantData.cycleThinking(delta);
    showNotice("Mode · " + root.assistantData.thinkingName);
  }
  function handleEscape() {
    if (showingCorrection) { assistantData.decideCorrection(false); return; }
    if (showingPermission) { decidePermission(false); return; }
    if (helpOpen) helpOpen = false;
    else if (selectedText) clearTextSelection();
    else if (searchOpen) closeSearch();
    else if (composerExpanded && composer.activeFocus) composerExpanded = false;
    else if (composer.activeFocus || messageIndex >= 0) { clearMessageSelection(); focusNavigation(); }
    else closeRequested();
  }

  onActiveChanged: {
    if (!active) closeViewer();
    if (active) {
      pinLatest = true; Qt.callLater(scrollToEnd);
      if (!passive) Qt.callLater(showingCorrection ? focusNavigation : compose);
    }
    else {
      composerExpanded = false; helpOpen = false; clearTextSelection(); clearMessageSelection();
      if (searchOpen) closeSearch();
      assistantData.flushDraft();
    }
  }
  onWindowFocusedChanged: ++spellingFocusRevision
  Connections {
    target: root.composer
    function onActiveFocusChanged() { ++root.spellingFocusRevision; if (root.composer.activeFocus) root.clearMessageSelection(); }
  }
  Connections {
    target: root.assistantData
    function onMessagesUpdating() {
      // Keep the reading position when older pages are prepended.
      if (root.pinLatest) { root.scrollAnchor = null; return; }
      const item = column.childAt(10, history.contentY + 2);
      root.scrollAnchor = item && item.message ? {id: item.message.id, offset: history.contentY - item.y} : null;
    }
    function onMessagesLoaded(older) {
      Qt.callLater(() => {
        column.forceLayout();
        if (root.pinLatest) root.scrollToEnd();
        else if (root.scrollAnchor) {
          const index = root.messages.findIndex(message => message.id === root.scrollAnchor.id);
          const item = root.itemFor(index);
          if (item) root.scrollTo(item.y + root.scrollAnchor.offset);
        }
        root.scrollAnchor = null;
        if (root.revealMessageID) root.revealMatch();
      });
    }
    function onMessageSent() { root.pinLatest = true; Qt.callLater(root.scrollToEnd); }
    function onConversationReset() {
      root.clearTextSelection(); root.clearMessageSelection();
      if (root.searchOpen) root.closeSearch();
      root.pinLatest = true;
      if (root.active) root.showNotice("Conversation reset");
    }
  }

  Item { id: navigationFocus; focus: true }
  onActivePermissionChanged: {
    if (!activePermission || activePermission.requestId !== submittedPermissionID) submittedPermissionID = "";
  }
  onShowingPermissionChanged: {
    if (showingPermission) {
      restoreComposerAfterPermission = composer.activeFocus;
      if (activeFocus) navigationFocus.forceActiveFocus();
    } else if (restoreComposerAfterPermission) {
      restoreComposerAfterPermission = false;
      if (active && windowFocused && !showingCorrection && !helpOpen) Qt.callLater(compose);
    }
  }
  onShowingCorrectionChanged: if (showingCorrection && activeFocus) navigationFocus.forceActiveFocus()
  Shortcut {
    sequences: ["Return", "Enter"]; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.active && root.windowFocused && root.showingCorrection
    onActivated: root.assistantData.decideCorrection(true)
  }
  Shortcut {
    sequence: "Escape"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.active && root.windowFocused && root.showingCorrection
    onActivated: root.assistantData.decideCorrection(false)
  }
  Shortcut {
    sequences: ["Return", "Enter"]; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.active && root.windowFocused && root.showingPermission
    onActivated: root.decidePermission(true)
  }
  Shortcut {
    sequence: "Escape"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.active && root.windowFocused && root.showingPermission
    onActivated: root.decidePermission(false)
  }
  Keys.onPressed: event => {
    if (!root.active || !root.windowFocused) return;
    if (event.key === Qt.Key_Escape) { root.handleEscape(); event.accepted = true; return; }
    if (root.showingPermission) {
      if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
        if (!event.isAutoRepeat) root.decidePermission(true);
      }
      event.accepted = true;
      return;
    }
    if (root.helpOpen) { event.accepted = true; return; }
    if (composer.activeFocus || searchField.activeFocus) return;
    if ((event.modifiers & Qt.ControlModifier) && event.key === Qt.Key_C && root.selectedText) {
      root.copyText(root.selectedText, "Selection copied"); event.accepted = true; return;
    }
    if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return;
    const key = event.text;
    if (root.searchOpen && (key === "n" || key === "N")) { root.moveMatch(key === "N" ? -1 : 1); event.accepted = true; }
    else if (key === "j" || key === "k") { root.moveMessageSelection(key === "j" ? 1 : -1); event.accepted = true; }
    else if (key === "G") { root.pinLatest = true; root.clearMessageSelection(); root.scrollToEnd(); event.accepted = true; }
    else if (key === "y") { if (!event.isAutoRepeat) root.yank(); event.accepted = true; }
    else if (key === "l" && root.selectedMessage) { if (!event.isAutoRepeat) root.openSelectedLink(); event.accepted = true; }
    else if (key === "o" && root.selectedMessage) { if (!event.isAutoRepeat) root.openSelectedImage(); event.accepted = true; }
    else if (key === "/") { root.openSearch(); event.accepted = true; }
    else if (key === "?") { if (!event.isAutoRepeat) root.helpOpen = true; event.accepted = true; }
    else if (key === "i" || event.key === Qt.Key_Return || event.key === Qt.Key_Enter) { root.compose(); event.accepted = true; }
  }
  Shortcut {
    sequence: "Ctrl+S"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseShortcuts && composerSurface.canReset
    onActivated: root.assistantData.resetConversation()
  }
  Shortcut {
    sequence: "Ctrl+Tab"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseShortcuts && !composer.inputMethodComposing
    onActivated: root.cycleThinking(1)
  }
  Shortcut {
    sequences: ["Ctrl+Shift+Tab", "Ctrl+Shift+Backtab"]; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseShortcuts && !composer.inputMethodComposing
    onActivated: root.cycleThinking(-1)
  }
  Shortcut {
    sequence: "Ctrl+Space"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseComposerShortcuts
    onActivated: root.composerExpanded = !root.composerExpanded
  }
  Shortcut {
    sequence: "Alt+Tab"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseComposerShortcuts
    onActivated: root.correctSpelling(false, "gemini")
  }
  Shortcut {
    sequence: "Ctrl+Alt+Tab"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseComposerShortcuts
    onActivated: root.correctSpelling(false)
  }
  Shortcut {
    sequence: "Ctrl+Alt+Shift+Tab"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseComposerShortcuts
    onActivated: root.correctSpelling(true)
  }
  Shortcut {
    sequence: "Ctrl+H"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseShortcuts
    onActivated: root.focusNavigation()
  }
  Shortcut {
    sequence: "Ctrl+L"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseShortcuts
    onActivated: root.compose()
  }
  Shortcut {
    sequence: "Ctrl+J"; context: Qt.ApplicationShortcut
    enabled: root.canUseShortcuts && !composer.inputMethodComposing
    onActivated: root.searchOpen ? root.moveMatch(1) : root.moveMessageSelection(1)
  }
  Shortcut {
    sequence: "Ctrl+K"; context: Qt.ApplicationShortcut
    enabled: root.canUseShortcuts && !composer.inputMethodComposing
    onActivated: root.searchOpen ? root.moveMatch(-1) : root.moveMessageSelection(-1)
  }
  Shortcut {
    sequence: "Ctrl+/"; context: Qt.ApplicationShortcut; autoRepeat: false
    enabled: root.canUseShortcuts && !composer.inputMethodComposing
    onActivated: root.openSearch()
  }
  Shortcut {
    sequences: ["Ctrl++", "Ctrl+=", "Ctrl+Shift++", "Ctrl+Shift+="]; context: Qt.ApplicationShortcut
    enabled: root.canUseShortcuts
    onActivated: root.changeTextSize(1)
  }
  Shortcut { sequence: "Ctrl+-"; context: Qt.ApplicationShortcut; enabled: root.canUseShortcuts; onActivated: root.changeTextSize(-1) }
  Shortcut { sequence: "Ctrl+0"; context: Qt.ApplicationShortcut; enabled: root.canUseShortcuts; onActivated: root.changeTextSize(0) }

  Item {
    id: chatSurface
    objectName: "assistantChatSurface"
    anchors.fill: parent
    visible: !root.showingCorrection
    layer.enabled: root.showingPermission
    layer.effect: MultiEffect {
      blurEnabled: true
      blur: 0.72
      blurMax: 32
      autoPaddingEnabled: false
    }
    ColumnLayout {
      id: layout
      anchors { fill: parent; leftMargin: 22; rightMargin: 22; topMargin: 16; bottomMargin: 18 }
      spacing: 10
    Rectangle {
      id: searchBar
      objectName: "assistantSearchBar"
      Layout.fillWidth: true
      Layout.preferredHeight: root.searchOpen ? 40 : 0
      visible: root.searchOpen
      radius: 20; color: Theme.surface
      RowLayout {
        anchors { fill: parent; leftMargin: 14; rightMargin: 8 }
        spacing: 8
        Icon { name: "search"; size: 16; color: root.accent }
        TextField {
          id: searchField
          objectName: "assistantSearchField"
          Layout.fillWidth: true
          placeholderText: "Search the conversation"
          color: Theme.foreground; placeholderTextColor: Theme.inactive
          font { family: "Ubuntu Nerd Font"; pixelSize: 15 }
          background: null
          onTextChanged: searchTimer.restart()
          Keys.onPressed: event => {
            if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
              searchTimer.stop();
              // Enter on an unchanged query steps to the previous (older) match.
              if (searchField.text === root.searchedQuery && root.searchMatches.length) root.moveMatch(event.modifiers & Qt.ShiftModifier ? 1 : -1);
              else root.runSearch();
              event.accepted = true;
            }
          }
        }
        Text {
          objectName: "assistantSearchCount"
          text: root.searchError || (root.searchMatches.length ? (root.searchIndex + 1) + " / " + root.searchMatches.length : "")
          color: root.searchError ? Theme.error : Theme.secondary
          font { family: "Ubuntu Nerd Font"; pixelSize: 13 }
        }
      }
      Timer { id: searchTimer; interval: 220; onTriggered: root.runSearch() }
    }
    Item {
      Layout.fillWidth: true; Layout.fillHeight: true
      Flickable {
        id: history
        objectName: "assistantHistory"
        anchors.fill: parent
        clip: true
        contentWidth: width
        contentHeight: column.height
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        // Only a user gesture (wheel, drag, scrollbar) releases the bottom anchor,
        // and returning to the end restores it. Layout can move contentY too, e.g.
        // pixel rounding while a reply grows: that must not stop the follow.
        readonly property bool userScrolling: moving || wheel.driving || historyScrollBar.pressed || wheelGesture.running
        readonly property bool atEnd: contentY >= contentHeight - height - 8
        property real lastContentY: 0
        onContentYChanged: {
          const upward = contentY < lastContentY - 0.5;
          lastContentY = contentY;
          if (root.programmaticScroll) return;
          // A gesture still settling at the bottom while the reply grows is
          // not a request to stop following: only moving up releases it.
          if (userScrolling && atEnd) root.pinLatest = true;
          else if (userScrolling && upward) root.pinLatest = false;
          if (contentY < 240) Qt.callLater(root.assistantData.loadOlderMessages);
        }
        onMovementEnded: if (atEnd) root.pinLatest = true
        onContentHeightChanged: Qt.callLater(root.followLatest)
        onHeightChanged: Qt.callLater(root.followLatest)
        ScrollBar.vertical: ScrollBar { id: historyScrollBar; policy: ScrollBar.AsNeeded }
        AcceleratedScroll { id: wheel; flickable: history; inputEnabled: root.active; onScrolled: wheelGesture.restart() }
        // Touchpad gestures arrive as native scroll events between movements.
        Timer { id: wheelGesture; interval: 200 }
        Column {
          id: column
          width: history.width
          spacing: 10
          topPadding: 4
          Text {
            width: parent.width
            visible: !root.assistantData.hasOlderMessages && root.messages.length > 0
            horizontalAlignment: Text.AlignHCenter
            text: root.messages.length ? Format.dateLabel(root.messages[0].timestamp) : ""
            color: Theme.inactive
            font { family: "Ubuntu Nerd Font"; pixelSize: 13 }
          }
          Repeater {
            id: rows
            model: KeyedListModel { rows: root.messages; immutableRows: true }
            delegate: AssistantMessage {
              id: bubble
              required property var row
              required property int index
              width: column.width
              message: row
              mathRenderer: root.assistantData.mathRenderer
              baseSize: 18
              textScale: root.textScale
              accent: root.accent
              assistantName: root.assistantData.title
              modelKey: root.assistantData.conversation
              selected: index === root.messageIndex
              searchQuery: root.activeQuery
              currentMatch: !!root.currentMatchID && row.id === root.currentMatchID
              onSelectedRequested: { root.messageIndex = index; root.focusNavigation(); }
              onTextSelectionStarted: root.claimTextSelection(bubble)
              onOpenRequested: url => root.linkOpener(url)
              onImageRequested: url => root.openImage(url)
              // Only new messages arriving at the end animate, never a page.
              Component.onCompleted: if (root.active && root.pinLatest && root.assistantData.sending && index >= root.messages.length - 2) playArrival()
            }
          }
        }
      }
      // An empty conversation shows the Gemini mark, name and status.
      Row {
        id: modelCard
        objectName: "assistantModelCard"
        anchors.centerIn: parent
        spacing: 20
        visible: root.messages.length === 0
        Image {
          objectName: "assistantModelLogo"
          anchors.verticalCenter: parent.verticalCenter
          width: 58; height: 58
          source: Format.modelIcon(root.assistantData.conversation, root.accent)
          sourceSize: Qt.size(Math.ceil(width * Screen.devicePixelRatio), Math.ceil(height * Screen.devicePixelRatio))
          fillMode: Image.PreserveAspectFit
          smooth: true
        }
        Column {
          anchors.verticalCenter: parent.verticalCenter
          spacing: 2
          Text {
            text: root.assistantData.title
            textFormat: Text.PlainText
            color: Theme.foreground
            font { family: "Ubuntu Nerd Font"; pixelSize: 34; weight: Font.DemiBold }
          }
          Text {
            objectName: "assistantStatus"
            text: !root.assistantData.available ? "Assistant service starting…"
              : root.assistantData.resetting ? "Resetting…" : root.assistantData.modelLabel
            textFormat: Text.PlainText
            color: Theme.secondary
            font { family: "Ubuntu Nerd Font"; pixelSize: 21 }
          }
        }
      }
      Rectangle {
        objectName: "assistantNotice"
        anchors { horizontalCenter: parent.horizontalCenter; bottom: parent.bottom; bottomMargin: 12 }
        width: noticeText.implicitWidth + 36; height: 34; radius: 17
        color: Theme.surfaceRaised
        visible: root.notice !== ""
        Text { id: noticeText; objectName: "assistantNoticeText"; anchors.centerIn: parent; text: root.notice; color: Theme.foreground; font { family: "Ubuntu Nerd Font"; pixelSize: 15 } }
      }
      Timer { id: noticeTimer; interval: 1600; onTriggered: root.notice = "" }
    }
    Rectangle {
      id: errorBanner
      objectName: "assistantError"
      Layout.fillWidth: true
      implicitHeight: errorText.implicitHeight + 16
      visible: !!root.assistantData.lastError
      color: Qt.alpha(Theme.error, 0.12); radius: 10
      Text {
        id: errorText
        anchors { left: parent.left; right: dismissError.left; verticalCenter: parent.verticalCenter; margins: 10 }
        text: root.assistantData.lastError; textFormat: Text.PlainText; wrapMode: Text.Wrap
        color: Theme.error; font { family: "Ubuntu Nerd Font"; pixelSize: 14 }
      }
      Button {
        id: dismissError
        anchors { right: parent.right; rightMargin: 6; verticalCenter: parent.verticalCenter }
        width: 28; height: 28; focusPolicy: Qt.NoFocus
        Accessible.name: "Dismiss error"
        background: null
        contentItem: Icon { name: "x"; size: 14; color: Theme.error }
        onClicked: root.assistantData.lastError = ""
      }
    }
    // The composer, then the thinking level as a dot on the far right.
    RowLayout {
      id: composerRow
      // The history keeps its gap above the composer even at zero height:
      // counting it keeps the composer's bottom edge still while it grows.
      readonly property real expandedHeight: Math.max(composerSurface.implicitHeight, layout.height - layout.spacing
        - (searchBar.visible ? searchBar.height + layout.spacing : 0) - (errorBanner.visible ? errorBanner.height + layout.spacing : 0))
      Layout.fillWidth: true
      readonly property real targetHeight: Math.round(composerSurface.implicitHeight + (expandedHeight - composerSurface.implicitHeight) * root.composerExpansion)
      // Exactly this height: the composer's fillHeight must not stretch the row.
      Layout.preferredHeight: targetHeight
      Layout.maximumHeight: targetHeight
      spacing: 14
      AssistantComposer {
        id: composerSurface
        Layout.fillWidth: true
        Layout.fillHeight: true
        expanded: root.composerExpanded || root.composerExpansion > 0
        assistantData: root.assistantData
        active: root.active
        vimEditing: root.vimEditing
        textSize: root.assistantData.textSize
        accent: root.accent
        onSubmitRequested: root.submit()
        onCopyRequested: text => root.copyText(text, "Text copied")
        onOpenRequested: url => root.linkOpener(url)
        onImageRequested: (url, urls) => root.openImage(url, urls)
      }
      AssistantThinkingDot {
        // Centered on the composer's buttons, which stay at its bottom.
        Layout.alignment: Qt.AlignBottom
        Layout.bottomMargin: composerSurface.buttonCenter - height / 2
        color: root.assistantData.thinkingColor
        level: root.assistantData.thinkingName
        onClicked: root.cycleThinking(1)
      }
    }
    }
  }
  AssistantPermission {
    anchors.fill: parent
    permission: root.showingPermission ? root.activePermission : null
    accent: root.accent
    textScale: root.textScale
  }
  AssistantCorrection {
    id: correctionReport
    anchors.fill: parent
    visible: root.showingCorrection
    report: root.assistantData.correction
    onFocusRequested: root.focusNavigation()
  }
  // Ctrl+wheel zooms the text; plain wheel stays with the history.
  WheelHandler {
    target: null
    enabled: root.active && !root.helpOpen && !root.showingPermission
    acceptedModifiers: Qt.ControlModifier
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    onWheel: event => { root.zoomWheel(event.angleDelta.y, event.pixelDelta.y); event.accepted = true; }
  }
  Rectangle {
    objectName: "assistantHelp"
    anchors.fill: parent
    visible: root.helpOpen
    color: Qt.alpha("#000000", 0.92)
    radius: 18
    MouseArea { anchors.fill: parent; onClicked: root.helpOpen = false }
    Column {
      anchors.centerIn: parent
      spacing: 6
      Repeater {
        model: [
          "CONVERSATION",
          "Enter     Send · Shift + Enter     New line",
          "Ctrl + s     Reset conversation and context (draft kept)",
          "Ctrl + Tab / + Shift     Mode: Hydrogen (fast) ↔ Neon (deep)",
          "Enter during a reply     Queue the message · again, empty     Stop and send it",
          "Send button during a reply, empty composer     Stop the reply",
          "Ctrl + Space     Expand / restore the writing area",
          "Alt + Tab     Correct with Gemini · Ctrl + Alt + Tab     Qwen · + Shift: undo",
          "Ctrl + h / Ctrl + l     Messages / composer",
          "MESSAGES",
          "Ctrl + j / k  or  j / k     Select the next / previous message",
          "y     Copy the selection, else the message's Markdown",
          "l     Open the message's first link · G     Latest message",
          "o     Open the message's image · then h / l     Other images · o / Esc     Close",
          "Ctrl + /  or  /     Search · n / N or Ctrl + j / k     Next / previous match",
          "Ctrl + + / − / 0, Ctrl + wheel     Text size",
          "Esc     Step back, then fold into the clock · Cmd + I     Toggle"
        ]
        delegate: Text {
          required property string modelData
          text: modelData
          textFormat: Text.PlainText
          color: modelData === modelData.toUpperCase() ? root.accent : Theme.foreground
          font { family: "JetBrainsMono Nerd Font"; pixelSize: modelData === modelData.toUpperCase() ? 13 : 15; weight: modelData === modelData.toUpperCase() ? Font.Bold : Font.Normal }
          topPadding: modelData === modelData.toUpperCase() ? 10 : 0
        }
      }
    }
  }
}
