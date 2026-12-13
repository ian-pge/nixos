import QtQuick
import QtTest
import QtMultimedia
import Quickshell

// Real keyboard routing with an in-memory transport: no reactions are sent.
ShellRoot {
  id: fixture
  property var beeperData: null
  property var panel: null
  property var openedUrls: []
  property var copiedTexts: []
  property int recordStarts: 0
  property int recordStops: 0
  property bool deferRecordFinish: false
  property int pickerOpens: 0
  Component {
    id: fakePicker
    QtObject {
      signal finished(var paths, string error)
      function open() { ++fixture.pickerOpens; }
    }
  }
  // Never instantiate the native CaptureSession or open the microphone.
  Component {
    id: fakeRecorder
    QtObject {
      required property string outputPath
      property bool recording: false
      property int duration: 1000
      signal finished(string path)
      signal failed(string message)
      function start() { ++fixture.recordStarts; recording = true; }
      function stop() { ++fixture.recordStops; recording = false; if (!fixture.deferRecordFinish) finished(outputPath); }
    }
  }
  Window { id: window; width: 1280; height: 900; visible: true }
  SignalSpy { id: closeSpy; target: fixture.panel; signalName: "closeRequested" }
  SignalSpy { id: pickerOpenedSpy; target: fixture.panel; signalName: "nativeDialogOpened" }
  SignalSpy { id: pickerClosedSpy; target: fixture.panel; signalName: "nativeDialogClosed" }
  SignalSpy { id: chatOpacitySpy; target: fixture.panel?.chatList ?? null; signalName: "opacityChanged" }
  TestResult { id: results }
  TestCase {
    name: "BeeperKeyboard"
    when: window.visible
    function create(file, parent, props) {
      const component = Qt.createComponent("file://" + Quickshell.shellDir + "/" + file);
      compare(component.status, Component.Ready, component.errorString());
      const item = component.createObject(parent, props);
      verify(item !== null); return item;
    }
    function pending(method) { return beeperData.requests.filter(request => request.method === method); }
    function waitForHistory() {
      const history = findChild(panel, "beeperMessages");
      tryVerify(() => !history.loading && (!history.count || history.itemAtIndex(history.count - 1)?.viewportReady === true));
    }
    function silentAudio() {
      function bytes(value, count) {
        let result = "";
        for (let i = 0; i < count; ++i) result += String.fromCharCode((value >>> (i * 8)) & 255);
        return result;
      }
      const samples = 16000;
      const wave = "RIFF" + bytes(36 + samples, 4) + "WAVEfmt "
        + bytes(16, 4) + bytes(1, 2) + bytes(1, 2) + bytes(8000, 4) + bytes(8000, 4)
        + bytes(1, 2) + bytes(8, 2) + "data" + bytes(samples, 4) + String.fromCharCode(128).repeat(samples);
      const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
      let encoded = "";
      for (let i = 0; i < wave.length; i += 3) {
        const bits = (wave.charCodeAt(i) << 16) | ((wave.charCodeAt(i + 1) || 0) << 8) | (wave.charCodeAt(i + 2) || 0);
        encoded += alphabet[(bits >>> 18) & 63] + alphabet[(bits >>> 12) & 63]
          + (i + 1 < wave.length ? alphabet[(bits >>> 6) & 63] : "=")
          + (i + 2 < wave.length ? alphabet[bits & 63] : "=");
      }
      return "data:audio/wav;base64," + encoded;
    }
    function selectAttachment(attachment) {
      beeperData.messages = [{id: "media-message", chatID: "chat-a", senderName: "Contact", attachments: [attachment]}];
      waitForHistory();
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 0); wait(20);
      return findChild(findChild(panel, "beeperMessages").itemAtIndex(0), "beeperMedia");
    }
    function init() {
      fixture.openedUrls = []; fixture.copiedTexts = [];
      fixture.recordStarts = 0; fixture.recordStops = 0; fixture.deferRecordFinish = false;
      fixture.pickerOpens = 0;
      beeperData = create("fixtures/PagedBeeperData.qml", fixture, {});
      panel = create("../features/messenger/BeeperPanel.qml", window.contentItem,
        {beeperData: beeperData, width: 1280, height: 900, active: true, windowFocused: true, recorderFactory: fakeRecorder, attachmentPickerFactory: fakePicker,
          clipboardWriter: text => { fixture.copiedTexts = fixture.copiedTexts.concat([text]); }});
      beeperData.replaceChats([
        {id: "chat-a", title: "First chat", accountID: "account-a", capabilities: {reaction: 2}},
        {id: "chat-b", title: "Second chat", capabilities: {reaction: 2}}
      ]);
      beeperData.accounts = [{id: "account-a", user: {id: "self"}}];
      beeperData.selectChat("chat-a");
      const messages = [];
      for (let i = 0; i < 8; ++i)
        messages.push({id: "message-" + i, chatID: "chat-a", senderName: "Contact", text: "Message " + i,
          timestamp: new Date(1700000000000 + i * 60000).toISOString()});
      beeperData.respond("messages", {items: messages, hasMore: false});
      tryCompare(panel, "restoringView", false);
      panel.focusNavigation(); closeSpy.clear(); wait(20);
      pickerOpenedSpy.clear(); pickerClosedSpy.clear();
    }
    function cleanup() {
      if (results.failed) console.error("FAILED", qtest_results.functionName);
      panel.active = false; panel.destroy(); beeperData.destroy(); wait(0);
    }
    function cleanupTestCase() {
      console.log("BeeperKeyboard: " + results.passCount + " passed, " + results.failCount + " failed");
      Qt.callLater(() => Qt.exit(results.failCount ? 1 : 0));
    }
    function test_ctrl_space_expands_composer_without_changing_draft_data() {
      return ["plain", "vim-insert", "vim-normal", "vim-visual"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_ctrl_space_expands_composer_without_changing_draft(data) {
      panel.vimEditing = data.mode !== "plain";
      beeperData.draftText = "Keep this draft\nAnd this line";
      beeperData.replyToMessageID = "message-0";
      beeperData.draftAttachments = [{path: "/tmp/keep.txt", type: "file", fileName: "keep.txt"}];
      panel.compose();
      panel.composer.cursorPosition = 8;
      if (data.mode === "vim-normal" || data.mode === "vim-visual") keyClick(Qt.Key_Escape);
      if (data.mode === "vim-visual") keyClick(Qt.Key_V);
      else if (data.mode !== "vim-normal") panel.composer.select(5, 9);
      const before = {text: panel.composer.text, cursor: panel.composer.cursorPosition,
        start: panel.composer.selectionStart, end: panel.composer.selectionEnd};
      const surface = findChild(panel, "beeperComposerSurface");
      wait(30);
      const restingHeight = surface.height;
      keyClick(Qt.Key_Space, Qt.ControlModifier);
      tryCompare(panel, "composerExpanded", true);
      tryVerify(() => surface.height > panel.height * 0.7 && surface.y < 100);
      verify(panel.composer.height > 400, "The editable text itself must fill the expanded area");
      verify(panel.composer.activeFocus);
      compare(panel.composer.text, before.text);
      compare(panel.composer.cursorPosition, before.cursor);
      compare(panel.composer.selectionStart, before.start);
      compare(panel.composer.selectionEnd, before.end);
      compare(beeperData.replyToMessageID, "message-0");
      compare(beeperData.draftAttachments[0].path, "/tmp/keep.txt");
      panel.height = 560;
      tryVerify(() => surface.y < 100 && surface.y + surface.height <= surface.parent.height + 1);
      keyClick(Qt.Key_Space, Qt.ControlModifier);
      tryCompare(panel, "composerExpanded", false);
      tryVerify(() => Math.abs(surface.height - restingHeight) < 1);
      compare(panel.composer.text, before.text);
      compare(panel.composer.selectionStart, before.start);
      compare(panel.composer.selectionEnd, before.end);
      compare(closeSpy.count, 0);
    }
    function test_ctrl_space_is_scoped_to_composer_and_resets_between_chats() {
      const surface = findChild(panel, "beeperComposerSurface");
      keyClick(Qt.Key_Space, Qt.ControlModifier);
      compare(panel.composerExpanded, false);
      panel.compose();
      keyClick(Qt.Key_Space, Qt.ControlModifier);
      tryCompare(panel, "composerExpanded", true);
      compare(beeperData.draftText, "", "Expanding an empty draft must not insert a space");
      surface.toggleEmojiPicker();
      tryCompare(panel, "emojiPickerOpen", true);
      keyClick(Qt.Key_Space, Qt.ControlModifier);
      compare(panel.composerExpanded, true);
      surface.closeEmojiPicker(true);
      beeperData.selectChat("chat-b");
      tryCompare(panel, "composerExpanded", false);
      panel.compose();
      keyClick(Qt.Key_Space, Qt.ControlModifier);
      tryCompare(panel, "composerExpanded", true);
      panel.active = false;
      compare(panel.composerExpanded, false);
    }
    function test_q_clamps_only_shelby_in_gausst() {
      const long = Array.from({length: 30}, (_, i) => "line " + i).join("\n");
      const lines = index => findChild(findChild(panel, "beeperMessages").itemAtIndex(index), "messageBody").lineCount;
      // Elsewhere q does nothing, even for Shelby.
      beeperData.messages = [{id: "elsewhere", chatID: "chat-a", senderName: "Shelby", text: long}];
      waitForHistory();
      keyClick(Qt.Key_Q);
      verify(!beeperData.shelbyCollapsed); compare(panel.notice, ""); compare(lines(0), 30);
      beeperData.replaceChats([{id: "chat-a", title: "Gausst", accountID: "account-a", capabilities: {reaction: 2}}]);
      beeperData.messages = [
        {id: "shelby", chatID: "chat-a", senderName: "Shelby", text: long},
        {id: "other", chatID: "chat-a", senderName: "Contact", text: long},
        {id: "mine", chatID: "chat-a", isSender: true, text: long}
      ];
      waitForHistory();
      verify(beeperData.canCollapseShelby);
      keyClick(Qt.Key_Q);
      verify(beeperData.collapseShelby); compare(panel.notice, "Shelby: 3 lines");
      tryVerify(() => lines(0) === 3);
      compare(lines(1), 30); compare(lines(2), 30);
      // Message search must reach text past the third line.
      panel.openConversationSearch(); tryVerify(() => lines(0) === 30);
      panel.closeConversationSearch(); tryVerify(() => lines(0) === 3);
      keyClick(Qt.Key_Q);
      verify(!beeperData.collapseShelby); compare(panel.notice, "Shelby: full messages");
      tryVerify(() => lines(0) === 30);
      beeperData.shelbyCollapsed = false;
    }
    function test_number_keys_react_to_the_selected_message_data() {
      return [
        {tag: "default", network: "WhatsApp", emoji: ["👍", "😂", "💜", "🔥", "💯", "🤡"]},
        {tag: "telegram_in_all", network: "Telegram", emoji: ["👍", "🤣", "❤️", "🔥", "💯", "🤡"]}
      ];
    }
    function test_ctrl_h_l_preserve_draft_reply_and_attachment_data() {
      return ["plain", "vim-insert", "vim-normal", "vim-visual"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_ctrl_h_l_preserve_draft_reply_and_attachment(data) {
      panel.vimEditing = data.mode !== "plain";
      beeperData.draftText = "Keep my draft";
      beeperData.replyToMessageID = "message-0";
      beeperData.draftAttachments = [{path: "/tmp/keep.txt", type: "file"}];
      keyClick(Qt.Key_L); compare(panel.navigation, "chats"); verify(!panel.composer.activeFocus);
      keyClick(Qt.Key_L, Qt.ControlModifier); verify(panel.composer.activeFocus);
      if (["vim-normal", "vim-visual"].includes(data.mode)) keyClick(Qt.Key_Escape);
      if (data.mode === "vim-visual") keyClick(Qt.Key_V);
      keyClick(Qt.Key_H, Qt.ControlModifier);
      compare(panel.navigation, "chats"); verify(!panel.composer.activeFocus);
      compare(beeperData.draftText, "Keep my draft"); compare(beeperData.replyToMessageID, "message-0");
      compare(beeperData.draftAttachment.path, "/tmp/keep.txt");
      keyClick(Qt.Key_L, Qt.ControlModifier); verify(panel.composer.activeFocus);
      panel.composer.deselect(); panel.composer.cursorPosition = panel.composer.length;
      keyClick(Qt.Key_L); compare(beeperData.draftText, "Keep my draftl");
      compare(pending("send").length, 0); compare(closeSpy.count, 0);
    }
    function test_ctrl_h_l_leave_search_and_emoji_inputs_data() {
      return ["chats", "messages", "emoji"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_ctrl_h_l_leave_search_and_emoji_inputs(data) {
      beeperData.draftText = "Keep";
      if (data.mode === "chats") panel.openChatSearch();
      else if (data.mode === "messages") panel.openConversationSearch();
      else { panel.compose(); keyClick(Qt.Key_S, Qt.ControlModifier); keyClick(Qt.Key_Slash); }
      wait(20);
      keyClick(Qt.Key_H, Qt.ControlModifier); compare(panel.navigation, "chats");
      verify(!panel.searchField.activeFocus); verify(!panel.emojiPickerOpen);
      keyClick(Qt.Key_L, Qt.ControlModifier); verify(panel.composer.activeFocus);
      compare(beeperData.draftText, "Keep");
    }
    function startChatSearch(query = "chat") {
      keyClick(Qt.Key_Slash, Qt.AltModifier); tryCompare(panel.searchField, "activeFocus", true);
      panel.searchField.text = query;
    }
    function test_t_selects_forward_destination_without_switching_or_sending() {
      beeperData.draftText = "Source draft";
      keyClick(Qt.Key_K, Qt.ControlModifier);
      keyClick(Qt.Key_T);
      compare(panel.forwardSource.id, "message-7"); compare(panel.navigation, "chats");
      verify(findChild(panel, "beeperForwardHint").visible);
      verify(!panel.searchField.activeFocus);
      keyClick(Qt.Key_J); compare(panel.searchChatID, "chat-b");
      compare(beeperData.currentChatID, "chat-a"); compare(pending("send").length, 0);
      // Background edits must not change the message the user chose to forward.
      beeperData.messages = beeperData.messages.map(message => Object.assign({}, message, {text: "Edited later"}));
      keyClick(Qt.Key_Return);
      compare(pending("send").length, 1);
      compare(pending("send")[0].params.chatID, "chat-b");
      compare(pending("send")[0].params.text, "Message 7");
      compare(pending("send")[0].params.replyToMessageID, "");
      compare(beeperData.currentChatID, "chat-b"); compare(panel.forwardSource, null);
      compare(beeperData.localDrafts["chat-a"].text, "Source draft");
      keyClick(Qt.Key_Return); compare(pending("send").length, 1);
      beeperData.respond("send", {});
      compare(panel.notice, "Message forwarded to Second chat");
    }
    function test_forward_search_and_escape_restore_source_selection_and_draft() {
      beeperData.draftText = "Keep"; beeperData.replyToMessageID = "message-0";
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_T);
      keyClick(Qt.Key_Slash); tryCompare(panel.searchField, "activeFocus", true);
      panel.searchField.text = "Second"; compare(panel.searchChatID, "chat-b");
      keyClick(Qt.Key_Escape);
      compare(panel.forwardSource, null); verify(!panel.searchOpen);
      compare(panel.selectedMessage.id, "message-7"); compare(panel.navigation, "messages");
      compare(beeperData.draftText, "Keep"); compare(beeperData.replyToMessageID, "message-0");
      compare(pending("send").length, 0); compare(closeSpy.count, 0);
    }
    function test_forward_search_includes_other_networks_and_low_priority_but_not_readonly() {
      beeperData.replaceChats([
        {id: "chat-a", title: "First chat", network: "Telegram"},
        {id: "chat-b", title: "Second chat", network: "WhatsApp", isLowPriority: true},
        {id: "readonly", title: "Read only", isReadOnly: true}
      ]);
      beeperData.networkFilter = "telegram";
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_T);
      compare(panel.filteredChats.map(chat => chat.id), ["chat-a", "chat-b"]);
      keyClick(Qt.Key_Slash); tryCompare(panel.searchField, "activeFocus", true);
      panel.searchField.text = "No match"; keyClick(Qt.Key_Return);
      compare(pending("send").length, 0); verify(panel.forwardSource !== null);
      panel.searchField.text = "Second"; keyClick(Qt.Key_Return);
      compare(pending("send")[0].params.chatID, "chat-b"); verify(!panel.searchOpen);
    }
    function test_forward_mouse_destination_and_panel_close_data() {
      return [{tag: "mouse", mouse: true}, {tag: "close", mouse: false}];
    }
    function test_forward_mouse_destination_and_panel_close(data) {
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_T);
      if (data.mouse) {
        const row = selectedChatRow("chat-b"); tryVerify(() => row !== null);
        mouseClick(row, row.width / 2, row.height / 2);
        compare(pending("send").length, 1); compare(pending("send")[0].params.chatID, "chat-b");
      } else {
        panel.active = false; compare(panel.forwardSource, null);
        compare(pending("send").length, 0);
      }
    }
    function test_t_in_composer_is_text_and_without_selection_does_nothing() {
      keyClick(Qt.Key_T); compare(panel.forwardSource, null);
      panel.compose(); keyClick(Qt.Key_T);
      compare(beeperData.draftText, "t"); compare(panel.forwardSource, null);
      compare(pending("send").length, 0);
    }
    function test_alt_j_k_switch_chats_while_typing_and_restore_drafts_data() {
      return ["plain", "vim-insert", "vim-normal", "vim-visual"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_alt_j_k_switch_chats_while_typing_and_restore_drafts(data) {
      beeperData.deferDrafts = true;
      panel.vimEditing = data.mode !== "plain";
      beeperData.draftText = "Keep my draft";
      panel.compose();
      if (["vim-normal", "vim-visual"].includes(data.mode)) keyClick(Qt.Key_Escape);
      if (data.mode === "vim-visual") keyClick(Qt.Key_V);
      keyClick(Qt.Key_J, Qt.AltModifier);
      compare(beeperData.currentChatID, "chat-b"); compare(panel.navigation, "chats");
      compare(beeperData.localDrafts["chat-a"].text, "Keep my draft");
      keyClick(Qt.Key_J, Qt.AltModifier); compare(beeperData.currentChatID, "chat-b");
      keyClick(Qt.Key_K, Qt.AltModifier);
      compare(beeperData.currentChatID, "chat-a"); compare(beeperData.draftText, "Keep my draft");
      keyClick(Qt.Key_K, Qt.AltModifier); compare(beeperData.currentChatID, "chat-a");
      panel.compose(); keyClick(Qt.Key_Slash, Qt.AltModifier);
      tryCompare(panel.searchField, "activeFocus", true); compare(panel.searchField.text, "");
      compare(beeperData.draftText, "Keep my draft");
      compare(pending("send").length, 0); compare(pending("read").length, 0);
    }
    function selectedChatRow(id) { return findChild(panel, "beeperChatRow-" + id); }
    function test_chat_search_highlights_first_match_before_accepting() {
      beeperData.selectChat("chat-b");
      startChatSearch();
      tryVerify(() => selectedChatRow("chat-a")?.chosen === true);
      verify(!selectedChatRow("chat-b").chosen);
      compare(beeperData.currentChatID, "chat-b");
      panel.searchField.text = "First";
      compare(panel.filteredChats.length, 1);
      verify(selectedChatRow("chat-a").chosen);
      compare(beeperData.currentChatID, "chat-b");
      keyClick(Qt.Key_Escape);
      verify(!panel.searchOpen); compare(panel.searchField.text, "");
      tryVerify(() => selectedChatRow("chat-b")?.chosen === true);
      compare(closeSpy.count, 0);
    }
    function test_chat_search_cycles_results_and_keeps_typing_focus_data() {
      return [{tag: "tab", next: Qt.Key_Tab, previous: Qt.Key_Tab, modifiers: Qt.NoModifier, reverseModifiers: Qt.ShiftModifier},
        {tag: "alt_j_k", next: Qt.Key_J, previous: Qt.Key_K, modifiers: Qt.AltModifier, reverseModifiers: Qt.AltModifier},
        {tag: "ctrl_j_k", next: Qt.Key_J, previous: Qt.Key_K, modifiers: Qt.ControlModifier, reverseModifiers: Qt.ControlModifier}];
    }
    function test_chat_search_cycles_results_and_keeps_typing_focus(data) {
      beeperData.replaceChats(beeperData.chats.concat([{id: "chat-c", title: "Third chat"}]));
      beeperData.draftText = "Keep this draft";
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 7);
      startChatSearch();
      for (const id of ["chat-b", "chat-c", "chat-a"]) {
        keyClick(data.next, data.modifiers);
        tryVerify(() => selectedChatRow(id)?.chosen === true);
        verify(panel.searchField.activeFocus);
        compare(beeperData.currentChatID, "chat-a"); compare(panel.networkFilter, "all");
        compare(panel.messageIndex, 7); compare(panel.searchField.text, "chat");
      }
      keyClick(data.previous, data.reverseModifiers);
      tryVerify(() => selectedChatRow("chat-c")?.chosen === true);
      verify(panel.searchField.activeFocus);
      compare(beeperData.draftText, "Keep this draft");
      for (const method of ["messages", "send", "read"]) compare(pending(method).length, 0);
      panel.searchField.cursorPosition = panel.searchField.length;
      keyClick(Qt.Key_Backspace);
      compare(panel.searchField.text, "cha");
      tryVerify(() => selectedChatRow("chat-a")?.chosen === true);
    }
    function test_chat_search_typing_never_fades_the_list_data() {
      return [{tag: "incremental", groupSize: 3}, {tag: "bulk", groupSize: 80}];
    }
    function test_chat_search_typing_never_fades_the_list(data) {
      const chats = [];
      for (const prefix of ["abc", "abx", "axy", "xyz"])
        for (let i = 0; i < data.groupSize; ++i) chats.push({id: prefix + i, title: prefix + i, preview: {text: "…"}});
      beeperData.replaceChats(chats);
      wait(180);
      startChatSearch(""); chatOpacitySpy.clear();
      const sidebar = findChild(panel, "beeperSidebar");
      for (const step of [
        {key: Qt.Key_A, groups: 3}, {key: Qt.Key_B, groups: 2}, {key: Qt.Key_C, groups: 1}, {key: Qt.Key_D, groups: 0},
        {key: Qt.Key_Backspace, groups: 1}, {key: Qt.Key_Backspace, groups: 2},
        {key: Qt.Key_Backspace, groups: 3}, {key: Qt.Key_Backspace, groups: 4}
      ]) {
        keyClick(step.key);
        compare(panel.filteredChats.length, step.groups * data.groupSize);
        compare(sidebar.networkProgress, 1, "Filtering must not restart the whole-list transition");
        compare(panel.chatList.opacity, 1);
        wait(20);
        compare(chatOpacitySpy.count, 0, "Typing and backspacing must keep the list fully opaque");
        verify(panel.searchField.activeFocus);
      }
    }
    function test_chat_search_ctrl_navigation_does_not_require_loaded_messages() {
      beeperData.selectChat("chat-b");
      startChatSearch();
      keyClick(Qt.Key_J, Qt.ControlModifier);
      compare(panel.searchChatID, "chat-b"); verify(panel.searchField.activeFocus);
      compare(pending("messages").length, 1);
      beeperData.respond("messages", {items: [], hasMore: false}); waitForHistory();
      keyClick(Qt.Key_K, Qt.ControlModifier);
      compare(panel.searchChatID, "chat-a"); verify(panel.searchField.activeFocus);
      compare(beeperData.currentChatID, "chat-b"); compare(pending("messages").length, 0);
    }
    function test_chat_search_ctrl_navigation_respects_shortcut_guards_data() {
      return ["inactive", "unfocused", "modal"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_chat_search_ctrl_navigation_respects_shortcut_guards(data) {
      startChatSearch();
      if (data.mode === "inactive") panel.active = false;
      else if (data.mode === "unfocused") panel.windowFocused = false;
      else panel.openModal("help");
      const selected = panel.searchChatID;
      keyClick(Qt.Key_J, Qt.ControlModifier); compare(panel.searchChatID, selected);
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.searchChatID, selected);
      verify(!panel.canNavigateChats);
      keyClick(Qt.Key_J, Qt.AltModifier); keyClick(Qt.Key_K, Qt.AltModifier);
      compare(panel.messageIndex, -1);
      compare(beeperData.currentChatID, "chat-a");
    }
    function test_chat_search_accepts_highlighted_result_data() {
      return [{tag: "return", key: Qt.Key_Return, modifiers: Qt.NoModifier},
        {tag: "keypad_enter", key: Qt.Key_Enter, modifiers: Qt.NoModifier},
        {tag: "ctrl_l", key: Qt.Key_L, modifiers: Qt.ControlModifier}];
    }
    function test_chat_search_accepts_highlighted_result(data) {
      beeperData.draftText = "Keep this draft";
      startChatSearch(); keyClick(Qt.Key_Tab);
      tryVerify(() => selectedChatRow("chat-b")?.chosen === true);
      keyClick(data.key, data.modifiers);
      compare(beeperData.currentChatID, "chat-b");
      verify(!panel.searchOpen); verify(!panel.searchField.activeFocus);
      compare(panel.searchField.text, ""); compare(panel.navigation, "messages");
      compare(beeperData.localDrafts["chat-a"].text, "Keep this draft");
      compare(pending("send").length, 0); compare(pending("read").length, 0);
    }
    function test_chat_search_preserves_highlight_on_refresh_and_falls_back_when_removed() {
      startChatSearch(); keyClick(Qt.Key_Tab);
      beeperData.replaceChats(beeperData.chats.slice().reverse());
      tryVerify(() => selectedChatRow("chat-b")?.chosen === true);
      beeperData.replaceChats(beeperData.chats.filter(chat => chat.id !== "chat-b"));
      tryVerify(() => selectedChatRow("chat-a")?.chosen === true);
      verify(panel.searchField.activeFocus);
    }
    function test_chat_search_mouse_opens_clicked_result() {
      startChatSearch();
      tryVerify(() => selectedChatRow("chat-b") !== null);
      mouseClick(selectedChatRow("chat-b"));
      compare(beeperData.currentChatID, "chat-b"); verify(!panel.searchOpen);
      tryVerify(() => selectedChatRow("chat-b")?.chosen === true);
    }
    function test_chat_search_without_matches_keeps_search_open() {
      startChatSearch("missing");
      compare(panel.filteredChats.length, 0);
      keyClick(Qt.Key_Tab); keyClick(Qt.Key_Tab, Qt.ShiftModifier);
      keyClick(Qt.Key_J, Qt.ControlModifier); keyClick(Qt.Key_K, Qt.ControlModifier);
      compare(panel.messageIndex, -1);
      keyClick(Qt.Key_Return); keyClick(Qt.Key_L, Qt.ControlModifier);
      verify(panel.searchOpen); verify(panel.searchField.activeFocus);
      compare(beeperData.currentChatID, "chat-a"); compare(panel.networkFilter, "all");
      panel.searchField.text = "Second";
      tryVerify(() => selectedChatRow("chat-b")?.chosen === true);
      keyClick(Qt.Key_L, Qt.ControlModifier);
      compare(beeperData.currentChatID, "chat-b"); verify(!panel.searchOpen);
    }
    function test_ctrl_f_stages_selection_and_restores_composer() {
      beeperData.deferAttachments = true;
      beeperData.draftText = "A file for you"; beeperData.replyToMessageID = "message-0";
      panel.compose(); keyClick(Qt.Key_F, Qt.ControlModifier);
      compare(fixture.pickerOpens, 1); compare(pickerOpenedSpy.count, 1);
      keyClick(Qt.Key_F, Qt.ControlModifier); compare(fixture.pickerOpens, 1);
      panel.attachmentPicker.finished(["/tmp/a file.txt"], "");
      compare(pickerClosedSpy.count, 1); compare(panel.attachmentPicker, null);
      compare(pending("stageAttachment")[0].params.path, "/tmp/a file.txt");
      beeperData.respond("stageAttachment", {path: "/tmp/staged.txt", type: "file"});
      compare(beeperData.draftAttachment.path, "/tmp/staged.txt");
      compare(beeperData.draftText, "A file for you"); compare(beeperData.replyToMessageID, "message-0");
      verify(panel.composer.activeFocus); compare(pending("send").length, 0);
    }
    function test_picker_cancel_or_failure_keeps_existing_attachment_data() {
      return [{tag: "cancel", error: ""}, {tag: "failure", error: "Yazi failed"}];
    }
    function test_picker_multiple_files_append_and_can_be_removed_individually() {
      beeperData.deferAttachments = true;
      beeperData.draftText = "Keep";
      beeperData.draftAttachments = [{path: "/tmp/existing.txt", type: "file", fileName: "existing.txt"}];
      panel.compose(); keyClick(Qt.Key_F, Qt.ControlModifier);
      panel.attachmentPicker.finished(["/tmp/one.txt", "/tmp/two.txt"], "");
      compare(pending("stageAttachments")[0].params.paths, ["/tmp/one.txt", "/tmp/two.txt"]);
      compare(beeperData.stagingAttachments, 1);
      keyClick(Qt.Key_Return); compare(pending("send").length, 0);
      beeperData.respond("stageAttachments", [{path: "/tmp/one-staged.txt", fileName: "one.txt", type: "file"},
        {path: "/tmp/two-staged.txt", fileName: "two.txt", type: "file"}]);
      compare(beeperData.stagingAttachments, 0);
      compare(beeperData.draftAttachments.length, 3);
      const preview = findChild(panel, "beeperDraftAttachments");
      tryCompare(preview, "count", 3); wait(20);
      const remove = findChild(panel, "beeperRemoveAttachment1"); verify(remove !== null);
      mouseClick(remove);
      compare(beeperData.draftAttachments.map(file => file.path), ["/tmp/existing.txt", "/tmp/two-staged.txt"]);
      compare(beeperData.draftText, "Keep"); compare(pending("send").length, 0);
    }
    function test_picker_failed_staging_preserves_existing_draft() {
      beeperData.deferAttachments = true;
      beeperData.draftAttachments = [{path: "/tmp/keep.txt", type: "file"}];
      panel.compose(); keyClick(Qt.Key_F, Qt.ControlModifier);
      panel.attachmentPicker.finished(["/tmp/one.txt", "/tmp/missing.txt"], "");
      beeperData.respond("stageAttachments", null, {message: "Missing file"});
      compare(beeperData.stagingAttachments, 0); compare(beeperData.draftAttachments.length, 1);
      compare(beeperData.draftAttachment.path, "/tmp/keep.txt");
    }
    function test_picker_cancel_or_failure_keeps_existing_attachment(data) {
      beeperData.deferAttachments = true;
      beeperData.draftText = "Keep"; beeperData.draftAttachments = [{path: "/tmp/keep.txt", type: "file"}];
      panel.compose(); keyClick(Qt.Key_F, Qt.ControlModifier);
      panel.attachmentPicker.finished([], data.error);
      compare(pickerClosedSpy.count, 1); compare(pending("stageAttachment").length, 0);
      compare(beeperData.draftText, "Keep"); compare(beeperData.draftAttachment.path, "/tmp/keep.txt");
      verify(panel.composer.activeFocus); compare(beeperData.lastError, data.error);
    }
    function test_picker_stages_to_original_chat_after_switch() {
      beeperData.deferAttachments = true; beeperData.draftText = "Original";
      panel.compose(); keyClick(Qt.Key_F, Qt.ControlModifier);
      panel.chooseChat(1); panel.focusNavigation();
      panel.attachmentPicker.finished(["/tmp/original.txt"], "");
      beeperData.respond("stageAttachment", {path: "/tmp/staged.txt", type: "file"});
      compare(beeperData.localDrafts["chat-a"].attachments[0].path, "/tmp/staged.txt");
      compare(beeperData.localDrafts["chat-a"].text, "Original");
      compare(beeperData.draftAttachment, null); verify(!panel.composer.activeFocus);
    }
    function test_ctrl_f_only_opens_from_writable_composer_data() {
      return ["navigation", "inactive", "unfocused", "readonly", "editing", "sending", "recording", "help", "vim-normal"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_ctrl_f_only_opens_from_writable_composer(data) {
      panel.compose();
      if (data.mode === "navigation") panel.focusNavigation();
      else if (data.mode === "inactive") panel.active = false;
      else if (data.mode === "unfocused") panel.windowFocused = false;
      else if (data.mode === "readonly") beeperData.replaceChats([Object.assign({}, beeperData.currentChat, {isReadOnly: true})]);
      else if (data.mode === "editing") panel.editMessageID = "message-0";
      else if (data.mode === "sending") beeperData.sending = true;
      else if (data.mode === "recording") panel.preparingRecording = true;
      else if (data.mode === "help") panel.openModal("help");
      else if (data.mode === "vim-normal") { panel.vimEditing = true; keyClick(Qt.Key_Escape); }
      wait(20); keyClick(Qt.Key_F, Qt.ControlModifier);
      compare(fixture.pickerOpens, data.mode === "vim-normal" ? 1 : 0);
    }
    function test_ctrl_s_opens_the_emoji_grid_from_navigation_and_composer_data() {
      return [{tag: "navigation", compose: false}, {tag: "composer", compose: true}];
    }
    function test_ctrl_s_opens_the_emoji_grid_from_navigation_and_composer(data) {
      beeperData.draftText = "Hello world";
      panel.composer.cursorPosition = 6;
      if (data.compose) panel.compose();
      keyClick(Qt.Key_S, Qt.ControlModifier); tryCompare(panel, "emojiPickerOpen", true);
      const picker = findChild(panel, "beeperEmojiPicker");
      tryVerify(() => picker.grid.activeFocus); compare(picker.searchInput.text, "");
      compare(picker.grid.currentIndex, 0);
      keyClick(Qt.Key_L); compare(picker.grid.currentIndex, 1);
      keyClick(Qt.Key_H); compare(picker.grid.currentIndex, 0);
      keyClick(Qt.Key_J); verify(picker.grid.currentIndex > 1);
      keyClick(Qt.Key_K); compare(picker.grid.currentIndex, 0);
      keyClick(Qt.Key_H); keyClick(Qt.Key_K); compare(picker.grid.currentIndex, 0);
      const chosen = picker.matches[0].emoji;
      keyClick(Qt.Key_Return); tryCompare(panel, "emojiPickerOpen", false);
      compare(beeperData.draftText, "Hello " + chosen + "world");
      verify(panel.composer.activeFocus); compare(beeperData.currentChatID, "chat-a");
      compare(pending("send").length, 0); compare(pending("react").length, 0);
    }
    function test_emoji_slash_focuses_search_and_hjkl_remain_text_there() {
      panel.compose(); keyClick(Qt.Key_S, Qt.ControlModifier); tryCompare(panel, "emojiPickerOpen", true);
      const picker = findChild(panel, "beeperEmojiPicker");
      keyClick(Qt.Key_Slash); tryVerify(() => picker.searchInput.activeFocus);
      compare(picker.searchInput.text, "");
      for (const key of [Qt.Key_H, Qt.Key_J, Qt.Key_K, Qt.Key_L]) keyClick(key);
      compare(picker.searchInput.text, "hjkl"); compare(picker.matches.length, 0);
      keyClick(Qt.Key_Return); verify(panel.emojiPickerOpen);
      picker.searchInput.text = "coeur"; tryVerify(() => picker.matches.length > 1);
      keyClick(Qt.Key_Down); verify(picker.grid.activeFocus);
      keyClick(Qt.Key_Slash); tryVerify(() => picker.searchInput.activeFocus);
      compare(picker.searchInput.text, "coeur");
      // Enter hands the results to the keyboard instead of inserting the first one.
      keyClick(Qt.Key_Return); verify(picker.grid.activeFocus); verify(panel.emojiPickerOpen);
      compare(picker.grid.currentIndex, 0); compare(beeperData.draftText, "");
      keyClick(Qt.Key_L); compare(picker.grid.currentIndex, 1);
      const chosen = picker.matches[1].emoji;
      keyClick(Qt.Key_Space); tryCompare(panel, "emojiPickerOpen", false);
      compare(beeperData.draftText, chosen); compare(pending("send").length, 0);
    }
    function test_ctrl_s_closes_picker_without_losing_selected_draft_text() {
      beeperData.draftText = "Keep this text"; panel.compose(); panel.composer.select(5, 9);
      keyClick(Qt.Key_S, Qt.ControlModifier); tryCompare(panel, "emojiPickerOpen", true);
      keyClick(Qt.Key_Slash); keyClick(Qt.Key_S, Qt.ControlModifier);
      tryCompare(panel, "emojiPickerOpen", false); verify(panel.composer.activeFocus);
      compare(panel.composer.selectedText, "this"); compare(beeperData.draftText, "Keep this text");
    }
    function preparedVoice() {
      return {path: "/tmp/fictional-voice.ogg", srcURL: "file:///tmp/fictional-voice.ogg", type: "voice-note"};
    }
    function test_ctrl_d_records_and_finishes_without_navigating_or_sending_data() {
      return [{tag: "navigation", compose: false}, {tag: "composer", compose: true}];
    }
    function test_ctrl_d_records_and_finishes_without_navigating_or_sending(data) {
      beeperData.deferRecording = true; beeperData.draftText = "Keep my caption";
      if (data.compose) panel.compose();
      const history = findChild(panel, "beeperMessages");
      const chatY = panel.chatList.contentY, messageY = history.contentY, atLatest = history.atYEnd;
      keyClick(Qt.Key_D, Qt.ControlModifier); tryCompare(panel, "preparingRecording", true);
      compare(pending("prepareRecording").length, 1); compare(fixture.recordStarts, 0);
      beeperData.respond("prepareRecording", preparedVoice());
      tryCompare(panel, "recording", true); compare(fixture.recordStarts, 1);
      keyClick(Qt.Key_D, Qt.ControlModifier); tryCompare(panel, "recording", false);
      compare(fixture.recordStops, 1); compare(beeperData.draftAttachment.path, preparedVoice().path);
      compare(beeperData.draftText, "Keep my caption"); compare(pending("send").length, 0);
      compare(panel.chatList.contentY, chatY);
      // The recording/attachment controls resize the history viewport.
      if (atLatest) tryVerify(() => history.atYEnd);
      else compare(history.contentY, messageY);
    }
    function test_enter_finishes_voice_then_sends_on_second_press_data() {
      const cases = [];
      for (const mode of ["navigation", "composer", "vim"])
        for (const key of [Qt.Key_Return, Qt.Key_Enter]) cases.push({tag: mode + "-" + key, mode: mode, key: key});
      return cases;
    }
    function test_enter_finishes_voice_then_sends_on_second_press(data) {
      beeperData.deferRecording = true; beeperData.draftText = "Keep my caption";
      panel.vimEditing = data.mode === "vim";
      if (data.mode !== "navigation") panel.compose();
      keyClick(Qt.Key_D, Qt.ControlModifier); beeperData.respond("prepareRecording", preparedVoice());
      verify(panel.recording);
      keyClick(data.key);
      verify(!panel.recording); compare(fixture.recordStops, 1);
      compare(beeperData.draftAttachment.path, preparedVoice().path);
      compare(beeperData.draftText, "Keep my caption"); compare(pending("send").length, 0);
      verify(panel.composer.activeFocus);
      keyClick(data.key); compare(pending("send").length, 1);
      compare(pending("send")[0].params.attachment.path, preparedVoice().path);
    }
    function test_escape_cancels_voice_without_sending_or_closing_panel_data() {
      return ["navigation", "composer", "vim", "preparing", "delayed"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_escape_cancels_voice_without_sending_or_closing_panel(data) {
      beeperData.deferRecording = true; beeperData.draftText = "Keep my caption";
      beeperData.replyToMessageID = "message-0";
      panel.vimEditing = data.mode === "vim";
      if (data.mode !== "navigation") panel.compose();
      fixture.deferRecordFinish = data.mode === "delayed";
      keyClick(Qt.Key_D, Qt.ControlModifier);
      if (data.mode !== "preparing") beeperData.respond("prepareRecording", preparedVoice());
      keyClick(Qt.Key_Escape);
      verify(!panel.recording); verify(!panel.preparingRecording);
      compare(closeSpy.count, 0); compare(beeperData.draftAttachment, null);
      if (data.mode === "preparing") beeperData.respond("prepareRecording", preparedVoice());
      if (data.mode === "delayed") panel.recorder.finished(preparedVoice().path);
      compare(panel.recorder, null); compare(beeperData.draftAttachment, null);
      compare(pending("discardAttachment").length, 1);
      compare(pending("discardAttachment")[0].params.path, preparedVoice().path);
      compare(beeperData.draftText, "Keep my caption"); compare(beeperData.replyToMessageID, "message-0");
      compare(pending("send").length, 0);
    }
    function test_enter_does_not_send_caption_while_voice_is_finalizing() {
      beeperData.deferRecording = true; fixture.deferRecordFinish = true;
      beeperData.draftText = "Keep my caption"; panel.compose();
      keyClick(Qt.Key_D, Qt.ControlModifier); beeperData.respond("prepareRecording", preparedVoice());
      keyClick(Qt.Key_Return); verify(!panel.recording); verify(panel.recorder !== null);
      keyClick(Qt.Key_Return); compare(pending("send").length, 0);
      panel.recorder.finished(preparedVoice().path);
      compare(pending("send").length, 0);
      keyClick(Qt.Key_Return); compare(pending("send").length, 1);
    }
    function test_recording_shortcut_keeps_existing_attachment_and_edit_draft() {
      beeperData.deferRecording = true; beeperData.draftText = "Keep text"; panel.compose(); panel.composer.cursorPosition = 0;
      beeperData.draftAttachments = [{type: "file", fileName: "Keep.pdf"}];
      keyClick(Qt.Key_D, Qt.ControlModifier); compare(pending("prepareRecording").length, 0);
      compare(beeperData.draftAttachment.fileName, "Keep.pdf"); compare(beeperData.draftText, "Keep text");
      beeperData.draftAttachments = []; panel.editMessageID = "edit"; panel.editText = "Keep edit";
      keyClick(Qt.Key_D, Qt.ControlModifier); compare(pending("prepareRecording").length, 0);
      compare(panel.editText, "Keep edit");
    }
    function test_recording_can_be_finished_from_help_even_when_disconnected() {
      beeperData.deferRecording = true;
      keyClick(Qt.Key_D, Qt.ControlModifier); beeperData.respond("prepareRecording", preparedVoice());
      tryCompare(panel, "recording", true); panel.openModal("help"); wait(20);
      keyClick(Qt.Key_D, Qt.ControlModifier); tryCompare(panel, "recording", false);
      compare(panel.modal, "help"); compare(pending("send").length, 0);
      panel.closeModal(); beeperData.draftAttachments = [];
      keyClick(Qt.Key_D, Qt.ControlModifier); beeperData.respond("prepareRecording", preparedVoice());
      beeperData.state = "offline";
      keyClick(Qt.Key_D, Qt.ControlModifier); tryCompare(panel, "recording", false);
      compare(fixture.recordStops, 2);
    }
    function test_recording_preparation_is_cancelled_when_panel_closes_even_if_reopened() {
      beeperData.deferRecording = true;
      keyClick(Qt.Key_D, Qt.ControlModifier); verify(panel.preparingRecording);
      panel.active = false; panel.active = true;
      beeperData.respond("prepareRecording", preparedVoice()); wait(20);
      compare(fixture.recordStarts, 0); verify(!panel.preparingRecording);
      compare(pending("discardAttachment").length, 1); compare(beeperData.draftAttachment, null);
    }
    function test_ctrl_d_cancels_preparation_and_cannot_start_a_late_microphone() {
      beeperData.deferRecording = true;
      keyClick(Qt.Key_D, Qt.ControlModifier); verify(panel.preparingRecording);
      keyClick(Qt.Key_D, Qt.ControlModifier); verify(!panel.preparingRecording);
      compare(pending("prepareRecording").length, 1);
      beeperData.respond("prepareRecording", preparedVoice()); wait(20);
      compare(fixture.recordStarts, 0); compare(pending("discardAttachment").length, 1);
      compare(beeperData.draftAttachment, null); compare(pending("send").length, 0);
    }
    function test_ctrl_d_from_emoji_search_closes_picker_and_starts_recording() {
      beeperData.deferRecording = true;
      keyClick(Qt.Key_S, Qt.ControlModifier); tryCompare(panel, "emojiPickerOpen", true);
      keyClick(Qt.Key_Slash); keyClick(Qt.Key_D, Qt.ControlModifier);
      tryCompare(panel, "emojiPickerOpen", false); verify(panel.preparingRecording);
      beeperData.respond("prepareRecording", preparedVoice()); tryCompare(panel, "recording", true);
      compare(fixture.recordStarts, 1); compare(pending("send").length, 0);
    }
    function test_recording_shortcut_ignores_inactive_read_only_and_search_contexts_data() {
      return ["inactive", "unfocused", "readonly", "sending", "dictating", "search", "message-search", "help", "disconnected"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_recording_shortcut_ignores_inactive_read_only_and_search_contexts(data) {
      beeperData.deferRecording = true;
      if (data.mode === "inactive") panel.active = false;
      else if (data.mode === "unfocused") panel.windowFocused = false;
      else if (data.mode === "readonly") beeperData.replaceChats([Object.assign({}, beeperData.currentChat, {isReadOnly: true})]);
      else if (data.mode === "sending") beeperData.sending = true;
      else if (data.mode === "dictating") panel.dictating = true;
      else if (data.mode === "search") panel.openChatSearch();
      else if (data.mode === "message-search") panel.openConversationSearch();
      else if (data.mode === "help") panel.openModal("help");
      else if (data.mode === "disconnected") beeperData.state = "offline";
      wait(20); keyClick(Qt.Key_D, Qt.ControlModifier);
      compare(pending("prepareRecording").length, 0); compare(fixture.recordStarts, 0);
    }
    function test_question_mark_help_is_complete_and_keyboard_scrollable() {
      keyClick(Qt.Key_Question); tryCompare(panel, "modal", "help"); tryVerify(() => panel.modalSurface.activeFocus);
      const help = findChild(panel, "beeperKeyboardHelp"), scroll = findChild(panel, "beeperHelpScroll");
      tryVerify(() => scroll.height > 100 && scroll.height < panel.height);
      verify(scroll.contentHeight > scroll.height, "The complete shortcut list must be scrollable");
      const footer = findChild(panel, "beeperHelpFooter");
      verify(footer.visible); verify(footer.mapToItem(panel.modalSurface, 0, footer.height).y <= panel.modalSurface.height - 8);
      for (const shortcut of ["Ctrl + s", "Ctrl + d", "h / j / k / l", "Alt + j / k", "Alt + /", "Ctrl + /", "Shift + A", "1 👍", "6 🤡", "Ctrl + 0"])
        verify(help.text.includes(shortcut), "Missing shortcut: " + shortcut);
      verify(!help.text.includes("Ctrl + d / u"));
      const chat = beeperData.currentChatID, start = scroll.contentY;
      keyClick(Qt.Key_J); tryVerify(() => scroll.contentY > start);
      keyClick(Qt.Key_K); compare(scroll.contentY, start);
      keyClick(Qt.Key_PageDown); verify(scroll.contentY > start);
      keyClick(Qt.Key_End); verify(scroll.contentY >= scroll.contentHeight - scroll.height - 1);
      keyClick(Qt.Key_Home); compare(scroll.contentY, start);
      compare(beeperData.currentChatID, chat);
      keyClick(Qt.Key_Question); compare(panel.modal, "");
      panel.compose(); keyClick(Qt.Key_Question);
      compare(panel.modal, ""); compare(panel.composer.text, "?");
    }
    function selectLinkedMessage(text, links = [], attachments = []) {
      beeperData.messages = [{id: "links", chatID: "chat-a", text: text, links: links, attachments: attachments}];
      waitForHistory();
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.selectedMessage.id, "links");
    }
    function test_space_never_opens_links() {
      selectLinkedMessage("Read https://one.example/page.", [
        {url: "https://one.example/page", title: "One"}, {url: "javascript:alert(1)"}
      ]);
      keyClick(Qt.Key_Space);
      compare(fixture.openedUrls, []); compare(panel.modal, "");
      compare(panel.selectedMessage.id, "links");
      selectLinkedMessage("https://one.example/ https://two.example/");
      keyClick(Qt.Key_Space); compare(panel.modal, ""); compare(fixture.openedUrls, []);
    }
    function test_attachment_chooser_opens_only_the_chosen_file_data() {
      return [{tag: "enter", key: Qt.Key_Return}, {tag: "o", key: Qt.Key_O}];
    }
    function test_attachment_chooser_opens_only_the_chosen_file(data) {
      selectLinkedMessage("Files", [], [
        {type: "file", path: "/tmp/first.pdf", fileName: "First.pdf"},
        {type: "file", path: "/tmp/second.pdf", fileName: "Second.pdf"}
      ]);
      const row = findChild(panel, "beeperMessages").itemAtIndex(0);
      captureFileOpens(row.attachmentItem(0)); captureFileOpens(row.attachmentItem(1));
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "attachments");
      tryCompare(panel.modalSurface, "activeFocus", true);
      const list = findChild(panel, "beeperAttachmentsList");
      compare(list.count, 2); compare(list.currentIndex, 0); compare(fixture.openedUrls.length, 0);
      keyClick(Qt.Key_J); compare(list.currentIndex, 1);
      keyClick(Qt.Key_J); compare(list.currentIndex, 1);
      keyClick(Qt.Key_K); compare(list.currentIndex, 0);
      keyClick(Qt.Key_K); compare(list.currentIndex, 0);
      beeperData.messages = JSON.parse(JSON.stringify(beeperData.messages));
      keyClick(Qt.Key_J); keyClick(data.key);
      tryCompare(fixture, "openedUrls", ["file:///tmp/second.pdf"]); compare(panel.modal, "");
      compare(beeperData.currentChatID, "chat-a"); compare(panel.selectedMessage.id, "links");
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "attachments");
      keyClick(Qt.Key_Escape); compare(panel.modal, "");
      compare(fixture.openedUrls.length, 1); compare(panel.attachmentChoices.length, 0);
    }
    function test_space_ignores_images_and_o_opens_them() {
      selectLinkedMessage("https://one.example/photo", [], [{type: "image", srcURL: picture("blue")}]);
      keyClick(Qt.Key_Space);
      compare(panel.modal, ""); compare(panel.previewAttachment, null);
      keyClick(Qt.Key_O);
      tryCompare(panel, "modal", "media"); compare(fixture.openedUrls.length, 0);
      compare(panel.previewAttachment.srcURL, picture("blue"));
      compare(pending("saveAttachment").length, 0);
    }
    function captureFileOpens(media) {
      media.fileOpener = url => { fixture.openedUrls = fixture.openedUrls.concat([url]); return true; };
    }
    function test_d_saves_every_attachment_without_opening() {
      const files = [
        {type: "file", srcURL: "file:///tmp/test-document.pdf", fileName: "document.pdf", mimeType: "application/pdf"},
        {type: "file", srcURL: "mxc://preview/archive", fileName: "archive.zip", mimeType: "application/zip"},
        {type: "file", srcURL: "mxc://preview/report", fileName: "report.csv", mimeType: "text/csv"}
      ];
      selectLinkedMessage("https://one.example/", [], files);
      captureFileOpens(findChild(panel, "beeperMessages").itemAtIndex(0).attachmentItem(0));
      keyClick(Qt.Key_Space); compare(pending("saveAttachment").length, 0);
      keyClick(Qt.Key_D);
      for (const file of files) {
        tryVerify(() => pending("saveAttachment").length === 1);
        compare(pending("saveAttachment")[0].params, {url: file.srcURL, fileName: file.fileName, mimeType: file.mimeType});
        keyClick(Qt.Key_D); wait(0);
        compare(pending("saveAttachment").length, 1, "Repeated d cannot duplicate an active batch");
        beeperData.respond("saveAttachment", {path: "/home/user/Téléchargements/" + file.fileName, name: file.fileName});
      }
      tryCompare(panel, "notice", "Saved 3 attachments to Téléchargements");
      compare(Object.keys(beeperData.attachmentSaveOperations).length, 0);
      compare(pending("saveAttachment").length, 0);
      compare(fixture.openedUrls.length, 0); compare(panel.modal, ""); compare(panel.previewAttachment, null);
      verify(!beeperData.audioPlayback.active); verify(!beeperData.audioPlayback.playWhenReady);
      compare(panel.selectedMessage.id, "links");
      panel.compose(); keyClick(Qt.Key_Space);
      compare(panel.composer.text, " "); compare(pending("saveAttachment").length, 0);
    }
    function test_mixed_attachments_offer_a_choice_and_d_saves_all_from_the_chooser() {
      selectLinkedMessage("Mixed attachments", [], [
        {type: "file", srcURL: "file:///tmp/document.pdf", fileName: "document.pdf"},
        {type: "img", srcURL: picture("blue")}
      ]);
      captureFileOpens(findChild(panel, "beeperMessages").itemAtIndex(0).attachmentItem(0));
      keyClick(Qt.Key_Space); compare(panel.modal, "");
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "attachments");
      tryVerify(() => panel.modalSurface.activeFocus);
      keyClick(Qt.Key_D); tryVerify(() => pending("saveAttachment").length === 1);
      compare(pending("saveAttachment")[0].params.url, "file:///tmp/document.pdf");
      beeperData.respond("saveAttachment", {path: "/home/user/Downloads/document.pdf"});
      tryVerify(() => pending("saveAttachment").length === 1);
      compare(pending("saveAttachment")[0].params.url, picture("blue"));
      beeperData.respond("saveAttachment", {path: "/home/user/Downloads/photo.png"});
      keyClick(Qt.Key_J); keyClick(Qt.Key_Return); tryCompare(panel, "modal", "media");
      compare(panel.previewAttachment.srcURL, picture("blue"));
      compare(fixture.openedUrls.length, 0); compare(pending("saveAttachment").length, 0);
    }
    function test_attachment_batch_continues_after_failure_and_reports_partial_success() {
      selectLinkedMessage("Files", [], [
        {id: "missing", type: "file"}, {path: "/tmp/second.pdf", fileName: "second.pdf"}
      ]);
      keyClick(Qt.Key_D);
      tryVerify(() => pending("saveAttachment").length === 1);
      compare(pending("saveAttachment")[0].params.url, "missing");
      beeperData.respond("saveAttachment", null, {message: "First file unavailable"});
      tryVerify(() => pending("saveAttachment").length === 1);
      compare(pending("saveAttachment")[0].params.url, "file:///tmp/second.pdf");
      beeperData.respond("saveAttachment", {path: "/home/user/Downloads/second.pdf"});
      tryCompare(panel, "notice", "Saved 1 / 2 attachments · 1 failed");
      compare(beeperData.lastError, "First file unavailable");
      compare(Object.keys(beeperData.attachmentSaveOperations).length, 0);
      compare(fixture.openedUrls.length, 0);
    }
    function test_attachment_batch_keeps_original_files_when_switching_chat_and_closing() {
      selectLinkedMessage("Files", [], [{type: "file", srcURL: "mxc://original/one"}, {type: "file", srcURL: "mxc://original/two"}]);
      keyClick(Qt.Key_D);
      tryVerify(() => pending("saveAttachment").length === 1);
      panel.chooseChat(1); panel.active = false;
      beeperData.respond("saveAttachment", {path: "/home/user/Downloads/one.pdf"});
      tryVerify(() => pending("saveAttachment").length === 1);
      compare(pending("saveAttachment")[0].params.url, "mxc://original/two");
      beeperData.respond("saveAttachment", {path: "/home/user/Downloads/two.pdf"});
      tryVerify(() => Object.keys(beeperData.attachmentSaveOperations).length === 0);
      compare(pending("saveAttachment").length, 0); compare(fixture.openedUrls.length, 0);
      compare(beeperData.currentChatID, "chat-b");
    }
    function test_open_file_button_downloads_before_opening_and_retries_failure() {
      const media = selectAttachment({type: "file", srcURL: "mxc://preview/document", fileName: "document.pdf"});
      captureFileOpens(media);
      media.openFile(); tryCompare(media, "openWhenReady", true);
      compare(pending("download").length, 1); compare(fixture.openedUrls.length, 0);
      beeperData.respond("download", null, {message: "Offline"});
      compare(media.errorText, "Offline"); verify(!media.openWhenReady);
      media.openFile(); tryCompare(media, "openWhenReady", true);
      compare(pending("download").length, 1);
      beeperData.respond("download", {srcURL: "file:///tmp/downloaded.pdf"});
      compare(fixture.openedUrls, ["file:///tmp/downloaded.pdf"]); verify(!media.openWhenReady);
    }
    function test_pending_file_open_is_cancelled_when_panel_closes() {
      const media = selectAttachment({type: "file", srcURL: "mxc://preview/document"});
      captureFileOpens(media);
      media.openFile(); tryCompare(media, "openWhenReady", true);
      panel.active = false;
      beeperData.respond("download", {srcURL: "file:///tmp/downloaded.pdf"});
      compare(fixture.openedUrls.length, 0);
    }
    function test_space_stays_text_while_composing_or_searching_a_linked_message() {
      selectLinkedMessage("https://one.example/");
      keyClick(Qt.Key_Return); verify(panel.composer.activeFocus);
      keyClick(Qt.Key_Space); compare(panel.composer.text, " "); compare(fixture.openedUrls.length, 0);
      keyClick(Qt.Key_Escape); keyClick(Qt.Key_K, Qt.ControlModifier);
      panel.openChatSearch(); wait(0);
      keyClick(Qt.Key_Space); compare(panel.searchField.text, " "); compare(fixture.openedUrls.length, 0);
    }
    function test_changing_conversation_cancels_the_attachment_chooser() {
      selectLinkedMessage("Files", [], [{type: "file", path: "/tmp/first.pdf"}, {type: "file", path: "/tmp/second.pdf"}]);
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "attachments");
      beeperData.selectChat("chat-b");
      compare(panel.modal, ""); compare(panel.attachmentChoices.length, 0); compare(fixture.openedUrls.length, 0);
    }
    function test_o_opens_a_single_document_in_its_application() {
      const media = selectAttachment({type: "file", path: "/tmp/document.pdf"});
      captureFileOpens(media);
      keyClick(Qt.Key_O);
      tryCompare(fixture, "openedUrls", ["file:///tmp/document.pdf"]);
      compare(panel.modal, ""); compare(pending("saveAttachment").length, 0);
    }
    function test_space_does_not_activate_a_focused_file_open_button() {
      const media = selectAttachment({type: "file", path: "/tmp/document.pdf"});
      captureFileOpens(media);
      const button = findChild(media, "beeperOpenFile");
      verify(!!button); button.forceActiveFocus(); verify(button.activeFocus);
      keyClick(Qt.Key_Space); wait(0);
      compare(fixture.openedUrls.length, 0); compare(pending("saveAttachment").length, 0);
    }
    function test_space_only_controls_audio_in_a_mixed_message() {
      selectLinkedMessage("Mixed", [], [
        {type: "img", srcURL: picture("red")},
        {id: "voice", type: "audio", srcURL: "mxc://preview/voice", duration: 30},
        {type: "file", path: "/tmp/document.pdf"}
      ]);
      keyClick(Qt.Key_Space);
      verify(beeperData.audioPlayback.playWhenReady);
      compare(JSON.parse(beeperData.audioPlayback.key), ["chat-a", "links", 1]);
      compare(panel.modal, ""); compare(pending("saveAttachment").length, 0);
      keyClick(Qt.Key_Space); verify(!beeperData.audioPlayback.playWhenReady);
    }
    function test_space_controls_the_voice_chosen_with_o_when_there_are_several() {
      selectLinkedMessage("Voices", [], [
        {type: "audio", srcURL: "mxc://preview/first", duration: 30},
        {type: "audio", srcURL: "mxc://preview/second", duration: 30}
      ]);
      keyClick(Qt.Key_O); tryVerify(() => panel.modalSurface.activeFocus);
      keyClick(Qt.Key_J); keyClick(Qt.Key_Return);
      compare(panel.modal, ""); verify(beeperData.audioPlayback.playWhenReady);
      compare(JSON.parse(beeperData.audioPlayback.key), ["chat-a", "links", 1]);
      keyClick(Qt.Key_Space); verify(!beeperData.audioPlayback.playWhenReady);
      compare(pending("download").length, 1);
      compare(pending("download")[0].params.url, "mxc://preview/second");
    }
    function test_message_shortcuts_stay_text_in_inputs_data() {
      return ["composer", "chat-search", "message-search"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_message_shortcuts_stay_text_in_inputs(data) {
      selectAttachment({type: "file", path: "/tmp/document.pdf"});
      let input;
      if (data.mode === "composer") { panel.compose(); input = panel.composer; }
      else if (data.mode === "chat-search") { panel.openChatSearch(); input = panel.searchField; }
      else { panel.openConversationSearch(); input = findChild(panel, "beeperMessageSearchInput"); }
      tryVerify(() => input.activeFocus);
      for (const key of [Qt.Key_O, Qt.Key_I, Qt.Key_D, Qt.Key_Space]) keyClick(key);
      compare(input.text, "oid "); compare(panel.modal, "");
      compare(pending("saveAttachment").length, 0); compare(fixture.openedUrls.length, 0);
    }
    function prepareReply(target = "old-original") {
      const context = [];
      for (let i = 0; i < 40; ++i) context.push({id: "context-" + i, chatID: "chat-a", text: "Context " + i,
        timestamp: new Date(1700000000000 + i * 60000).toISOString()});
      beeperData.messages = context.concat([{id: "reply", chatID: "chat-a", text: "A reply", linkedMessageID: target,
        timestamp: new Date(1700000000000 + 40 * 60000).toISOString()}]);
      waitForHistory(); panel.focusNavigation();
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.selectedMessage.id, "reply");
    }
    function oldOriginal() { return {id: "old-original", chatID: "chat-a", text: "Original", timestamp: "2020-01-01T10:00:00Z"}; }
    function beginOlderReply() {
      prepareReply();
      beeperData.hasOlderMessages = true; beeperData.oldestCursor = "reply-page-0";
      keyClick(Qt.Key_I); compare(panel.replyTargetID, "old-original");
      tryVerify(() => pending("message").length === 1);
      beeperData.respond("message", oldOriginal());
      tryVerify(() => pending("messages").length === 1);
    }
    function test_i_selects_and_reveals_the_loaded_original_without_changing_the_draft() {
      beeperData.draftText = "Keep this draft";
      prepareReply("context-0");
      keyClick(Qt.Key_I); tryVerify(() => panel.selectedMessage?.id === "context-0");
      const history = findChild(panel, "beeperMessages");
      tryVerify(() => history.itemAtIndex(0)?.inVisibleViewport === true);
      compare(beeperData.draftText, "Keep this draft"); compare(panel.navigation, "messages");
      compare(pending("message").length, 0); compare(pending("messages").length, 0);
      compare(panel.replyTargetID, "");
    }
    function test_i_loads_original_context_past_twenty_pages_using_public_cursors() {
      beginOlderReply();
      for (let page = 0; page < 22; ++page) {
        tryVerify(() => pending("messages").length === 1);
        compare(pending("messages")[0].params.cursor, "reply-page-" + page);
        compare(pending("messages")[0].params.direction, "before");
        beeperData.respond("messages", {items: [], oldestCursor: "reply-page-" + (page + 1), hasMore: true});
      }
      tryVerify(() => pending("messages").length === 1);
      beeperData.respond("messages", {items: [oldOriginal()], hasMore: false});
      tryVerify(() => panel.selectedMessage?.id === "old-original");
      compare(panel.replyTargetID, ""); compare(panel.notice, ""); compare(beeperData.lastError, "");
    }
    function test_i_reports_deleted_or_inaccessible_originals() {
      prepareReply(); keyClick(Qt.Key_I);
      tryVerify(() => pending("message").length === 1);
      beeperData.respond("message", null, {code: "not_found", message: "Missing"});
      tryCompare(panel, "notice", "Original message unavailable");
      compare(panel.selectedMessage.id, "reply"); compare(panel.replyTargetID, "");
      compare(pending("messages").length, 0);
    }
    function test_i_history_failure_stops_and_can_retry() {
      beginOlderReply(); beeperData.respond("messages", null, {message: "Offline"});
      compare(panel.replyTargetID, ""); verify(panel.notice.includes("Press i to retry"));
      wait(150); compare(pending("messages").length, 0);
      keyClick(Qt.Key_I); tryVerify(() => pending("messages").length === 1);
      beeperData.respond("messages", {items: [oldOriginal()], hasMore: false});
      tryVerify(() => panel.selectedMessage?.id === "old-original");
    }
    function test_leaving_a_reply_lookup_prevents_a_late_jump_data() {
      return ["escape", "selection", "scroll", "chat", "close"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_leaving_a_reply_lookup_prevents_a_late_jump(data) {
      beginOlderReply();
      if (data.mode === "escape") keyClick(Qt.Key_Escape);
      else if (data.mode === "selection") keyClick(Qt.Key_K, Qt.ControlModifier);
      else if (data.mode === "scroll") panel.userHistoryScroll();
      else if (data.mode === "chat") panel.chooseChat(1);
      else panel.active = false;
      compare(panel.replyTargetID, "");
      beeperData.respond("messages", {items: [oldOriginal()], hasMore: false});
      wait(50);
      verify(panel.selectedMessage?.id !== "old-original"); compare(closeSpy.count, 0);
    }
    function test_number_keys_react_to_the_selected_message(data) {
      beeperData.replaceChats(beeperData.chats.map(chat => chat.id === "chat-a"
        ? Object.assign({}, chat, {network: data.network, capabilities: {reaction: 2, allowedReactions: data.emoji}}) : chat));
      compare(beeperData.networkFilter, "all");
      keyClick(Qt.Key_1); compare(pending("react").length, 0);
      keyClick(Qt.Key_K, Qt.ControlModifier);
      compare(panel.messageIndex, 7);
      const emoji = data.emoji;
      for (let i = 0; i < emoji.length; ++i) {
        keyClick(Qt.Key_1 + i);
        compare(pending("react").length, 1);
        if (i > 0) {
          compare(pending("react")[0].params.reactionKey, emoji[i - 1]);
          verify(pending("react")[0].params.remove);
          beeperData.respond("react", {});
        }
        const params = pending("react")[0].params;
        compare(params.chatID, "chat-a"); compare(params.messageID, "message-7");
        compare(params.reactionKey, emoji[i]); verify(!params.remove);
        beeperData.respond("react", {});
        compare(beeperData.messages[7].reactions[0].reactionKey, emoji[i]);
        compare(pending("message")[0].params.messageID, "message-7");
        beeperData.respond("message", beeperData.messages[7]);
      }
      compare(panel.modal, "");
      keyClick(Qt.Key_7); compare(pending("react").length, 0);
      panel.openModal("help"); wait(0);
      const help = findChild(panel, "beeperKeyboardHelp");
      for (let i = 0; i < emoji.length; ++i) verify(help.text.includes((i + 1) + " " + emoji[i]));
    }
    function test_one_toggles_thumbs_up_without_removing_other_peoples_reactions() {
      beeperData.messages = beeperData.messages.map((message, index) => index === 7
        ? Object.assign({}, message, {reactions: [{id: "theirs", participantID: "contact", reactionKey: "👍"}]}) : message);
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_1);
      compare(pending("react")[0].params.reactionKey, "👍"); verify(!pending("react")[0].params.remove);
      beeperData.respond("react", {}); beeperData.respond("message", beeperData.messages[7]);
      compare(beeperData.messages[7].reactions.length, 2);
      keyClick(Qt.Key_1); verify(pending("react")[0].params.remove);
      beeperData.respond("react", {});
      compare(beeperData.messages[7].reactions.length, 1); compare(beeperData.messages[7].reactions[0].id, "theirs");
    }
    function test_telegram_thumbs_up_uses_the_allowed_unicode_variant() {
      beeperData.replaceChats([Object.assign({}, beeperData.currentChat,
        {network: "Telegram", capabilities: {reaction: 2, allowedReactions: ["👍\uFE0F", "❤️", "🔥"]}})]);
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_1);
      compare(pending("react")[0].params.reactionKey, "👍\uFE0F");
      verify(!pending("react")[0].params.remove); compare(beeperData.lastError, "");
      beeperData.respond("react", {});
      beeperData.respond("message", Object.assign({}, beeperData.messages[7],
        {reactions: [{participantID: "self", reactionKey: "👍"}]}));
      keyClick(Qt.Key_1);
      compare(pending("react")[0].params.reactionKey, "👍");
      verify(pending("react")[0].params.remove, "The same emoji toggles off even with a different presentation selector");
    }
    function test_reaction_variants_do_not_bypass_allowed_skin_tones_or_sequences() {
      beeperData.replaceChats([Object.assign({}, beeperData.currentChat,
        {capabilities: {reaction: 2, allowedReactions: ["👍🏽", "❤️‍🔥"]}})]);
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_1);
      compare(pending("react").length, 0); verify(!!beeperData.lastError);
    }
    function test_ctrl_navigation_preserves_draft_and_escape_returns_to_chats() {
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 7);
      keyClick(Qt.Key_Return); verify(panel.composer.activeFocus);
      for (let key = Qt.Key_1; key <= Qt.Key_6; ++key) keyClick(key);
      compare(panel.composer.text, "123456"); compare(pending("react").length, 0);
      keyClick(Qt.Key_K, Qt.ControlModifier);
      compare(panel.messageIndex, 7); verify(!panel.composer.activeFocus);
      keyClick(Qt.Key_K, Qt.ControlModifier);
      compare(panel.messageIndex, 6); verify(!panel.composer.activeFocus);
      compare(beeperData.draftText, "123456");
      keyClick(Qt.Key_Escape); compare(panel.navigation, "chats");
      compare(panel.messageIndex, -1); verify(!findChild(panel, "beeperMessages").itemAtIndex(6).selected);
      keyClick(Qt.Key_J, Qt.ControlModifier);
      compare(panel.messageIndex, 7); compare(beeperData.currentChatID, "chat-a");
      keyClick(Qt.Key_Escape); keyClick(Qt.Key_J);
      compare(beeperData.currentChatID, "chat-b"); compare(panel.messageIndex, -1);
      keyClick(Qt.Key_K); compare(beeperData.currentChatID, "chat-a");
      compare(beeperData.localDrafts["chat-a"].text, "123456");
    }
    function test_reaction_changes_preserve_other_participants_data() {
      return [{tag: "account_identity", participants: false}, {tag: "chat_identity", participants: true}];
    }
    function test_reaction_changes_preserve_other_participants(data) {
      if (data.participants) {
        beeperData.accounts = [];
        beeperData.replaceChats([Object.assign({}, beeperData.currentChat,
          {participants: {items: [{id: "self", isSelf: true}, {id: "contact", isSelf: false}]}})]);
      }
      beeperData.messages = beeperData.messages.map((message, index) => index === 7
        ? Object.assign({}, message, {reactions: [{id: "mine", participantID: "self", reactionKey: "😂"},
          {id: "theirs", participantID: "contact", reactionKey: "🔥"}]}) : message);
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_3);
      compare(pending("react")[0].params.reactionKey, "😂"); verify(pending("react")[0].params.remove);
      beeperData.respond("react", {});
      compare(pending("react")[0].params.reactionKey, "💜"); verify(!pending("react")[0].params.remove);
      beeperData.respond("react", {});
      const updated = beeperData.messages[7];
      compare(updated.reactions.length, 2);
      compare(updated.reactions.find(reaction => reaction.participantID === "contact").id, "theirs");
      compare(updated.reactions.find(reaction => reaction.participantID === "self").reactionKey, "💜");
      beeperData.respond("message", updated);
      keyClick(Qt.Key_3);
      compare(pending("react")[0].params.reactionKey, "💜"); verify(pending("react")[0].params.remove);
      beeperData.respond("react", {});
      compare(beeperData.messages[7].reactions.length, 1);
      compare(beeperData.messages[7].reactions[0].id, "theirs");
      compare(pending("react").length, 0);
    }
    function test_fast_reaction_changes_are_serialized_and_last_choice_wins() {
      keyClick(Qt.Key_K, Qt.ControlModifier);
      keyClick(Qt.Key_2); keyClick(Qt.Key_3); keyClick(Qt.Key_4);
      compare(pending("react").length, 1); compare(pending("react")[0].params.reactionKey, "😂");
      beeperData.respond("react", {});
      compare(pending("react").length, 1); verify(pending("react")[0].params.remove);
      compare(pending("react")[0].params.reactionKey, "😂");
      beeperData.respond("react", {});
      compare(pending("react").length, 1); verify(!pending("react")[0].params.remove);
      compare(pending("react")[0].params.reactionKey, "🔥");
      beeperData.respond("react", {});
      compare(pending("react").length, 0);
      compare(beeperData.messages[7].reactions.length, 1);
      compare(beeperData.messages[7].reactions[0].reactionKey, "🔥");
    }
    function test_reaction_refresh_removes_a_message_hidden_in_the_meantime() {
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_2);
      beeperData.respond("react", {});
      beeperData.respond("message", Object.assign({}, beeperData.messages[7], {isHidden: true}));
      compare(beeperData.messages.length, 7);
      compare(panel.messageIndex, -1);
    }
    function test_stale_reaction_refresh_cannot_restore_previous_choice() {
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_2);
      beeperData.respond("react", {});
      const stale = beeperData.messages[7];
      compare(pending("message").length, 1);
      keyClick(Qt.Key_3); beeperData.respond("react", {}); beeperData.respond("react", {});
      compare(beeperData.messages[7].reactions[0].reactionKey, "💜");
      beeperData.respond("message", stale);
      compare(beeperData.messages[7].reactions[0].reactionKey, "💜");
      compare(pending("message").length, 1);
      // The API acknowledges a queued write before all reads reflect it.
      beeperData.respond("message", stale);
      compare(beeperData.messages[7].reactions[0].reactionKey, "💜");
      compare(Object.keys(beeperData.reactionOperations).length, 0);
    }
    function test_reaction_failure_stops_replacement_and_restricted_emoji_keeps_previous() {
      beeperData.messages = beeperData.messages.map((message, index) => index === 7
        ? Object.assign({}, message, {reactions: [{participantID: "self", reactionKey: "💜"}]}) : message);
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_1);
      verify(pending("react")[0].params.remove);
      beeperData.respond("react", null, {message: "Rejected"});
      compare(pending("react").length, 0); compare(pending("message").length, 0);
      compare(beeperData.messages[7].reactions[0].reactionKey, "💜");
      beeperData.replaceChats([Object.assign({}, beeperData.currentChat, {capabilities: {reaction: 2, allowedReactions: ["💜"]}})]);
      keyClick(Qt.Key_1); compare(pending("react").length, 0);
      verify(!!beeperData.lastError); compare(beeperData.messages[7].reactions[0].reactionKey, "💜");
    }
    function test_reaction_refresh_targets_older_selected_message() {
      keyClick(Qt.Key_K, Qt.ControlModifier); panel.moveMessageSelection(-7);
      compare(panel.messageIndex, 0); keyClick(Qt.Key_5);
      compare(pending("react")[0].params.messageID, "message-0");
      beeperData.respond("react", {});
      compare(pending("message")[0].params.messageID, "message-0");
      compare(pending("messages").length, 0);
      beeperData.respond("message", beeperData.messages[0]);
      compare(panel.messageIndex, 0);
      compare(beeperData.messages[0].reactions[0].reactionKey, "💯");
      verify(!beeperData.messages[7].reactions?.length);
    }
    function test_selection_restarts_at_latest_after_leaving_history_data() {
      return ["sidebar", "compose", "mouse", "window", "panel"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_selection_restarts_at_latest_after_leaving_history(data) {
      keyClick(Qt.Key_K, Qt.ControlModifier); panel.moveMessageSelection(-3);
      compare(panel.messageIndex, 4);
      if (data.mode === "sidebar") keyClick(Qt.Key_Escape);
      else if (data.mode === "compose") keyClick(Qt.Key_Return);
      else if (data.mode === "mouse") mouseClick(panel.composer, 20, 20);
      else if (data.mode === "window") { panel.windowFocused = false; panel.windowFocused = true; }
      else { panel.active = false; panel.active = true; wait(20); }
      compare(panel.selectedMessage, null);
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 7);
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 6);
    }
    function test_reply_then_reenter_history_selects_newest_message() {
      keyClick(Qt.Key_K, Qt.ControlModifier); panel.moveMessageSelection(-3);
      keyClick(Qt.Key_R); compare(beeperData.replyToMessageID, "message-4");
      compare(panel.selectedMessage, null);
      beeperData.draftText = "My reply"; keyClick(Qt.Key_Return);
      compare(pending("send")[0].params.replyToMessageID, "message-4");
      beeperData.respond("send", {chatID: "chat-a", pendingMessageID: "sent"});
      beeperData.respond("messages", {items: beeperData.messages.concat([
        {id: "sent", chatID: "chat-a", text: "My reply", isSender: true, timestamp: "2026-09-26T10:00:00Z"}
      ]), hasMore: false});
      waitForHistory();
      compare(panel.selectedMessage, null);
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.selectedMessage.id, "sent");
    }
    function test_refresh_cannot_restore_selection_after_returning_to_sidebar() {
      keyClick(Qt.Key_K, Qt.ControlModifier); panel.moveMessageSelection(-3);
      beeperData.messagesUpdating();
      panel.focusNavigation();
      beeperData.messagesLoaded(false);
      compare(panel.selectedMessage, null);
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 7);
    }
    function test_escape_cancels_reply_or_edit_before_leaving_composer_data() {
      return [{tag: "reply", edit: false}, {tag: "edit", edit: true}];
    }
    function test_escape_cancels_reply_or_edit_before_leaving_composer(data) {
      beeperData.messages = [{id: "original", chatID: "chat-a", isSender: true, text: "Message original"}];
      waitForHistory();
      beeperData.draftText = "Brouillon conservé";
      beeperData.draftAttachments = [{type: "file", fileName: "notes.txt"}];
      keyClick(Qt.Key_K, Qt.ControlModifier);
      keyClick(data.edit ? Qt.Key_E : Qt.Key_R);
      if (data.edit) {
        compare(panel.editMessageID, "original"); compare(panel.composer.text, "Message original");
      } else compare(beeperData.replyToMessageID, "original");
      verify(panel.composer.activeFocus);

      keyClick(Qt.Key_Escape);
      compare(beeperData.replyToMessageID, ""); compare(panel.editMessageID, "");
      verify(!findChild(findChild(panel, "beeperComposerSurface"), "beeperQuote").visible);
      verify(panel.composer.activeFocus); compare(panel.navigation, "compose");
      compare(panel.composer.text, "Brouillon conservé");
      compare(beeperData.draftText, "Brouillon conservé");
      compare(beeperData.draftAttachment.fileName, "notes.txt");
      compare(panel.selectedMessage, null); compare(closeSpy.count, 0);

      keyClick(Qt.Key_Escape);
      compare(beeperData.draftAttachment, null);
      verify(panel.composer.activeFocus); compare(panel.navigation, "compose");
      compare(panel.composer.text, "Brouillon conservé"); compare(closeSpy.count, 0);

      keyClick(Qt.Key_Escape);
      compare(panel.navigation, "chats"); verify(!panel.composer.activeFocus);
      compare(closeSpy.count, 0);
      keyClick(Qt.Key_Escape); compare(closeSpy.count, 1);
    }
    function test_escape_removes_attachment_before_leaving_composer_data() {
      return [{tag: "with_text", text: "Brouillon conservé"}, {tag: "attachment_only", text: ""}];
    }
    function test_escape_removes_attachment_before_leaving_composer(data) {
      beeperData.draftText = data.text;
      beeperData.draftAttachments = [{type: "file", fileName: "notes.txt", path: "/fixture/attachments/notes.txt"}];
      keyClick(Qt.Key_Return);
      const surface = findChild(panel, "beeperComposerSurface");
      verify(panel.composer.activeFocus); verify(surface.sendMode);

      keyClick(Qt.Key_Escape);
      compare(beeperData.draftAttachment, null);
      compare(beeperData.localDrafts["chat-a"].attachments, []);
      compare(beeperData.localDrafts["chat-a"].text, data.text);
      compare(beeperData.draftText, data.text); compare(panel.composer.text, data.text);
      verify(panel.composer.activeFocus); compare(panel.navigation, "compose");
      compare(surface.sendMode, !!data.text); compare(closeSpy.count, 0);
      compare(pending("send").length, 0);

      keyClick(Qt.Key_Escape);
      compare(panel.navigation, "chats"); verify(!panel.composer.activeFocus);
      compare(closeSpy.count, 0);
      keyClick(Qt.Key_J); compare(beeperData.currentChatID, "chat-b");
    }
    function test_reactions_respect_chat_capabilities_and_read_only_state() {
      keyClick(Qt.Key_K, Qt.ControlModifier);
      for (const capability of [false, 0, -1]) {
        beeperData.replaceChats([{id: "chat-a", capabilities: {reaction: capability}}]);
        keyClick(Qt.Key_2); compare(pending("react").length, 0);
      }
      beeperData.replaceChats([{id: "chat-a", capabilities: {reaction: 2}, isReadOnly: true}]);
      keyClick(Qt.Key_3); compare(pending("react").length, 0);
      keyClick(Qt.Key_Return); verify(!panel.composer.activeFocus);
      beeperData.replaceChats([{id: "chat-a", capabilities: {reaction: 2}}]);
      beeperData.state = "offline";
      panel.reactToSelectedMessage("🔥"); compare(pending("react").length, 0);
    }
    function test_reaction_completion_cannot_reload_another_conversation() {
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_6);
      compare(pending("react")[0].params.reactionKey, "🤡");
      compare(pending("react")[0].params.messageID, "message-7");
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 6);
      compare(pending("react")[0].params.messageID, "message-7");
      panel.chooseChat(1); compare(beeperData.currentChatID, "chat-b");
      compare(pending("messages").length, 1);
      beeperData.respond("react", {});
      compare(pending("messages").length, 1);
      verify(!beeperData.trailingMessagesRefresh);
      compare(pending("messages")[0].params.chatID, "chat-b");
    }
    function test_shortcuts_do_not_escape_search_dialog_or_inactive_window() {
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 7);
      panel.openChatSearch(); wait(0);
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 7);
      keyClick(Qt.Key_1); keyClick(Qt.Key_6); compare(panel.searchField.text, "16"); compare(pending("react").length, 0);
      keyClick(Qt.Key_Escape);
      panel.openModal("help"); wait(0);
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_2);
      compare(panel.messageIndex, 7); compare(pending("react").length, 0);
      keyClick(Qt.Key_Escape); panel.windowFocused = false;
      keyClick(Qt.Key_K, Qt.ControlModifier); keyClick(Qt.Key_3);
      compare(panel.messageIndex, -1); compare(pending("react").length, 0);
    }
    function test_opening_another_chat_clears_the_previous_message_selection() {
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 7);
      panel.openChat("chat-b", "");
      compare(panel.messageIndex, -1);
      beeperData.respond("messages", {items: [{id: "message-7", chatID: "chat-b", text: "A different chat"}], hasMore: false});
      tryCompare(panel, "restoringView", false);
      keyClick(Qt.Key_1); compare(pending("react").length, 0);
    }
    function test_open_selected_video_and_preserve_selection_on_close() {
      const media = selectAttachment({type: "video", srcURL: "file://" + Quickshell.shellDir + "/fixtures/fullscreen-video.mp4", duration: 20});
      const inlinePlayer = findChild(media, "beeperMediaPlayer"); verify(inlinePlayer !== null);
      inlinePlayer.play(); tryCompare(inlinePlayer, "playbackState", MediaPlayer.PlayingState);
      keyClick(Qt.Key_Space); compare(panel.modal, "");
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "media");
      compare(pending("saveAttachment").length, 0);
      verify(panel.photoPreviewOpen); verify(panel.videoPreviewOpen);
      const viewer = findChild(panel, "beeperPhotoViewer");
      tryCompare(viewer, "activeFocus", true);
      tryVerify(() => inlinePlayer.playbackState !== MediaPlayer.PlayingState);
      const fullscreenPlayer = findChild(viewer, "beeperMediaPlayer"); verify(fullscreenPlayer !== null);
      tryCompare(fullscreenPlayer, "playbackState", MediaPlayer.PlayingState, 3000);
      keyClick(Qt.Key_Space); tryCompare(fullscreenPlayer, "playbackState", MediaPlayer.PausedState);
      compare(panel.modal, "media"); compare(panel.messageIndex, 0);
      findChild(viewer, "beeperMediaPlay").forceActiveFocus();
      keyClick(Qt.Key_D);
      compare(pending("saveAttachment").length, 1);
      compare(pending("saveAttachment")[0].params.url, "file://" + Quickshell.shellDir + "/fixtures/fullscreen-video.mp4");
      compare(fullscreenPlayer.playbackState, MediaPlayer.PausedState);
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "");
      compare(panel.selectedMessage.id, "media-message"); compare(closeSpy.count, 0);
      verify(inlinePlayer.playbackState !== MediaPlayer.PlayingState);
    }
    function test_space_toggles_selected_audio_and_stays_text_in_composer() {
      const media = selectAttachment({type: "audio", srcURL: silentAudio(), duration: 2});
      const player = findChild(media, "beeperMediaPlayer"); verify(player !== null);
      player.audioOutput.muted = true;
      keyClick(Qt.Key_Space); tryCompare(player, "playbackState", MediaPlayer.PlayingState);
      keyClick(Qt.Key_Space); tryCompare(player, "playbackState", MediaPlayer.PausedState);
      compare(panel.modal, ""); compare(pending("saveAttachment").length, 0);
      keyClick(Qt.Key_Return); verify(panel.composer.activeFocus);
      keyClick(Qt.Key_Space); compare(panel.composer.text, " ");
      compare(player.playbackState, MediaPlayer.PausedState); compare(pending("saveAttachment").length, 0);
    }
    function startVoice(seconds = 2) {
      // The local 30-second silent FLAC has a seekable duration, unlike a data URL.
      // Generated with FFmpeg anullsrc=r=8000:cl=mono, -t 30 -c:a flac.
      const source = seconds === 30 ? Qt.resolvedUrl("fixtures/silent-audio.flac").toString() : silentAudio();
      const media = selectAttachment({id: "voice-asset", type: "audio", srcURL: source, duration: seconds});
      const player = beeperData.audioPlayback.player;
      player.audioOutput.muted = true;
      keyClick(Qt.Key_Space); tryCompare(player, "playbackState", MediaPlayer.PlayingState);
      return media;
    }
    function test_h_l_seek_the_playing_voice_without_requiring_its_selection_data() {
      return ["navigation", "play", "rate", "slider", "offscreen", "another-chat"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_h_l_seek_the_playing_voice_without_requiring_its_selection(data) {
      const media = startVoice(30), player = beeperData.audioPlayback.player;
      tryVerify(() => player.seekable && player.duration === 30000);
      if (data.mode === "play") findChild(media, "beeperMediaPlay").forceActiveFocus();
      else if (data.mode === "rate") findChild(media, "beeperMediaRate").forceActiveFocus();
      else if (data.mode === "slider") findChild(media, "beeperMediaSeek").forceActiveFocus();
      else if (data.mode === "offscreen") findChild(panel, "beeperMessages").itemAtIndex(0).renderMedia = false;
      else if (data.mode === "another-chat") {
        panel.chooseChat(1); beeperData.respond("messages", {items: [], hasMore: false});
        waitForHistory(); panel.focusNavigation();
      }
      const selected = panel.selectedMessage?.id || "", navigation = panel.navigation;
      player.setPosition(10000);
      tryVerify(() => Math.abs(player.position - 10000) < 500);
      keyClick(Qt.Key_H);
      tryVerify(() => Math.abs(player.position - 5000) < 500, 1000);
      keyClick(Qt.Key_L);
      tryVerify(() => Math.abs(player.position - 10000) < 500, 1000);
      compare(player.playbackState, MediaPlayer.PlayingState);
      compare(panel.selectedMessage?.id || "", selected);
      compare(panel.navigation, navigation);
    }
    function test_playing_voice_does_not_steal_h_l_from_inputs_or_modals_data() {
      return ["composer", "chat-search", "message-search", "help"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_playing_voice_does_not_steal_h_l_from_inputs_or_modals(data) {
      startVoice(30); const player = beeperData.audioPlayback.player;
      if (data.mode === "composer") {
        keyClick(Qt.Key_L, Qt.ControlModifier); verify(panel.composer.activeFocus);
      } else if (data.mode === "chat-search") panel.openChatSearch();
      else if (data.mode === "message-search") panel.openConversationSearch();
      else panel.openModal("help");
      wait(20);
      player.setPosition(10000);
      tryVerify(() => Math.abs(player.position - 10000) < 500);
      keyClick(Qt.Key_H);
      verify(Math.abs(player.position - 10000) < 500);
      keyClick(Qt.Key_L);
      verify(Math.abs(player.position - 10000) < 500);
      compare(player.playbackState, MediaPlayer.PlayingState);
      if (data.mode === "composer") compare(beeperData.draftText, "hl");
      else if (data.mode === "chat-search") compare(panel.searchField.text, "hl");
      else if (data.mode === "message-search") compare(window.activeFocusItem.text, "hl");
      else compare(panel.modal, "help");
    }
    function test_voice_seek_clamps_to_the_recording_and_paused_navigation_does_not_seek() {
      startVoice(30); const audio = beeperData.audioPlayback, player = audio.player;
      tryVerify(() => player.seekable && player.duration === 30000);
      player.setPosition(1000); keyClick(Qt.Key_H);
      tryVerify(() => player.position >= 0 && player.position < 500);
      audio.pause(); player.setPosition(10000);
      keyClick(Qt.Key_L); compare(player.position, 10000);
      keyClick(Qt.Key_H); compare(player.position, 10000); compare(panel.navigation, "chats");
      audio.seek(50000); compare(player.position, 30000);
      audio.seek(-50000); compare(player.position, 0);
      compare(player.playbackState, MediaPlayer.PausedState);
    }
    function test_voice_survives_reaction_updates_scrolling_typing_and_chat_changes() {
      const media = startVoice(), player = beeperData.audioPlayback.player;
      const key = beeperData.audioPlayback.key, source = player.source;
      keyClick(Qt.Key_1); beeperData.respond("react", {});
      beeperData.respond("message", beeperData.messages[0]);
      compare(player.playbackState, MediaPlayer.PlayingState);
      const row = findChild(panel, "beeperMessages").itemAtIndex(0);
      row.renderMedia = false; wait(10);
      compare(player.playbackState, MediaPlayer.PlayingState, "Offscreen delegate unloading must not pause");
      panel.compose(); keyClick(Qt.Key_A); keyClick(Qt.Key_Return);
      verify(pending("send").length > 0); compare(player.playbackState, MediaPlayer.PlayingState);
      panel.chooseChat(1);
      beeperData.respond("messages", {items: [], hasMore: false});
      panel.active = false; panel.visible = false; wait(20);
      compare(beeperData.audioPlayback.key, key); compare(player.source, source);
      compare(player.playbackState, MediaPlayer.PlayingState, "Changing or hiding the conversation must not stop a voice note");
    }
    function test_voice_controls_reattach_after_delegate_recreation() {
      startVoice();
      const player = beeperData.audioPlayback.player, saved = beeperData.messages[0];
      player.playbackRate = 1.5;
      beeperData.messages = []; wait(0);
      compare(player.playbackState, MediaPlayer.PlayingState);
      beeperData.messages = [JSON.parse(JSON.stringify(saved))]; wait(20);
      waitForHistory();
      keyClick(Qt.Key_K, Qt.ControlModifier);
      const media = findChild(findChild(panel, "beeperMessages").itemAtIndex(0), "beeperMedia");
      verify(media.currentAudio); compare(findChild(media, "beeperMediaRate").text, "1.5×");
      keyClick(Qt.Key_Space); tryCompare(player, "playbackState", MediaPlayer.PausedState);
    }
    function test_voice_escape_pauses_from_every_chat_surface_data() {
      return ["navigation", "composer", "help", "photo", "emoji", "search"].map(mode => ({tag: mode, mode: mode}));
    }
    function test_voice_escape_pauses_from_every_chat_surface(data) {
      startVoice(); const player = beeperData.audioPlayback.player;
      if (data.mode === "composer") panel.compose();
      else if (data.mode === "help") panel.openModal("help");
      else if (data.mode === "photo") {
        panel.previewAttachment = {type: "img", srcURL: "data:image/svg+xml," + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="5" height="5"/>')};
        panel.openModal("media");
      } else if (data.mode === "emoji") findChild(panel, "beeperComposerSurface").toggleEmojiPicker();
      else if (data.mode === "search") panel.openChatSearch();
      wait(20); compare(player.playbackState, MediaPlayer.PlayingState);
      keyClick(Qt.Key_Escape); tryCompare(player, "playbackState", MediaPlayer.PausedState);
      verify(!beeperData.audioPlayback.playWhenReady);
    }
    function test_playing_another_voice_pauses_the_previous_and_preserves_its_position_data() {
      return [{tag: "keyboard", click: false}, {tag: "button", click: true}];
    }
    function test_playing_another_voice_pauses_the_previous_and_preserves_its_position(data) {
      const first = startVoice(30), audio = beeperData.audioPlayback, player = audio.player, firstKey = audio.key;
      tryVerify(() => player.seekable && player.duration === 30000);
      player.setPosition(10000);
      beeperData.messages = beeperData.messages.concat([{
        id: "second-voice", chatID: "chat-a", senderName: "Contact",
        attachments: [{type: "audio", srcURL: "mxc://preview/second", duration: 2}]
      }]);
      waitForHistory();
      keyClick(Qt.Key_J, Qt.ControlModifier); compare(panel.selectedMessage.id, "second-voice");
      compare(audio.key, firstKey, "Selection alone must not interrupt playback");
      compare(player.playbackState, MediaPlayer.PlayingState);
      const second = findChild(findChild(panel, "beeperMessages").itemAtIndex(1), "beeperMedia");
      if (data.click) mouseClick(findChild(second, "beeperMediaPlay"));
      else keyClick(Qt.Key_Space);
      compare(JSON.parse(audio.key), ["chat-a", "second-voice", 0]);
      verify(player.playbackState !== MediaPlayer.PlayingState, "Pause immediately while the next vocal downloads");
      verify(!first.currentAudio); verify(second.currentAudio);
      verify(audio.pausedPositions[firstKey] >= 10000);
      compare(findChild(first, "beeperMediaPlayer").position, audio.pausedPositions[firstKey]);
      beeperData.respond("download", {srcURL: silentAudio()});
      tryCompare(player, "playbackState", MediaPlayer.PlayingState);
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.messageIndex, 0);
      keyClick(Qt.Key_Space);
      compare(audio.key, firstKey);
      tryCompare(player, "playbackState", MediaPlayer.PlayingState);
      tryVerify(() => player.position >= 10000 && player.position < 13000);
      keyClick(Qt.Key_Space); tryCompare(player, "playbackState", MediaPlayer.PausedState);
    }
    function test_switching_voice_ignores_the_previous_download_data() {
      return [{tag: "old-download-first", oldFirst: true}, {tag: "old-download-last", oldFirst: false}];
    }
    function test_switching_voice_ignores_the_previous_download(data) {
      selectAttachment({type: "audio", srcURL: "mxc://preview/first", duration: 2});
      const audio = beeperData.audioPlayback, player = audio.player;
      player.audioOutput.muted = true;
      keyClick(Qt.Key_Space);
      audio.play("second-voice", {type: "audio", srcURL: "mxc://preview/second", duration: 30});
      const requests = pending("download"); compare(requests.length, 2);
      const source = Qt.resolvedUrl("fixtures/silent-audio.flac").toString();
      if (data.oldFirst) {
        requests[0].callback({srcURL: silentAudio()}, null);
        compare(audio.sourceUrl, ""); verify(audio.downloading);
      }
      requests[1].callback({srcURL: source}, null);
      tryCompare(player, "playbackState", MediaPlayer.PlayingState);
      if (!data.oldFirst) requests[0].callback({srcURL: silentAudio()}, null);
      compare(audio.key, "second-voice"); compare(audio.sourceUrl, source);
      compare(player.source.toString(), source);
    }
    function test_pending_voice_survives_chat_changes_and_escape_prevents_late_playback_data() {
      return [{tag: "continue", cancel: false}, {tag: "escape", cancel: true}];
    }
    function test_pending_voice_survives_chat_changes_and_escape_prevents_late_playback(data) {
      selectAttachment({type: "audio", srcURL: "mxc://preview/voice", duration: 2});
      keyClick(Qt.Key_Space); tryCompare(beeperData.audioPlayback, "playWhenReady", true);
      const player = beeperData.audioPlayback.player; player.audioOutput.muted = true;
      panel.chooseChat(1); panel.compose(); wait(10);
      if (data.cancel) keyClick(Qt.Key_Escape);
      beeperData.respond("download", {srcURL: silentAudio()}); wait(20);
      if (data.cancel) { verify(!beeperData.audioPlayback.playWhenReady); verify(player.playbackState !== MediaPlayer.PlayingState); }
      else tryCompare(player, "playbackState", MediaPlayer.PlayingState);
    }
    function test_o_opens_and_closes_photo_while_space_keeps_it_open() {
      const photo = {type: "img", srcURL: "data:image/svg+xml," + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="640" height="480"><rect width="640" height="480" fill="blue"/></svg>')};
      selectAttachment(photo);
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "media");
      compare(pending("saveAttachment").length, 0);
      compare(panel.previewAttachment.srcURL, photo.srcURL);
      const photoView = findChild(panel.modalSurface, "beeperFullscreenPhoto");
      verify(photoView.expanded);
      compare(photoView.width, panel.width); compare(photoView.height, panel.height);
      verify(!findChild(panel, "beeperModalSurface").visible);
      const image = findChild(photoView, "beeperMediaImage");
      tryCompare(image, "status", Image.Ready);
      fuzzyCompare(image.paintedHeight, panel.height, 0.5);
      keyClick(Qt.Key_Space); wait(20); compare(panel.modal, "media");
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "");
      compare(panel.selectedMessage.id, "media-message");
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "media");
      keyClick(Qt.Key_Escape); tryCompare(panel, "modal", "");
      compare(panel.selectedMessage.id, "media-message");
      keyClick(Qt.Key_Return); keyClick(Qt.Key_Space);
      compare(panel.composer.text, " "); compare(panel.modal, "");
    }
    function picture(color) {
      return "data:image/svg+xml," + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="64" height="48"><rect width="64" height="48" fill="' + color + '"/></svg>');
    }
    function gallery() {
      const message = (id, index, extra) => Object.assign({id: id, chatID: "chat-a", senderName: "Contact",
        timestamp: new Date(1700000000000 + index * 60000).toISOString()}, extra);
      return [
        message("photo-a", 0, {attachments: [{id: "a", type: "img", srcURL: picture("red")}]}),
        message("text", 1, {text: "No attachment"}),
        message("video", 2, {attachments: [{id: "v", type: "video", srcURL: "mxc://preview/video"}]}),
        message("album", 3, {attachments: [{id: "b", type: "img", srcURL: picture("green")},
          {id: "c", type: "img", isGif: true, srcURL: "mxc://preview/gif"}]}),
        message("photo-d", 4, {attachments: [{id: "d", type: "img", fileName: "Plage.jpg", mimeType: "image/jpeg", srcURL: picture("yellow")}]})
      ];
    }
    function openFromMessage(index) {
      waitForHistory();
      panel.messageIndex = index; wait(20);
      keyClick(Qt.Key_O);
      if (panel.modal === "attachments") { tryVerify(() => panel.modalSurface.activeFocus); keyClick(Qt.Key_Return); }
      tryCompare(panel, "modal", "media");
    }
    function test_photo_viewer_h_l_walk_photos_and_gifs_but_not_videos() {
      beeperData.messages = gallery();
      openFromMessage(3);
      compare(panel.previewAttachment.id, "b");
      keyClick(Qt.Key_L); compare(panel.previewAttachment.id, "c"); compare(panel.selectedMessage.id, "album");
      keyClick(Qt.Key_L); compare(panel.previewAttachment.id, "d"); compare(panel.selectedMessage.id, "photo-d");
      keyClick(Qt.Key_L); compare(panel.previewAttachment.id, "d", "The newest photo stays shown");
      for (const id of ["c", "b", "a"]) { keyClick(Qt.Key_H); compare(panel.previewAttachment.id, id); }
      compare(panel.selectedMessage.id, "photo-a", "The video and the text message are skipped");
      keyClick(Qt.Key_H); compare(panel.previewAttachment.id, "a");
      compare(pending("messages").length, 0, "No older page exists");
      compare(panel.modal, "media");
      keyClick(Qt.Key_Escape); tryCompare(panel, "modal", "");
      compare(panel.selectedMessage.id, "photo-a", "Closing returns to the photo shown last");
    }
    function test_photo_viewer_h_loads_older_pages_at_the_oldest_photo() {
      const messages = gallery();
      beeperData.messages = messages.slice(3);
      beeperData.oldestCursor = "older"; beeperData.hasOlderMessages = true;
      openFromMessage(0);
      compare(panel.previewAttachment.id, "b");
      keyClick(Qt.Key_H);
      compare(pending("messages").length, 1);
      compare(pending("messages")[0].params.cursor, "older");
      compare(panel.previewAttachment.id, "b", "The photo stays until the older page arrives");
      beeperData.respond("messages", {items: messages.slice(0, 3), hasMore: false});
      tryVerify(() => panel.previewAttachment.id === "a");
      compare(panel.selectedMessage.id, "photo-a");
      keyClick(Qt.Key_Escape); tryCompare(panel, "modal", "");
    }
    function test_d_saves_the_viewed_media_without_closing() {
      beeperData.messages = gallery();
      openFromMessage(4);
      const notice = findChild(panel.modalSurface, "beeperViewerNoticeText");
      keyClick(Qt.Key_Return);
      compare(pending("saveAttachment").length, 0, "Enter no longer downloads");
      keyClick(Qt.Key_D);
      compare(panel.modal, "media", "d keeps the photo open");
      compare(pending("saveAttachment").length, 1);
      compare(pending("saveAttachment")[0].params, {url: picture("yellow"), fileName: "Plage.jpg", mimeType: "image/jpeg"});
      compare(notice.text, "Saving…");
      keyClick(Qt.Key_D);
      compare(pending("saveAttachment").length, 1, "One save at a time");
      beeperData.respond("saveAttachment", {path: "/home/user/Téléchargements/Plage (2).jpg", name: "Plage (2).jpg"});
      compare(notice.text, "Saved to Téléchargements · Plage (2).jpg");
      verify(!panel.modalSurface.noticeFailed);
      keyClick(Qt.Key_D);
      beeperData.respond("saveAttachment", null, {code: "save_failed", message: "Could not write the file."});
      compare(notice.text, "Could not write the file.");
      verify(panel.modalSurface.noticeFailed, "Failures use the error color");
      keyClick(Qt.Key_Escape); tryCompare(panel, "modal", "");
    }
    function test_d_in_an_album_downloads_only_the_displayed_attachment() {
      beeperData.messages = gallery(); openFromMessage(3);
      keyClick(Qt.Key_L); compare(panel.previewAttachment.id, "c");
      keyClick(Qt.Key_D); compare(pending("saveAttachment").length, 1);
      compare(pending("saveAttachment")[0].params.url, "mxc://preview/gif");
      beeperData.respond("saveAttachment", {path: "/home/user/Downloads/animation.gif", name: "animation.gif"});
      wait(20); compare(pending("saveAttachment").length, 0); compare(panel.modal, "media");
    }
    function noticeText() { return findChild(panel, "beeperNoticeText").text; }
    function test_y_copies_the_whole_selected_message() {
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.selectedMessage.id, "message-7");
      keyClick(Qt.Key_Y);
      compare(fixture.copiedTexts, ["Message 7"]);
      compare(noticeText(), "Message copied");
      compare(panel.selectedMessage.id, "message-7", "Copying keeps the message selection");
      compare(panel.navigation, "messages");
    }
    function selectLinkMessage(text) {
      panel.linkOpener = url => { fixture.openedUrls = fixture.openedUrls.concat([url]); return true; };
      beeperData.messages = [{id: "link-message", chatID: "chat-a", senderName: "Contact", text: text}];
      waitForHistory();
      keyClick(Qt.Key_K, Qt.ControlModifier); compare(panel.selectedMessage.id, "link-message");
    }
    function test_l_opens_the_first_link_of_the_selected_message() {
      selectLinkMessage("Look at https://example.test/a and www.example.test/b");
      keyClick(Qt.Key_L);
      compare(fixture.openedUrls, ["https://example.test/a"]);
      compare(noticeText(), "Opened the first of 2 links");
      compare(panel.selectedMessage.id, "link-message", "Opening keeps the message selection");
    }
    function test_l_on_a_message_without_link_says_so() {
      selectLinkMessage("No address here");
      keyClick(Qt.Key_L);
      compare(fixture.openedUrls, []);
      compare(noticeText(), "This message has no link");
    }
    function test_y_on_a_message_without_text_says_so() {
      selectAttachment({type: "img", srcURL: picture("red")});
      keyClick(Qt.Key_Y);
      compare(fixture.copiedTexts, []);
      compare(noticeText(), "This message has no text");
    }
    function selectRowText(index, from, to) {
      const row = findChild(panel, "beeperMessages").itemAtIndex(index);
      mouseMove(findChild(row, "messageBody"), 4, 4);
      tryVerify(() => findChild(row, "beeperMessageTextSelection") !== null);
      const layer = findChild(row, "beeperMessageTextSelection");
      tryVerify(() => layer.width === findChild(row, "messageBody").width && layer.implicitHeight > 0);
      const a = layer.positionToRectangle(from), b = layer.positionToRectangle(to);
      mousePress(layer, a.x + 1, a.y + a.height / 2);
      mouseMove(layer, b.x + 1, b.y + b.height / 2);
      mouseRelease(layer, b.x + 1, b.y + b.height / 2);
      return row;
    }
    function test_mouse_selection_copies_with_y_or_ctrl_c_and_escape_clears_it() {
      waitForHistory();
      selectRowText(7, 0, 7);
      compare(panel.selectedText, "Message");
      keyClick(Qt.Key_C, Qt.ControlModifier);
      compare(fixture.copiedTexts, ["Message"]);
      compare(panel.selectedText, "Message", "Ctrl+C keeps the selection");
      keyClick(Qt.Key_Y);
      compare(fixture.copiedTexts, ["Message", "Message"]);
      compare(panel.selectedText, "", "y clears the selection, like a Vim yank");
      compare(noticeText(), "Selection copied");
      selectRowText(7, 8, 9);
      compare(panel.selectedText, "7");
      keyClick(Qt.Key_Escape);
      compare(panel.selectedText, "", "Escape first clears the selection");
      compare(closeSpy.count, 0); verify(panel.active);
    }
    function test_selecting_in_another_message_replaces_the_previous_selection() {
      waitForHistory();
      const first = selectRowText(7, 0, 7);
      selectRowText(6, 8, 9);
      compare(first.selectedText, "");
      compare(panel.selectedText, "6");
      keyClick(Qt.Key_Y);
      compare(fixture.copiedTexts, ["6"]);
    }
    function test_space_starts_audio_after_download_finishes() {
      const media = selectAttachment({type: "audio", srcURL: "mxc://preview/voice", duration: 2});
      compare(pending("download").length, 0, "Audio is downloaded by the persistent player on demand");
      const player = findChild(media, "beeperMediaPlayer"); player.audioOutput.muted = true;
      keyClick(Qt.Key_Space); tryCompare(media, "playWhenReady", true);
      compare(pending("download").length, 1);
      beeperData.respond("download", {srcURL: silentAudio()});
      tryCompare(player, "playbackState", MediaPlayer.PlayingState);
      keyClick(Qt.Key_Space); tryCompare(player, "playbackState", MediaPlayer.PausedState);
    }
    function test_fullscreen_photo_waits_for_download_without_a_stale_error() {
      selectAttachment({type: "img", srcURL: "mxc://preview/photo"});
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "media");
      const photo = findChild(panel.modalSurface, "beeperFullscreenPhoto");
      verify(photo.downloading); compare(photo.errorText, "");
      const source = "data:image/svg+xml," + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="640" height="480"><rect width="640" height="480" fill="blue"/></svg>');
      while (pending("download").length) beeperData.respond("download", {srcURL: source});
      tryCompare(findChild(photo, "beeperMediaImage"), "status", Image.Ready);
      compare(photo.errorText, "");
      keyClick(Qt.Key_O); tryCompare(panel, "modal", "");
    }
    function test_second_space_cancels_audio_while_downloading() {
      const media = selectAttachment({type: "audio", srcURL: "mxc://preview/voice", duration: 2});
      const player = findChild(media, "beeperMediaPlayer"); player.audioOutput.muted = true;
      keyClick(Qt.Key_Space); tryCompare(media, "playWhenReady", true);
      keyClick(Qt.Key_Space); tryCompare(media, "playWhenReady", false);
      beeperData.respond("download", {srcURL: silentAudio()}); wait(100);
      compare(player.playbackState, MediaPlayer.StoppedState);
    }
  }
}
