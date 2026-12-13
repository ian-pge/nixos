import QtQuick
import QtTest
import Quickshell

ShellRoot {
  id: fixture
  property var beeperData: null
  property var format: null
  Component.onCompleted: {
    if (Quickshell.env("QT_QPA_PLATFORM") !== "offscreen") { Qt.exit(1); return; }
    const component = Qt.createComponent("file://" + Quickshell.shellDir + "/../features/messenger/BeeperData.qml");
    if (component.status !== Component.Ready) { console.error(component.errorString()); Qt.exit(1); return; }
    beeperData = component.createObject(fixture, {demo: true});
    format = Qt.createQmlObject('import QtQml; import "file://' + Quickshell.shellDir + '/../features/messenger/BeeperFormat.js" as F; QtObject { property var library: F }', fixture).library;
  }
  TestResult { id: results }
  TestCase {
    name: "BeeperData"
    when: beeperData !== null && beeperData.demoMessages.studio !== undefined
    function cleanupTestCase() { console.log("BeeperData: " + results.passCount + " passed, " + results.failCount + " failed"); Qt.exit(results.failCount ? 1 : 0); }
    function cleanup() { if (results.failed) console.error("FAILED", qtest_results.functionName); }
    function test_waveform_cache_keeps_duration_for_unplayed_voice_notes() {
      const url = "mxc://test/voice-duration", key = JSON.stringify(url);
      const data = Qt.createQmlObject('import QtQuick; import "file://' + Quickshell.shellDir
        + '/../features/messenger"; BeeperData { demo: true; enabled: false; '
        + 'function request(method, params, callback, quiet) { if (method === "waveform") '
        + 'callback({peaks: [0.2, 1, 0.4], durationMs: 65000}, null); } }', fixture);
      try {
        data.waveformQueue = [url];
        data.processWaveforms();
        compare(data.waveforms[key].durationMs, 65000);
        compare(data.waveforms[key].peaks, [0.2, 1, 0.4]);
        verify(!data.waveforms[key].pending);
        verify(!data.waveformBusy);
      } finally {
        data.destroy();
      }
    }
    function test_switch_discards_stale_async_messages() {
      beeperData.selectChat("lea"); beeperData.selectChat("studio"); beeperData.selectChat("alex");
      wait(20); compare(beeperData.currentChatID, "alex"); compare(beeperData.messages.length, 0);
    }
    function test_clear_selection_discards_inflight_history_and_draft() {
      beeperData.selectChat("lea"); wait(10);
      beeperData.selectChat("studio");
      beeperData.draftText = "Draft before an empty network";
      beeperData.clearSelection();
      wait(20);
      compare(beeperData.currentChatID, ""); compare(beeperData.messages.length, 0);
      compare(beeperData.draftText, ""); verify(!beeperData.loadingMessages);
      compare(beeperData.localDrafts.studio.text, "Draft before an empty network");
      beeperData.selectChat("studio"); wait(20);
      compare(beeperData.draftText, "Draft before an empty network");
    }
    function test_event_during_inflight_request_gets_trailing_refresh() {
      beeperData.selectChat("studio"); wait(20);
      beeperData.loadMessages(false);
      beeperData.demoMessages.studio = beeperData.demoMessages.studio.concat([{id: "trailing", chatID: "studio", text: "Arrivé pendant le chargement", timestamp: new Date().toISOString()}]);
      beeperData.loadMessages(false);
      verify(beeperData.trailingMessagesRefresh);
      wait(30);
      verify(beeperData.messages.some(message => message.id === "trailing"));
      verify(!beeperData.trailingMessagesRefresh);
    }
    function test_refresh_preserves_loaded_chat_pages_and_cursor() {
      const tail = {id: "older-page-chat", title: "Ancienne conversation"};
      beeperData.chatsInitialized = true; beeperData.chatsCursor = "oldest-page-cursor"; beeperData.hasMoreChats = false;
      beeperData.refreshChats(false);
      beeperData.replaceChats(beeperData.chats.concat([tail]));
      wait(20);
      verify(beeperData.chats.some(chat => chat.id === tail.id));
      compare(beeperData.chatsCursor, "oldest-page-cursor"); verify(!beeperData.hasMoreChats);
      beeperData.acceptLine(JSON.stringify({event: "chatsDeleted", data: {ids: [tail.id]}}));
      verify(!beeperData.chats.some(chat => chat.id === tail.id));
    }
    function test_send_then_switch_clears_original_chat_draft() {
      beeperData.selectChat("studio"); wait(0);
      beeperData.draftText = "Envoyé avant de changer de conversation";
      beeperData.sendMessage(); beeperData.selectChat("lea");
      wait(20); beeperData.selectChat("studio"); wait(20);
      compare(beeperData.draftText, "");
    }
    function test_reply_updates_unread_count_without_marking_new_arrivals_or_other_chats() {
      beeperData.selectChat("studio"); wait(20);
      beeperData.replaceChats(beeperData.chats.map(chat => ["studio", "lea"].includes(chat.id)
        ? Object.assign({}, chat, {unreadCount: 4, isMarkedUnread: true}) : chat));
      beeperData.draftText = "Reply before a new arrival"; beeperData.sendMessage();
      beeperData.demoMessages.studio = beeperData.demoMessages.studio.concat([
        {id: "after-reply-started", chatID: "studio", text: "New arrival", isUnread: true, timestamp: new Date().toISOString()}
      ]);
      beeperData.selectChat("lea");
      tryCompare(beeperData, "sending", false); wait(20);
      const original = beeperData.chats.find(chat => chat.id === "studio");
      compare(original.unreadCount, 1); verify(!original.isMarkedUnread);
      compare(beeperData.currentChat.unreadCount, 4); verify(beeperData.currentChat.isMarkedUnread);
      beeperData.markChatRead("studio"); wait(20);
      compare(beeperData.chats.find(chat => chat.id === "studio").unreadCount, 0);
    }
    function test_edit_while_send_pending_survives_chat_switch() {
      beeperData.selectChat("studio"); wait(0);
      beeperData.draftText = "Message à envoyer";
      beeperData.sendMessage(); beeperData.draftText = "Nouveau brouillon"; beeperData.selectChat("lea");
      wait(20); beeperData.selectChat("studio"); wait(20);
      compare(beeperData.draftText, "Nouveau brouillon");
    }
    function test_late_draft_does_not_overwrite_new_typing() {
      beeperData.selectChat("lea"); beeperData.draftText = "Nouvelle saisie avant la réponse";
      wait(20); compare(beeperData.draftText, "Nouvelle saisie avant la réponse");
    }
    function test_assistant_draft_opens_the_chat_and_never_replaces_user_text() {
      const data = Qt.createQmlObject('import QtQuick; import "file://' + Quickshell.shellDir
        + '/../features/messenger"; BeeperData { demo: true; property var staged: []; '
        + 'function stageAttachments(paths, chatID) { if (paths.length) { staged = staged.concat([chatID + ":" + paths.join(",")]); '
        + 'appendAttachments(chatID, paths.map(path => ({path: path, fileName: path}))); } } }', fixture);
      try {
        tryVerify(() => data.demoMessages.studio !== undefined);
        const opened = [];
        // MessengerController shows the panel and selects the chat on this signal.
        data.openRequested.connect((chatID, messageID) => { opened.push(chatID); data.selectChat(chatID, messageID); });
        compare(data.proposeDraft("studio", "   ", ""), "invalid");
        compare(data.proposeDraft("lea", "Bonjour Léa", "m1"), "ok");
        compare(opened, ["lea"]); compare(data.currentChatID, "lea");
        compare(data.draftText, "Bonjour Léa"); compare(data.replyToMessageID, "m1");
        wait(20); compare(data.draftText, "Bonjour Léa");
        compare(data.proposeDraft("lea", "Autre texte", ""), "draft_exists");
        data.selectChat("studio"); wait(20);
        compare(data.proposeDraft("lea", "Autre texte", ""), "draft_exists");
        data.draftText = "Je tape ici";
        compare(data.proposeDraft("studio", "Autre texte", ""), "draft_exists");
        compare(data.draftText, "Je tape ici"); compare(opened, ["lea"]);
        data.selectChat("lea"); wait(20); compare(data.draftText, "Bonjour Léa");
        compare(data.staged, []);
        compare(data.proposeDraft("alex", "", "", ["/tmp/a.png", "/tmp/b.pdf"]), "ok");
        compare(data.staged, ["alex:/tmp/a.png,/tmp/b.pdf"]); compare(data.currentChatID, "alex");
        compare(data.draftText, ""); compare(data.draftAttachments.length, 2);
        compare(data.proposeDraft("alex", "Avec texte", "", []), "draft_exists");
      } finally {
        data.destroy();
      }
    }
    function test_dedup_and_chronology_preserve_equal_timestamp_order() {
      const before = [{id: "a", timestamp: "2026-09-24T10:00:00Z", text: "old"}, {id: "b", timestamp: "2026-09-24T10:00:00Z"}];
      const after = [{id: "a", timestamp: "2026-09-24T10:00:00Z", text: "edited"}, {id: "c", timestamp: "2026-09-24T09:00:00Z"}];
      const rows = fixture.format.mergeMessages(before, after);
      compare(rows.length, 3); compare(rows[0].id, "c"); compare(rows[1].id, "a"); compare(rows[1].text, "edited"); compare(rows[2].id, "b");
    }
    function test_media_types_use_official_voice_note_and_mime() {
      compare(fixture.format.attachmentType({type: "voice-note"}), "audio");
      compare(fixture.format.attachmentType({type: "video", mimeType: "video/mp4", isGif: true}), "video");
      compare(fixture.format.attachmentType({mimeType: "image/gif"}), "gif");
      compare(fixture.format.attachmentType({type: "img"}), "image");
      compare(fixture.format.attachmentType({type: "unknown", isVoiceNote: true}), "audio");
      compare(fixture.format.attachmentType({type: "unknown", isSticker: true}), "image");
      compare(fixture.format.attachmentType({type: "img", isGif: true}), "gif");
      compare(fixture.format.attachmentSource({id: "mxc://beeper/id"}), "mxc://beeper/id");
    }
    function test_deletion_events_remove_cached_messages_and_warning_visible() {
      beeperData.selectChat("studio"); wait(20);
      const id = beeperData.messages[0].id;
      beeperData.acceptLine(JSON.stringify({event: "messagesDeleted", data: {chatID: "studio", ids: [id]}}));
      verify(!beeperData.messages.some(message => message.id === id));
      beeperData.loadMessages(false); wait(20);
      verify(!beeperData.messages.some(message => message.id === id));
      beeperData.acceptLine(JSON.stringify({event: "sendFailed", data: {message: "Message non transmis"}}));
      compare(beeperData.lastError, "Message non transmis");
    }
    function test_safe_plain_body_and_capability_limits() {
      compare(fixture.format.text({text: "<b>Texte</b>", plainText: "Texte"}), "Texte");
      verify(!fixture.format.supports({capabilities: {edit: 0}}, "edit"));
      verify(!fixture.format.supports({isReadOnly: true}, "reply"));
      verify(fixture.format.supports({capabilities: {reply: 2}}, "reply"));
      verify(!fixture.format.supports({capabilities: {edit: 2, editMaxAge: 1}}, "edit", {timestamp: "2020-01-01T00:00:00Z"}));
      compare(fixture.format.links({links: [{url: "javascript:alert(1)"}, {url: "https://example.test"}]}).length, 1);
    }
    function test_search_excerpt_marks_each_term_and_preserves_original_accents() {
      const message = {text: "<b>ignored</b>", plainText: "  Café\n\tchez    Léa et CAFE\u0301 🐈 "};
      compare(fixture.format.searchExcerpt(message, "lea cafe 🐈"),
        "<b>Café</b> chez <b>Léa</b> et <b>CAFE\u0301</b> <b>🐈</b>");
      compare(fixture.format.searchExcerpt({text: "Banana + a+b"}, "ana nan a+b"), "B<b>anana</b> + <b>a+b</b>");
    }
    function test_search_excerpt_uses_the_first_match_and_keeps_complete_characters() {
      const message = {text: "Avant ".repeat(45) + "Cible et cible " + "après ".repeat(45)};
      const excerpt = fixture.format.searchExcerpt(message, "cible", 40);
      verify(excerpt.startsWith("…") && excerpt.endsWith("…"));
      verify(excerpt.includes("<b>Cible</b> et <b>cible</b>"));
      verify(excerpt.replace(/<\/?b>/g, "").length <= 40);
      for (const text of ["🐈".repeat(12), "e\u0301".repeat(12)]) {
        const cut = fixture.format.searchExcerpt({text}, "absent", 11);
        compare(cut, text.slice(0, 8) + "…");
      }
    }
    function test_search_excerpt_escapes_text_before_adding_bold_tags() {
      const source = '<img src="x"> & <b>Card</b>';
      compare(fixture.format.searchExcerpt({text: source}, "img & card"),
        '&lt;<b>img</b> src=&quot;x&quot;&gt; <b>&amp;</b> &lt;b&gt;<b>Card</b>&lt;/b&gt;');
      compare(fixture.format.searchExcerpt({text: "<b>"}, "<b>"), "<b>&lt;b&gt;</b>");
    }
    function test_search_excerpt_styled_text_renders_punctuation_literally() {
      const source = 'L\'été & "l’hiver" <b>ici</b>';
      const label = Qt.createQmlObject('import QtQuick; Text { textFormat: Text.PlainText }', fixture);
      try {
        label.text = source;
        const width = label.implicitWidth;
        label.textFormat = Text.StyledText;
        label.text = fixture.format.searchExcerpt({text: source}, "absent");
        fuzzyCompare(label.implicitWidth, width, 0.1);
      } finally { label.destroy(); }
    }
    function test_search_excerpt_describes_captionless_media() {
      compare(fixture.format.searchExcerpt({attachments: [{type: "img"}]}, "photo"), "<b>Photo</b>");
      compare(fixture.format.searchExcerpt({type: "VOICE"}, ""), "Voice message");
      compare(fixture.format.searchExcerpt({attachments: [{fileName: "Été & <test>.pdf"}]}, "ete"),
        "<b>Été</b> &amp; &lt;test&gt;.pdf");
    }
    function test_links_merge_metadata_and_plain_text_without_duplicates() {
      const links = fixture.format.messageLinks({
        links: [{url: "https://example.test/page", title: "Page title"}, {url: "https://example.test/page"}, {url: "file:///tmp/private"}],
        plainText: "Read https://example.test/page, then (https://en.example/wiki/Article_(topic)). Also www.example.test/info!"
      });
      compare(links.length, 3);
      compare(links[0].url, "https://example.test/page"); compare(links[0].title, "Page title");
      compare(links[1].url, "https://en.example/wiki/Article_(topic)");
      compare(links[2].url, "https://www.example.test/info");
      compare(fixture.format.messageLinks({text: "mailto:hello@example.test"})[0].url, "mailto:hello@example.test");
      compare(fixture.format.messageLinks({text: "javascript:alert(1) file:///tmp/file data:text/plain,hello"}).length, 0);
    }
    function test_sender_photo_comes_from_the_person_not_the_group() {
      const chat = {id: "g", type: "group", imgURL: "file:///group.png", accountID: "account", participants: {items: [
        {id: "person", imgURL: "file:///person.png", fullName: "Person"}
      ]}};
      const profile = fixture.format.senderProfile({senderID: "person", senderName: "Person"}, chat, []);
      compare(profile.imgURL, "file:///person.png"); compare(profile.title, "Person");
      compare(fixture.format.senderProfile({senderID: "missing"}, chat, []).imgURL, "");
      const self = fixture.format.senderProfile({isSender: true}, chat, [{id: "account", user: {imgURL: "file:///self.png"}}]);
      compare(self.imgURL, "file:///self.png"); compare(self.title, "You");
    }
    function test_read_receipts_resolve_only_confirmed_group_readers() {
      const chat = {type: "group", accountID: "account", participants: {items: [
        {id: "self", fullName: "My name", isSelf: true},
        {id: "camille", fullName: "Camille"}, {id: "noe", fullName: "Noé"},
        {id: "unread", fullName: "Not read"}
      ]}};
      const seen = {camille: true, noe: "2026-09-25T10:30:00Z", unread: false, self: true, invalid: "false", missing: null};
      compare(fixture.format.readReceiptLabel({isSender: true, seen: seen}, chat, []), "Read by Camille, Noé");
      compare(fixture.format.readReceiptLabel({senderID: "camille", seen: seen}, chat, []), "Read by Noé");
      compare(fixture.format.readReceiptLabel({seen: {"unknown-user": true}}, chat, []), "Read by unknown-user");
      compare(fixture.format.readReceiptLabel({isSender: true, seen: {"account-self": true, noe: true}}, chat,
        [{id: "account", user: {id: "account-self"}}]), "Read by Noé");
    }
    function test_read_receipts_do_not_infer_reading_from_delivery() {
      const chat = {type: "single", title: "Léa", participants: {items: [{id: "lea", fullName: "Léa Martin", isSelf: false}]}};
      for (const seen of [true, "2026-09-25T10:30:00Z"])
        compare(fixture.format.readReceiptLabel({isSender: true, seen: seen}, chat, []), "Read by Léa Martin");
      compare(fixture.format.readReceiptLabel({isSender: true, seen: true}, {type: "single", title: "Léa"}, []), "Read by Léa");
      compare(fixture.format.readReceiptLabel({seen: true}, chat, []), "");
      compare(fixture.format.readReceiptLabel({isSender: true, seen: true}, {type: "group", title: "Everyone"}, []), "Read");
      for (const seen of [undefined, null, false, "", "false", {}, {lea: false}, []])
        compare(fixture.format.readReceiptLabel({isSender: true, seen: seen, isUnread: false,
          sendStatus: {status: "SUCCESS", deliveredToUsers: ["lea"]}}, chat, []), "");
    }
    function test_all_networks_hide_self_but_keep_confirmed_readers() {
      const chat = {type: "group", accountID: "account", participants: {items: [
        {id: "self", isSelf: true}, {id: "camille", fullName: "Camille"}, {id: "noe", fullName: "Noé"}
      ]}};
      for (const network of ["Telegram", "WhatsApp", "Signal", "Instagram", "Messenger", "Google Messages", "SMS", "Unknown network"]) {
        chat.network = network;
        compare(fixture.format.readReceiptLabel({senderID: "camille", seen: {self: true}}, chat, []), "", network);
        compare(fixture.format.readReceiptLabel({senderID: "camille", seen: {self: true, noe: true}}, chat, []), "Read by Noé", network);
        compare(fixture.format.readReceiptLabel({isSender: true, seen: {self: true, camille: true}}, chat, []), "Read by Camille", network);
        compare(fixture.format.readReceiptLabel({senderID: "camille", seen: {"account-self": true}}, chat,
          [{id: "account", user: {id: "account-self"}}]), "", network);
        compare(fixture.format.readReceiptLabel({seen: true}, chat, []), "", network);
        compare(fixture.format.readReceiptLabel({seen: "2026-09-25T10:30:00Z"}, chat, []), "", network);
        compare(fixture.format.readReceiptLabel({isSender: true, seen: true}, chat, []), "Read", network);
        compare(fixture.format.readReceiptLabel({isSender: true}, chat, []), "", network);
      }
    }
    function test_telegram_private_receipt_marks_only_the_last_confirmed_message() {
      const chat = {network: "Telegram", type: "single", participants: {items: [
        {id: "self", isSelf: true}, {id: "lea", fullName: "Léa", isSelf: false}
      ]}};
      const rows = [
        {id: "earlier", isSender: true, senderID: "self", timestamp: "2026-09-25T10:00:00Z", seen: {self: true, lea: true}},
        {id: "received", senderID: "lea", timestamp: "2026-09-25T10:01:00Z", seen: {self: true}},
        {id: "pending", isSender: true, timestamp: "2026-09-25T10:02:00Z", sendStatus: {status: "PENDING"}},
        {id: "failed", isSender: true, timestamp: "2026-09-25T10:03:00Z", sendStatus: {status: "FAIL_PERMANENT"}},
        {id: "marker", isSender: true, senderID: "self", timestamp: "2026-09-25T10:04:00Z", seen: {self: true, lea: "2026-09-25T10:05:00Z"}},
        {id: "same-time", isSender: true, timestamp: "2026-09-25T10:04:00Z"},
        {id: "newer", isSender: true, timestamp: "2026-09-25T10:06:00Z", sendStatus: {status: "SUCCESS", deliveredToUsers: ["lea"]}},
        {id: "undated", isSender: true}
      ];
      const before = JSON.stringify(rows);
      const labels = fixture.format.readReceiptLabels(rows, chat, []);
      compare(labels.earlier, ""); compare(labels.marker, "Read by Léa");
      for (const id of ["received", "pending", "failed", "same-time", "newer", "undated"]) compare(labels[id], "", id);
      compare(JSON.stringify(rows), before, "Derived receipts must not change the API snapshots");
      chat.type = "group";
      compare(fixture.format.readReceiptLabels(rows, chat, []).earlier, "Read by Léa", "Group receipts remain per message");
      chat.type = "single"; chat.network = "WhatsApp";
      compare(fixture.format.readReceiptLabels(rows, chat, []).earlier, "Read by Léa", "Other networks keep their existing receipt semantics");
    }
    function test_telegram_receipt_uses_history_order_for_equal_or_missing_timestamps() {
      const chat = {type: "single", title: "Léa", accountID: "telegram-account"};
      const accounts = [{id: "telegram-account", network: "Telegram"}];
      for (const timestamp of ["2026-09-25T10:00:00Z", undefined]) {
        const rows = [
          {id: "first", isSender: true, timestamp: timestamp, seen: true},
          {id: "last", isSender: true, timestamp: timestamp, seen: "2026-09-25T10:05:00Z"},
          {id: "unread", isSender: true, timestamp: timestamp},
          {id: "pending", isSender: true, timestamp: timestamp, seen: true, sendStatus: {status: "PENDING"}},
          {id: "failed", isSender: true, timestamp: timestamp, seen: true, sendStatus: {status: "FAIL_PERMANENT"}}
        ];
        const labels = fixture.format.readReceiptLabels(rows, chat, accounts);
        compare(labels.last, "Read by Léa");
        for (const id of ["first", "unread", "pending", "failed"]) compare(labels[id], "", id);
      }
    }
    function test_group_colors_follow_identity_and_survive_history_loading() {
      beeperData.selectChat("studio"); wait(20);
      const original = Object.assign({}, beeperData.senderColors);
      const added = [];
      for (let i = 0; i < 20; ++i) added.push({id: "color-message-" + i,
        chatID: "studio", senderID: "color-person-" + i, senderName: "Même nom", text: "Bonjour"});
      beeperData.messages = added.concat(beeperData.messages);
      const colors = Object.values(beeperData.senderColors);
      compare(new Set(colors).size, colors.length);
      for (const id of Object.keys(original)) compare(beeperData.senderColors[id], original[id]);
      const author = beeperData.senderColors["color-person-0"];
      beeperData.messages = beeperData.messages.slice().reverse().concat([
        {id: "renamed", chatID: "studio", senderID: "color-person-0", senderName: "Nom modifié"}
      ]);
      compare(beeperData.senderColors["color-person-0"], author);
      beeperData.selectChat("lea"); wait(20); compare(Object.keys(beeperData.senderColors).length, 0);
      beeperData.selectChat("studio"); wait(20);
      compare(beeperData.senderColors["color-person-0"], author);
    }
    function test_status_revision_prevents_late_startup_response_from_resetting_connection() {
      const component = Qt.createComponent("file://" + Quickshell.shellDir + "/../features/messenger/BeeperData.qml");
      const data = component.createObject(fixture, {demo: true});
      data.applyStatus({state: "loading-token", revision: 1});
      verify(!data.tokenRequired);
      data.pending[999] = {method: "status", callback: (result, error) => data.applyStatus(result)};
      data.acceptLine(JSON.stringify({event: "status", data: {state: "connected", revision: 3}}));
      data.acceptLine(JSON.stringify({id: 999, result: {state: "needs-token", revision: 2}}));
      compare(data.state, "connected"); verify(!data.tokenRequired);
      data.applyStatus({state: "offline", revision: 4}); verify(!data.tokenRequired);
      data.applyStatus({state: "keyring-unavailable", revision: 5}); verify(!data.tokenRequired);
      data.applyStatus({state: "needs-token", revision: 6}); verify(data.tokenRequired);
      data.applyStatus({state: "invalid-token", revision: 7}); verify(data.tokenRequired);
      data.destroy();
    }
    function test_malformed_response_does_not_erase_chats() {
      const count = beeperData.chats.length;
      beeperData.acceptLine("not json"); compare(beeperData.chats.length, count); verify(!!beeperData.lastError);
    }
    function test_failed_send_preserves_draft() {
      beeperData.draftText = "Message à garder";
      beeperData.pending[123] = {method: "send", callback: (result, error) => { verify(!!error); }};
      beeperData.acceptLine(JSON.stringify({id: 123, error: {code: "uncertain", message: "Résultat incertain"}}));
      compare(beeperData.draftText, "Message à garder"); compare(beeperData.lastError, "Résultat incertain");
    }
  }
}
