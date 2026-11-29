pragma ComponentBehavior: Bound
import QtQuick
import "../ui/Theme.js" as Theme
import "../features/usage/UsageLimits.js" as Limits

BarBlock {
  id: root
  objectName: "usageBlock"
  required property var controller
  circularContent: true
  accent: Theme.usageAccent
  // Two stacked countdowns reach into the widget's rounded end. The last cell
  // then keeps them as far from that curve as the first dial sits from the
  // opposite one; a single line stays near the widest point and needs less.
  property real stackedEndInset: Theme.barSize(7)

  // A provider with five-hour and weekly windows gets one dual-ring dial:
  // outer ring = five hours (lavender), inner ring = week (Pink).
  component QuotaDial: BarDial {
    id: dial
    required property var source
    required property string windowKey
    property string innerWindowKey: ""
    property bool showResetBadge: true
    readonly property var resetCredits: source.snapshot?.resetCredits ?? null
    readonly property bool resetReadFailed: source.snapshot?.resetCreditsUnavailable === true
    readonly property bool hasResetBadge: showResetBadge && (resetCredits > 0 || resetReadFailed)
    readonly property var quota: Limits.barWindow(source.snapshot, windowKey)
    readonly property var innerQuota: innerWindowKey !== "" ? Limits.barWindow(source.snapshot, innerWindowKey) : null
    readonly property var remaining: Limits.remainingPercent(quota, root.controller.now)
    readonly property var innerRemaining: Limits.remainingPercent(innerQuota, root.controller.now)
    dualRing: innerWindowKey !== ""
    value: remaining
    innerValue: innerRemaining
    accent: remaining === 0 ? Theme.error : root.accent
    innerAccent: innerRemaining === 0 ? Theme.error : Theme.usageWeekAccent
    interactive: false
    accessibleText: dualRing
      ? Limits.dualQuotaTooltip(label, source, quota, innerQuota, root.controller.now)
      : Limits.quotaTooltip(label, source, quota, root.controller.now)
    readonly property string resetFailureText: showResetBadge && resetReadFailed
      ? "\nResets : vérification temporairement indisponible" : ""
    tooltipOverride: dualRing
      ? Limits.dualRemainingText(quota, innerQuota, root.controller.now) + resetFailureText
      : resetFailureText !== ""
        ? (remaining === null ? "—" : Math.round(remaining) + "%") + resetFailureText : ""

    DialBadge {
      id: counter
      objectName: "resetCreditsBadge"
      visible: dial.hasResetBadge
      z: 2
      compact: true
      x: dial.width - width - Theme.barSize(3)
      y: dial.height - height - Theme.barSize(2)
      color: root.accent
      labelObjectName: "resetCreditsCount"
      text: dial.resetReadFailed ? "?" : dial.resetCredits > 0 ? String(dial.resetCredits) : ""
      // Overlay at bottom-right inside the dial: clears the 12h–3h critical arc
      // and never adds a gap or moves its countdown.
      // No second glass region, which would refract the capsule again.
      Accessible.role: Accessible.Indicator
      Accessible.name: dial.source.name + ": " + (dial.resetCredits === null
        ? "nombre de resets indisponible" : Limits.plural(dial.resetCredits, "reset disponible", "resets disponibles"))

    }
  }

  component Countdown: Text {
    id: countdown
    required property var row
    required property color ink
    property int size: Theme.barSize(16)
    // Column skips hidden countdowns; they reserve no width either.
    text: Limits.quotaResetText(row, root.controller.now)
    visible: text !== ""
    width: visible ? Math.ceil(metrics.advanceWidth) : 0
    color: ink
    font.family: "Ubuntu"
    font.pixelSize: size
    horizontalAlignment: Text.AlignLeft
    elide: Text.ElideRight
    textFormat: Text.PlainText
    Accessible.role: Accessible.StaticText
    TextMetrics { id: metrics; font: countdown.font; text: countdown.text }
  }

  component QuotaRow: Item {
    property alias source: dial.source
    property alias windowKey: dial.windowKey
    property alias innerWindowKey: dial.innerWindowKey
    property alias label: dial.label
    property alias logoSource: dial.logoSource
    property alias dialName: dial.objectName
    property alias showResetBadge: dial.showResetBadge
    property bool atRoundedEnd: false
    readonly property bool hasCountdown: countdowns.width > 0
    readonly property bool stacked: fiveHourCountdown.visible && weeklyCountdown.visible
    readonly property real trailing: atRoundedEnd && stacked ? root.stackedEndInset : Theme.barSize(2)
    // Each reading keeps its countdowns within one widget-height cell.
    implicitHeight: Theme.barSize(32)
    implicitWidth: dial.width + (hasCountdown ? Theme.barSize(4) + countdowns.width + trailing : 0)

    QuotaDial {
      id: dial
      anchors.verticalCenter: parent.verticalCenter
    }
    // Five hours on top in the outer ring's colour, the week below in the
    // inner ring's colour; a single-window dial keeps one full-size line.
    Column {
      id: countdowns
      objectName: dial.objectName + "Countdowns"
      x: dial.width + Theme.barSize(4)
      anchors.verticalCenter: parent.verticalCenter
      spacing: -Theme.barSize(1)
      Countdown {
        id: fiveHourCountdown
        objectName: dial.objectName + "Countdown"
        row: dial.quota
        ink: dial.dualRing ? dial.accent : Theme.foreground
        size: dial.dualRing ? Theme.barSize(13) : Theme.barSize(16)
        font.weight: dial.dualRing ? Font.Medium : Font.Normal
        Accessible.name: dial.label + (dial.dualRing ? " · 5 h" : "") + " · Reset automatique : " + text
      }
      Countdown {
        id: weeklyCountdown
        objectName: dial.objectName + "WeeklyCountdown"
        row: dial.innerQuota
        ink: dial.innerAccent
        size: Theme.barSize(13)
        font.weight: Font.Medium
        Accessible.name: dial.label + " · Semaine · Reset automatique : " + text
      }
    }
  }

  Row {
    spacing: Theme.barSize(4)
    QuotaRow {
      dialName: "gptUsageDial"
      label: "GPT / Codex"
      source: root.controller.codex
      windowKey: "codex"
      logoSource: Qt.resolvedUrl("../features/usage/icons/codex.svg")
    }
    QuotaRow {
      dialName: "claudeUsageDial"
      label: "Claude"
      source: root.controller.claude
      windowKey: "five_hour"
      innerWindowKey: "seven_day"
      logoSource: Qt.resolvedUrl("../features/usage/icons/claude.svg")
    }
    // Antigravity CLI's Gemini group; it has no reset balance to badge.
    QuotaRow {
      dialName: "geminiUsageDial"
      label: "Gemini"
      source: root.controller.gemini
      windowKey: "five_hour"
      innerWindowKey: "seven_day"
      showResetBadge: false
      atRoundedEnd: true
      logoSource: Qt.resolvedUrl("../features/usage/icons/gemini.svg")
    }
  }
}
