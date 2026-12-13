import QtQuick
import QtTest
import Quickshell

// The Gemini panel and the morphing bottom notch, with an in-memory transport.
// Neither Antigravity nor the Go helper is started.
ShellRoot {
  id: fixture
  Window { id: window; width: 1400; height: 1000; visible: true }
  property var store: null
  property var panel: null
  property var notch: null
  property var copied: []
  property var opened: []
  QtObject {
    id: weather
    property var days: ({})
    property string temperatureText: "11°"
  }
  QtObject {
    id: calendar
    property date today: new Date(2026, 10, 12, 12)
    property string timeText: "12:00"
    property var weather: weather
  }
  QtObject {
    id: assistant
    property var assistantData: fixture.store
    property bool visible: false
    property bool passive: false
    property bool blocked: false
    property string targetMonitor: "eDP-1"
    property int focusSerial: 0
    function show(monitor) { targetMonitor = monitor || "eDP-1"; visible = true; ++focusSerial; }
    function hide() { visible = false; }
  }
  TestResult { id: results }
  TestCase {
    name: "Assistant"
    when: window.visible
    function create(file, parent, props) {
      const c = Qt.createComponent("file://" + Quickshell.shellDir + "/" + file);
      compare(c.status, Component.Ready, c.errorString());
      const item = c.createObject(parent, props); verify(item !== null); return item;
    }
    function init() {
      copied = []; opened = [];
      store = create("fixtures/FakeAssistantData.qml", fixture, {});
      panel = create("../features/assistant/AssistantPanel.qml", window.contentItem,
        {assistantData: store, width: 960, height: 700, active: true, windowFocused: true,
         clipboardWriter: text => { copied = copied.concat([text]); }, linkOpener: url => { opened = opened.concat([url]); return true; }});
      window.requestActivate();
      tryVerify(() => panel.composer.activeFocus);
    }
    function cleanup() {
      if (results.failed) console.error("FAILED", qtest_results.functionName);
      if (notch) { notch.destroy(); notch = null; }
      panel.active = false; panel.destroy(); store.destroy(); wait(0);
    }
    function cleanupTestCase() {
      console.log("Assistant: " + results.passCount + " passed, " + results.failCount + " failed");
      Qt.callLater(() => Qt.exit(results.failCount ? 1 : 0));
    }
    function snapshot(revision, items, extra) {
      return Object.assign({conversation: "gemini", revision: revision, resetRevision: 0, generating: false, items: items}, extra || {});
    }
    function stream(revision, items, extra) { store.acceptLine(JSON.stringify({event: "changed", data: snapshot(revision, items, extra)})); }
    function find(name) { return findChild(panel, name); }
    function findAll(item, name, out) {
      out = out || [];
      if (item.objectName === name && item.visible) out.push(item);
      for (const child of item.children) findAll(child, name, out);
      return out;
    }

    function test_send_streams_and_stop_keeps_next_draft() {
      store.draftText = "Bonjour Gemini";
      keyClick(Qt.Key_Return);
      compare(store.pending("send").length, 1); compare(store.pending("send")[0].params.text, "Bonjour Gemini");
      compare(store.draftText, "", "The composer clears at once");
      stream(1, [store.message("u", "user", "Bonjour Gemini"), store.message("a", "assistant", "…", {state: "generating"})], {generating: true});
      store.respond("send", {messageID: "u"});
      compare(store.messages.length, 2); verify(store.generating);
      compare(find("assistantAction").Accessible.name, "Stop the reply");
      find("assistantAction").clicked();
      compare(store.pending("cancel").length, 1, "The send button stops a running reply");
      stream(3, [store.message("a", "assistant", "Bonjour !", {state: "stopped"})]);
      compare(store.messages[1].text, "Bonjour !"); verify(!store.generating);
      wait(0);
      compare(store.pending("send").length, 0, "Nothing was queued");
      // An older chunk arriving late never replaces a newer snapshot.
      stream(2, [store.message("a", "assistant", "Bon", {state: "generating"})], {generating: true});
      compare(store.messages[1].text, "Bonjour !"); verify(!store.generating);
    }
    function test_hidden_history_skips_stream_chunks_and_resumes_with_the_same_delegate() {
      function reply(text) {
        return store.message("a", "assistant", text, {state: "generating", activity: text});
      }
      stream(1, [store.message("u", "user", "Question"), reply("A")], {generating: true});
      const row = panel.itemFor(1);
      panel.active = false;
      panel.visible = false;
      stream(2, [reply("AB")], {generating: true});
      stream(3, [reply("ABC")], {generating: true});
      compare(panel.messages[1].text, "ABC");
      compare(row.message.text, "A");
      panel.visible = true; panel.active = true;
      compare(panel.itemFor(1), row);
      compare(row.message.text, "ABC");
      panel.compact = true;
      stream(4, [reply("ABCD")], {generating: true});
      compare(panel.compactText, "ABCD");
      compare(row.message.text, "ABC");
      stream(5, [store.message("a", "assistant", "Fini")]);
      compare(row.message.text, "Fini");
      panel.compact = false;
      compare(panel.itemFor(1), row);
    }
    function test_changed_timestamp_reorders_a_reply() {
      stream(1, [store.message("u", "user", "A"), store.message("a", "assistant", "B")]);
      stream(2, [store.message("a", "assistant", "B2", {timestamp: "2026-11-11T10:00:00Z"})]);
      compare(panel.messages.length, 2);
      compare(panel.messages[0].text, "B2");
      compare(panel.messages[1].text, "A");
    }
    function test_enter_during_a_reply_queues_then_stops_and_sends() {
      store.draftText = "Première";
      keyClick(Qt.Key_Return);
      stream(1, [store.message("u", "user", "Première"), store.message("a", "assistant", "…", {state: "generating"})], {generating: true});
      store.respond("send", {messageID: "u"});
      store.draftText = "Deuxième";
      compare(find("assistantAction").Accessible.name, "Queue message");
      keyClick(Qt.Key_Return);
      compare(store.draftText, "", "The draft leaves the composer");
      compare(store.queued.text, "Deuxième");
      verify(find("assistantQueued").visible);
      compare(store.pending("send").length, 0, "Nothing is sent while Gemini works");
      store.draftText = "Troisième";
      keyClick(Qt.Key_Return);
      compare(store.queued.text, "Deuxième\n\nTroisième", "Later drafts join the queued message");
      compare(find("assistantAction").Accessible.name, "Stop and send the queued message");
      keyClick(Qt.Key_Return);
      compare(store.pending("cancel").length, 1, "Enter on an empty composer stops the reply");
      compare(store.pending("send").length, 0, "The queue waits for the turn to end");
      stream(2, [store.message("a", "assistant", "Réponse", {state: "stopped"})]);
      tryVerify(() => store.pending("send").length === 1);
      compare(store.pending("send")[0].params.text, "Deuxième\n\nTroisième");
      verify(store.queued === null); verify(!find("assistantQueued").visible);
    }
    function test_queue_leaves_by_itself_and_can_be_edited() {
      stream(1, [store.message("a", "assistant", "…", {state: "generating"})], {generating: true});
      store.draftText = "Plus tard";
      panel.submit();
      find("assistantEditQueued").clicked();
      verify(store.queued === null);
      compare(store.draftText, "Plus tard", "The pencil brings it back to the composer");
      panel.submit();
      stream(2, [store.message("a", "assistant", "Fini")]);
      tryVerify(() => store.pending("send").length === 1);
      compare(store.pending("send")[0].params.text, "Plus tard", "Sent when the reply ends");
    }
    function test_failed_send_restores_the_draft() {
      store.draftText = "Question";
      panel.submit();
      store.respond("send", null, {message: "Wait for the current reply to finish."});
      compare(store.draftText, "Question");
      compare(store.lastError, "Wait for the current reply to finish.");
      verify(find("assistantError").visible);
    }
    function test_reset_shortcut_keeps_draft() {
      compare(find("assistantResetIcon").name, "broom", "Reset button uses the broom icon");
      stream(1, [store.message("u", "user", "Avant")]);
      store.draftText = "Brouillon";
      keyClick(Qt.Key_S, Qt.ControlModifier);
      compare(store.pending("reset").length, 1); verify(store.busy);
      verify(!find("assistantAction").enabled, "No send while resetting");
      store.respond("reset", snapshot(2, [], {resetRevision: 2}));
      compare(store.messages.length, 0); compare(store.draftText, "Brouillon");
      compare(panel.notice, "Conversation reset");
      keyClick(Qt.Key_S, Qt.ControlModifier);
      compare(store.pending("reset").length, 0, "An empty conversation has nothing to reset");
      compare(store.draftText, "Brouillon");
    }
    function test_permission_overlay_blurs_chat_and_responds_to_enter_and_escape() {
      const perm = {
        requestId: "perm-1",
        toolName: "mcp_google-gmail_send_message",
        subtitle: "google-gmail · send_message",
        title: "Send email",
        detail: "To: lucie@example.com\nSubject: Ce soir\n\nOn mange à 20h ?",
        options: [
          {id: "allow", name: "Allow", kind: "allow_once"},
          {id: "deny", name: "Deny", kind: "reject_once"}
        ]
      };
      stream(1, [
        store.message("u", "user", "Envoie un mail à Lucie pour ce soir"),
        store.message("a", "assistant", "…", {state: "generating", thinking: false, permission: perm,
          steps: [{kind: "mail", summary: "Send email", detail: "{}", status: "running"}]})
      ], {generating: true});
      const overlay = find("assistantPermissionOverlay");
      const card = find("assistantPermission");
      const chatSurface = find("assistantChatSurface");
      verify(overlay !== null && overlay.visible, "Centered permission overlay appears");
      verify(card !== null && card.visible, "Centered permission card renders");
      verify(chatSurface.layer.enabled, "Background chat blurs behind the permission card");
      fuzzyCompare(card.mapToItem(panel, card.width / 2, card.height / 2).x, panel.width / 2, 1, "Permission card is horizontally centered");
      fuzzyCompare(card.mapToItem(panel, card.width / 2, card.height / 2).y, panel.height / 2, 1, "Permission card is vertically centered");
      compare(find("assistantPermissionTitle").text, "Send email");
      compare(find("assistantPermissionSubtitle").text, "google-gmail · send_message");
      compare(find("assistantPermissionDetail").text, perm.detail);
      const assistantRow = panel.itemFor(1);
      compare(findChild(assistantRow, "assistantMessageTime").text, "Permission…");
      verify(!findChild(assistantRow, "assistantActivity").visible, "The activity line pauses during permission wait");
      verify(findChild(assistantRow, "assistantStep").visible, "Steps stay open while the permission waits");
      wait(160);
      const screenshot = Quickshell.env("QS_PERMISSION_SCREENSHOT");
      if (screenshot) grabImage(panel).save(screenshot);
      // Enter accepts once; repeated Enter before resolution never double-sends.
      keyClick(Qt.Key_Return);
      keyClick(Qt.Key_Return);
      compare(store.pending("respondPermission").length, 1);
      compare(store.pending("respondPermission")[0].params.conversation, "gemini");
      compare(store.pending("respondPermission")[0].params.requestId, "perm-1");
      compare(store.pending("respondPermission")[0].params.optionId, "allow");
      store.respond("respondPermission", {ok: true});
      stream(2, [store.message("a", "assistant", "C'est envoyé.", {state: "complete", thinking: false,
        steps: [{kind: "mail", summary: "Send email", detail: "{}", status: "done"}]})]);
      verify(!overlay.visible, "Overlay clears once resolved");
      verify(!chatSurface.layer.enabled, "Background unblurs once resolved");
      tryVerify(() => panel.composer.activeFocus, 500, "Composer regains focus after permission");

      // Second permission: Escape rejects without closing the notch.
      let closed = 0;
      const onClose = () => { ++closed; };
      panel.closeRequested.connect(onClose);
      try {
        const perm2 = {
          requestId: "perm-2",
          toolName: "run_command",
          subtitle: "run_command",
          title: "Delete file",
          detail: "rm /tmp/old.txt",
          options: [
            {id: "allow", name: "Allow", kind: "allow_once"},
            {id: "deny", name: "Deny", kind: "reject_once"}
          ]
        };
        stream(3, [store.message("a2", "assistant", "…", {state: "generating", thinking: false, permission: perm2,
          steps: [{kind: "terminal", summary: "Delete file", detail: "rm /tmp/old.txt", status: "running"}]})], {generating: true});
        verify(overlay.visible && chatSurface.layer.enabled);
        keyClick(Qt.Key_Escape);
        compare(closed, 0, "Escape rejects permission instead of closing the chat");
        compare(store.pending("respondPermission").length, 1);
        compare(store.pending("respondPermission")[0].params.requestId, "perm-2");
        compare(store.pending("respondPermission")[0].params.optionId, "deny");
        store.respond("respondPermission", {ok: true});
        stream(4, [store.message("a2", "assistant", "Annulé.", {state: "complete", thinking: false})]);
        verify(!overlay.visible && !chatSurface.layer.enabled);
      } finally {
        panel.closeRequested.disconnect(onClose);
      }
    }
    function test_steps_stay_open_while_working_then_fold_into_a_summary() {
      const thought = {thought: "**Step 1** Checking details", thoughtHtml: "<p><strong>Step 1</strong> Checking details</p>"};
      const steps = [
        {kind: "note", summary: "Je regarde tes mails.", status: "done"},
        {kind: "mail", summary: "Recherche des derniers mails", detail: "in:inbox", status: "done"},
        {kind: "terminal", summary: "Liste les captures", detail: "ls ~/Pictures/Screenshots", status: "failed"}
      ];
      stream(1, [store.message("a", "assistant", "…", Object.assign({state: "generating", thinking: true,
        steps: steps, activity: "Checking details"}, thought))], {generating: true});
      verify(find("assistantStep").visible, "Steps are listed while the agent works");
      verify(!find("assistantStepsHeader").visible, "No folded summary while working");
      verify(find("assistantActivity").visible, "The activity line says what happens now");
      compare(find("assistantActivityLabel").text, "Checking details");
      verify(!find("assistantStepsThought").visible, "The raw reasoning stays hidden while working");
      verify(!find("assistantMessageBody").visible, "The placeholder is hidden");

      stream(2, [store.message("a", "assistant", "Réponse finale.", Object.assign({state: "complete", thinking: false,
        steps: steps, durationMs: 6200}, thought))]);
      verify(find("assistantStepsHeader").visible, "The steps fold once the answer arrives");
      compare(find("assistantStepsSummary").text, "2 étapes · 6 s");
      verify(!find("assistantActivity").visible);
      verify(find("assistantStep") === null || !find("assistantStep").visible, "Folded steps are hidden");

      wait(100); // the history settles its scroll position after the reply grows
      mouseClick(find("assistantStepsToggle"));
      tryVerify(() => find("assistantStep") !== null && find("assistantStep").visible, 500, "Clicking the summary opens the steps");
      verify(find("assistantStepsThought").visible, "The reasoning fold appears with the steps");
      verify(!find("assistantStepsThoughtBody").visible);
      wait(100);
      mouseClick(find("assistantStepsThoughtToggle"));
      verify(find("assistantStepsThoughtBody").visible, "The reasoning opens on demand");
      const rows = findAll(panel, "assistantStep");
      compare(rows.length, 3);
      const mailDetail = findChild(rows[1], "assistantStepDetail");
      verify(!mailDetail.visible, "Commands are hidden by default");
      wait(100);
      mouseClick(findChild(rows[1], "assistantStepLabel"));
      verify(mailDetail.visible, "Clicking a step shows its exact command");
      compare(mailDetail.text, "in:inbox");
      stream(3, [store.message("a", "assistant", "Réponse finale.", Object.assign({state: "complete", thinking: false,
        steps: [steps[2], steps[2], Object.assign({}, steps[2], {status: "done"})], durationMs: 6200}, thought))]);
      tryVerify(() => findAll(panel, "assistantStepLabel").length === 3, 500);
      compare(findAll(panel, "assistantStepLabel").map(label => label.text).join(" | "),
        "Liste les captures | Liste les captures · essai 2 | Liste les captures · essai 3", "Retries with the same summary are numbered");
      wait(100);
      mouseClick(find("assistantStepsToggle"));
      verify(findAll(panel, "assistantStep").length === 0, "Clicking the summary again folds the steps");
    }
    function test_pasted_images_are_sent_and_images_show_in_bubbles() {
      const logo = "file://" + Quickshell.shellDir + "/../features/assistant/assets/qwen/logo.png";
      keyClick(Qt.Key_V, Qt.ControlModifier | Qt.ShiftModifier);
      compare(store.pending("pasteImage").length, 1, "Ctrl+Shift+V asks the backend for the clipboard image");
      store.respond("pasteImage", {path: "/state/attachments/image-1.png", url: logo});
      tryVerify(() => find("assistantPendingImages").visible, 500, "The pasted image waits above the text");
      verify(find("assistantAction").enabled, "An image alone can be sent");
      keyClick(Qt.Key_Return);
      compare(store.pending("send").length, 1);
      compare(store.pending("send")[0].params.images.join(), "/state/attachments/image-1.png");
      compare(store.pending("send")[0].params.text, "");
      compare(store.pendingImages.length, 0, "Sending empties the pending images");
      store.respond("send", {messageID: "u"});

      stream(1, [
        store.message("u", "user", "", {images: [logo]}),
        store.message("a", "assistant", "Voilà ton smiley.", {images: [logo]})
      ]);
      const pictures = () => findAll(panel, "assistantImagePicture");
      tryVerify(() => pictures().length === 2 && pictures().every(p => p.status === Image.Ready), 2000, "Both bubbles show their image");
      verify(!findChild(panel.itemFor(0), "assistantMessageBody").visible, "An image without text has no empty text line");
      verify(findChild(panel.itemFor(1), "assistantMessageBody").visible);
      const replyImage = findChild(panel.itemFor(1), "assistantImage");
      const replyBody = findChild(panel.itemFor(1), "assistantMessageBody");
      verify(replyImage.mapToItem(panel, 0, 0).y > replyBody.mapToItem(panel, 0, 0).y, "The agent's image follows its text");
      wait(150);
      mouseClick(replyImage);
      compare(opened[opened.length - 1], logo, "A click opens the image in the default viewer");

      // With a host photo window, the click opens the full-monitor viewer.
      panel.externalViewer = true;
      const count = opened.length, other = logo + "?second";
      stream(2, [store.message("u", "user", "", {images: [logo]}),
        store.message("a", "assistant", "Voilà.", {images: [other]})]);
      tryVerify(() => pictures().length === 2 && findChild(panel.itemFor(1), "assistantImagePicture").source.toString() === other);
      wait(150);
      mouseClick(findChild(panel.itemFor(1), "assistantImage"));
      verify(panel.viewerOpen, "The image opens in the photo viewer");
      compare(opened.length, count, "…and no longer in the default viewer");
      compare(panel.viewerAttachment.srcURL, other); compare(panel.viewerAttachment.type, "image");
      compare(panel.viewerAttachment.fileName, "logo.png");
      panel.stepViewer(1); compare(panel.viewerAttachment.srcURL, other, "The last image stays");
      panel.stepViewer(-1); compare(panel.viewerAttachment.srcURL, logo, "h shows the previous image of the conversation");
      panel.closeViewer(); verify(!panel.viewerOpen); compare(panel.viewerAttachment, null);
      panel.openImage(logo, [logo]); verify(panel.viewerOpen);
      panel.closeViewer();
      keyClick(Qt.Key_H, Qt.ControlModifier); keyClick(Qt.Key_K); compare(panel.messageIndex, 1);
      keyClick(Qt.Key_O); verify(panel.viewerOpen, "o opens the selected message's image");
      compare(panel.viewerAttachment.srcURL, other);
      panel.active = false; verify(!panel.viewerOpen, "Closing the chat closes the viewer");
      panel.active = true; panel.externalViewer = false;
    }
    function test_message_keys_copy_source_and_open_links() {
      stream(1, [store.message("u", "user", "Lien ?"),
        store.message("a", "assistant", "Voir **ceci**", {html: '<p>Voir <a href="https://example.test/?a=1&amp;b=2">ceci</a></p>'})]);
      keyClick(Qt.Key_H, Qt.ControlModifier);
      verify(!panel.composer.activeFocus);
      keyClick(Qt.Key_K); compare(panel.messageIndex, 1);
      keyClick(Qt.Key_Y); compare(copied[0], "Voir **ceci**");
      keyClick(Qt.Key_L); compare(opened[0], "https://example.test/?a=1&b=2");
      keyClick(Qt.Key_K); compare(panel.messageIndex, 0);
      keyClick(Qt.Key_Return); verify(panel.composer.activeFocus); compare(panel.messageIndex, -1);
    }
    function test_search_loads_older_pages_until_the_match() {
      store.applySnapshot(snapshot(1, [store.message("new", "user", "récent")], {hasMore: true, oldestCursor: "1"}));
      keyClick(Qt.Key_Slash, Qt.ControlModifier);
      tryVerify(() => find("assistantSearchField").activeFocus);
      find("assistantSearchField").text = "ancien";
      keyClick(Qt.Key_Return);
      compare(store.pending("search").length, 1);
      store.respond("search", {ids: ["old"]});
      compare(store.pending("messages").length, 1); compare(store.pending("messages")[0].params.cursor, "1");
      store.respond("messages", {items: [store.message("old", "user", "ancien message", {timestamp: "2026-11-11T10:00:00Z"})], hasMore: false, oldestCursor: "0", revision: 1, resetRevision: 0});
      compare(store.messages[0].id, "old");
      tryCompare(panel, "messageIndex", 0);
      compare(find("assistantSearchCount").text, "1 / 1");
      keyClick(Qt.Key_Escape); verify(!panel.searchOpen);
    }
    function test_spelling_correction_applies_only_to_unchanged_draft() {
      store.draftText = "Les fille"; panel.composer.cursorPosition = panel.composer.length;
      keyClick(Qt.Key_Tab, Qt.ControlModifier | Qt.AltModifier);
      compare(store.pending("correctText").length, 1); compare(store.pending("correctText")[0].params.text, "Les fille");
      const id=store.pending("correctText")[0].params.reportId;
      store.respond("correctText", {reportId:id,text: "Les filles", edits: [{start: 4, end: 9, replacement: "filles"}]});
      compare(store.draftText,"Les fille");
      store.acceptLine(JSON.stringify({event:"correctionChanged",data:{id:id,provider:"qwen",state:"accepted"}}));
      store.dismissCorrection();panel.compose();
      compare(store.draftText, "Les filles"); compare(store.pending("send").length, 0);
      keyClick(Qt.Key_Tab, Qt.ControlModifier | Qt.AltModifier | Qt.ShiftModifier);
      compare(store.draftText, "Les fille");
    }
    function test_correction_report_highlights_and_explains_without_notice() {
      store.acceptLine(JSON.stringify({event:"correctionChanged",data:{id:"c1",provider:"gemini",state:"applied",
        html:'<p>Les <span style="color:#ed8796;font-weight:600">filles</span> sont <span style="color:#ed8796;font-weight:600">allées</span> au cinéma.</p>',
        explanations:[{from:"fille",to:"filles",reason:"Avec « les », le nom est au pluriel."},{from:"aller",to:"allées",reason:"Avec être, le participe passé s’accorde avec le sujet féminin pluriel."}]}}));
      verify(panel.showingCorrection);compare(panel.notice,"");
      verify(find("assistantCorrectionLogo").source.toString().endsWith("usage/icons/gemini.svg"));
      verify(!find("assistantCorrectionStatus").visible);
      const text=findChild(panel,"assistantCorrectedText");verify(text.visible);verify(text.text.includes("#ed8796"));
      wait(100);const screenshot=Quickshell.env("QS_CORRECTION_SCREENSHOT");if(screenshot)grabImage(panel).save(screenshot);
    }
    function test_correction_opens_immediately_and_stays_dismissed() {
      const controller = create("../shell/AssistantController.qml", fixture,
        {assistantData: store, focusedMonitor: "eDP-1", availableMonitors: ["eDP-1"]});
      let presentations = 0;
      store.correctionPresented.connect(() => ++presentations);
      try {
        const report = {id:"pending-correction",provider:"qwen",state:"running",source:"Les fille <exemple>"};
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:report}));
        verify(controller.visible); verify(controller.passive); compare(controller.focusSerial,0);
        verify(panel.showingCorrection);
        compare(find("assistantCorrectionReport").color.toString(),"#000000");
        verify(find("assistantCorrectionProgress").running);
        verify(find("assistantCorrectionLogo").source.toString().endsWith("assets/qwen/logo.png"));
        verify(!find("assistantCorrectionStatus").visible);
        const editor=find("assistantCorrectedText");
        compare(editor.getText(0,editor.length),"Les fille <exemple>");
        wait(100);
        const screenshot=Quickshell.env("QS_CORRECTION_LOADING_SCREENSHOT");
        if(screenshot)grabImage(panel).save(screenshot);
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:Object.assign({},report,{state:"ready",html:"<p>Les filles &lt;exemple&gt;</p>"})}));
        compare(presentations,1);verify(!find("assistantCorrectionProgress").running);
        verify(!find("assistantCorrectionStatus").visible);
        compare(editor.getText(0,editor.length),"Les filles <exemple>");
        controller.hide();verify(!controller.visible);compare(store.correction,null);
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:Object.assign({},report,{state:"applied",html:"<p>Les filles</p>"})}));
        verify(!controller.visible);compare(store.correction,null);compare(presentations,1);
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:Object.assign({},report,{id:"next-correction"})}));
        verify(controller.visible);compare(presentations,2);
        controller.show();verify(!controller.passive);compare(store.correction,null);
      } finally {controller.destroy();wait(0);}
    }
    function test_correction_previews_its_own_draft_until_enter() {
      const controller=create("../shell/AssistantController.qml",fixture,{assistantData:store,focusedMonitor:"eDP-1",availableMonitors:["eDP-1"]});
      try {
        store.draftText="Les fille";panel.composer.cursorPosition=panel.composer.length;
        panel.correctSpelling();verify(panel.correctingSpelling);
        const id=store.pending("correctText")[0].params.reportId;
        const report={id:id,provider:"qwen",state:"running",source:"Les fille"};
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:report}));
        verify(panel.showingCorrection);verify(controller.visible);
        keyClick(Qt.Key_Return);compare(store.pending("decideCorrection").length,0);
        store.respond("correctText",{reportId:id,text:"Les filles",edits:[{start:4,end:9,replacement:"filles"}]});
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:Object.assign({},report,{state:"ready",explaining:true,html:"<p>Les filles</p>",explanations:[]})}));
        compare(store.draftText,"Les fille");verify(panel.correctingSpelling);
        verify(find("assistantCorrectionProgress").running);
        const preview=find("assistantCorrectedText");compare(preview.getText(0,preview.length),"Les filles");
        keyClick(Qt.Key_Return);compare(store.pending("decideCorrection")[0].params.status,"accept");
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:Object.assign({},report,{state:"accepted"})}));
        compare(store.draftText,"Les filles");verify(!panel.correctingSpelling);verify(!controller.visible);
        compare(store.pending("finishCorrection")[0].params.status,"applied");compare(store.pending("send").length,0);
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:Object.assign({},report,{state:"ready",explaining:false,html:"<p>Les filles</p>"})}));
        verify(!controller.visible);compare(store.correction,null);
      } finally {controller.destroy();wait(0);}
    }
    function test_escape_keeps_original_even_if_the_result_arrives_late() {
      const controller=create("../shell/AssistantController.qml",fixture,{assistantData:store,focusedMonitor:"eDP-1",availableMonitors:["eDP-1"]});
      try {
        store.draftText="Les fille";panel.correctSpelling();
        const id=store.pending("correctText")[0].params.reportId;
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:{id:id,provider:"qwen",state:"running",source:"Les fille"}}));
        keyClick(Qt.Key_Escape);compare(store.pending("decideCorrection")[0].params.status,"reject");
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:{id:id,provider:"qwen",state:"dismissed"}}));
        verify(!controller.visible);verify(!panel.correctingSpelling);
        store.respond("correctText",{reportId:id,text:"Les filles",edits:[{}]});
        compare(store.draftText,"Les fille");compare(store.pending("send").length,0);
      } finally {controller.destroy();wait(0);}
    }
    function test_zoom_and_composer_expansion() {
      const size = store.textSize;
      keyClick(Qt.Key_Equal, Qt.ControlModifier); compare(store.textSize, size + 2);
      keyClick(Qt.Key_0, Qt.ControlModifier); compare(store.textSize, 18);
      const composer = find("assistantComposerSurface"), before = composer.height;
      const bottom = () => composer.mapToItem(panel, 0, composer.height).y;
      const restingBottom = bottom();
      keyClick(Qt.Key_Space, Qt.ControlModifier);
      tryVerify(() => composer.height > before + 300);
      tryVerify(() => Math.abs(bottom() - restingBottom) < 0.5, 1000, "The composer grows upward only");
      keyClick(Qt.Key_Space, Qt.ControlModifier);
      tryCompare(composer, "height", before);
    }
    function test_empty_conversation_shows_tinted_gemini_mark() {
      compare(store.conversation, "gemini");
      compare(store.title, "Gemini");
      verify(find("assistantModelCard").visible, "An empty conversation shows the model card");
      verify(find("assistantModelLogo").source.toString().includes(encodeURIComponent("rgb(183,189,248)")));
    }
    function test_ctrl_l_sets_gemini_thinking_from_green_to_red() {
      const dot = find("assistantThinkingDot"), surface = find("assistantComposerSurface");
      verify(dot.visible);
      const dotX = dot.mapToItem(panel, 0, 0).x, surfaceRight = surface.mapToItem(panel, surface.width, 0).x;
      verify(dotX > surfaceRight, "The dot sits right of a shorter composer");
      fuzzyCompare(dot.mapToItem(panel, 0, dot.height / 2).y, find("assistantAction").mapToItem(panel, 0, 20).y, 1, "Centered on the buttons");
      // Gemini starts in green Hydrogen fast mode (low) and toggles to red Neon deep mode (xhigh).
      store.draftText = "abc";
      compare(store.thinkingLevel, "low"); compare(String(dot.color), "#a6da95");
      compare(store.modelLabel, "Gemini 4 Hydrogen · Fast");
      const colors = [];
      for (let i = 0; i < 2; ++i) { keyClick(Qt.Key_L, Qt.ControlModifier); colors.push(store.thinkingLevel + " " + store.thinkingColor); }
      compare(store.draftText, "abc", "Ctrl+L never types an l");
      compare(colors.join(", "), "xhigh #ed8796, low #a6da95");
      // A streamed snapshot sent before the change cannot bring the old level back.
      keyClick(Qt.Key_L, Qt.ControlModifier);
      compare(store.thinkingLevel, "xhigh");
      compare(store.modelLabel, "Gemini 4 Neon · Deep");
      stream(1, [], {thinkingLevel: "low"});
      compare(store.thinkingLevel, "xhigh");
      // Respond to the 3 queued setThinking calls; refuse the last one to verify rollback.
      for (let i = 0; i < 2; ++i) store.respond("setThinking", snapshot(i + 2, undefined, {thinkingLevel: "low"}));
      store.respond("setThinking", null, {message: "Could not save the thinking level."});
      compare(store.thinkingLevel, "low");
      keyClick(Qt.Key_L, Qt.ControlModifier);
      compare(store.thinkingLevel, "xhigh");
      compare(store.pending("select").length, 0, "Ctrl+L never switches the model");
      compare(store.pending("setThinking").pop().params.conversation, "gemini");
      compare(find("assistantNoticeText").text, "Mode · Neon · Deep");
      mouseClick(dot);
      compare(store.thinkingLevel, "low", "A click toggles back to fast Hydrogen");
      compare(find("assistantNoticeText").text, "Mode · Hydrogen · Fast");
    }
    function test_ctrl_tab_switches_between_gemini_and_qwen() {
      store.draftText = "pour Gemini";
      stream(1, [store.message("g", "assistant", "Réponse Gemini")]);
      keyClick(Qt.Key_Tab, Qt.ControlModifier);
      compare(store.draftText, "pour Gemini", "Ctrl+Tab never types a tab");
      const saved = store.pending("saveDraft").pop();
      compare(saved.params.conversation, "gemini"); compare(saved.params.text, "pour Gemini", "The draft stays with Gemini");
      compare(store.pending("select")[0].params.conversation, "qwen");
      compare(find("assistantNoticeText").text, "Model · Qwen 4");
      store.respond("select", snapshot(2, [], {conversation: "qwen", draft: "pour Qwen", thinkingLevel: "off", thinkingLevels: ["off", "high"]}));
      compare(store.conversation, "qwen"); compare(store.title, "Qwen 4"); compare(store.modelLabel, "Qwen 4 · Local · Fast");
      compare(store.messages.length, 0, "Gemini's messages leave with it");
      compare(store.draftText, "pour Qwen", "Qwen's draft comes back");
      verify(find("assistantModelLogo").source.toString().includes(encodeURIComponent("rgb(145,215,227)")), "The Qwen mark in Sky");
      const dot = find("assistantThinkingDot");
      verify(dot.visible, "Qwen has its own dot");
      compare(dot.color, Qt.color("#a6da95"), "Green without reasoning");
      keyClick(Qt.Key_L, Qt.ControlModifier);
      compare(store.pending("setThinking").pop().params, {conversation: "qwen", level: "high"});
      compare(store.thinkingLevel, "high"); compare(store.modelLabel, "Qwen 4 · Local · Thinking");
      compare(dot.color, Qt.color("#ed8796"), "Red with reasoning");
      compare(find("assistantNoticeText").text, "Mode · Thinking");
      // A late Gemini snapshot never shows in Qwen's conversation.
      stream(3, [store.message("g2", "assistant", "Encore Gemini")]);
      compare(store.messages.length, 0);
      store.draftText = "Salut Qwen";
      keyClick(Qt.Key_Return);
      compare(store.pending("send")[0].params.conversation, "qwen");
      keyClick(Qt.Key_Backtab, Qt.ControlModifier | Qt.ShiftModifier);
      compare(store.pending("select")[0].params.conversation, "gemini", "Ctrl+Shift+Tab goes back");
      store.respond("select", snapshot(4, [store.message("g", "assistant", "Réponse Gemini")], {draft: "pour Gemini"}));
      compare(store.title, "Gemini"); verify(find("assistantThinkingDot").visible);
      compare(store.messages.length, 1);
    }
    function test_composer_buttons_stay_centered_at_every_text_size() {
      const surface = find("assistantComposerSurface"), reset = find("assistantReset"), action = find("assistantAction");
      const dot = find("assistantThinkingDot");
      for (const size of [14, 18, 22, 26, 30]) {
        store.setTextSize(size); wait(30);
        const r = reset.mapToItem(surface, 0, 0), a = action.mapToItem(surface, 0, 0);
        fuzzyCompare(surface.radius, surface.height / 2, 0.01, "A single line stays a capsule at " + size);
        fuzzyCompare(r.y, surface.height - r.y - reset.height, 1, "Reset centered vertically at " + size);
        fuzzyCompare(r.x, r.y, 1, "Reset concentric with the round end at " + size);
        fuzzyCompare(surface.width - a.x - action.width, a.y, 1, "Send concentric with the round end at " + size);
        fuzzyCompare(dot.mapToItem(surface, 0, dot.height / 2).y, surface.height / 2, 1, "The dot follows at " + size);
      }
      store.setTextSize(18);
    }
    function test_typing_across_wrap_at_large_text_sizes_never_oscillates() {
      panel.compose();
      const surface = find("assistantComposerSurface");
      for (const size of [18, 20, 22, 24, 28, 32]) {
        store.setTextSize(size); wait(20);
        panel.composer.text = "";
        const widthAtOneLine = panel.composer.width;
        for (let i = 0; i < 160; ++i)
          panel.composer.insert(panel.composer.length, i % 7 === 6 ? " " : "a");
        wait(20);
        verify(panel.composer.lineCount >= 2, "Text wraps cleanly at " + size);
        fuzzyCompare(panel.composer.width, widthAtOneLine, 0.5, "Wrapping never changes composer width at " + size);
        verify(!surface.oneLine, "Multi-line state settles cleanly at " + size);
      }
      store.setTextSize(18);
    }
    function test_caret_stays_solid_while_typing() {
      panel.compose();
      const caret = find("assistantComposerCursor");
      verify(caret);
      caret.blinkOn = false;
      keyClick(Qt.Key_A);
      verify(caret.blinkOn, "Typing shows the caret");
    }
        function test_streaming_follows_until_the_user_scrolls_up() {
      const history = find("assistantHistory");
      let text = "Début";
      stream(1, [store.message("u", "user", "Q"), store.message("a", "assistant", text, {state: "generating"})], {generating: true});
      function grow(revision) {
        text += "<br/>ligne " + revision;
        stream(revision, [store.message("a", "assistant", text, {state: "generating"})], {generating: true});
        wait(20);
      }
      for (let i = 2; i < 50; ++i) grow(i);
      verify(history.contentHeight > history.height * 2);
      fuzzyCompare(history.contentY, history.contentHeight - history.height, 1, "Streaming stays at the end");
      mouseWheel(history, history.width / 2, history.height / 2, 0, 360);
      tryVerify(() => !panel.pinLatest && history.contentY < history.contentHeight - history.height - 100);
      wait(300); // let the wheel glide settle
      const reading = history.contentY;
      for (let i = 50; i < 55; ++i) grow(i);
      fuzzyCompare(history.contentY, reading, 1, "Reading position is kept while the reply grows");
      for (let n = 0; n < 40 && !panel.pinLatest; ++n) { mouseWheel(history, history.width / 2, history.height / 2, 0, -360); wait(30); }
      verify(panel.pinLatest, "Returning to the end resumes following");
      for (let i = 55; i < 60; ++i) grow(i);
      fuzzyCompare(history.contentY, history.contentHeight - history.height, 1);
    }
        function test_activity_line_follows_the_agent_until_text_then_resumes_for_tools() {
      // Only the reply: findChild returns the first bubble of the history.
      stream(1, [store.message("a", "assistant", "…", {state: "generating", thinking: true})], {generating: true});
      const line = find("assistantActivity");
      verify(line !== null && line.visible);
      compare(find("assistantActivityLabel").text, "Réflexion…", "A neutral line until the agent says more");
      verify(!find("assistantMessageBody").visible || find("assistantMessageBody").html === "", "The placeholder is hidden");
      tryVerify(() => findChild(panel, "assistantAvatar").scale !== 1, 2000, "The avatar breathes");
      stream(2, [store.message("a", "assistant", "Bonjour", {state: "generating", thinking: false})], {generating: true});
      tryVerify(() => !find("assistantActivity").visible);
      stream(3, [store.message("a", "assistant", "…", {state: "generating", thinking: true,
        steps: [{kind: "note", summary: "Bonjour", status: "done"}, {kind: "file", summary: "Liste le dossier", detail: "ls", status: "running"}]})], {generating: true});
      tryVerify(() => find("assistantStep") !== null && find("assistantStep").visible, 1000, "A tool call reopens the steps");
      verify(!find("assistantActivity").visible, "A running step already says what happens");
      stream(4, [store.message("a", "assistant", "Bonjour", {state: "complete", thinking: false,
        steps: [{kind: "note", summary: "Bonjour", status: "done"}, {kind: "file", summary: "Liste le dossier", detail: "ls", status: "done"}]})]);
      tryVerify(() => !find("assistantActivity").visible);
      compare(findChild(panel, "assistantAvatar").scale, 1);
    }
        function test_notch_grows_from_the_bottom_edge_and_folds_back() {
      panel.active = false;
      notch = create("../bar/BottomNotch.qml", window.contentItem,
        {calendar: calendar, assistant: assistant, panelWindow: null, monitorName: "eDP-1",
         availableWidth: 1400, availableHeight: 940, windowFocused: true});
      notch.anchors.bottom = window.contentItem.bottom;
      notch.anchors.horizontalCenter = window.contentItem.horizontalCenter;
      const compactWidth = notch.width, compactHeight = notch.height;
      compare(compactHeight, notch.compactHeight);
      verify(findChild(notch, "calendarNotch").visible);
      const pointer = findChild(notch, "calendarNotchPointer");
      mouseClick(pointer, pointer.width / 2, pointer.height / 2, Qt.RightButton);
      verify(assistant.visible); verify(notch.active);
      // Monotone growth on both axes, bottom edge fixed.
      let previous = notch.height;
      tryVerify(() => { verify(notch.height >= previous); previous = notch.height; return notch.height === notch.compactHeight + notch.panelHeight; }, 1000);
      compare(notch.width, notch.panelWidth + 2 * notch.openCorner);
      compare(notch.mapToItem(window.contentItem, 0, notch.height).y, window.height);
      // The date, time and weather row stays along the edge, under the chat.
      const clock = findChild(notch, "calendarNotch");
      verify(clock.visible); compare(clock.opacity, 1);
      compare(clock.mapToItem(window.contentItem, 0, clock.height).y, window.height);
      const chat = findChild(notch, "assistantChatSurface");
      verify(chat.mapToItem(window.contentItem, 0, chat.height).y <= clock.mapToItem(window.contentItem, 0, 0).y + 1, "The chat sits above the clock row");
      tryCompare(findChild(notch, "assistantPanel"), "opacity", 1);
      assistant.hide();
      tryCompare(notch, "height", compactHeight, 1000);
      compare(notch.width, compactWidth);
      tryCompare(notch, "presented", false);
      verify(findChild(notch, "calendarNotch").visible);
    }
    function test_correction_notch_fits_content_and_scrolls_long_reports() {
      panel.active = false;
      notch = create("../bar/BottomNotch.qml", window.contentItem,
        {calendar:calendar,assistant:assistant,panelWindow:null,monitorName:"eDP-1",availableWidth:1400,availableHeight:940});
      notch.anchors.bottom = window.contentItem.bottom;
      assistant.passive = true;
      const update = report => store.acceptLine(JSON.stringify({event:"correctionChanged",data:report}));
      const shortReport = {id:"sized-report",provider:"qwen",state:"applied",
        html:"<p>Les filles sont allées au cinéma.</p>",
        explanations:[{from:"fille",to:"filles",reason:"Avec « les », le nom est au pluriel."},
          {from:"aller",to:"allées",reason:"Avec être, le participe passé s’accorde avec le sujet féminin pluriel."}]};
      try {
        update({id:"sized-report",provider:"qwen",state:"running",source:"Les fille sont aller au cinéma."});
        assistant.visible = true;
        const report = findChild(notch,"assistantCorrectionReport");
        const scroll = findChild(notch,"assistantCorrectionScroll");
        tryVerify(() => notch.height === notch.compactHeight + Math.ceil(report.implicitHeight));
        verify(notch.height < 250,"The loading panel fits a short source");
        const loadingHeight = notch.height;
        update(shortReport);
        tryVerify(() => notch.height > loadingHeight && notch.height === notch.compactHeight + Math.ceil(report.implicitHeight));
        verify(notch.height < 400,"A short correction leaves the rest of the screen free");
        verify(scroll.contentHeight <= scroll.availableHeight + 1,"The full report fits without scrolling");
        compare(notch.mapToItem(window.contentItem,0,notch.height).y,window.height);
        const wideHeight = notch.height;
        notch.availableWidth = 480;
        tryVerify(() => notch.height > wideHeight && notch.height === notch.compactHeight + Math.ceil(report.implicitHeight));
        notch.availableWidth = 1400;
        tryCompare(notch,"height",wideHeight);
        const screenshot=Quickshell.env("QS_CORRECTION_COMPACT_SCREENSHOT");
        if(screenshot)grabImage(notch).save(screenshot);
        update(Object.assign({},shortReport,{html:"<p>Une longue correction.</p>".repeat(90)}));
        tryCompare(notch,"height",notch.maximumHeight);
        verify(scroll.contentHeight > scroll.availableHeight,"Long reports scroll inside the capped panel");
        compare(notch.mapToItem(window.contentItem,0,notch.height).y,window.height);
        update(shortReport);
        tryCompare(notch,"height",wideHeight);
        store.dismissCorrection();
        tryCompare(notch,"height",notch.maximumHeight,1000,"The conversation keeps its existing height");
      } finally {assistant.visible=false;assistant.passive=false;}
    }
    function test_line_above_the_clock_only_while_gemini_drives_chrome() {
      panel.active = false;
      const controller = create("../shell/AssistantController.qml", fixture,
        {assistantData: store, focusedMonitor: "eDP-1", availableMonitors: ["eDP-1"]});
      notch = create("../bar/BottomNotch.qml", window.contentItem,
        {calendar: calendar, assistant: controller, panelWindow: null, monitorName: "eDP-1",
         availableWidth: 1400, availableHeight: 940, windowFocused: true});
      notch.anchors.bottom = window.contentItem.bottom;
      const clock = findChild(notch, "calendarNotch");
      const label = () => findChild(notch, "assistantCompactLabel");
      const lineHeight = notch.compactHeight + notch.lineHeight;
      const chrome = (id, activity, extra) => store.message(id, "assistant", "…", Object.assign({state: "generating", thinking: true, activity: activity,
        steps: [{kind: "note", summary: "J’ouvre la page.", status: "done"}, {kind: "browser", action: "navigate", summary: "Ouvre la page", detail: "{}", status: "done"}]}, extra || {}));
      const done = id => store.message(id, "assistant", "Voilà.", {state: "complete", thinking: false});
      const clockAtTheBottom = () => {
        verify(clock.visible && clock.opacity > 0.99, "The clock row stays");
        compare(clock.mapToItem(window.contentItem, 0, clock.height).y, window.height);
      };
      const lined = () => { tryCompare(notch, "height", lineHeight, 1000); compare(notch.width, notch.compactWidth, "The line does not widen the notch"); clockAtTheBottom(); };
      const full = message => { tryCompare(notch, "height", notch.maximumHeight, 1000, message); verify(controller.visible && !controller.compact); clockAtTheBottom(); };
      const closed = message => { tryCompare(notch, "height", notch.compactHeight, 1000, message); verify(!controller.compact); };

      // Chat closed: Gemini driving Chrome shows the line above the clock.
      stream(1, [store.message("u", "user", "Ouvre la météo"), chrome("a", "Je cherche la ville")], {generating: true});
      verify(!controller.visible && controller.compact);
      lined();
      verify(!notch.active && !notch.wantsKeyboard, "No keyboard nor dimming for the line");
      compare(label().text, "Ouvre la page", "The last Chrome action stays, not the reasoning after it");
      compare(findChild(notch, "assistantCompactAction").name, "globe");
      verify(Qt.colorEqual(findChild(notch, "assistantCompactAction").color, "#7dc4e4"), "Navigation is Sapphire");
      compare(findChild(notch, "assistantCompactStatus").name, "check", "A finished action shows its check");
      verify(!findChild(notch, "assistantChatSurface").visible);
      const screenshot = Quickshell.env("QS_COMPACT_SCREENSHOT");
      if (screenshot) { wait(300); grabImage(notch).save(screenshot); }
      stream(2, [chrome("a", "Clique", {thinking: false, permission: {requestId: "p", title: "Click", options: [{id: "allow", kind: "allow_once"}]}})], {generating: true});
      verify(label().text.indexOf("Cmd+I") >= 0, "A permission while closed points to Cmd+I");
      // Cmd+I opens the chat, which stays open for this reply; Cmd+I folds it again.
      controller.toggle("eDP-1");
      full("Cmd+I opens the chat");
      stream(3, [chrome("a", "Défile")], {generating: true});
      verify(!controller.compact, "Opened during this reply: it stays open");
      controller.toggle("eDP-1");
      verify(controller.visible && controller.compact, "Cmd+I folds the chat while Gemini drives Chrome");
      lined();
      controller.toggle("eDP-1");
      full("and opens it again");
      // Without Chrome, Cmd+I closes the chat, and no line remains.
      stream(4, [done("a")]);
      full("The answer keeps the chat open");
      controller.toggle("eDP-1");
      verify(!controller.visible);
      closed("Closed outside a Chrome reply: no line");

      // Closed: the line during the reply, then the chat opens on its answer.
      stream(5, [store.message("u2", "user", "Et samedi ?"), chrome("b", "Ouvre samedi")], {generating: true});
      lined();
      stream(6, [done("b")]);
      full("The end of the Chrome reply opens the chat");
      // Open: a new Chrome reply folds it; a click opens it; a permission keeps it open.
      stream(7, [store.message("u3", "user", "Et dimanche ?"), chrome("c", "Ouvre dimanche")], {generating: true});
      verify(controller.compact);
      lined();
      const expand = findChild(notch, "assistantCompactExpand");
      mouseClick(expand, expand.width / 2, expand.height / 2);
      full("A click opens the chat");
      stream(8, [store.message("u4", "user", "Et lundi ?"), chrome("d", "Clique", {thinking: false,
        permission: {requestId: "p2", title: "Click", options: [{id: "allow", kind: "allow_once"}]}})], {generating: true});
      verify(!controller.compact, "Permissions need the full chat");
      // Closed during the reply: the line stays until the answer opens the chat.
      controller.hide();
      verify(controller.compact);
      lined();
      stream(9, [done("d")]);
      full("The answer opens the chat again");
      controller.hide();
      closed("And once closed, nothing stays above the clock");
      tryCompare(notch, "presented", false);
      controller.destroy();
    }
    function test_passive_correction_notch_does_not_claim_keyboard() {
      notch = create("../bar/BottomNotch.qml", window.contentItem,
        {calendar:calendar,assistant:assistant,panelWindow:null,monitorName:"eDP-1",availableWidth:1400,availableHeight:940,windowFocused:false});
      const source=Qt.createQmlObject('import QtQuick; TextInput { text: "Les fille" }',window.contentItem);
      try {
        source.forceActiveFocus();
        store.acceptLine(JSON.stringify({event:"correctionChanged",data:{id:"passive",provider:"qwen",state:"running",source:"Les fille"}}));
        assistant.passive=true;assistant.visible=true;
        tryVerify(()=>notch.active);wait(100);
        verify(source.activeFocus,"Opening the preview keeps focus in the source");
        verify(!notch.chatFocused);
        verify(notch.wantsKeyboard,"A deliberate click may focus the review for Enter/Escape");
      } finally {assistant.visible=false;assistant.passive=false;source.destroy();}
    }
  }
}
