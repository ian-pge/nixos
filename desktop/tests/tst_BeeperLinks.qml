import QtQuick
import QtTest
import Quickshell

ShellRoot {
  id: fixture
  property var message: null
  property var format: null
  property var opened: []
  readonly property string localImage: "file://" + Quickshell.shellDir + "/fixtures/sticker.webp"
  readonly property string firstUrl: "https://youtu.be/ABCDEFGHIJK?si=sharing-parameter"
  readonly property string secondUrl: "https://youtu.be/LMNOPQRSTUV?si=another-parameter"
  Component.onCompleted: format = Qt.createQmlObject('import QtQml; import "file://' + Quickshell.shellDir + '/../features/messenger/BeeperFormat.js" as F; QtObject { property var library: F }', fixture).library
  Window { id: window; visible: true; width: 900; height: 700; color: "#181926" }
  SignalSpy { id: copied; target: fixture.message; signalName: "copyLinkRequested" }
  TestResult { id: results }
  TestCase {
    name: "BeeperLinks"
    when: window.visible && fixture.format !== null
    function init() { fixture.opened = []; }
    function cleanup() { if (results.failed) console.error("FAILED", qtest_results.functionName); if (message) { message.destroy(); message = null; wait(0); } }
    function cleanupTestCase() { console.log("BeeperLinks: " + results.passCount + " passed, " + results.failCount + " failed"); Qt.callLater(() => Qt.exit(results.failCount ? 1 : 0)); }
    function show(text, links = [], data = null, render = true) {
      const component = Qt.createComponent("file://" + Quickshell.shellDir + "/../features/messenger/BeeperMessage.qml");
      compare(component.status, Component.Ready, component.errorString());
      message = component.createObject(window.contentItem, {x: 20, y: 20, width: 850, networkAccent: "#a6da95",
        beeperData: data ? Object.assign({quote: () => ({state: "missing"})}, data) : null, renderMedia: render,
        message: {id: "links", isSender: true, text: text, links: links},
        linkOpener: url => { fixture.opened = fixture.opened.concat([url]); }});
      verify(message !== null); wait(30); copied.clear();
    }
    function descendants(item, name) {
      let items = [];
      for (const child of item.children || []) {
        if (child.objectName === name) items.push(child);
        items = items.concat(descendants(child, name));
      }
      return items;
    }
    function test_plain_urls_become_video_cards_in_message_order() {
      const original = "Regarde ces vidéos dans cet ordre\n\n\n" + fixture.firstUrl + "\n\n\net\n\n\n" + fixture.secondUrl;
      show(original, [], null, false);
      compare(message.plainBody, original, "Copy/edit keeps the exact original message");
      compare(message.linkedParts.map(part => part.kind), ["text", "link", "text", "link"]);
      const cards = descendants(message, "beeperMessageLink"); compare(cards.length, 2);
      for (const card of cards) card.renderEnabled = false;
      message.renderMedia = true;
      compare(cards[0].link.url, fixture.firstUrl); compare(cards[1].link.url, fixture.secondUrl);
      compare(findChild(cards[0], "beeperLinkTitle").text, "Vidéo YouTube");
      compare(findChild(cards[0], "beeperLinkAddress").text, "youtu.be/ABCDEFGHIJK");
      verify(cards[0].mapToItem(message, 0, 0).y < cards[1].mapToItem(message, 0, 0).y);
      verify(message.height - cards[0].height - cards[1].height < 150, "Blank lines around URLs must not inflate the bubble");
      verify(!findChild(message, "messageBody").visible);
      mouseClick(cards[0]); compare(fixture.opened, [fixture.firstUrl]);
    }
    function test_youtube_aliases_share_one_thumbnail_and_keep_the_shared_target() {
      const liveID = Quickshell.env("BEEPER_TEST_YOUTUBE_ID"), id = liveID || "ABCDEFGHIJK";
      const url = "https://youtu.be/" + id + "?t=42";
      const canonical = "https://www.youtube.com/watch?v=" + id;
      // Only an explicitly provided video ID should contact YouTube.
      show(url, [{url, img: liveID ? "" : fixture.localImage}, {url: canonical, title: "Le titre de la vidéo"}], null, false);
      message.renderMedia = true;
      const cards = descendants(message, "beeperMessageLink");
      compare(cards.length, 1);
      compare(findChild(cards[0], "beeperLinkTitle").text, "Le titre de la vidéo");
      const thumbnail = findChild(cards[0], "beeperLinkThumbnail");
      const poster = "https://i.ytimg.com/vi/" + id + "/hqdefault.jpg";
      compare(cards[0].link.poster, poster);
      compare(thumbnail.source.toString(), liveID ? poster : fixture.localImage);
      tryCompare(thumbnail, "status", Image.Ready, 10000);
      verify(thumbnail.width > 0); compare(thumbnail.height, thumbnail.width * 9 / 16);
      mouseClick(thumbnail); compare(fixture.opened, [url]);
      compare(fixture.format.messageLinks(message.message).map(link => link.url), [url]);
      const height = message.height;
      message.renderMedia = false;
      compare(thumbnail.source.toString(), ""); compare(message.height, height);
    }
    function test_only_video_urls_have_thumbnails() {
      const format = fixture.format, id = "ABCDEFGHIJK";
      for (const path of ["watch?list=abc&v=", "shorts/", "embed/", "live/"])
        compare(format.linkPresentation({url: "https://youtube.com/" + path + id}).key, "YouTube:" + id);
      for (const url of ["https://youtube.com/@channel", "https://youtube.com/watch?v=bad", "https://youtube.com/playlist?list=" + id,
                         "https://youtube.com@other.example/watch?v=" + id, "https://example.com/watch?v=" + id])
        verify(!format.linkPresentation({url: url}).video);
    }
    function test_tiktok_short_link_uses_beeper_poster_and_opens_original() {
      const original = "https://vm.tiktok.com/abc/", url = "https://www.tiktok.com/@person/video/123456";
      show(original, [{url: url, originalURL: original, img: fixture.localImage, title: "Le clip"}]);
      const cards = descendants(message, "beeperMessageLink"); compare(cards.length, 1);
      compare(cards[0].displayTitle, "Le clip");
      const image = findChild(cards[0], "beeperLinkThumbnail");
      tryCompare(image, "status", Image.Ready);
      compare(image.fillMode, Image.PreserveAspectFit);
      mouseClick(image); compare(fixture.opened, [original]);
    }
    function test_generic_preview_downloads_matrix_image_only_when_visible() {
      const url = "https://videos.example/episode", calls = [];
      const data = {request: (method, params, cb) => { calls.push(method); cb({srcURL: fixture.localImage}); }};
      show(url, [{url: url, img: "mxc://media.example/id"}], data, false);
      compare(calls.length, 0);
      message.renderMedia = true;
      const image = findChild(message, "beeperLinkThumbnail");
      tryCompare(image, "status", Image.Ready); compare(calls, ["download"]);
      verify(!findChild(message, "beeperMessageLink").link.video);
    }
    function test_article_autolink_uses_native_beeper_preview_once() {
      const shared = "https://www.publisher.example/story?id=1", bare = shared.replace("www.", "");
      const img = "localmxc://local-telegram/article", requests = [];
      show("Source : <" + shared + ">", [{url: bare, img, title: "Le titre", summary: "Le résumé"}],
        {request: (method, params, cb) => { requests.push([method, params.url]); cb({srcURL: fixture.localImage}); }});
      const cards = descendants(message, "beeperMessageLink");
      compare(cards.length, 1);
      compare(findChild(message, "beeperLinkParagraph").text, "Source :");
      compare(findChild(cards[0], "beeperLinkTitle").text, "Le titre");
      compare(findChild(cards[0], "beeperLinkSummary").text, "Le résumé");
      const image = findChild(cards[0], "beeperLinkThumbnail");
      tryCompare(image, "status", Image.Ready); compare(requests, [["download", img]]);
      mouseClick(image); compare(fixture.opened, [shared]);
      compare(message.plainBody, "Source : <" + shared + ">");
      compare(fixture.format.messageLinks({text: shared + " " + shared + " " + shared + "2", links: [{url: bare}]}).length, 2);
    }
    function test_article_with_no_beeper_image_uses_published_metadata() {
      const shared = "https://www.publisher.example/article", calls = [];
      show(shared, [], {request: (method, params, cb) => {
        calls.push([method, params.url]);
        cb({title: "Published title", summary: "Published description"});
      }});
      const card = findChild(message, "beeperMessageLink");
      tryCompare(card, "displayTitle", "Published title");
      compare(card.summary, "Published description"); verify(!card.hasThumbnail);
      compare(calls, [["linkPoster", shared]]);
    }
    function test_reel_and_tiktok_fetch_missing_poster_and_ignore_stale_result() {
      const calls = [], data = {request: (method, params, cb) => { calls.push({method, url: params.url, cb}); }};
      const reel = "https://www.instagram.com/reel/Abc123/", clip = "https://www.tiktok.com/@creator/video/123456";
      show(reel + "?igsh=test", [], data);
      tryCompare(calls, "length", 1); compare(calls[0].url, reel); compare(calls[0].method, "linkPoster");
      message.message = {id: "links", isSender: true, text: clip};
      tryCompare(calls, "length", 2); compare(calls[1].url, clip);
      calls[0].cb({img: fixture.localImage, title: "Ancien titre"});
      const card = findChild(message, "beeperMessageLink");
      compare(card.displayTitle, "Vidéo TikTok");
      calls[1].cb({img: fixture.localImage, title: "Titre TikTok"});
      tryCompare(findChild(card, "beeperLinkThumbnail"), "status", Image.Ready);
      compare(card.displayTitle, "Titre TikTok");
    }
    function test_private_reel_falls_back_to_clickable_link() {
      const url = "https://instagram.com/reel/missing/";
      show(url, [], {request: (method, params, cb) => cb({})});
      const card = findChild(message, "beeperMessageLink");
      tryCompare(card, "hasThumbnail", false); mouseClick(card); compare(fixture.opened, [url]);
    }
    function test_metadata_title_is_used_without_a_duplicate_card_or_html() {
      const title = '<b>A useful video</b>';
      show("Look " + fixture.firstUrl, [{url: fixture.firstUrl, title, img: fixture.localImage}]);
      const cards = descendants(message, "beeperMessageLink"); compare(cards.length, 1);
      const label = findChild(cards[0], "beeperLinkTitle");
      compare(label.text, title); compare(label.textFormat, Text.PlainText);
      compare(fixture.format.linkPresentation({url: "https://youtube.com@evil.example/video"}).site, "evil.example");
      compare(fixture.format.linkPresentation({url: "javascript:alert(1)"}), null);
      compare(fixture.format.messageParts({text: '<img src="https://not-loaded.invalid/pixel">'}), []);
      compare(fixture.format.messageParts({text: '`https://example.test/code`'}), []);
    }
    function test_copy_menu_keeps_complete_url_and_search_keeps_geometry() {
      show(fixture.firstUrl, [{url: fixture.firstUrl, img: fixture.localImage}]);
      const card = findChild(message, "beeperMessageLink"), bubble = findChild(message, "beeperMessageBubble");
      const width = bubble.width, height = bubble.height;
      message.searchQuery = "sharing-parameter"; verify(card.searchMatch); wait(20);
      compare(bubble.width, width); compare(bubble.height, height);
      mouseClick(card, card.width / 2, card.height / 2, Qt.RightButton);
      const menu = findChild(card, "beeperLinkMenu"); tryCompare(menu, "opened", true);
      mouseClick(findChild(card, "beeperLinkCopy"));
      compare(copied.count, 1); compare(copied.signalArguments[0][0], fixture.firstUrl);
      compare(fixture.opened.length, 0);
    }
    function test_prose_around_cards_stays_selectable() {
      show("Bonjour tout le monde\n" + fixture.firstUrl, [{url: fixture.firstUrl, img: fixture.localImage}]);
      const paragraph = findChild(message, "beeperLinkParagraph"); mouseMove(paragraph, 4, 4);
      tryVerify(() => findChild(paragraph, "beeperMessageTextSelection") !== null);
      const selection = findChild(paragraph, "beeperMessageTextSelection");
      selection.select(0, 7); compare(message.selectedText, "Bonjour"); verify(!selection.activeFocus);
      message.clearTextSelection(); compare(message.selectedText, "");
    }
    function test_plain_message_geometry_is_stable_while_history_measures_it_hidden() {
      show("An ordinary message with enough words to wrap inside a conversation bubble.");
      verify(!message.hasLinkCards);
      const width = message.preferredContentWidth, height = message.height;
      message.visible = false; wait(30);
      compare(message.preferredContentWidth, width); compare(message.height, height);
      message.visible = true; wait(30);
      compare(message.preferredContentWidth, width); compare(message.height, height);
    }
    function test_cards_fit_received_and_sent_messages_at_different_widths() {
      show(fixture.firstUrl, [{url: fixture.firstUrl, img: fixture.localImage, title: "A long video title that should wrap inside the card without stretching the conversation"}]);
      for (const outgoing of [false, true]) for (const width of [850, 360, 260]) for (const scale of [1, 1.8]) {
        message.textScale = scale;
        message.message = Object.assign({}, message.message, {isSender: outgoing}); message.width = width; wait(20);
        const card = findChild(message, "beeperMessageLink"), bubble = findChild(message, "beeperMessageBubble");
        verify(card.width <= bubble.width - 28); verify(bubble.width <= width - 42);
        verify(card.height >= 72); verify(findChild(card, "beeperLinkTitle").width > 0);
      }
    }
    function test_z_capture() {
      const path = Quickshell.env("BEEPER_LINK_SCREENSHOT"); if (!path) return;
      show("Regarde ces vidéos dans cet ordre\n\n\n" + fixture.firstUrl + "\n\n\net\n\n" + fixture.secondUrl,
        [{url: fixture.firstUrl, img: fixture.localImage, title: "Le futur des mathématiques"},
         {url: fixture.secondUrl, img: fixture.localImage, title: "Comprendre le rétro-engineering"}]);
      let captured = false;
      verify(window.contentItem.grabToImage(result => { verify(result.saveToFile(path)); captured = true; }));
      tryVerify(() => captured);
    }
  }
}
