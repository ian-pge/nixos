import QtQuick
import QtTest
import Quickshell

ShellRoot {
  id: fixture
  property var beeperData: null
  property var panel: null
  property string stage: ""
  Window { id: window; width: 1280; height: 900; visible: true }
  TestResult { id: results }
  SignalSpy { id: mediaVisibility; signalName: "renderMediaChanged" }
  TestCase {
    name: "BeeperPagination"
    when: window.visible
    function create(file, parent, props) {
      const component = Qt.createComponent("file://" + Quickshell.shellDir + "/" + file);
      compare(component.status, Component.Ready, component.errorString());
      const item = component.createObject(parent, props);
      verify(item !== null); return item;
    }
    function init() {
      fixture.stage = "";
      mediaVisibility.target = null; mediaVisibility.clear();
      beeperData = create("fixtures/PagedBeeperData.qml", fixture, {});
      panel = create("../features/messenger/BeeperPanel.qml", window.contentItem,
        {beeperData: beeperData, width: 1280, height: 900, active: true, windowFocused: true});
    }
    function cleanup() {
      if (results.failed) console.error("FAILED", qtest_results.functionName, fixture.stage);
      panel.active = false; panel.destroy(); beeperData.destroy(); wait(0);
    }
    function cleanupTestCase() {
      console.log("BeeperPagination: " + results.passCount + " passed, " + results.failCount + " failed");
      Qt.callLater(() => Qt.exit(results.failCount ? 1 : 0));
    }
    function chats(start, count, network) {
      const rows = [];
      for (let i = start; i < start + count; ++i)
        rows.push({id: "chat-" + i, title: "Conversation " + i, network: network || "Telegram"});
      return rows;
    }
    function messages(start, count) {
      const rows = [];
      for (let i = start; i < start + count; ++i)
        rows.push({id: "message-" + i, chatID: "chat-0", senderName: "Contact",
          text: "Message " + i + ": a little text for stable history geometry.",
          timestamp: new Date(1700000000000 + i * 60000).toISOString()});
      return rows;
    }
    function pending(method) { return beeperData.requests.filter(request => request.method === method); }
    function waitRequest(method) { tryVerify(() => pending(method).length === 1, 2000); return pending(method)[0]; }
    function stateSnapshot(rows) {
      return {items: rows.map(row => Object.assign({unreadCount: 0, isMarkedUnread: false, isLowPriority: false, network: ""}, row))};
    }
    function seedStates(rows) {
      beeperData.replaceChats(rows);
      waitRequest("chatStates"); beeperData.respond("chatStates", stateSnapshot(rows));
    }
    function assertState(id, count, marked, total) {
      const chat = beeperData.chatStore.records[id];
      compare(chat.unreadCount, count); compare(chat.isMarkedUnread, marked);
      compare(beeperData.unreadConversationCount("all"), total);
      const visible = beeperData.chats.find(row => row.id === id);
      if (visible) { compare(visible.unreadCount, count); compare(visible.isMarkedUnread, marked); }
    }
    function seedHistory() {
      beeperData.replaceChats(chats(0, 1)); beeperData.selectChat("chat-0");
      beeperData.respond("messages", {items: messages(30, 30), oldestCursor: "history-30", hasMore: true});
      tryCompare(panel, "restoringView", false);
      wait(150);
      compare(pending("messages").length, 0, "Opening starts at the latest messages, not the oldest page");
    }
    function test_unchanged_scan_keeps_the_sidebar_and_supersedes_older_pages() {
      const rows = [{id: "chat-0", title: "First", network: "Telegram", unreadCount: 2}];
      seedStates(rows);
      const before = beeperData.chats, filtered = panel.filteredChats;
      beeperData.refreshChats(false);
      beeperData.refreshUnreadCounts();
      beeperData.respond("chatStates", stateSnapshot(rows));
      verify(beeperData.chats === before);
      verify(panel.filteredChats === filtered);
      beeperData.respond("chats", {items: [Object.assign({}, rows[0], {unreadCount: 0})]});
      assertState("chat-0", 2, false, 1);
    }
    function test_repeated_page_preserves_rows_and_an_edit_only_replaces_its_target() {
      seedHistory();
      const before = beeperData.messages;
      beeperData.loadMessages(false);
      beeperData.respond("messages", {items: messages(50, 10)});
      verify(beeperData.messages === before);
      const page = messages(50, 10);
      page[5].text = "Edited";
      beeperData.loadMessages(false);
      beeperData.respond("messages", {items: page});
      verify(beeperData.messages[24] === before[24]);
      compare(beeperData.quote("message-55").message.text, "Edited");
      verify(beeperData.messages[26] === before[26]);
    }
    function test_click_starts_history_immediately_even_during_keyboard_navigation() {
      beeperData.navigationLoadDelay = 90;
      beeperData.replaceChats(chats(0, 3));
      panel.chooseChat(1);
      verify(beeperData.historyLoadPending);
      const sidebar = findChild(panel, "beeperSidebar");
      sidebar.chatSelected(1);
      verify(!beeperData.historyLoadPending);
      compare(pending("messages")[0].params.chatID, "chat-1");
      sidebar.chatSelected(2);
      compare(pending("messages")[1].params.chatID, "chat-2");
      wait(130);
      compare(pending("messages").length, 2);
    }
    function test_opening_stays_at_latest_when_message_layout_finishes_later() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      verify(list.atYEnd);
      const height = list.contentHeight;
      list.itemAtIndex(list.count - 1).height += 120;
      tryCompare(list, "contentHeight", height + 120);
      tryVerify(() => list.atYEnd);
      verify(beeperData.viewAtLatest);
    }
    function test_reopening_keeps_latest_after_history_and_viewport_resize() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      const lastRow = list.itemAtIndex(list.count - 1);
      panel.active = false; panel.visible = false;
      compare(list.count, 30);
      compare(list.itemAtIndex(29), lastRow, "Closing retains the measured bubbles");
      verify(!lastRow.renderMedia, "Hidden cached bubbles must unload their media");
      panel.visible = true; panel.active = true;
      tryCompare(list, "count", 30); tryCompare(list, "loading", false);
      compare(list.itemAtIndex(29), lastRow, "Reopening reuses the same bubble");
      tryCompare(panel, "restoringView", false);
      panel.height -= 180;
      tryVerify(() => list.atYEnd);
      panel.width = 800;
      tryVerify(() => !list.finishPending && list.atYEnd);
      verify(beeperData.viewAtLatest);
      compare(pending("messages").length, 0);
    }
    function test_opening_anchor_releases_on_scroll_and_preserves_reading_position() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      mouseWheel(list, list.width / 2, list.height / 2, 0, 120);
      tryVerify(() => !panel.historyInteracting);
      verify(!list.atYEnd);
      const y = list.contentY;
      panel.active = false; panel.visible = false;
      panel.visible = true; panel.active = true;
      tryCompare(list, "loading", false); tryCompare(panel, "restoringView", false);
      fuzzyCompare(list.contentY, y, 0.5);
      list.itemAtIndex(list.count - 1).height += 120;
      tryCompare(list, "finishPending", false); wait(20);
      fuzzyCompare(list.contentY, y, 0.5);
      verify(!beeperData.viewAtLatest);
    }
    function test_cached_history_keeps_edits_and_deletions_while_closed() {
      seedHistory();
      const list = findChild(panel, "beeperMessages"), kept = list.itemAtIndex(10);
      const keptID = kept.message.id, removedID = beeperData.messages[0].id;
      panel.active = false; panel.visible = false;
      beeperData.messages = beeperData.messages.filter(row => row.id !== removedID)
        .map(row => row.id === keptID ? Object.assign({}, row, {text: "Edited while closed"}) : row);
      tryCompare(list, "count", 29);
      compare(list.itemAtIndex(9), kept);
      compare(kept.message.text, "Edited while closed");
      verify(!kept.renderMedia);
      panel.visible = true; panel.active = true;
      tryCompare(panel, "restoringView", false);
      compare(list.itemAtIndex(9), kept);
      compare(findChild(kept, "messageBody").text, "Edited while closed");
      compare(pending("messages").length, 0);
    }
    function test_explicit_message_target_releases_the_opening_anchor() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      panel.openChat("chat-0", "message-38");
      tryCompare(panel, "messageIndex", 8);
      verify(!list.atYEnd);
      const y = list.contentY;
      list.itemAtIndex(list.count - 1).height += 120;
      tryCompare(list, "finishPending", false); wait(20);
      fuzzyCompare(list.contentY, y, 0.5);
    }
    function test_first_visible_chat_is_selected_when_initial_page_arrives_without_marking_read() {
      beeperData.networkFilter = "whatsapp";
      beeperData.refreshChats(false);
      compare(beeperData.currentChatID, ""); compare(pending("messages").length, 0);
      beeperData.respond("chats", {items: [
        {id: "lowPriority", network: "WhatsApp", title: "LowPriority", isLowPriority: true},
        {id: "other-network", network: "Telegram", title: "Elsewhere"},
        {id: "first", network: "WhatsApp", title: "First visible", unreadCount: 3},
        {id: "second", network: "WhatsApp", title: "Second visible"}
      ], hasMore: false});
      tryCompare(beeperData, "currentChatID", "first"); compare(panel.chatIndex, 0);
      compare(waitRequest("messages").params.chatID, "first");
      beeperData.respond("messages", {items: [{id: "unread", chatID: "first", text: "Still unread", isUnread: true}], hasMore: false});
      wait(250); compare(beeperData.currentChat.unreadCount, 3);
      compare(pending("read").length, 0); compare(pending("messages").length, 0);
    }
    function test_cached_chats_are_selected_only_after_the_panel_stays_open() {
      panel.active = false;
      beeperData.replaceChats(chats(0, 3));
      wait(20); compare(beeperData.currentChatID, "");
      panel.active = true; panel.active = false;
      wait(20); compare(beeperData.currentChatID, ""); compare(pending("messages").length, 0);
      panel.active = true;
      tryCompare(beeperData, "currentChatID", "chat-0");
      compare(waitRequest("messages").params.chatID, "chat-0");
    }
    function test_initial_selection_waits_for_a_matching_chat_and_connection() {
      beeperData.networkFilter = "whatsapp";
      beeperData.replaceChats(chats(0, 2, "Telegram"));
      wait(20); compare(beeperData.currentChatID, "");
      beeperData.state = "offline";
      beeperData.replaceChats(beeperData.chats.concat(chats(2, 2, "WhatsApp")));
      wait(20); compare(beeperData.currentChatID, "");
      beeperData.state = "connected";
      tryCompare(beeperData, "currentChatID", "chat-2");
      compare(waitRequest("messages").params.chatID, "chat-2");
    }
    function test_explicit_open_and_existing_selection_win_over_default_selection() {
      panel.active = false; beeperData.replaceChats(chats(0, 3));
      panel.active = true;
      panel.openChat("chat-2", "notification-target");
      wait(20); compare(beeperData.currentChatID, "chat-2");
      compare(waitRequest("messages").params.chatID, "chat-2");
      beeperData.respond("messages", {items: [{id: "notification-target", chatID: "chat-2", text: "Target"}], hasMore: false});
      beeperData.draftText = "Keep this conversation and draft";
      panel.active = false; panel.active = true; wait(30);
      compare(beeperData.currentChatID, "chat-2"); compare(panel.chatIndex, 2);
      compare(beeperData.draftText, "Keep this conversation and draft");
      compare(pending("messages").length, 0); compare(pending("read").length, 0);
    }
    function test_opening_scrolling_focus_and_new_messages_never_request_read() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      wait(250); compare(pending("read").length, 0);
      list.positionViewAtIndex(8, ListView.Beginning); panel.updateView();
      list.positionViewAtEnd(); panel.updateView(); wait(250);
      compare(pending("read").length, 0);
      panel.windowFocused = false; panel.windowFocused = true; wait(250);
      compare(pending("read").length, 0);
      beeperData.loadMessages(false);
      beeperData.respond("messages", {items: messages(60, 1), hasMore: false}); wait(250);
      compare(pending("read").length, 0);
    }
    function test_unread_errors_do_not_change_flags_and_success_refreshes_target_chat() {
      seedHistory();
      beeperData.replaceChats(chats(0, 2).map(chat => Object.assign({}, chat, {unreadCount: 0, isMarkedUnread: false})));
      panel.focusNavigation(); keyClick(Qt.Key_N);
      compare(waitRequest("unread").params.chatID, "chat-0");
      verify(!beeperData.currentChat.isMarkedUnread, "Keep confirmed flags until the reply");
      beeperData.respond("unread", null, {message: "Offline"}); wait(20);
      verify(!beeperData.currentChat.isMarkedUnread); compare(pending("chats").length, 0);
      keyClick(Qt.Key_N); compare(waitRequest("unread").params.chatID, "chat-0");
      beeperData.selectChat("chat-1");
      beeperData.respond("messages", {items: [], hasMore: false});
      beeperData.respond("unread", {id: "chat-0", unreadCount: 0, isMarkedUnread: true});
      waitRequest("chats");
      beeperData.respond("chats", {items: beeperData.chats.map(chat => chat.id === "chat-0" ? Object.assign({}, chat, {isMarkedUnread: true}) : chat), hasMore: false});
      verify(beeperData.chats.find(chat => chat.id === "chat-0").isMarkedUnread);
      verify(!beeperData.currentChat.isMarkedUnread, "A delayed reply must not mark the newly selected chat");
    }
    function test_partial_unread_reply_preserves_conversation_metadata_and_filter_membership() {
      beeperData.replaceChats(chats(0, 2, "Telegram")); beeperData.networkFilter = "telegram";
      panel.chooseChat(0); beeperData.respond("messages", {items: [], hasMore: false});
      panel.focusNavigation(); keyClick(Qt.Key_N); waitRequest("unread");
      beeperData.respond("unread", {id: "chat-0", unreadCount: 0, isMarkedUnread: true});
      compare(beeperData.currentChatID, "chat-0"); compare(beeperData.currentChat.title, "Conversation 0");
      compare(beeperData.currentChat.network, "Telegram"); verify(beeperData.currentChat.isMarkedUnread);
      verify(panel.filteredChats.some(chat => chat.id === "chat-0"));
    }
    function test_repeated_marks_wait_for_confirmation_and_are_idempotent_afterwards() {
      seedStates([{id: "chat-0", network: "Telegram", unreadCount: 3}]);
      verify(beeperData.markChatRead("chat-0"));
      for (let i = 0; i < 10; ++i) verify(!beeperData.markChatRead("chat-0"));
      compare(pending("read").length, 1); assertState("chat-0", 3, false, 1);
      beeperData.respond("read", {id: "chat-0", unreadCount: 0, isMarkedUnread: false});
      assertState("chat-0", 0, false, 0);
      for (let i = 0; i < 10; ++i) verify(!beeperData.markChatRead("chat-0"));
      compare(pending("read").length, 0);
      verify(beeperData.markChatUnread("chat-0"));
      for (let i = 0; i < 10; ++i) verify(!beeperData.markChatUnread("chat-0"));
      compare(pending("unread").length, 1); assertState("chat-0", 0, false, 0);
      beeperData.respond("unread", {id: "chat-0", unreadCount: 0, isMarkedUnread: true});
      assertState("chat-0", 0, true, 1);
      for (let i = 0; i < 10; ++i) verify(!beeperData.markChatUnread("chat-0"));
      compare(pending("unread").length, 0);
    }
    function test_opposite_actions_are_disabled_while_confirmation_is_pending() {
      seedStates([{id: "chat-0", network: "Telegram", unreadCount: 2}]);
      beeperData.markChatRead("chat-0");
      for (let i = 0; i < 20; ++i) {
        verify(!beeperData.markChatUnread("chat-0")); verify(!beeperData.markChatRead("chat-0"));
        assertState("chat-0", 2, false, 1);
      }
      compare(pending("read").length, 1); compare(pending("unread").length, 0);
      beeperData.respond("read", {id: "chat-0", unreadCount: 0, isMarkedUnread: false});
      assertState("chat-0", 0, false, 0);
      verify(beeperData.markChatUnread("chat-0"));
      beeperData.respond("unread", {id: "chat-0", unreadCount: 0, isMarkedUnread: true});
      assertState("chat-0", 0, true, 1);
    }
    function test_failed_and_empty_acknowledgements_do_not_change_confirmed_state() {
      seedStates([{id: "chat-0", network: "Telegram", unreadCount: 3}]);
      beeperData.markChatRead("chat-0"); beeperData.respond("read", null, {message: "Offline"});
      assertState("chat-0", 3, false, 1); compare(beeperData.lastError, "Offline");
      verify(!beeperData.readStateOperations["chat-0"]);
      beeperData.markChatRead("chat-0"); beeperData.respond("read", {});
      assertState("chat-0", 3, false, 1); verify(beeperData.lastError.includes("did not confirm"));
    }
    function test_old_catalog_response_cannot_undo_a_confirmed_mark() {
      const original = {id: "chat-0", network: "Telegram", title: "Keep metadata", unreadCount: 3};
      seedStates([original]);
      beeperData.refreshChats(false); beeperData.markChatRead("chat-0");
      beeperData.respond("read", {id: "chat-0", unreadCount: 0, isMarkedUnread: false});
      beeperData.respond("chats", {items: [original], hasMore: false});
      assertState("chat-0", 0, false, 0);
      waitRequest("chats"); beeperData.respond("chats", {items: [Object.assign({}, original, {unreadCount: 0})]});
      assertState("chat-0", 0, false, 0); compare(beeperData.chats[0].title, "Keep metadata");
      beeperData.refreshChats(false); beeperData.respond("chats", {items: [original]});
      assertState("chat-0", 3, false, 1); // A later external change is authoritative for BOTH views.
    }
    function test_late_catalog_page_preserves_newer_scan_state_and_still_loads_metadata() {
      beeperData.refreshChats(false);
      waitRequest("chatStates");
      beeperData.respond("chatStates", stateSnapshot([{id: "chat-0", network: "Telegram", isMarkedUnread: true}]));
      beeperData.respond("chats", {items: [{id: "chat-0", network: "Telegram", title: "Metadata", unreadCount: 0}]});
      assertState("chat-0", 0, true, 1); compare(beeperData.chats[0].title, "Metadata");
      verify(!beeperData.markChatUnread("chat-0")); compare(pending("unread").length, 0);
    }
    function test_late_complete_scan_does_not_replace_newer_page_state() {
      waitRequest("chatStates");
      beeperData.refreshChats(false);
      beeperData.respond("chats", {items: [{id: "chat-0", network: "Telegram", unreadCount: 0}]});
      beeperData.respond("chatStates", stateSnapshot([{id: "chat-0", network: "Telegram", unreadCount: 9}]));
      assertState("chat-0", 0, false, 0);
    }
    function test_complete_scan_and_sidebar_share_the_same_state_and_priority() {
      seedStates([{id: "chat-0", title: "Loaded", network: "Telegram", unreadCount: 4}]);
      beeperData.refreshUnreadCounts();
      beeperData.respond("chatStates", stateSnapshot([
        {id: "chat-0", network: "Telegram", unreadCount: 0, isLowPriority: true},
        {id: "hidden", network: "WhatsApp", isMarkedUnread: true}]));
      assertState("chat-0", 0, false, 1);
      compare(beeperData.chats[0].title, "Loaded"); verify(beeperData.chats[0].isLowPriority);
      compare(beeperData.chats.length, 1, "The complete lightweight scan does not invent sidebar metadata");
      compare(beeperData.unreadConversationCount("whatsapp"), 1);
    }
    function test_scan_started_before_a_mutation_cannot_restore_old_flags() {
      seedStates([{id: "chat-0", network: "Telegram", unreadCount: 3}]);
      beeperData.refreshUnreadCounts(); beeperData.markChatRead("chat-0");
      beeperData.respond("read", {id: "chat-0", unreadCount: 0, isMarkedUnread: false});
      beeperData.respond("chatStates", stateSnapshot([{id: "chat-0", network: "Telegram", unreadCount: 3}]));
      assertState("chat-0", 0, false, 0);
      waitRequest("chatStates");
      beeperData.respond("chatStates", stateSnapshot([{id: "chat-0", network: "Telegram", unreadCount: 0}]));
      assertState("chat-0", 0, false, 0);
    }
    function test_pending_mutation_does_not_accept_read_flags_from_background_pages() {
      seedStates([{id: "chat-0", network: "Telegram", title: "Before", unreadCount: 2}]);
      beeperData.markChatRead("chat-0"); beeperData.refreshChats(false);
      beeperData.respond("chats", {items: [{id: "chat-0", network: "Telegram", title: "After", unreadCount: 0}]});
      assertState("chat-0", 2, false, 1); compare(beeperData.chats[0].title, "After");
      beeperData.respond("read", null, {message: "Offline"});
      assertState("chat-0", 2, false, 1);
    }
    function test_reply_receipt_and_new_arrival_use_beepers_confirmed_count() {
      seedStates([{id: "chat-0", network: "Telegram", unreadCount: 3, preview: {id: "new-message"}}]);
      beeperData.markChatRead("chat-0", "old-message");
      assertState("chat-0", 3, false, 1);
      compare(pending("read")[0].params.messageID, "old-message");
      beeperData.respond("read", {id: "chat-0", unreadCount: 1, isMarkedUnread: false});
      assertState("chat-0", 1, false, 1);
      beeperData.markChatRead("chat-0");
      beeperData.respond("read", {id: "chat-0", unreadCount: 0, isMarkedUnread: false});
      assertState("chat-0", 0, false, 0);
    }
    function test_failed_scan_and_invalid_snapshot_keep_last_confirmed_records() {
      seedStates([{id: "chat-0", network: "Telegram", unreadCount: 1}]);
      beeperData.refreshUnreadCounts(); beeperData.respond("chatStates", null, {message: "Busy"});
      verify(beeperData.unreadCountsReady); assertState("chat-0", 1, false, 1);
      beeperData.refreshUnreadCounts(); beeperData.respond("chatStates", {items: [{id: "broken"}]});
      verify(beeperData.unreadCountsReady); assertState("chat-0", 1, false, 1);
    }
    function test_deleted_chat_and_late_mutation_reply_cannot_resurrect_the_counter() {
      seedStates([{id: "chat-0", network: "Telegram", unreadCount: 1}]);
      beeperData.markChatRead("chat-0");
      beeperData.acceptLine(JSON.stringify({event: "chatsDeleted", data: {ids: ["chat-0"]}}));
      compare(beeperData.unreadConversationCount("all"), 0); compare(beeperData.chats.length, 0);
      beeperData.respond("read", {id: "chat-0", unreadCount: 0, isMarkedUnread: false});
      compare(beeperData.unreadConversationCount("all"), 0); compare(beeperData.chats.length, 0);
    }
    function test_complete_catalog_removal_clears_the_selected_record_and_total() {
      seedStates([{id: "chat-0", network: "Telegram", unreadCount: 1}]);
      beeperData.selectChat("chat-0");
      beeperData.refreshUnreadCounts(); beeperData.respond("chatStates", stateSnapshot([]));
      compare(beeperData.currentChatID, ""); compare(beeperData.chats.length, 0);
      compare(beeperData.unreadConversationCount("all"), 0); verify(beeperData.unreadCountsReady);
    }
    function test_priority_confirmation_moves_one_record_between_counter_buckets() {
      seedStates([{id: "chat-0", network: "Telegram", isMarkedUnread: true}]);
      beeperData.setChatLowPriority("chat-0", true);
      compare(beeperData.unreadConversationCount("all"), 1);
      beeperData.respond("updateChat", {isLowPriority: true});
      compare(beeperData.unreadConversationCount("all"), 0);
      compare(beeperData.unreadConversationCount("all", true), 1);
      verify(beeperData.chats[0].isLowPriority);
    }
    function test_n_preserves_the_backend_priority_placement_of_an_inbox_conversation() {
      const original = {id: "chat-0", title: "Conversation", network: "Google Messages", isLowPriority: false, isMarkedUnread: false, unreadCount: 0};
      beeperData.replaceChats([original]); beeperData.networkFilter = "sms";
      panel.chooseChat(0); beeperData.respond("messages", {items: messages(0, 3), hasMore: false});
      tryCompare(panel, "restoringView", false); panel.focusNavigation();
      keyClick(Qt.Key_N); waitRequest("unread");
      // Read-state updates leave Beeper's priority flag untouched.
      const marked = Object.assign({}, original, {isLowPriority: false, isMarkedUnread: true});
      beeperData.respond("unread", marked); waitRequest("chats");
      beeperData.respond("chats", {items: [marked], hasMore: false});
      wait(40); panel.chatList.forceLayout();
      verify(panel.filteredChats.some(chat => chat.id === "chat-0"));
      compare(beeperData.currentChatID, "chat-0"); compare(beeperData.messages.length, 3);
      verify(!beeperData.currentChat.isLowPriority, "Marking unread must not move an inbox chat into low_priority");
      compare(pending("updateChat").length, 0);
      const row = findChild(panel, "beeperChatRow-chat-0"); verify(row !== null); verify(row.unread);
      beeperData.refreshChats(false); beeperData.respond("chats", {items: [marked], hasMore: false});
      compare(panel.filteredChats.length, 1, "Subsequent refreshes must not hide it again");
    }
    function test_unread_header_counts_complete_conversations_per_network_not_loaded_messages() {
      beeperData.replaceChats([{id: "loaded", network: "Telegram", title: "Only loaded chat", unreadCount: 50}]);
      waitRequest("chatStates");
      beeperData.respond("chatStates", stateSnapshot([
        {id: "loaded", network: "Telegram", unreadCount: 50},
        {id: "tg-2", network: "Telegram", isMarkedUnread: true}, {id: "tg-3", network: "Telegram", unreadCount: 1},
        {id: "wa-1", network: "WhatsApp", unreadCount: 1}, {id: "wa-2", network: "WhatsApp", unreadCount: 1},
        {id: "sms", network: "Google Messages", unreadCount: 1},
        {id: "sig-1", network: "Signal", unreadCount: 1}, {id: "sig-2", network: "Signal", unreadCount: 1}]));
      const counter = findChild(panel, "beeperUnreadConversationCount");
      compare(counter.text, "8 unread");
      beeperData.networkFilter = "telegram"; compare(counter.text, "3 unread");
      beeperData.networkFilter = "sms"; compare(counter.text, "1 unread");
      beeperData.networkFilter = "all"; panel.searchField.text = "No matching title";
      compare(counter.text, "8 unread", "Title search does not change the network's total");
    }
    function test_unread_counter_ignores_late_results_after_disconnect_and_retries_on_connect() {
      waitRequest("chatStates"); beeperData.respond("chatStates", stateSnapshot([{id: "target", network: "Telegram", unreadCount: 1}]));
      beeperData.markChatUnread("target"); waitRequest("unread"); beeperData.respond("unread", {});
      waitRequest("chatStates"); beeperData.state = "offline";
      beeperData.respond("chatStates", stateSnapshot([{id: "stale", network: "Telegram", unreadCount: 999}]));
      verify(!beeperData.unreadCountsReady);
      const counter = findChild(panel, "beeperUnreadConversationCount"); verify(!counter.text.includes("999"));
      beeperData.state = "connected"; waitRequest("chatStates");
      beeperData.respond("chatStates", stateSnapshot([{id: "target", network: "Telegram", unreadCount: 1}, {id: "other", network: "Telegram", unreadCount: 1}]));
      compare(counter.text, "2 unread");
    }
    function test_unread_counter_error_is_not_zero_and_event_refreshes_are_coalesced() {
      waitRequest("chatStates"); beeperData.respond("chatStates", null, {message: "Unavailable"});
      verify(!beeperData.unreadCountsReady); compare(beeperData.lastError, "");
      compare(findChild(panel, "beeperUnreadConversationCount").text, "— unread");
      wait(200); compare(pending("chatStates").length, 0);
      beeperData.scheduleUnreadCounts(true); waitRequest("chatStates");
      for (let i = 0; i < 10; ++i) beeperData.acceptLine(JSON.stringify({event: "chatsChanged", data: {}}));
      compare(pending("chatStates").length, 1);
      beeperData.respond("chatStates", stateSnapshot([{id: "target", network: "Telegram", unreadCount: 1}, {id: "other", network: "Telegram", unreadCount: 1}]));
      wait(200); compare(pending("chatStates").length, 0, "Passive changes are throttled, not scanned for every event");
    }
    function test_chats_fill_viewport_then_paginate_near_bottom() {
      beeperData.refreshChats(false);
      beeperData.respond("chats", {items: chats(0, 2), oldestCursor: "page-1", hasMore: true});
      compare(waitRequest("chats").params.cursor, "page-1");
      wait(180); compare(pending("chats").length, 1, "One request in flight");
      beeperData.respond("chats", {items: chats(2, 20), oldestCursor: "page-2", hasMore: true});
      wait(250); compare(pending("chats").length, 0);
      panel.chatList.positionViewAtEnd();
      compare(waitRequest("chats").params.cursor, "page-2");
      beeperData.respond("chats", {items: chats(22, 4), hasMore: false});
      panel.chatList.positionViewAtEnd(); wait(250);
      compare(pending("chats").length, 0); compare(beeperData.chats.length, 26);
    }
    function test_network_filter_keeps_paging_until_matching_chats_are_visible() {
      beeperData.networkFilter = "whatsapp";
      beeperData.refreshChats(false);
      beeperData.respond("chats", {items: chats(0, 20), oldestCursor: "page-1", hasMore: true});
      waitRequest("chats"); compare(panel.filteredChats.length, 0);
      beeperData.respond("chats", {items: chats(20, 15, "WhatsApp"), oldestCursor: "page-2", hasMore: true});
      wait(250); compare(pending("chats").length, 0); compare(panel.filteredChats.length, 15);
    }
    function test_sidebar_refresh_does_not_scroll_back_to_the_selected_chat() {
      beeperData.replaceChats(chats(0, 90));
      panel.chooseChat(60);
      beeperData.respond("messages", {items: [], hasMore: false});
      const list = panel.chatList;
      wait(350);
      list.positionViewAtIndex(18, ListView.Beginning); list.forceLayout(); wait(30);
      const first = list.itemAtIndex(list.indexAt(1, list.contentY + 2));
      verify(first !== null);
      const anchor = first.row.id, offset = first.y - list.contentY;
      const before = beeperData.chats;
      beeperData.replaceChats([{id: "new-chat", title: "New activity", network: "Telegram"}].concat(before));
      wait(350); list.forceLayout();
      compare(beeperData.currentChatID, "chat-60");
      const after = list.itemAtIndex(list.indexAt(1, list.contentY + 2));
      compare(after.row.id, anchor, "A passive refresh must keep the conversation being browsed in view");
      fuzzyCompare(after.y - list.contentY, offset, 0.5);
      const y = list.contentY; wait(250);
      fuzzyCompare(list.contentY, y, 0.5, "No delayed automatic scroll after the refresh");
      const latest = beeperData.chats;
      beeperData.replaceChats([latest.find(chat => chat.id === "chat-80")].concat(latest.filter(chat => chat.id !== "chat-80")));
      wait(350); list.forceLayout();
      const reordered = list.itemAtIndex(list.indexAt(1, list.contentY + 2));
      compare(reordered.row.id, anchor, "New activity in another chat must not move the reading position");
      fuzzyCompare(reordered.y - list.contentY, offset, 0.5);
    }
    function test_mark_unread_keeps_the_selected_chat_visible_when_the_api_reorders_it() {
      beeperData.replaceChats(chats(0, 80));
      panel.chooseChat(40); beeperData.respond("messages", {items: [], hasMore: false});
      const list = panel.chatList;
      wait(100); list.forceLayout();
      const selected = list.itemAtIndex(40);
      verify(selected !== null && selected.y >= list.contentY && selected.y + selected.height <= list.contentY + list.height + 0.5);
      panel.focusNavigation(); keyClick(Qt.Key_N);
      compare(waitRequest("unread").params.chatID, "chat-40");
      beeperData.respond("unread", {id: "chat-40", unreadCount: 0, isMarkedUnread: true}); waitRequest("chats");
      const updated = Object.assign({}, beeperData.chats[40], {isMarkedUnread: true});
      beeperData.respond("chats", {items: [updated].concat(beeperData.chats.filter(chat => chat.id !== updated.id)), hasMore: false});
      wait(100); list.forceLayout();
      compare(beeperData.currentChatID, "chat-40"); compare(panel.chatIndex, 0);
      const moved = list.itemAtIndex(0);
      verify(moved !== null, "The marked conversation must remain on screen, not just exist in the model");
      verify(moved.y >= list.contentY && moved.y + moved.height <= list.contentY + list.height + 0.5);
      verify(moved.unread);
    }
    function test_sidebar_keyboard_selection_cancels_pending_wheel_motion() {
      beeperData.replaceChats(chats(0, 80));
      panel.chooseChat(0); beeperData.respond("messages", {items: [], hasMore: false});
      const list = panel.chatList;
      list.positionViewAtIndex(20, ListView.Beginning); list.forceLayout(); wait(20);
      mouseWheel(list, list.width / 2, list.height / 2, 0, -120);
      panel.chooseChat(50); list.forceLayout();
      const destination = list.contentY;
      wait(250);
      fuzzyCompare(list.contentY, destination, 0.5);
      const selected = list.itemAtIndex(50);
      verify(selected !== null);
      verify(selected.y >= list.contentY && selected.y + selected.height <= list.contentY + list.height + 0.5);
    }
    function test_sidebar_motion_stops_while_a_dialog_is_open() {
      beeperData.replaceChats(chats(0, 80)); wait(20);
      const list = panel.chatList;
      list.positionViewAtIndex(20, ListView.Beginning); list.forceLayout();
      mouseWheel(list, list.width / 2, list.height / 2, 0, -120);
      panel.openModal("help");
      const paused = list.contentY; wait(250);
      fuzzyCompare(list.contentY, paused, 0.5);
      panel.closeModal(); wait(250);
      fuzzyCompare(list.contentY, paused, 0.5);
    }
    function test_failed_or_repeated_chat_cursor_does_not_loop() {
      beeperData.refreshChats(false);
      beeperData.respond("chats", {items: chats(0, 1), oldestCursor: "page-1", hasMore: true});
      waitRequest("chats");
      beeperData.respond("chats", null, {message: "offline"});
      wait(350); compare(pending("chats").length, 0); verify(beeperData.chatsPaginationBlocked);
      beeperData.refreshChats(false);
      beeperData.respond("chats", {items: chats(0, 1), oldestCursor: "page-1", hasMore: true});
      waitRequest("chats");
      beeperData.respond("chats", {items: chats(0, 1), oldestCursor: "page-1", hasMore: true});
      wait(350); compare(pending("chats").length, 0); verify(!beeperData.hasMoreChats);
    }
    function test_history_prepend_preserves_visible_message_and_selection() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      panel.userHistoryScroll();
      list.positionViewAtIndex(0, ListView.Beginning);
      panel.messageIndex = 1;
      compare(waitRequest("messages").params.cursor, "history-30");
      const anchorID = beeperData.messages[Math.max(0, list.indexAt(1, list.contentY + 12))].id;
      const anchorRow = list.itemAtIndex(0);
      verify(anchorRow.renderMedia);
      mediaVisibility.target = anchorRow; mediaVisibility.clear();
      beeperData.respond("messages", {items: messages(0, 30), oldestCursor: "history-0", hasMore: true});
      tryCompare(panel, "restoringView", false); wait(180);
      fixture.stage = "prepend anchor " + anchorID + " / " + beeperData.messages[Math.max(0, list.indexAt(1, list.contentY + 12))].id + ", y=" + list.contentY;
      compare(beeperData.messages[Math.max(0, list.indexAt(1, list.contentY + 12))].id, anchorID);
      fixture.stage = "prepend selection " + panel.messageIndex;
      compare(beeperData.messages[panel.messageIndex].id, "message-31");
      compare(list.itemAtIndex(30), anchorRow);
      compare(mediaVisibility.count, 0, "Prepending preserves visible media instead of restarting their decoders");
      fixture.stage = "prepend pending " + JSON.stringify(pending("messages").map(request => request.params));
      compare(pending("messages").length, 0); verify(!list.atYEnd);
      const before = beeperData.viewPositions["chat-0"].messageID;
      panel.changeTextSize(2); tryCompare(panel, "restoringView", false); wait(30);
      fixture.stage = "zoom anchor " + before + " / " + beeperData.messages[Math.max(0, list.indexAt(1, list.contentY + 12))].id;
      compare(beeperData.messages[Math.max(0, list.indexAt(1, list.contentY + 12))].id, before);
    }
    function test_short_history_fills_automatically_and_stops_at_end() {
      beeperData.replaceChats(chats(0, 1)); beeperData.selectChat("chat-0");
      beeperData.respond("messages", {items: messages(3, 1), oldestCursor: "history-3", hasMore: true});
      compare(waitRequest("messages").params.cursor, "history-3");
      beeperData.respond("messages", {items: messages(0, 3), oldestCursor: "history-0", hasMore: false});
      wait(250); compare(pending("messages").length, 0); verify(!beeperData.hasOlderMessages);
    }
    function test_prepend_does_not_fetch_again_before_the_new_rows_are_laid_out() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      panel.userHistoryScroll();
      list.positionViewAtIndex(0, ListView.Beginning);
      waitRequest("messages");
      beeperData.respond("messages", {items: messages(0, 30), oldestCursor: "history-0", hasMore: true});
      verify(list.loading, "The asynchronous prepend has not finished yet");
      panel.paginateVisibleLists();
      compare(pending("messages").length, 0, "Wait for the restored anchor before fetching another page");
      tryCompare(list, "loading", false);
      tryCompare(panel, "historyUpdatePending", false);
      wait(200);
      compare(pending("messages").length, 0);
    }
    function test_hidden_panel_does_not_page_and_stale_chat_responses_are_ignored() {
      panel.active = false;
      beeperData.refreshChats(false);
      beeperData.respond("chats", {items: chats(0, 2), oldestCursor: "page-1", hasMore: true});
      wait(250); compare(pending("chats").length, 0);
      panel.active = true; waitRequest("chats");
      beeperData.selectChat("chat-0"); beeperData.selectChat("chat-1");
      beeperData.respond("messages", {items: messages(0, 3), oldestCursor: "stale", hasMore: true});
      compare(beeperData.messages.length, 0); compare(beeperData.currentChatID, "chat-1");
      beeperData.respond("messages", {items: [], hasMore: false});
      wait(250); compare(pending("messages").length, 0);
    }
    function test_history_failure_and_nonadvancing_cursor_stop_automatic_retries() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      panel.userHistoryScroll();
      list.positionViewAtIndex(0, ListView.Beginning); waitRequest("messages");
      beeperData.respond("messages", null, {message: "offline"});
      wait(350); compare(pending("messages").length, 0); verify(beeperData.messagesPaginationBlocked);
      beeperData.loadMessages(false);
      beeperData.respond("messages", {items: messages(30, 30), oldestCursor: "history-30", hasMore: true});
      waitRequest("messages");
      beeperData.respond("messages", {items: messages(30, 1), oldestCursor: "history-30", hasMore: true});
      wait(350); compare(pending("messages").length, 0); verify(!beeperData.hasOlderMessages);
    }
    function test_sending_from_history_returns_to_end_after_refresh() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      list.positionViewAtIndex(8, ListView.Beginning); panel.updateView();
      verify(!list.atYEnd);
      beeperData.draftText = "Sent while reading history";
      beeperData.sendMessage(); compare(pending("read").length, 0);
      beeperData.respond("send", {pendingMessageID: "sent"});
      compare(waitRequest("read").params.chatID, "chat-0");
      compare(pending("read")[0].params.messageID, "message-59");
      tryVerify(() => list.atYEnd);
      waitRequest("messages");
      beeperData.respond("messages", {items: messages(60, 1), hasMore: false});
      tryCompare(panel, "restoringView", false); wait(30);
      verify(list.atYEnd); verify(beeperData.viewAtLatest);
      compare(beeperData.draftText, "");
    }
    function test_send_during_older_page_keeps_end_through_both_responses() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      list.positionViewAtIndex(0, ListView.Beginning); waitRequest("messages");
      beeperData.draftText = "Send during pagination";
      beeperData.sendMessage(); beeperData.respond("send", {});
      tryVerify(() => list.atYEnd); verify(beeperData.trailingMessagesRefresh);
      beeperData.respond("messages", {items: messages(0, 30), oldestCursor: "history-0", hasMore: false});
      waitRequest("messages");
      beeperData.respond("messages", {items: messages(60, 1), hasMore: false});
      tryCompare(panel, "restoringView", false); wait(30);
      verify(list.atYEnd);
    }
    function test_sent_reply_stays_at_end_when_original_arrives_later() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      list.positionViewAtIndex(8, ListView.Beginning);
      beeperData.replyToMessageID = "remote-original";
      beeperData.draftText = "Reply from history"; beeperData.sendMessage();
      compare(waitRequest("send").params.replyToMessageID, "remote-original");
      beeperData.respond("send", {});
      waitRequest("messages");
      beeperData.respond("messages", {items: [Object.assign(messages(60, 1)[0], {isSender: true, linkedMessageID: "remote-original"})], hasMore: false});
      tryCompare(panel, "restoringView", false); wait(30);
      verify(list.atYEnd);
      waitRequest("message");
      beeperData.respond("message", {id: "remote-original", chatID: "chat-0", senderName: "Camille", text: "An original long enough to need several lines in the quote. ".repeat(10)});
      wait(50);
      verify(list.atYEnd, "Resolving the quote must keep the just-sent reply visible");
      verify(panel.pinLatest);
      mouseWheel(list, list.width / 2, list.height / 2, 0, 120, Qt.NoButton, Qt.NoModifier);
      verify(!panel.pinLatest, "Ordinary scrolling releases the send anchor");
      panel.pinLatest = true; panel.focusNavigation(); panel.navigation = "messages";
      keyClick(Qt.Key_K, Qt.ControlModifier); verify(!panel.pinLatest, "Message navigation also releases the anchor");
    }
    function test_failed_send_does_not_move_reader_or_clear_draft() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      list.positionViewAtIndex(8, ListView.Beginning); panel.updateView();
      const position = list.contentY;
      beeperData.draftText = "Keep on failure"; beeperData.sendMessage();
      beeperData.respond("send", null, {message: "not sent"}); wait(50);
      compare(list.contentY, position); compare(beeperData.draftText, "Keep on failure");
      compare(pending("read").length, 0, "An unsuccessful reply must not mark the chat read");
    }
    function test_late_send_success_never_scrolls_another_chat() {
      seedHistory();
      beeperData.replaceChats(chats(0, 2));
      beeperData.draftText = "Old chat send"; beeperData.sendMessage();
      beeperData.selectChat("chat-1");
      beeperData.respond("messages", {items: messages(0, 30).map(row => Object.assign({}, row, {chatID: "chat-1"})), hasMore: false});
      tryCompare(panel, "restoringView", false); wait(20);
      const list = findChild(panel, "beeperMessages");
      list.positionViewAtIndex(8, ListView.Beginning); panel.updateView();
      const position = list.contentY;
      beeperData.respond("send", {}); wait(50);
      compare(waitRequest("read").params.chatID, "chat-0");
      compare(pending("read")[0].params.messageID, "message-59");
      compare(list.contentY, position); compare(beeperData.currentChatID, "chat-1");
      verify(beeperData.viewPositions["chat-0"].atLatest);
      compare(pending("messages").length, 0);
    }
    function test_reply_keeps_read_boundary_from_before_new_incoming_message() {
      seedHistory();
      beeperData.draftText = "Reply in flight"; beeperData.sendMessage();
      beeperData.loadMessages(false);
      beeperData.respond("messages", {items: messages(60, 1), hasMore: false});
      beeperData.respond("send", {});
      compare(waitRequest("read").params.messageID, "message-59", "The new message must remain unread");
      beeperData.respond("read", {id: "chat-0", unreadCount: 1, isMarkedUnread: false});
      beeperData.markChatRead(beeperData.currentChatID);
      compare(waitRequest("read").params.chatID, "chat-0");
      verify(!pending("read")[0].params.messageID, "Manual marking covers the entire conversation");
    }
    function test_refresh_does_not_destroy_visible_delegates_or_cancel_inertia() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      list.positionViewAtIndex(15, ListView.Beginning); list.forceLayout();
      const item = list.itemAtIndex(15);
      verify(item !== null);
      list.flick(0, 800); wait(20); verify(list.flicking);
      beeperData.loadMessages(false);
      beeperData.respond("messages", {items: messages(30, 31), hasMore: false});
      wait(20);
      compare(list.itemAtIndex(15), item, "Unchanged messages keep the same QML delegate");
      verify(list.flicking, "A background snapshot must not stop a user scroll");
      list.cancelFlick();
    }
    function test_pagination_is_not_starved_by_continuous_scroll_events() {
      beeperData.refreshChats(false);
      beeperData.respond("chats", {items: chats(0, 2), oldestCursor: "page-1", hasMore: true});
      for (let i = 0; i < 12; ++i) { panel.schedulePagination(); wait(20); }
      compare(pending("chats").length, 1, "Fetch during the gesture, not only after its end");
    }
    function test_ctrl_u_half_page_uses_native_animation_and_mouse_drag_does_not_scroll() {
      seedHistory();
      const list = findChild(panel, "beeperMessages");
      list.positionViewAtIndex(15, ListView.Beginning); list.forceLayout();
      const before = list.contentY;
      panel.focusNavigation(); panel.navigation = "messages";
      keyClick(Qt.Key_U, Qt.ControlModifier); wait(20);
      verify(list.moving); tryCompare(list, "moving", false, 2000);
      fuzzyCompare(list.contentY, before - list.height / 2, 2);
      compare(list.acceptedButtons, Qt.NoButton);
      mouseDrag(list, list.width / 2, list.height / 2, 0, -100);
      fuzzyCompare(list.contentY, before - list.height / 2, 2);
    }
    function test_mixed_heights_do_not_resize_the_scrollbar_when_scrolling() {
      beeperData.replaceChats(chats(0, 1)); beeperData.selectChat("chat-0");
      const batch = messages(0, 200).map((row, index) => Object.assign(row, index % 3 === 0
        ? {text: "A long message\n".repeat(8)} : index % 3 === 1 ? {attachments: [{type: "img"}]} : {}));
      beeperData.respond("messages", {items: batch, hasMore: false});
      tryCompare(panel, "restoringView", false); wait(60);
      const list = findChild(panel, "beeperMessages"), bar = findChild(panel, "beeperHistoryScrollBar");
      list.forceLayout();
      const extent = list.contentHeight, size = bar.size;
      for (const index of [0, 10, 70, 110, 170, 199]) {
        list.positionViewAtIndex(index, ListView.Beginning); wait(20);
        fuzzyCompare(list.contentHeight, extent, 0.1);
        fuzzyCompare(bar.size, size, 0.00001);
      }
      let activeMedia = 0;
      for (let i = 0; i < list.count; ++i) if (list.itemAtIndex(i).renderMedia) ++activeMedia;
      verify(activeMedia < 20, "Offscreen avatars and media must remain lazy");
    }
    function test_bubbles_have_twelve_pixel_gaps_and_metadata_inside() {
      seedHistory();
      const list = findChild(panel, "beeperMessages"); list.forceLayout();
      const first = list.itemAtIndex(0), second = list.itemAtIndex(1);
      const firstBubble = findChild(first, "beeperMessageBubble"), secondBubble = findChild(second, "beeperMessageBubble");
      const gap = second.y + secondBubble.mapToItem(second, 0, 0).y
        - first.y - firstBubble.mapToItem(first, 0, 0).y - firstBubble.height;
      fuzzyCompare(gap, 12, 0.1);
      const meta = findChild(first, "beeperMessageMeta"), pos = meta.mapToItem(firstBubble, 0, 0);
      verify(pos.y >= 0 && pos.y + meta.height <= firstBubble.height);
    }
  }
}
