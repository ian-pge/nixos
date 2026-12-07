import QtQuick
import QtTest
import Quickshell

// The real bar view with inert providers: no CLI, account or network access.
ShellRoot {
  id: root
  readonly property real start: Date.UTC(2026, 9, 21, 8, 0)
  property var block: null
  property var theme: null
  Component.onCompleted: {
    theme = Qt.createQmlObject('import QtQml; import "file://' + Quickshell.shellDir + '/../ui/Theme.js" as T; QtObject { property var library: T }', root).library;
    const component = Qt.createComponent("file://" + Quickshell.shellDir + "/../bar/UsageBlock.qml");
    if (component.status !== Component.Ready) {
      console.error(component.errorString()); Qt.exit(1); return;
    }
    block = component.createObject(window.contentItem, {x: 10, y: 10, controller: controller});
  }
  QtObject {
    id: claudeSource
    property string name: "Claude"
    property var snapshot: null
    property string error: ""
    property bool loading: false
    property real updatedAt: root.start
  }
  QtObject {
    id: codexSource
    property string name: "Codex"
    property var snapshot: null
    property string error: ""
    property bool loading: false
    property real updatedAt: root.start
  }
  QtObject {
    id: geminiSource
    property string name: "Gemini"
    property var snapshot: null
    property string error: ""
    property bool loading: false
    property real updatedAt: root.start
  }
  QtObject {
    id: controller
    property var claude: claudeSource
    property var codex: codexSource
    property var gemini: geminiSource
    property real now: root.start
  }
  Window {
    id: window
    visible: true
    width: 300; height: 150
  }
  TestResult { id: results }
  TestCase {
    name: "UsageBlock"
    when: window.visible && root.block !== null
    function cleanupTestCase() {
      console.log("UsageBlock: " + results.passCount + " passed, " + results.failCount + " failed");
      Qt.callLater(() => Qt.exit(results.failCount ? 1 : 0));
    }
    function cleanup() {
      if (results.failed) console.error("FAILED", qtest_results.functionName);
    }
    function init() {
      controller.now = root.start;
      codexSource.snapshot = {resetCredits: 0, limits: [
        {minutes: 10080, percent: 20, resetsAt: root.start + (2 * 1440 + 4 * 60 + 8) * 60000}]};
      claudeSource.snapshot = {resetCredits: 1, limits: [
        {window: "five_hour", percent: 10, resetsAt: root.start + (4 * 60 + 5) * 60000},
        {window: "seven_day", percent: 30, resetsAt: root.start + 1440 * 60000}]};
      geminiSource.snapshot = {limits: [
        {window: "five_hour", percent: 25, resetsAt: root.start + (2 * 60 + 30) * 60000},
        {window: "seven_day", percent: 60, resetsAt: root.start + 5 * 1440 * 60000}]};
      wait(0);
    }
    function countdown(name) { return findChild(block, name + "Countdown"); }
    function weekly(name) { return findChild(block, name + "WeeklyCountdown"); }
    function test_each_dial_uses_its_own_reset() {
      compare(countdown("gptUsageDial").text, "2 j");
      verify(!weekly("gptUsageDial").visible, "Codex has a single window");
      compare(countdown("claudeUsageDial").text, "4h05");
      compare(weekly("claudeUsageDial").text, "1 j");
      compare(countdown("geminiUsageDial").text, "2h30");
      compare(weekly("geminiUsageDial").text, "5 j");
      verify(findChild(findChild(block, "claudeUsageDial"), "resetCreditsBadge").visible);
      verify(!findChild(findChild(block, "geminiUsageDial"), "resetCreditsBadge").visible, "Gemini has no reset badge");
      compare(block.height, root.theme.barGroupHeight, "Keep every quota on one row");
      for (const name of ["gptUsageDial", "claudeUsageDial", "geminiUsageDial"]) {
        const column = findChild(block, name + "Countdowns"), dial = findChild(block, name);
        const dual = name !== "gptUsageDial";
        compare(dial.dualRing, dual);
        compare(dial.scale, 1, "Usage icons keep the standard BarDial size");
        compare(dial.width, root.theme.barSize(32)); compare(dial.height, root.theme.barSize(32));
        compare(findChild(dial, "dialLogo").width, dual ? root.theme.barSize(13) : root.theme.barIconSize,
          "The logo shrinks only to clear the inner ring");
        compare(countdown(name).font.pixelSize, root.theme.barSize(13));
        if (dual) compare(weekly(name).font.pixelSize, countdown(name).font.pixelSize);
        compare(countdown(name).fontSizeMode, Text.FixedSize);
        const position = column.mapToItem(block, 0, 0);
        for (const text of [countdown(name), weekly(name)].filter(item => item.visible))
          tryVerify(() => text.width > 0 && text.contentWidth <= text.width, 1000, name + " text must fit");
        verify(position.x >= dial.mapToItem(block, dial.width, 0).x);
        const badge = findChild(dial, "resetCreditsBadge");
        if (badge.visible)
          verify(position.x >= badge.mapToItem(block, badge.width, 0).x + root.theme.barSize(2),
            "Countdown and reset badge must not overlap");
        fuzzyCompare(position.y + column.height / 2, dial.mapToItem(block, 0, dial.height / 2).y, 0.5);
        verify(position.x + column.width <= block.width);
        verify(position.y >= 0 && position.y + column.height <= block.height, name + " countdowns fit the row");
      }
      verify(weekly("claudeUsageDial").mapToItem(block, 0, 0).y > countdown("claudeUsageDial").mapToItem(block, 0, 0).y,
        "Five hours on top, the week below");
      // Stacked countdowns at the rounded end keep clear of its curve.
      const last = findChild(block, "geminiUsageDialCountdowns");
      fuzzyCompare(block.width - last.mapToItem(block, last.width, 0).x,
        block.horizontalPadding + block.stackedEndInset, 0.5);
      const middle = findChild(block, "claudeUsageDialCountdowns");
      compare(middle.parent.width, findChild(block, "claudeUsageDial").width + root.theme.barSize(4)
        + middle.width + root.theme.barSize(2), "Inner cells keep the ordinary gap");
    }
    function test_rings_and_countdowns_share_colours() {
      const claude = findChild(block, "claudeUsageDial");
      compare(claude.value, 90, "Outer ring: five hours remaining");
      compare(claude.innerValue, 70, "Inner ring: week remaining");
      compare(findChild(block, "geminiUsageDial").value, 75);
      compare(findChild(block, "geminiUsageDial").innerValue, 40);
      compare(countdown("claudeUsageDial").color, root.theme.usageAccent);
      compare(weekly("claudeUsageDial").color, root.theme.usageWeekAccent);
      compare(countdown("gptUsageDial").color, root.theme.foreground);
      compare(claude.tooltipText, "5 h : 90%\nSemaine : 70%");
      verify(claude.accessibleText.includes("5 h : 90 % restants"));
      verify(claude.accessibleText.includes("Semaine : 70 % restants"));
      verify(claude.accessibleText.includes("1 reset disponible"));
      const gemini = findChild(block, "geminiUsageDial").accessibleText;
      verify(gemini.startsWith("Gemini"));
      verify(!gemini.includes("resets"), "No reset balance line for Gemini");
      claudeSource.snapshot = {resetCredits: 1, limits: [
        {window: "five_hour", percent: 100, resetsAt: root.start + 60000},
        {window: "seven_day", percent: 100, resetsAt: root.start + 1440 * 60000}]};
      compare(claude.accent, root.theme.error); compare(claude.innerAccent, root.theme.error);
      compare(countdown("claudeUsageDial").color, root.theme.error, "An exhausted window turns its countdown red");
      compare(weekly("claudeUsageDial").color, root.theme.error);
    }
    function test_clock_tick_and_new_snapshot_update_the_text() {
      controller.now += 60000;
      compare(countdown("gptUsageDial").text, "2 j");
      compare(countdown("claudeUsageDial").text, "4h04");
      compare(weekly("claudeUsageDial").text, "23h59");
      tryVerify(() => weekly("claudeUsageDial").contentWidth <= weekly("claudeUsageDial").width,
        1000, "The longest hour/minute reading fits to the right of the icon");
      codexSource.snapshot = {limits: [{minutes: 10080, percent: 0, resetsAt: controller.now + 60000}]};
      compare(countdown("gptUsageDial").text, "1 min");
      controller.now += 60000;
      compare(countdown("gptUsageDial").text, "");
      verify(!countdown("gptUsageDial").visible);
    }
    function test_failed_reset_read_has_an_explicit_unknown_badge() {
      claudeSource.snapshot = Object.assign({}, claudeSource.snapshot,
        {resetCredits: null, resetCreditsUnavailable: true});
      const dial = findChild(block, "claudeUsageDial");
      verify(findChild(dial, "resetCreditsBadge").visible);
      compare(findChild(dial, "resetCreditsCount").text, "?");
      verify(dial.tooltipText.includes("vérification temporairement indisponible"));
      verify(dial.tooltipText.startsWith("5 h : 90%"));
      claudeSource.snapshot = Object.assign({}, claudeSource.snapshot,
        {resetCredits: 1, resetCreditsUnavailable: false});
      compare(findChild(dial, "resetCreditsCount").text, "1");
      verify(!dial.tooltipText.includes("indisponible"));
    }
    function test_reset_badges_stay_inside_the_rounded_widget() {
      for (const count of [1, 12, null]) {
        claudeSource.snapshot = {resetCredits: count, resetCreditsUnavailable: count === null,
          limits: [{window: "seven_day", percent: 0, resetsAt: null}]};
        codexSource.snapshot = {resetCredits: count, resetCreditsUnavailable: count === null,
          limits: [{minutes: 10080, percent: 0, resetsAt: null}]};
        wait(20);
        const background = findChild(block, "barBlockBackground"), radius = background.radius;
        for (const name of ["gptUsageDial", "claudeUsageDial"]) {
          const dial = findChild(block, name), logo = findChild(dial, "dialLogo");
          const badge = findChild(dial, "resetCreditsBadge"), r = badge.radius;
          verify(badge.visible);
          compare(badge.x + badge.width, dial.width - root.theme.barSize(3));
          compare(badge.y, dial.height - badge.height - root.theme.barSize(2));
          compare(badge.height, root.theme.barSize(10));
          compare(badge.color, root.theme.usageAccent, "Reset badges share the provider-logo lavender accent");
          verify(badge.y >= logo.y + logo.height / 2,
            "Overlay leaves the centre of the provider logo clear");
          const label = findChild(badge, "resetCreditsCount");
          verify(label.implicitWidth <= badge.width - root.theme.barSize(2),
            "Multiple-digit counts remain readable inside the badge");
          for (const [cx, cy, start] of [[r, r, 180], [badge.width-r, r, 270],
              [badge.width-r, badge.height-r, 0], [r, badge.height-r, 90]]) {
            for (let angle = start; angle <= start + 90; angle += 15) {
              const point = badge.mapToItem(background,
                cx + r * Math.cos(angle * Math.PI / 180), cy + r * Math.sin(angle * Math.PI / 180));
              verify(point.x >= 0 && point.x <= background.width && point.y >= 0 && point.y <= background.height,
                JSON.stringify({name, count, point, width: background.width, height: background.height}));
              const nearestX = Math.max(radius, Math.min(background.width-radius, point.x));
              const nearestY = Math.max(radius, Math.min(background.height-radius, point.y));
              verify(Math.hypot(point.x-nearestX, point.y-nearestY) <= radius + 0.01,
                "Badge must fit inside the rounded background, including at its ends");
            }
          }
        }
      }
    }
    function test_badges_never_move_countdowns_or_neighbouring_dials() {
      wait(20); // Let the Row and TextMetrics settle before capturing positions.
      const names = ["gptUsageDial", "claudeUsageDial", "geminiUsageDial"];
      const baseline = names.map(name => {
        const dial = findChild(block, name);
        return {dialX: dial.mapToItem(block, 0, 0).x,
          textX: findChild(block, name + "Countdowns").mapToItem(block, 0, 0).x, width: dial.parent.width};
      });
      const width = block.width;
      for (const count of [0, 1, 12, null, 2, 0]) {
        for (const source of [claudeSource, codexSource])
          source.snapshot = Object.assign({}, source.snapshot,
            {resetCredits: count, resetCreditsUnavailable: count === null});
        wait(20);
        compare(block.width, width);
        for (let index = 0; index < names.length; index++) {
          const name = names[index], dial = findChild(block, name), initial = baseline[index];
          compare(dial.mapToItem(block, 0, 0).x, initial.dialX);
          compare(findChild(block, name + "Countdowns").mapToItem(block, 0, 0).x, initial.textX);
          compare(dial.parent.width, initial.width);
        }
      }
    }
    function test_missing_timestamp_is_not_a_made_up_countdown() {
      const fullWidth = block.width;
      claudeSource.snapshot = {limits: [{window: "five_hour", percent: 0, resetsAt: null}]};
      compare(countdown("claudeUsageDial").text, "");
      compare(weekly("claudeUsageDial").text, "");
      verify(!countdown("claudeUsageDial").visible);
      tryVerify(() => block.width < fullWidth, 1000);
      compare(findChild(block, "claudeUsageDial").parent.width, root.theme.barSize(32),
        "An icon without a countdown reserves no text space");
      compare(findChild(block, "claudeUsageDial").innerValue, null, "A missing week is unknown, not empty");
      // Only the week has a reset: one line, still centred on the dial.
      claudeSource.snapshot = {limits: [{window: "five_hour", percent: 5, resetsAt: null},
        {window: "seven_day", percent: 5, resetsAt: controller.now + 3 * 1440 * 60000}]};
      compare(countdown("claudeUsageDial").text, "");
      compare(weekly("claudeUsageDial").text, "3 j");
      const column = findChild(block, "claudeUsageDialCountdowns"), dial = findChild(block, "claudeUsageDial");
      tryVerify(() => Math.abs(column.mapToItem(block, 0, column.height / 2).y
        - dial.mapToItem(block, 0, dial.height / 2).y) <= 0.5, 1000);
      claudeSource.snapshot = {limits: [{window: "five_hour", percent: 5, resetsAt: controller.now + 60000}]};
      compare(countdown("claudeUsageDial").text, "1 min");
      verify(countdown("claudeUsageDial").visible);
      verify(!weekly("claudeUsageDial").visible);
      geminiSource.snapshot = {limits: [{window: "five_hour", percent: 5, resetsAt: controller.now + 60000}]};
      const single = findChild(block, "geminiUsageDialCountdowns");
      tryVerify(() => Math.abs(block.width - single.mapToItem(block, single.width, 0).x
        - block.horizontalPadding - root.theme.barSize(2)) <= 0.5, 1000,
        "A single line at the rounded end keeps the ordinary gap");
      codexSource.snapshot = null;
      compare(countdown("gptUsageDial").text, "");
      claudeSource.snapshot = null;
      geminiSource.snapshot = null;
      const iconsOnlyWidth = root.theme.barSize(32) * 3 + root.theme.barSize(4) * 2
        + root.theme.barGroupHeight - root.theme.barSize(32);
      tryCompare(block, "width", iconsOnlyWidth);
      claudeSource.snapshot = {limits: [{window: "five_hour", percent: 5, resetsAt: controller.now + 60000}]};
      tryVerify(() => block.width > iconsOnlyWidth, 1000);
    }
  }
}
