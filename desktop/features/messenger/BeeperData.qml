import QtQuick
import Quickshell
import Quickshell.Io
import "./BeeperFormat.js" as Format
import "../../ui/Theme.js" as Theme

// One instance is shared by all monitors. No credentials enter logs or Nix.
Scope {
  id: root
  property list<string> command: ["quickshell-beeper", "--stdio"]
  property bool enabled: true
  property bool demo: false
  property string state: demo ? "demo" : "loading-token"
  property real statusRevision: -1
  property bool savingToken: false
  readonly property string connectionState: state
  readonly property bool tokenRequired: state === "needs-token" || state === "invalid-token"
  property string statusMessage: ""
  property string lastError: ""
  readonly property bool connected: state === "connected" || state === "demo"
  property var accounts: []
  property bool loadingAccounts: false
  property int accountsGeneration: 0
  readonly property var accountConnectionIssues: Format.accountConnectionIssues(accounts, chats)
  readonly property string serviceConnectionIssue: Format.serviceConnectionIssue(state)
  property string networkFilter: "all"
  property bool showLowPriority: false
  property bool unreadFirst: false
  property var lowPriorityPending: ({})
  property var readStateOperations: ({})
  property int chatsRevision: 0
  property var reactionOperations: ({})
  property var attachmentSaveOperations: ({})
  property var chatStore: ({records: {}, order: [], versions: {}, complete: false})
  property int chatStateSequence: 0
  readonly property var chats: {
    const {order, records} = chatStore;
    return order.map(id => records[id]);
  }
  readonly property var inboxChats: {
    const low = showLowPriority, network = networkFilter;
    return Format.orderChats(chats.filter(chat => Format.isChatInView(chat, low)
      && (network === "all" || Format.networkBadge(chat.network).key === network)), unreadFirst);
  }
  readonly property int inboxUnreadCount: unreadConversationCount(networkFilter)
  readonly property alias chatPreviews: previewResolver.entries
  property bool loadingUnreadCounts: false
  property bool unreadCountsDirty: false
  property bool unreadCountsUrgent: false
  property int unreadCountsGeneration: 0
  property real lastUnreadCountsAttempt: 0
  readonly property bool unreadCountsReady: demo || chatStore.complete
  property var messages: []
  readonly property var messageIndexes: {
    const indexes = Object.create(null);
    messages.forEach((message, index) => { indexes[message.id] = index; });
    return indexes;
  }
  property var readReceiptCache: ({})
  readonly property var readReceiptReaders: Format.readReceiptReaders(messages, currentChat, accounts, readReceiptCache)
  property var quotedMessages: ({})
  property var waveforms: ({})
  readonly property alias audioPlayback: audioPlayback
  property var waveformQueue: []
  property bool waveformBusy: false
  property var searchResults: []
  property string currentChatID: ""
  property string targetMessageID: ""
  readonly property var currentChat: chatStore.records[currentChatID] || null
  property var senderColorRegistry: ({})
  property var senderColors: ({})
  property bool loading: false
  property bool loadingMessages: false
  property int navigationLoadDelay: 90
  readonly property bool historyLoadPending: navigationLoadTimer.running
  property bool trailingChatsRefresh: false
  property bool trailingMessagesRefresh: false
  property bool sending: false
  property bool hasOlderMessages: false
  property bool hasMoreChats: false
  // A failed page pauses automatic pagination until a fresh refresh/reconnect.
  // Do not turn a viewport sentinel into a tight retry loop.
  property bool chatsPaginationBlocked: false
  property bool messagesPaginationBlocked: false
  property alias chatTextSize: preferences.textSize
  // q clamps Shelby's messages, only inside the gausst conversation.
  readonly property bool canCollapseShelby: Format.isShelbyCollapseChat(currentChat)
  property alias shelbyCollapsed: preferences.shelbyCollapsed
  readonly property bool collapseShelby: canCollapseShelby && shelbyCollapsed
  property string oldestCursor: ""
  property string chatsCursor: ""
  property bool chatsInitialized: false
  property var deletedChatIDs: ({})
  property var deletedMessageIDs: ({})
  property string draftText: ""
  property var draftAttachments: []
  readonly property var draftAttachment: draftAttachments[0] || null
  property int stagingAttachments: 0
  property string replyToMessageID: ""
  property bool viewFocused: false
  property var viewOwner: null
  // Only the last active monitor retains message layouts while the panel is
  // closed. This is independent of focus/notification and playback ownership.
  property var historyOwner: null
  property bool viewAtLatest: true
  property var viewPositions: ({})
  property int sequence: 0
  property int chatGeneration: 0
  property int draftRevision: 0
  property bool restoringDraft: false
  property bool draftDirty: false
  property var pending: ({})
  property var localDrafts: ({})
  property var savedSendDrafts: ({})
  property var retiredSendDrafts: ({})
  readonly property var recoverableDrafts: savedSendDrafts[currentChatID] || []
  property var demoMessages: ({})
  signal openRequested(string chatID, string messageID)
  signal messagesUpdating()
  signal messagesLoaded(bool older)
  signal messageSent(string chatID)
  signal quotesUpdating()
  signal quotesUpdated()
  signal tokenStored()
  signal chatPriorityChanged(string chatID, bool lowPriority)
  signal readStateApplying(string chatID)
  signal readStateApplied(string chatID)
  signal attachmentsSaved(string chatID, string messageID, int saved, int total, string directory)

  BeeperAudioPlayback { id: audioPlayback; beeperData: root }
  BeeperChatPreviews { id: previewResolver; beeperData: root }

  PersistentProperties {
    id: preferences
    reloadableId: "messengerPreferences"
    property int textSize: Theme.beeperFont.body
    property bool shelbyCollapsed: false
  }
  function toggleShelbyCollapsed() {
    if (!canCollapseShelby) return false;
    shelbyCollapsed = !shelbyCollapsed;
    return true;
  }
  function setChatTextSize(size) {
    chatTextSize = Math.max(14, Math.min(36, Math.round(size)));
  }
  function saveMessageAttachments(message) {
    const chatID = message?.chatID || currentChatID, messageID = message?.id;
    const attachments = (message?.attachments || []).map(attachment => Object.assign({}, attachment));
    const key = JSON.stringify([chatID, messageID]);
    if (!chatID || !messageID || !attachments.length || attachmentSaveOperations[key]) return false;
    attachmentSaveOperations = Object.assign({}, attachmentSaveOperations, {[key]: true});
    let saved = 0, firstError = "", directory = "Downloads";
    // Keep the original message's files even if the view changes or closes.
    // Serialize saves and keep going after a failure so every file is tried.
    function saveNext(index) {
      if (index === attachments.length) {
        const operations = Object.assign({}, root.attachmentSaveOperations);
        delete operations[key]; root.attachmentSaveOperations = operations;
        if (firstError) root.lastError = firstError;
        root.attachmentsSaved(chatID, messageID, saved, attachments.length, directory);
        return;
      }
      const attachment = attachments[index];
      root.request("saveAttachment", {url: Format.attachmentSource(attachment),
        fileName: attachment.fileName || "", mimeType: attachment.mimeType || attachment.mime || ""}, (result, error) => {
        if (error || !result?.path) firstError = firstError || error?.message || "Could not save this attachment.";
        else { ++saved; directory = result.path.split("/").slice(-2, -1)[0] || "Downloads"; }
        Qt.callLater(() => saveNext(index + 1));
      }, true);
    }
    Qt.callLater(() => saveNext(0));
    return true;
  }
  function ensureWaveform(url) {
    if (demo || !connected || !url) return;
    const key = JSON.stringify(url);
    if (waveforms[key]) return;
    const cache = Object.assign({}, waveforms);
    if (waveformQueue.length >= 32) {
      delete cache[JSON.stringify(waveformQueue[0])];
      waveformQueue = waveformQueue.slice(1);
    }
    const finished = Object.keys(cache).filter(id => !cache[id].pending);
    if (finished.length >= 128) delete cache[finished[0]];
    cache[key] = {pending: true, peaks: []}; waveforms = cache;
    waveformQueue = waveformQueue.concat([url]);
    processWaveforms();
  }
  function processWaveforms() {
    if (waveformBusy || !connected || !waveformQueue.length) return;
    const url = waveformQueue[0], key = JSON.stringify(url);
    waveformQueue = waveformQueue.slice(1); waveformBusy = true;
    request("waveform", {url: url}, (result, error) => {
      waveforms = Object.assign({}, waveforms, {[key]: {pending: false,
        peaks: !error && result?.peaks ? result.peaks : [],
        durationMs: !error && result?.durationMs > 0 ? result.durationMs : 0}});
      waveformBusy = false; Qt.callLater(processWaveforms);
    }, true);
  }
  onConnectedChanged: {
    if (connected) {
      const cache = Object.assign({}, waveforms);
      for (const key of Object.keys(cache)) if (!cache[key].pending && !cache[key].peaks.length) delete cache[key];
      waveforms = cache;
      Qt.callLater(processWaveforms);
      Qt.callLater(() => scheduleUnreadCounts(true));
    } else {
      navigationLoadTimer.stop(); messagesTimer.stop(); refreshTimer.stop();
      ++accountsGeneration; loadingAccounts = false;
      ++unreadCountsGeneration; unreadCountsTimer.stop();
      loadingUnreadCounts = false;
      chatStore = Object.assign({}, chatStore, {complete: false});
    }
  }
  // All confirmed chat state lives in this store. The ordered sidebar and the
  // complete unread total are projections of the SAME records, never caches
  // patched independently. Pending actions do not alter these records.
  function replaceChats(rows) {
    commitChatRows(rows, ++chatStateSequence, "replace");
  }
  function commitChatRows(rows, sequence, mode) {
    const previousStore = chatStore;
    const replace = mode === "replace", scan = mode === "states";
    let records = replace ? {} : previousStore.records;
    // Advance the request watermark even if the data did not change. Only
    // published records and ordering need to invalidate the views.
    const versions = replace ? {} : previousStore.versions;
    const ids = [], seen = Object.create(null), completedReads = [];
    const deleted = deletedChatIDs, pendingReads = readStateOperations;
    const stateFields = ["unreadCount", "isMarkedUnread", "network", "isLowPriority"];
    for (const row of rows) {
      const id = row?.id;
      if (!id || deleted[id] || seen[id]) continue;
      seen[id] = true;
      if (!scan) ids.push(id);
      const previous = records[id];
      const stale = (versions[id] || 0) > sequence || (mode !== "patch" && pendingReads[id]);
      if (!stale) versions[id] = sequence;
      // The lightweight chatStates response contains only these four fields.
      if (scan && (stale || (previous && previous.unreadCount === row.unreadCount
          && previous.isMarkedUnread === row.isMarkedUnread && previous.network === row.network
          && previous.isLowPriority === row.isLowPriority))) continue;
      const merged = Object.assign({}, previous, row);
      if (stale) {
        for (const field of stateFields) {
          if (previous?.[field] !== undefined) merged[field] = previous[field];
          else delete merged[field];
        }
      } else if (mode !== "patch" && !scan) {
        merged.unreadCount = row.unreadCount || 0;
        merged.isMarkedUnread = row.isMarkedUnread === true;
        merged.isLowPriority = row.isLowPriority === true;
      }
      if (!scan && previous && JSON.stringify(merged) === JSON.stringify(previous)) continue;
      if (records === previousStore.records) records = Object.assign({}, records);
      records[id] = merged;
      if (Format.isChatUnread(previousStore.records[id]) && !Format.isChatUnread(merged)) completedReads.push(id);
    }
    let order = previousStore.order;
    if (scan) {
      let removed = false;
      for (const id of Object.keys(records))
        if (!seen[id] && (versions[id] || 0) <= sequence && !pendingReads[id]) {
          if (records === previousStore.records) records = Object.assign({}, records);
          delete records[id]; delete versions[id]; removed = true;
        }
      if (removed) order = order.filter(id => records[id]);
    } else if (replace) order = ids;
    else if (mode === "page" && ids.some((id, i) => order[i] !== id))
      order = ids.concat(order.filter(id => !seen[id]));
    else if (mode === "older") {
      const existing = Object.create(null);
      for (const id of order) existing[id] = true;
      const extra = ids.filter(id => !existing[id]);
      if (extra.length) order = order.concat(extra);
    }
    const complete = scan || (replace ? demo : previousStore.complete);
    if (records !== previousStore.records || order !== previousStore.order || complete !== previousStore.complete) {
      for (const id of completedReads) readStateApplying(id);
      chatStore = {records, order, versions, complete};
      for (const id of completedReads) readStateApplied(id);
    } else previewResolver.refreshExpired();
    if (scan && currentChatID && !records[currentChatID]) clearSelection();
  }
  function removeChats(ids) {
    const records = Object.assign({}, chatStore.records), versions = Object.assign({}, chatStore.versions);
    for (const id of ids) { delete records[id]; delete versions[id]; }
    chatStore = {records: records, order: chatStore.order.filter(id => records[id]),
      versions: versions, complete: chatStore.complete};
  }
  function unreadConversationCount(network, lowPriorityOnly = showLowPriority) {
    return Object.values(chatStore.records).filter(chat => Format.isChatUnread(chat)
      && Format.isChatInView(chat, lowPriorityOnly)
      && (network === "all" || Format.networkBadge(chat.network).key === network)).length;
  }
  function scheduleUnreadCounts(immediate = false) {
    if (demo || !connected) return;
    unreadCountsDirty = true; unreadCountsUrgent = unreadCountsUrgent || immediate;
    if (Object.keys(readStateOperations).length || loadingUnreadCounts) return;
    if (unreadCountsTimer.running && !immediate) return;
    unreadCountsTimer.interval = immediate ? 0 : Math.max(150, 3000 - (Date.now() - lastUnreadCountsAttempt));
    unreadCountsTimer.restart();
  }
  function refreshUnreadCounts() {
    if (demo || !connected || loadingUnreadCounts) return;
    if (Object.keys(readStateOperations).length) { unreadCountsDirty = true; return; }
    const generation = unreadCountsGeneration, revision = chatsRevision, sequence = ++chatStateSequence;
    unreadCountsDirty = false; unreadCountsUrgent = false;
    loadingUnreadCounts = true; lastUnreadCountsAttempt = Date.now();
    request("chatStates", {}, (result, error) => {
      if (generation !== unreadCountsGeneration || !connected) return;
      loadingUnreadCounts = false;
      if (revision !== chatsRevision) { scheduleUnreadCounts(true); return; }
      if (!error && Array.isArray(result?.items) && result.items.every(row => row?.id
          && validReadState(row.id, row) && typeof row.network === "string" && typeof row.isLowPriority === "boolean"))
        commitChatRows(result.items, sequence, "states");
      // A failed scan leaves the last confirmed records intact.
      if (unreadCountsDirty) scheduleUnreadCounts(unreadCountsUrgent);
    }, true);
  }

  function refreshSenderColors() {
    if (currentChat?.type !== "group") {
      if (Object.keys(senderColors).length) senderColors = ({});
      return;
    }
    const identities = (currentChat.participants?.items || []).map(person => person.id).filter(Boolean);
    for (const message of messages) {
      if (!message.chatID || message.chatID === currentChatID) identities.push(Format.senderKey(message));
    }
    for (const entry of Object.values(quotedMessages))
      if (entry.state === "ready" && entry.message) identities.push(Format.senderKey(entry.message));
    const previous = senderColorRegistry[currentChatID];
    if (previous && identities.every(id => previous[id])) {
      if (senderColors !== previous) senderColors = previous;
      return;
    }
    const colors = Format.assignSenderColors(previous || {}, identities, Theme.beeperSenderColors);
    // Preserve existing assignments when history or new participants arrive.
    senderColorRegistry[currentChatID] = colors;
    senderColors = colors;
  }
  onCurrentChatChanged: refreshSenderColors()
  onMessagesChanged: refreshSenderColors()
  onQuotedMessagesChanged: refreshSenderColors()

  function request(method, params, callback, quiet) {
    if (demo) { demoRequest(method, params || {}, callback); return; }
    if (!backend.running) { if (callback) callback(null, {message: "The messaging service is unavailable."}); return; }
    const id = ++sequence;
    pending[id] = {callback: callback, method: method, quiet: quiet === true};
    backend.write(JSON.stringify({id: id, method: method, params: params || {}}) + "\n");
  }
  function acceptLine(line) {
    let response;
    try { response = JSON.parse(line); } catch (_) { lastError = "Could not read the service response."; return; }
    if (response.event) {
      if (response.event === "status") {
        applyStatus(response.data);
      } else if (response.event === "chatsChanged") { refreshTimer.restart(); scheduleUnreadCounts(); }
      else if (response.event === "chatsDeleted") {
        const ids = new Set(response.data.ids || []);
        const deleted = Object.assign({}, deletedChatIDs);
        ids.forEach(id => { deleted[id] = true; }); deletedChatIDs = deleted;
        if (ids.has(currentChatID)) clearSelection();
        removeChats(ids);
        scheduleUnreadCounts(true);
      }
      else if (response.event === "messagesChanged") {
        previewResolver.invalidate(response.data.chatID);
        if (response.data.chatID === currentChatID) { invalidateQuotes(); messagesTimer.restart(); }
      }
      else if (response.event === "messagesDeleted") {
        const chatID = response.data.chatID;
        previewResolver.invalidate(chatID);
        const ids = new Set(response.data.ids || []);
        const deleted = deletedMessageIDs[chatID] || {};
        ids.forEach(id => { deleted[id] = true; });
        deletedMessageIDs = Object.assign({}, deletedMessageIDs, {[chatID]: deleted});
        if (chatID === currentChatID) messages = messages.filter(message => !ids.has(message.id));
      } else if (response.event === "sendFailed" || response.event === "warning") lastError = response.data.message || response.data.error || "An action failed. Check the conversation before trying again.";
      else if (response.event === "pendingResolved") { refreshTimer.restart(); if (response.data.chatID === currentChatID) messagesTimer.restart(); }
      else if (response.event === "openChat") openRequested(response.data.chatID, response.data.messageID || "");
      return;
    }
    const operation = pending[response.id];
    if (!operation) return;
    delete pending[response.id];
    if (response.error && !operation.quiet) lastError = response.error.message || "The action failed.";
    if (operation.callback) operation.callback(response.result, response.error || null);
  }
  function applyStatus(result) {
    if (!result || !result.state) return;
    if (typeof result.revision === "number") {
      if (result.revision < statusRevision) return;
      statusRevision = result.revision;
    }
    const wasConnected = connected;
    state = result.state; statusMessage = result.message || "";
    if (connected && !wasConnected) refresh();
  }
  function initialize() {
    request("status", {}, (result, error) => {
      if (error || !result) return;
      applyStatus(result);
    });
  }
  function retryConnection() {
    if (savingToken) return;
    lastError = "";
    request("reconnect", {}, (result, error) => { if (!error) applyStatus(result); });
  }
  function connectToken(token) {
    if (savingToken) return;
    lastError = ""; savingToken = true;
    request("connect", {token: token}, (result, error) => {
      savingToken = false;
      if (error) { initialize(); return; }
      applyStatus(result);
      tokenStored();
    });
  }
  function refresh() {
    invalidateQuotes();
    scheduleUnreadCounts(true);
    refreshAccounts();
    refreshChats(false);
    if (currentChatID) loadMessages(false);
  }
  function refreshAccounts() {
    if (!connected || loadingAccounts) return;
    const generation = accountsGeneration;
    loadingAccounts = true;
    request("accounts", {}, (result, error) => {
      if (generation !== accountsGeneration || !connected) return;
      loadingAccounts = false;
      const rows = Array.isArray(result) ? result : result?.items;
      if (!error && Array.isArray(rows) && JSON.stringify(rows) !== JSON.stringify(accounts)) accounts = rows;
    }, true);
  }
  function refreshChats(older) {
    if (!older) refreshTimer.stop();
    if (older && (!hasMoreChats || !chatsCursor || chatsPaginationBlocked)) return;
    if (loading) { if (!older) trailingChatsRefresh = true; return; }
    if (!older) chatsPaginationBlocked = false;
    const cursor = older ? chatsCursor : "";
    const revision = chatsRevision, sequence = ++chatStateSequence;
    loading = true;
    request("chats", older ? {cursor: cursor, direction: "before"} : {}, (result, error) => {
      // A catalog request started before a local mutation must not undo it.
      if (revision !== chatsRevision) {
        loading = false; trailingChatsRefresh = false;
        Qt.callLater(() => refreshChats(false));
        return;
      }
      if (trailingChatsRefresh) { trailingChatsRefresh = false; Qt.callLater(() => refreshChats(false)); }
      if (error || !result) { chatsPaginationBlocked = true; loading = false; return; }
      commitChatRows(result.items || [], sequence, older ? "older" : "page");
      if (older || !chatsInitialized) {
        chatsCursor = result.oldestCursor || "";
        hasMoreChats = !!result.hasMore && !!chatsCursor && chatsCursor !== cursor;
      }
      chatsInitialized = true;
      loading = false;
    });
  }
  function startChat(accountID, user, callback) {
    request("startChat", {accountID: accountID, user: user}, (result, error) => {
      const id = result?.id || result?.chatID;
      if (!error && !id) error = {message: "Beeper did not return a conversation. Refresh before trying again."};
      if (error) { callback(null, error); return; }
      const chat = Object.assign({}, chatStore.records[id], result, {id: id});
      commitChatRows([chat], ++chatStateSequence, "page");
      callback(chat, null);
    }, true);
  }
  function restoreComposer(draft) {
    restoringDraft = true;
    draftText = draft?.text || "";
    draftAttachments = attachmentsOf(draft);
    replyToMessageID = draft?.replyToMessageID || "";
    restoringDraft = false;
  }
  function switchConversation(chatID) {
    navigationLoadTimer.stop(); messagesTimer.stop();
    flushDraft(); draftDirty = false;
    ++chatGeneration;
    if (Object.keys(quotedMessages).length) quotedMessages = ({});
    currentChatID = chatID;
    if (messages.length) messages = [];
    loadingMessages = false; trailingMessagesRefresh = false;
    hasOlderMessages = false; oldestCursor = ""; messagesPaginationBlocked = false;
    restoreComposer(localDrafts[chatID]);
  }
  function selectChat(chatID, messageID, deferHistory = false) {
    targetMessageID = messageID || "";
    if (!chatID) return;
    const chat = chatStore.order.includes(chatID) ? chatStore.records[chatID] : null;
    // Explicit targets (including notifications) must be visible in the list.
    if (chat && !Format.isChatInView(chat, showLowPriority)) showLowPriority = !showLowPriority;
    if (networkFilter !== "all" && (!chat || Format.networkBadge(chat.network).key !== networkFilter)) networkFilter = "all";
    if (chatID === currentChatID) {
      if (historyLoadPending && (!deferHistory || targetMessageID)) loadMessages(false);
      else if (targetMessageID && !loadingMessages) messagesLoaded(false);
      return;
    }
    switchConversation(chatID);
    const generation = chatGeneration, revision = draftRevision;
    request("getDraft", {chatID: chatID}, (result, error) => {
      if (error || !result || generation !== chatGeneration) return;
      const recovered = mergeSavedSendDrafts(chatID, result.savedDrafts || []);
      if (revision !== draftRevision) {
        if (recovered) persistChatDraft(chatID);
        return;
      }
      // The service returns an explicit empty text when the draft was cleared.
      const hasContent = hasDraftContent(result);
      if (!hasContent && result.text !== "") return;
      restoreComposer(result);
      if (hasContent) localDrafts[chatID] = draftSnapshot();
      else delete localDrafts[chatID];
    });
    // Selection/drafts change immediately. During rapid sidebar navigation,
    // fetch only the conversation where the user pauses, not every row crossed.
    if (deferHistory && !demo && navigationLoadDelay > 0) navigationLoadTimer.restart();
    else loadMessages(false);
    updateView();
  }
  function clearSelection() {
    targetMessageID = "";
    switchConversation("");
    viewFocused = false; updateView(); messagesLoaded(false);
  }
  function loadMessages(older) {
    if (!currentChatID) return;
    if (!older) { navigationLoadTimer.stop(); messagesTimer.stop(); }
    if (older && (!hasOlderMessages || !oldestCursor || messagesPaginationBlocked)) return;
    if (loadingMessages) { if (!older) trailingMessagesRefresh = true; return; }
    if (!older) messagesPaginationBlocked = false;
    const generation = chatGeneration, chatID = currentChatID, cursor = older ? oldestCursor : "";
    loadingMessages = true;
    const params = {chatID: chatID};
    if (older) { params.cursor = cursor; params.direction = "before"; }
    request("messages", params, (result, error) => {
      if (generation !== chatGeneration) return;
      if (trailingMessagesRefresh) { trailingMessagesRefresh = false; Qt.callLater(() => { if (generation === chatGeneration) loadMessages(false); }); }
      if (error || !result) { messagesPaginationBlocked = true; loadingMessages = false; return; }
      messagesUpdating();
      const next = Format.mergeMessages(messages, result.items || [], messageIndexes, deletedMessageIDs[chatID]);
      if (next !== messages) messages = next;
      if (older || !oldestCursor) {
        oldestCursor = result.oldestCursor || "";
        hasOlderMessages = !!result.hasMore && !!oldestCursor && oldestCursor !== cursor;
      }
      loadingMessages = false;
      messagesLoaded(older);
    });
  }
  function toggleMessageReaction(message, reaction) {
    const chat = currentChat, chatID = currentChatID;
    if (!connected || !message?.id || !reaction || !Format.supports(chat, "reaction", message)) return;
    if (message.chatID && message.chatID !== chatID) return;
    reaction = Format.allowedReaction(chat, reaction);
    if (!reaction) {
      lastError = "This reaction is not supported in this conversation."; return;
    }
    const key = JSON.stringify([chatID, message.id]);
    let operation = reactionOperations[key];
    if (!operation) {
      const selfIDs = Format.selfParticipantIDs(chat, accounts);
      const keys = Format.ownReactionKeys(message, selfIDs);
      operation = {key: key, chatID: chatID, messageID: message.id, selfIDs: selfIDs,
        keys: keys, desired: keys.length === 1 ? keys[0] : "", busy: false, refreshing: false, revision: 0};
      reactionOperations[key] = operation;
    }
    operation.desired = Format.reactionIdentity(operation.desired) === Format.reactionIdentity(reaction) ? "" : reaction;
    ++operation.revision;
    processReaction(operation);
  }
  function processReaction(operation) {
    if (reactionOperations[operation.key] !== operation || operation.busy) return;
    if (!connected) { delete reactionOperations[operation.key]; return; }
    const previous = operation.keys.find(key => Format.reactionIdentity(key) !== Format.reactionIdentity(operation.desired));
    const reaction = previous || (operation.desired && !operation.keys.some(key => Format.reactionIdentity(key) === Format.reactionIdentity(operation.desired)) ? operation.desired : "");
    if (!reaction) { refreshReaction(operation); return; }
    const remove = !!previous;
    operation.busy = true;
    request("react", {chatID: operation.chatID, messageID: operation.messageID, reactionKey: reaction, remove: remove}, (result, error) => {
      operation.busy = false;
      if (reactionOperations[operation.key] !== operation) return;
      if (error) { delete reactionOperations[operation.key]; return; }
      operation.keys = remove ? operation.keys.filter(key => key !== reaction) : operation.keys.concat([reaction]);
      if (operation.selfIDs.length) applyReactionUpdate(operation);
      processReaction(operation);
    });
  }
  function applyReactionUpdate(operation, result = null) {
    if (currentChatID !== operation.chatID) return;
    const current = messages[messageIndexes[operation.messageID]];
    if (!current) return;
    const updated = result ? Object.assign({}, current, result)
      : Format.withOwnReactions(current, operation.selfIDs, operation.keys);
    const next = Format.mergeMessages(messages, [updated], messageIndexes);
    if (next === messages) return;
    messagesUpdating();
    messages = next;
    messagesLoaded(false);
  }
  function refreshReaction(operation) {
    if (currentChatID !== operation.chatID) { delete reactionOperations[operation.key]; return; }
    if (operation.refreshing) return;
    operation.refreshing = true;
    const revision = operation.revision;
    // Refresh the actual target, which may be outside the newest history page.
    request("message", {chatID: operation.chatID, messageID: operation.messageID}, (result, error) => {
      operation.refreshing = false;
      if (reactionOperations[operation.key] !== operation) return;
      if (revision !== operation.revision) { processReaction(operation); return; }
      delete reactionOperations[operation.key];
      if (error || !result || result.id !== operation.messageID || currentChatID !== operation.chatID
          || result.chatID && result.chatID !== operation.chatID) return;
      // A queued API mutation may not be reflected in the first read yet.
      const keys = Format.ownReactionKeys(result, operation.selfIDs);
      if (operation.selfIDs.length && (keys.length !== operation.keys.length
          || keys.some(key => !operation.keys.some(own => Format.reactionIdentity(own) === Format.reactionIdentity(key))))) return;
      applyReactionUpdate(operation, result);
    }, true);
  }
  function quote(messageID) {
    if (!messageID) return {state: "missing", message: null};
    if (deletedMessageIDs[currentChatID]?.[messageID]) return {state: "missing", message: null};
    const loaded = messages[messageIndexes[messageID]];
    if (loaded) return {state: loaded.isDeleted || loaded.isHidden ? "missing" : "ready", message: loaded};
    return quotedMessages[messageID] || {state: "idle", message: null};
  }
  function invalidateQuotes() {
    // Preserve in-flight requests; refresh cached originals after edits/reconnect.
    const ids = Object.keys(quotedMessages);
    if (!ids.length) return;
    const pendingQuotes = {};
    for (const id of ids)
      if (quotedMessages[id].state === "loading") pendingQuotes[id] = quotedMessages[id];
    replaceQuotes(pendingQuotes);
  }
  function replaceQuotes(cache) {
    // Quote text can change row heights after the list is laid out. Let views
    // save their anchor before publishing it, including the just-sent end row.
    quotesUpdating(); quotedMessages = cache; quotesUpdated();
  }
  function ensureQuote(messageID) {
    if (!currentChatID || !messageID || !connected || quote(messageID).state !== "idle") return;
    const generation = chatGeneration, chatID = currentChatID;
    quotedMessages = Object.assign({}, quotedMessages, {[messageID]: {state: "loading", message: null}});
    // The public retrieve-message endpoint avoids paging the entire history.
    // A missing original is local to its quote, not an error banner for the chat.
    request("message", {chatID: chatID, messageID: messageID}, (result, error) => {
      if (generation !== chatGeneration) return;
      const unavailable = error || !result?.id || result.isDeleted || result.isHidden
        || (result.chatID && result.chatID !== chatID);
      replaceQuotes(Object.assign({}, quotedMessages, {[messageID]: {
        state: unavailable ? "missing" : "ready", message: unavailable ? null : result
      }}));
    }, true);
  }
  function draftChanged() {
    if (restoringDraft || !currentChatID) return;
    ++draftRevision; draftDirty = true;
    localDrafts[currentChatID] = draftSnapshot();
    draftTimer.restart();
  }
  function flushDraft(callback) {
    draftTimer.stop();
    // A quick switch can precede getDraft. Never overwrite an unread draft
    // with the temporary empty composer.
    if (currentChatID && (draftDirty || callback)) persistChatDraft(currentChatID, callback);
  }
  function draftSnapshot() {
    return {text: draftText, attachments: draftAttachments.slice(), replyToMessageID: replyToMessageID};
  }
  function persistChatDraft(chatID, callback) {
    if (currentChatID === chatID) { draftTimer.stop(); draftDirty = false; localDrafts[chatID] = draftSnapshot(); }
    const snapshot = localDrafts[chatID];
    request("saveDraft", Object.assign({chatID: chatID}, snapshot || {},
      {savedDrafts: savedSendDrafts[chatID] || []}), (result, error) => {
      if (error && currentChatID === chatID && localDrafts[chatID] === snapshot) draftDirty = true;
      if (callback) callback(result, error);
    });
  }
  function hasDraftContent(draft) {
    return !!draft && (!!draft.text || attachmentsOf(draft).length > 0 || !!draft.replyToMessageID);
  }
  function attachmentsOf(draft) {
    // Read pre-multiselect drafts and send backups without a disk migration.
    return Array.isArray(draft?.attachments) ? draft.attachments : draft?.attachment ? [draft.attachment] : [];
  }
  function replaceDraft(chatID, draft) {
    const value = {text: draft.text || "", attachments: attachmentsOf(draft), replyToMessageID: draft.replyToMessageID || ""};
    localDrafts[chatID] = value;
    if (currentChatID !== chatID) return;
    restoreComposer(value);
    draftChanged();
  }
  // A draft written by the assistant. It opens the chat for review and never
  // replaces what the user is already writing there.
  function proposeDraft(chatID, text, replyTo, paths = []) {
    if (!chatID || (!String(text || "").trim() && !paths.length)) return "invalid";
    if (hasDraftContent(chatID === currentChatID ? draftSnapshot() : localDrafts[chatID])) return "draft_exists";
    openRequested(chatID, "");
    replaceDraft(chatID, {text: text, replyToMessageID: replyTo || ""});
    if (currentChatID !== chatID) persistChatDraft(chatID);
    // Copied into the panel's private storage, then appended to this draft.
    stageAttachments(paths, chatID);
    return "ok";
  }
  function saveSendDraft(chatID, draft) {
    const saved = Object.assign({id: Date.now() + "-" + (++sequence)}, draft);
    savedSendDrafts = Object.assign({}, savedSendDrafts, {[chatID]: (savedSendDrafts[chatID] || []).concat([saved])});
    return saved.id;
  }
  function retireSendDraft(chatID, id) {
    retiredSendDrafts[id] = true;
    savedSendDrafts = Object.assign({}, savedSendDrafts, {[chatID]: (savedSendDrafts[chatID] || []).filter(draft => draft.id !== id)});
  }
  function mergeSavedSendDrafts(chatID, drafts) {
    const existing = savedSendDrafts[chatID] || [], ids = new Set(existing.map(draft => draft.id));
    const recovered = [];
    for (const draft of Array.isArray(drafts) ? drafts : []) {
      if (!draft?.id || retiredSendDrafts[draft.id] || ids.has(draft.id) || !hasDraftContent(draft)) continue;
      recovered.push(draft); ids.add(draft.id);
    }
    if (recovered.length) savedSendDrafts = Object.assign({}, savedSendDrafts, {[chatID]: existing.concat(recovered)});
    return recovered.length > 0;
  }
  function restoreSavedSendDraft() {
    if (sending || !currentChatID || !recoverableDrafts.length) return;
    const chatID = currentChatID, saved = recoverableDrafts[0], current = draftSnapshot();
    // Explicit recovery swaps drafts; it never overwrites the next message.
    if (hasDraftContent(current)) saveSendDraft(chatID, current);
    retireSendDraft(chatID, saved.id);
    replaceDraft(chatID, saved); persistChatDraft(chatID);
  }
  function markChatRead(chatID, messageID, callback) {
    return changeReadState(chatID, "read", messageID || "", callback);
  }
  function markChatUnread(chatID, callback) {
    return changeReadState(chatID, "unread", "", callback);
  }
  function validReadState(chatID, result) {
    return result?.id === chatID && typeof result.unreadCount === "number"
      && isFinite(result.unreadCount) && result.unreadCount >= 0
      && typeof result.isMarkedUnread === "boolean";
  }
  function changeReadState(chatID, method, messageID, callback) {
    const chat = chatStore.records[chatID];
    if (!chat || !connected || deletedChatIDs[chatID] || readStateOperations[chatID]) return false;
    // Setting an already-confirmed state is a no-op, not another write.
    if (!messageID && (method === "read" ? !Format.isChatUnread(chat) : chat.isMarkedUnread === true)) return false;
    ++chatsRevision; lastError = "";
    const operation = {method: method, messageID: messageID};
    readStateOperations = Object.assign({}, readStateOperations, {[chatID]: operation});
    const params = {chatID: chatID};
    if (messageID) params.messageID = messageID;
    request(method, params, (result, error) => {
      ++chatsRevision;
      if (!error && !validReadState(chatID, result))
        error = {message: "Beeper did not confirm the conversation's read state. Refresh to check it."};
      const operations = Object.assign({}, readStateOperations);
      delete operations[chatID]; readStateOperations = operations;
      if (!error && !deletedChatIDs[chatID]) applyReadState(chatID, result);
      if (error) lastError = error.message || "Could not change the conversation's read state.";
      else refreshChats(false);
      scheduleUnreadCounts(true);
      if (callback) callback(result, error);
    }, true);
    return true;
  }
  function applyReadState(chatID, result) {
    if (!result || result.id !== chatID || deletedChatIDs[chatID]) return;
    const changes = {id: chatID};
    if (typeof result.unreadCount === "number") changes.unreadCount = result.unreadCount;
    if (typeof result.isMarkedUnread === "boolean") changes.isMarkedUnread = result.isMarkedUnread;
    commitChatRows([changes], ++chatStateSequence, "patch");
  }
  function setChatLowPriority(chatID, lowPriority) {
    const chat = chatStore.order.includes(chatID) ? chatStore.records[chatID] : null;
    if (!connected || !chat || lowPriorityPending[chatID] || typeof lowPriority !== "boolean") return;
    lastError = "";
    lowPriorityPending = Object.assign({}, lowPriorityPending, {[chatID]: true});
    request("updateChat", {chatID: chatID, changes: {isLowPriority: lowPriority}}, (result, error) => {
      const pending = Object.assign({}, lowPriorityPending); delete pending[chatID]; lowPriorityPending = pending;
      if (error || deletedChatIDs[chatID]) return;
      ++chatsRevision;
      const changes = {isLowPriority: typeof result?.isLowPriority === "boolean" ? result.isLowPriority : lowPriority};
      if (typeof result?.isMuted === "boolean") changes.isMuted = result.isMuted;
      commitChatRows([Object.assign({id: chatID}, changes)], ++chatStateSequence, "patch");
      chatPriorityChanged(chatID, changes.isLowPriority);
      refreshChats(false); scheduleUnreadCounts(true);
    });
  }
  // The public API has no native forward operation. Copy the message's text
  // and media, without using either conversation's composer or reply target.
  function forwardMessage(message, chatID, callback) {
    const chat = chatStore.records[chatID];
    if (!chat || chat.isReadOnly || deletedChatIDs[chatID] || sending || !connected || message?.isDeleted) return false;
    const text = Format.text(message), attachments = (message?.attachments || []).map(file => Object.assign({}, file));
    if (!text.trim() && !attachments.length) return false;
    sending = true; lastError = "";
    const staged = [];
    let accepted = 0;
    function finish(error) {
      sending = false;
      staged.forEach(file => request("discardAttachment", {path: file.path}));
      if (error) lastError = (accepted ? accepted + " attachment(s) already forwarded. " : "") + error.message;
      if (accepted) {
        if (currentChatID === chatID) loadMessages(false);
        refreshChats(false);
      }
      if (!error) messageSent(chatID);
      if (callback) callback(error);
    }
    function sendNext(index) {
      if (deletedChatIDs[chatID] || chatStore.records[chatID]?.isReadOnly) { finish({message: "Conversation unavailable."}); return; }
      request("send", {chatID: chatID, text: index === 0 ? text : "", attachment: staged[index] || null,
        replyToMessageID: ""}, (result, error) => {
        // Never retry an uncertain send or repeat files already accepted.
        if (error) { finish(error); return; }
        ++accepted;
        if (index + 1 < staged.length) sendNext(index + 1);
        else finish(null);
      });
    }
    function prepare(index) {
      if (index === attachments.length) { sendNext(0); return; }
      const attachment = attachments[index], source = Format.attachmentSource(attachment);
      function stage(path) {
        const type = attachment.isSticker || attachment.type === "sticker" ? "sticker"
          : attachment.isVoiceNote || ["voice-note", "voiceNote", "voice_note"].includes(attachment.type) ? "voice-note"
          : Format.attachmentType(attachment);
        request("stageAttachment", {path: path, type: type}, (file, error) => {
          if (error || !file?.path) { finish(error || {message: "Could not prepare the forwarded attachment."}); return; }
          staged.push(Object.assign({}, file, {fileName: attachment.fileName || file.fileName,
            mimeType: attachment.mimeType || attachment.mime || file.mimeType}));
          prepare(index + 1);
        });
      }
      if (!source) { finish({message: "This attachment is unavailable."}); return; }
      if (source.startsWith("file://")) stage(source);
      else request("download", {url: source}, (result, error) => {
        if (error || !result?.srcURL?.startsWith("file://")) {
          finish(error || {message: result?.error || "Could not download the forwarded attachment."}); return;
        }
        stage(result.srcURL);
      });
    }
    // Prepare the entire message first: a missing photo must not send just its caption.
    prepare(0);
    return true;
  }
  function sendMessage() {
    if (!currentChatID || sending || stagingAttachments || !connected || (!draftText.trim() && !draftAttachments.length)) return;
    const chatID = currentChatID, snapshot = draftSnapshot();
    // Snapshot the boundary before sending so a message arriving during the
    // request stays unread, even if the user switches conversations meanwhile.
    const readThroughID = currentChat?.preview?.id || messages[messages.length - 1]?.id || "";
    sending = true; lastError = "";
    const savedID = saveSendDraft(chatID, snapshot);
    // Start a fresh composer synchronously. Preserve the submitted payload on
    // disk before dispatch, independently of the next draft and any late reply.
    replaceDraft(chatID, {}); persistChatDraft(chatID);
    let remaining = snapshot;
    function finish(error) {
      sending = false;
      if (error) {
        if (!deletedChatIDs[chatID]) {
          const current = currentChatID === chatID ? draftSnapshot() : localDrafts[chatID];
          if (!hasDraftContent(current)) { retireSendDraft(chatID, savedID); replaceDraft(chatID, remaining); }
          persistChatDraft(chatID);
        }
        return;
      }
      retireSendDraft(chatID, savedID);
      if (!deletedChatIDs[chatID]) persistChatDraft(chatID);
      viewPositions[chatID] = {atLatest: true};
      markChatRead(chatID, readThroughID);
      messageSent(chatID);
      if (currentChatID === chatID) loadMessages(false);
      refreshChats(false);
    }
    function sendNext() {
      if (deletedChatIDs[chatID]) { finish({message: "Conversation removed"}); return; }
      const files = attachmentsOf(remaining);
      // The public API accepts one attachment per message. Send in selection
      // order, with the user's text/reply only on the first message.
      request("send", {chatID: chatID, text: remaining.text, attachment: files[0] || null,
        replyToMessageID: remaining.replyToMessageID}, (result, error) => {
        if (error) { finish(error); return; }
        if (files.length <= 1) { finish(null); return; }
        remaining = {text: "", attachments: files.slice(1), replyToMessageID: ""};
        savedSendDrafts = Object.assign({}, savedSendDrafts, {[chatID]: (savedSendDrafts[chatID] || []).map(draft =>
          draft.id === savedID ? Object.assign({id: savedID}, remaining) : draft)});
        // Record progress before sending the next file: recovery must never
        // include a file already accepted by Beeper. Stop on any failure.
        persistChatDraft(chatID, (saved, saveError) => { if (saveError) finish(saveError); else sendNext(); });
      });
    }
    sendNext();
  }
  function stageAttachment(path, chatID = currentChatID) {
    ++stagingAttachments;
    request("stageAttachment", {path: path}, (result, error) => {
      --stagingAttachments;
      if (!error && result?.path) appendAttachments(chatID, [result]);
    });
  }
  function stageAttachments(paths, chatID = currentChatID) {
    if (!paths.length) return;
    if (paths.length === 1) { stageAttachment(paths[0], chatID); return; }
    ++stagingAttachments;
    request("stageAttachments", {paths: paths}, (result, error) => {
      --stagingAttachments;
      if (!error && Array.isArray(result)) appendAttachments(chatID, result);
    });
  }
  function appendAttachments(chatID, files) {
    if (deletedChatIDs[chatID]) { files.forEach(file => request("discardAttachment", {path: file.path})); return; }
    const draft = currentChatID === chatID ? draftSnapshot() : localDrafts[chatID] || {};
    replaceDraft(chatID, Object.assign({}, draft, {attachments: attachmentsOf(draft).concat(files)}));
    persistChatDraft(chatID);
  }
  function pasteAttachment() {
    const chatID = currentChatID;
    request("clipboardAttachment", {}, (result, error) => { if (!error && result?.path) appendAttachments(chatID, [result]); });
  }
  function replaceDraftImage(chatID, index, original, replacement) {
    const draft = currentChatID === chatID ? draftSnapshot() : localDrafts[chatID] || {};
    const files = attachmentsOf(draft).slice();
    if (deletedChatIDs[chatID] || !files[index] || Format.attachmentSource(files[index]) !== Format.attachmentSource(original)) {
      request("discardAttachment", {path: replacement.path}, null, true);
      return false;
    }
    files[index] = replacement;
    replaceDraft(chatID, Object.assign({}, draft, {attachments: files}));
    persistChatDraft(chatID, (result, error) => {
      if (!error && original.path && original.path !== replacement.path)
        request("discardAttachment", {path: original.path}, null, true);
    });
    return true;
  }
  function clearAttachment(index = -1) {
    const removed = index < 0 ? draftAttachments : draftAttachments.slice(index, index + 1);
    draftAttachments = index < 0 ? [] : draftAttachments.filter((_, i) => i !== index);
    if (removed.length) flushDraft((result, error) => {
      if (!error) removed.forEach(file => request("discardAttachment", {path: file.path}));
    });
  }
  function updateView() { request("setView", {chatID: currentChatID, focused: viewFocused, atLatest: viewAtLatest}); }
  onViewFocusedChanged: updateView()
  onViewAtLatestChanged: updateView()
  onDraftTextChanged: draftChanged()
  onDraftAttachmentsChanged: draftChanged()
  onReplyToMessageIDChanged: draftChanged()
  Component.onCompleted: { if (demo) initializeDemo(); }
  Component.onDestruction: flushDraft()

  Timer { id: draftTimer; interval: 300; onTriggered: root.flushDraft() }
  // Account status has no dedicated public WebSocket event. One shared poll
  // keeps failures and recoveries current, even while a chat receives no messages.
  Timer {
    interval: 5000; repeat: true
    running: root.enabled && !root.demo && root.connected
    onTriggered: root.refreshAccounts()
  }
  Timer { id: unreadCountsTimer; interval: 150; onTriggered: root.refreshUnreadCounts() }
  Timer { id: navigationLoadTimer; interval: root.navigationLoadDelay; onTriggered: root.loadMessages(false) }
  Timer { id: refreshTimer; interval: 150; onTriggered: root.refreshChats(false) }
  Timer { id: messagesTimer; interval: 100; onTriggered: root.loadMessages(false) }
  Timer { id: restartTimer; interval: 3000; onTriggered: if (root.enabled && !root.demo) backend.running = true }
  Process {
    id: backend
    command: root.command
    running: root.enabled && !root.demo
    stdinEnabled: true
    onStarted: {
      root.statusRevision = -1;
      root.state = "loading-token";
      root.statusMessage = "Restoring your saved access token…";
      root.initialize();
    }
    stdout: SplitParser { onRead: data => root.acceptLine(data) }
    onExited: {
      root.state = "offline"; root.statusMessage = "Reconnecting to the service…";
      const callbacks = root.pending; root.pending = ({});
      for (const id in callbacks) if (callbacks[id].callback) callbacks[id].callback(null, {message: "Connection interrupted. Check the result before sending again."});
      restartTimer.restart();
    }
  }

  // Deterministic, local-only visual fixture. It never starts the API process.
  function initializeDemo() {
    state = "demo";
    accounts = [{id: "signal", network: "Signal"}, {id: "whatsapp", network: "WhatsApp"}, {id: "telegram", network: "Telegram"}];
    const now = new Date();
    replaceChats([
      {id: "studio", title: "Atelier du dimanche", type: "group", network: "Signal", accountID: "signal", unreadCount: 2, preview: {text: "Camille : cette lumière ✨"}, isPinned: true,
        participants: {total: 3, hasMore: false, items: [{id: "camille", fullName: "Camille"}, {id: "noe", fullName: "Noé"}, {id: "self", fullName: "You", isSelf: true}]}},
      {id: "lea", title: "Léa Martin", network: "WhatsApp", accountID: "whatsapp", unreadCount: 0, preview: {text: "On se retrouve à 18 h ?"}},
      {id: "design", title: "Design & café", network: "Telegram", accountID: "telegram", unreadCount: 4, preview: {text: "Une idée pour le week-end"}},
      {id: "alex", title: "Alex", network: "Signal", accountID: "signal", unreadCount: 0, preview: {text: "Voice message"}},
      {id: "maison", title: "À la maison", network: "WhatsApp", accountID: "whatsapp", unreadCount: 0, isMuted: true, preview: {text: "À tout à l’heure ♡"}}]);
    demoMessages = {studio: [
      {id: "1", chatID: "studio", senderName: "Camille", text: "J’ai trouvé un petit atelier près du canal pour dimanche. Vous venez ?", timestamp: now.toISOString(), isSender: false},
      {id: "2", chatID: "studio", senderName: "Moi", text: "Oui ! Un carnet, un café, et rien de prévu. Ça me va très bien.", linkedMessageID: "1", timestamp: now.toISOString(), isSender: true, seen: {camille: true, noe: now.toISOString()}},
      {id: "3", chatID: "studio", senderName: "Camille", text: "Exactement le programme 🌿", linkedMessageID: "2", timestamp: now.toISOString(), isSender: false, reactions: [{participantID: "self", reactionKey: "💜", emoji: true}, {participantID: "noe", reactionKey: "👍", emoji: true}]},
      {id: "4", chatID: "studio", senderName: "Noé", text: "Je vous rejoins vers 10 h. Je ramène les croissants !", timestamp: now.toISOString(), isSender: false}]};
    const illustration = '<svg xmlns="http://www.w3.org/2000/svg" width="900" height="460" viewBox="0 0 900 460"><defs><linearGradient id="sky" x2="0" y2="1"><stop stop-color="#8aadf4"/><stop offset="1" stop-color="#f5bde6"/></linearGradient></defs><rect width="900" height="460" fill="url(#sky)"/><circle cx="685" cy="120" r="58" fill="#eed49f"/><path d="M0 285 Q180 220 400 285 T900 275 V460 H0Z" fill="#363a4f"/><path d="M0 315 Q240 260 410 320 T900 310 V460 H0Z" fill="#24273a"/><path d="M270 460 L455 292 L495 292 L655 460Z" fill="#91d7e3" opacity=".75"/><path d="M0 365 Q190 320 285 348 L205 460 H0Z" fill="#a6da95"/><path d="M675 460 L585 340 Q775 290 900 325 V460Z" fill="#8bd5ca"/><text x="40" y="70" fill="#24273a" font-family="sans-serif" font-size="17" letter-spacing="4">DIMANCHE AU CANAL</text></svg>';
    demoMessages.studio.splice(1, 0, {id: "photo", chatID: "studio", senderName: "Camille", text: "Le coin idéal pour une pause.", isSender: false, attachments: [{id: "demo-image", type: "img", mimeType: "image/svg+xml", fileName: "illustration-du-canal.svg", srcURL: "data:image/svg+xml;charset=utf-8," + encodeURIComponent(illustration)}]});
    demoMessages.design = [{id: "demo-file", chatID: "design", senderName: "Alex", text: "Le programme de l’atelier — document de démonstration.", timestamp: now.toISOString(), attachments: [{type: "unknown", fileName: "Programme de l’atelier.pdf", mimeType: "application/pdf", fileSize: 245760}]}];
    demoMessages.studio = demoMessages.studio.map((message, index) => Object.assign({}, message, {timestamp: new Date(now.getTime() - (4 - index) * 180000).toISOString()}));
    selectChat("studio");
  }
  function demoRequest(method, params, callback) {
    let result = {};
    if (method === "status") result = {state: "demo"};
    else if (method === "accounts") result = {items: accounts};
    else if (method === "chats") result = {items: chats};
    else if (method === "contacts") result = {items: [{id: "demo-alex", fullName: "Alex (demo)", username: "alex"}].filter(user =>
      (user.fullName + " @" + user.username).toLowerCase().includes(params.query.toLowerCase()))};
    else if (method === "startChat") {
      const user = params.user || {id: params.userID};
      const id = "demo-new-" + params.accountID + "-" + (user.id || user.phoneNumber || user.username || user.email);
      result = chatStore.records[id] || {id: id, accountID: params.accountID,
        network: accounts.find(account => (account.accountID || account.id) === params.accountID)?.network || "Beeper",
        title: user.fullName || user.phoneNumber || user.username || user.email || "Alex (demo)",
        type: "single", unreadCount: 0, participants: {items: [user], total: 1, hasMore: false}};
      if (!demoMessages[id]) demoMessages[id] = [];
    }
    else if (method === "messages") result = {items: demoMessages[params.chatID] || []};
    else if (method === "message") result = (demoMessages[params.chatID] || []).find(message => message.id === params.messageID) || {};
    else if (method === "getDraft") result = localDrafts[params.chatID] || {};
    else if (method === "send") {
      const rows = (demoMessages[params.chatID] || []).slice();
      rows.push({id: "demo-" + (++sequence), chatID: params.chatID, text: params.text, senderName: "Moi", isSender: true, linkedMessageID: params.replyToMessageID || "", timestamp: new Date().toISOString(), attachments: params.attachment ? [params.attachment] : []});
      demoMessages[params.chatID] = rows;
    } else if (method === "delete") {
      demoMessages[params.chatID] = (demoMessages[params.chatID] || []).filter(message => message.id !== params.messageID);
    } else if (method === "edit") {
      demoMessages[params.chatID] = (demoMessages[params.chatID] || []).map(message => message.id === params.messageID ? Object.assign({}, message, {text: params.text}) : message);
    } else if (method === "react") {
      demoMessages[params.chatID] = (demoMessages[params.chatID] || []).map(message => {
        if (message.id !== params.messageID) return message;
        const reactions = (message.reactions || []).filter(reaction => reaction.id !== "demo-own");
        if (!params.remove) reactions.push({id: "demo-own", participantID: "self", reactionKey: params.reactionKey, emoji: true});
        return Object.assign({}, message, {reactions: reactions});
      });
    } else if (method === "read") {
      const rows = demoMessages[params.chatID] || [];
      const boundary = params.messageID ? rows.findIndex(message => message.id === params.messageID) : rows.length - 1;
      if (params.messageID && boundary < 0) {
        if (callback) Qt.callLater(() => callback(null, {message: "The read boundary is unavailable."}));
        return;
      }
      demoMessages[params.chatID] = rows.map((message, index) => index <= boundary ? Object.assign({}, message, {isUnread: false}) : message);
      const unread = demoMessages[params.chatID].filter(message => !message.isSender && message.isUnread !== false).length;
      result = Object.assign({}, chatStore.records[params.chatID], {unreadCount: unread, isMarkedUnread: false});
    } else if (method === "unread") {
      result = Object.assign({}, chatStore.records[params.chatID], {isMarkedUnread: true});
    } else if (method === "updateChat") {
      result = Object.assign({}, chatStore.records[params.chatID], params.changes);
    } else if (method === "stageAttachment") result = {path: params.path, srcURL: params.path, type: "file", fileName: params.path.split("/").pop()};
    else if (method === "stageAttachments") result = params.paths.map(path => ({path: path, srcURL: path, type: "file", fileName: path.split("/").pop()}));
    else if (method === "search") {
      const words = String(params.query || "").trim().toLowerCase().split(/\s+/).filter(Boolean);
      const rows = Object.values(demoMessages).reduce((all, page) => all.concat(page), []);
      result = {items: rows.filter(message => (!params.chatID || message.chatID === params.chatID)
        && words.every(word => Format.text(message).toLowerCase().includes(word))), hasMore: false};
    }
    if (callback) Qt.callLater(() => callback(result, null));
  }
}
