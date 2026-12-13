// Structural contracts complement the real QML policy tests in tst_ShellCoordinator.
import assert from "node:assert/strict";
import {readFileSync, existsSync, readdirSync} from "node:fs";
const read = file => readFileSync(new URL("../" + file, import.meta.url), "utf8");
const bar = read("bar/Bar.qml"), capsule = read("bar/CentralCapsule.qml");
const shell = read("shell.qml"), host = read("shell/MessengerHost.qml");
assert.ok(!existsSync(new URL("../shell/StatusData.qml", import.meta.url)), "No legacy state façade");
assert.doesNotMatch(shell + bar + capsule, /statusData|StatusData/);
assert.match(bar, /CentralCapsule\s*\{/);
assert.match(bar, /item: messengerSurface\.presented \? messengerSurface\.surfaceItem : null/);
assert.match(bar, /sourceWidth: presented \? centerMorph\.targetWidth : centerMorph\.width/);
assert.match(bar, /sourceHeight: presented \? centerMorph\.targetHeight : centerMorph\.height/);
assert.match(capsule, /targetWidth: Math\.min\(preferredWidth,\s*modeMaximumWidth\(targetMode\)\)/);
assert.match(capsule, /calendarMaximumWidth: Math\.min\(calendarPanelWidth,/);
assert.match(capsule, /maximumWidth: Math\.min\(panelWidth,/);
assert.doesNotMatch(capsule, /maximumWidth: workspaceSwitcher\./,
  "Five workspace slots must not shrink calendar, storage or system panels");
assert.match(capsule, /y: root\.barTopInset/);
assert.match(capsule, /Math\.max\(root\.messengerHost\.originContentOpacity, overlayReveal\)/);
assert.match(capsule, /drawBackground: !root\.messengerHost\.presented\s*\|\| \(root\.messengerHost\.active && overlayDuringChat && overlayReveal > 0\)/);
assert.match(capsule, /returningFromChat: root\.messengerHost\.presented && !root\.messengerHost\.active/);
assert.match(host, /windowFocused: root\.windowFocused && \(activeFocus \|\| emojiPickerOpen\)/);
assert.doesNotMatch(host, /NotificationPopup|notificationData/,
  "The chat never owns a notification surface");
assert.doesNotMatch(shell + capsule, /inlineMonitor|inlinePresentation/);
for (const type of ["NetworkController", "BluetoothController", "UpdateController", "PolkitController",
  "BrightnessController", "DictationController", "CalendarController", "SystemController", "MediaController",
  "PowerController", "UsageController", "StorageController", "ShellCoordinator", "BeeperData", "MessengerController"]) {
  assert.equal((shell.match(new RegExp("\\b" + type + "\\s*\\{", "g")) || []).length, 1, type + " must be unique per session");
}
const ipc = read("shell/ShellIntegration.qml");
// The drawing cursor, palette and focus/search indicators have outlines.
const outlines = {"BeeperImageEditor.qml": 2, "BeeperLinkCard.qml": 1, "BeeperNewChat.qml": 1};
for (const name of readdirSync(new URL("../features/messenger/", import.meta.url)).filter(name => name.endsWith('.qml'))) {
  const source = read("features/messenger/" + name);
  assert.equal((source.match(/\bborder(?:\.width|\s*\{)/g) || []).length, outlines[name] ?? 0, "Messenger outlines: " + name);
  for (const output of source.match(/AudioOutput\s*\{[^}]*\}/g) || [])
    assert.match(output, /device:\s*\w+\.defaultAudioOutput\b/, "Messenger audio follows the default output: " + name);
}
for (const name of ["toggleBeeper", "dismissNotification", "toggleDoNotDisturb", "refreshNix",
  "mediaPlayPause", "mediaNext", "mediaPrevious", "volumeUp", "volumeDown", "toggleAudioMute",
  "toggleAudio", "toggleCalendar", "toggleMicrophoneMute", "showVolume", "showBrightness",
  "brightnessUp", "brightnessDown", "toggleWifi", "toggleBluetooth", "toggleUpdates",
  "toggleLauncher", "toggleUsage", "toggleStorage"])
  assert.ok(ipc.includes("function " + name + "("), "Stable IPC command " + name);
assert.match(ipc, /target: "topbar"/);
console.log("PASS: controller ownership, narrow central capsule, independent messenger and stable IPC contracts");
