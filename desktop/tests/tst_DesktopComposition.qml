import QtQuick
import QtTest
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import Quickshell.Networking
import Quickshell.Services.UPower
import Quickshell.Wayland

// Instantiate the complete production composition only in a private nested
// Wayland session, with helper processes/agents disabled and fictional chat.
ShellRoot {
  id: fixture
  property var app: null
  property var theme: null
  property string stage: ""
  property int tooltipCaptureExit: -1
  property int tooltipPointerExit: -1
  Process {
    id: tooltipPointer
    stdout: SplitParser { onRead: line => console.log("Tooltip pointer:", line) }
    stderr: SplitParser { onRead: line => console.log("Tooltip pointer error:", line) }
    onExited: code => fixture.tooltipPointerExit = code
  }
  Process {
    id: tooltipCapture
    command: [Quickshell.env("QS_TEST_GRIM"), Quickshell.env("QS_TOOLTIP_DIAGNOSTIC")]
    onExited: code => fixture.tooltipCaptureExit = code
  }
  QtObject {
    id: noticeState
    property bool visible: false
    property string targetMonitor: ""
    property var presented: ({appName: "System", summary: "Task finished", body: "Fictional notification", image: "", appIcon: ""})
    function close() { visible = false; }
    function activate() {}
  }
  QtObject {
    id: previewAudio
    property int volume: 65
    property bool muted: false
    readonly property real volumeStep: 0.05
    property bool microphoneAvailable: true
    property bool microphoneMuted: false
    readonly property var outputs: []
    readonly property var inputs: []
    readonly property var sink: null
    readonly property var microphoneSource: null
    function icon() { return "volume-1"; }
    function setVolume(delta) { volume = Math.max(0, Math.min(100, volume + Math.round(delta * 100))); }
    function toggleMicrophoneMute() { microphoneMuted = !microphoneMuted; return true; }
    function deviceLabel(node) { return node.name; }
    function selectDevice(node) {}
  }
  QtObject {
    id: usageHoverProbe
    property var claude: null
    property var codex: null
    property var gemini: null
    property real now: 0
    property int refreshCalls: 0
    function refresh(force) { ++refreshCalls; }
  }
  QtObject {
    id: previewBluetoothAdapter
    property bool enabled: false
    property bool discovering: false
  }
  Component.onCompleted: {
    // Reloading during QtTest execution destroys its active test runner.
    Quickshell.watchFiles = false;
    if (Quickshell.env("QS_MESSENGER_PRIVATE_DBUS") !== "1"
        || Quickshell.env("QT_QPA_PLATFORM") !== "wayland") { Qt.exit(1); return; }
    theme = Qt.createQmlObject('import QtQml; import "file://' + Quickshell.shellDir + '/../ui/Theme.js" as T; QtObject { property var library: T }', fixture).library;
    const component = Qt.createComponent("file://" + Quickshell.shellDir + "/../shell.qml");
    if (component.status !== Component.Ready) { console.error(component.errorString()); Qt.exit(1); return; }
    app = component.createObject(fixture, {servicesEnabled: false});
    // Keep this layout fixture independent of transient native BlueZ objects.
    app.services.bluetooth.nativeDevices = [];
  }
  TestResult { id: results }
  TestCase {
    name: "DesktopComposition"
    when: fixture.app !== null
    function initTestCase() {
      fixture.stage = "initialize desktop viewport";
      const screenWidth = Number(Quickshell.env("QS_BAR_SCREEN_WIDTH") || 1600);
      verify(screenWidth >= 800);
      tryVerify(() => app.bars.length > 0 && app.bars[0].screen.width > 0);
      // Constrain larger nested outputs to the requested logical viewport.
      // QS_TEST_FLOAT=1 stabilizes only the test window when tiling is too narrow.
      const bar = app.bars[0];
      fixture.stage = "initial margins: " + bar.margins.left + ", " + bar.margins.right;
      compare(bar.margins.left, 0); compare(bar.margins.right, 0);
      bar.margins.right = Qt.binding(() => Math.max(0, bar.screen.width - screenWidth));
      fixture.stage = "viewport width: " + bar.contentItem.width + ", expected " + screenWidth;
      tryCompare(bar.contentItem, "width", screenWidth);
      tryCompare(bar.barContent, "width", screenWidth - 20);
      compare(bar.barContent.x, 10);
    }
    function cleanupTestCase() {
      if (results.failCount) console.error("Last desktop stage:", fixture.stage);
      console.log("DesktopComposition: " + results.passCount + " passed, " + results.failCount + " failed");
      Qt.callLater(() => Qt.exit(results.failCount ? 1 : 0));
    }
    function cleanup() { if (results.failed) console.error("FAILED", qtest_results.functionName, fixture.stage); }
    function visibleText(item) {
      if (!item.visible) return "";
      return (typeof item.text === "string" ? item.text : "") + " "
        + Array.from(item.children || []).map(visibleText).join(" ");
    }
    function test_backdrop_follows_the_common_rule_without_dimming_the_bar() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], capsule = bar.capsule;
      const backdrop = findChild(bar.contentItem, "panelBackdrop");
      verify(backdrop !== null);
      compare(backdrop.dimAmount, 0.6, "The preview must use the special-workspace default without a service environment");
      try {
        app.coordinator.messenger.hide();
        app.coordinator.close(app.coordinator.mode);
        tryCompare(backdrop, "opacity", 0, 1000);
        tryCompare(findChild(bar.contentItem, "topLeftBarModules"), "opacity", 1, 1000);
        compare(backdrop.y, 0);
        compare(backdrop.width, bar.contentItem.width);
        compare(backdrop.height, bar.contentItem.height);
        verify(!backdrop.enabled);
        verify(bar.barContent.z > backdrop.z);
        for (const mode of ["workspaces", "volume", "brightness", "media"]) {
          app.coordinator.targetMonitor = bar.monitorName; app.coordinator.mode = mode;
          verify(!backdrop.shown, "An exempt central widget must not request dimming: " + mode);
        }
        for (const mode of ["bluetooth", "wifi", "updates", "launcher", "calendar", "system", "storage", "audio"]) {
          fixture.stage = "backdrop for " + mode;
          app.coordinator.targetMonitor = bar.monitorName; app.coordinator.mode = mode;
          fixture.stage += " " + JSON.stringify({shown: backdrop.shown, requested: bar.dimming.requested,
            keyboard: bar.keyboardSelectorActive, height: capsule.contentViews[mode].implicitHeight,
            targetMonitor: app.coordinator.targetMonitor, monitor: bar.monitorName});
          verify(backdrop.shown);
          tryCompare(backdrop, "opacity", backdrop.dimAmount, 1000);
          compare(findChild(bar.contentItem, "topLeftBarModules").opacity, 1);
        }
        fixture.stage = "backdrop excludes other monitors";
        app.coordinator.targetMonitor = "other-preview-monitor";
        verify(!backdrop.shown);
        tryCompare(backdrop, "opacity", 0, 1000);
        app.coordinator.targetMonitor = bar.monitorName;
        tryCompare(backdrop, "opacity", backdrop.dimAmount, 1000);
        fixture.stage = "backdrop panel-to-chat handoff";
        app.coordinator.messenger.show(bar.monitorName);
        verify(backdrop.shown);
        compare(backdrop.opacity, backdrop.dimAmount, "Panel-to-chat handoff must not flash the background");
        fixture.stage = "backdrop chat-to-panel handoff";
        app.coordinator.targetMonitor = bar.monitorName; app.coordinator.mode = "calendar";
        app.coordinator.messenger.hide();
        verify(backdrop.shown);
        compare(backdrop.opacity, backdrop.dimAmount, "Chat-to-panel handoff keeps the same dimming");
        app.coordinator.close(app.coordinator.mode);
        fixture.stage = "backdrop closes: " + JSON.stringify({shown: backdrop.shown, visible: backdrop.visible, opacity: backdrop.opacity});
        verify(!backdrop.shown); verify(backdrop.visible);
        tryCompare(backdrop, "visible", false, 1000);
        compare(backdrop.opacity, 0);
      } finally {
        app.coordinator.messenger.hide(); app.coordinator.close(app.coordinator.mode);
        tryCompare(capsule.messengerHost, "presented", false, 1000);
      }
    }
    function test_special_workspace_uses_native_dimming_without_a_second_veil() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], backdrop = findChild(bar.contentItem, "panelBackdrop");
      const policy = bar.dimming;
      try {
        app.coordinator.messenger.hide(); app.coordinator.close(app.coordinator.mode);
        // Inject compositor presence only; never open a real special workspace.
        policy.specialWorkspaceOpen = true;
        verify(policy.requested); verify(policy.compositorOwnsBackdrop);
        verify(backdrop.suppressed); verify(!backdrop.visible);
        for (const mode of ["workspaces", "volume", "brightness", "bluetooth", "launcher"]) {
          app.coordinator.targetMonitor = bar.monitorName; app.coordinator.mode = mode;
          verify(policy.requested); verify(!backdrop.shown); verify(!backdrop.visible);
        }
        app.coordinator.messenger.show(bar.monitorName);
        verify(policy.chatOpen); verify(policy.requested);
        verify(!backdrop.visible, "Chat over a special workspace must not add another veil");
        policy.specialWorkspaceOpen = false;
        verify(policy.requested); verify(backdrop.shown);
        tryVerify(() => backdrop.opacity === backdrop.dimAmount);
        for (const mode of ["volume", "brightness"]) {
          app.coordinator.targetMonitor = bar.monitorName; app.coordinator.mode = mode;
          verify(policy.chatOpen); verify(backdrop.shown);
        }
        policy.specialWorkspaceOpen = true;
        verify(backdrop.suppressed); verify(!backdrop.visible);
        app.coordinator.close(app.coordinator.mode); app.coordinator.messenger.hide();
        verify(policy.requested, "The remaining special workspace still owns dimming");
        policy.specialWorkspaceOpen = false;
        verify(!policy.requested); verify(!backdrop.shown);
      } finally {
        policy.specialWorkspaceOpen = Qt.binding(() => (bar.hyprlandMonitor?.lastIpcObject?.specialWorkspace?.id ?? 0) < 0);
        app.coordinator.messenger.hide(); app.coordinator.close(app.coordinator.mode);
        tryCompare(bar.capsule.messengerHost, "presented", false, 1000);
      }
    }
    function test_notification_does_not_request_dimming() {
      const bar = app.bars[0], capsule = bar.capsule;
      const backdrop = findChild(bar.contentItem, "panelBackdrop");
      try {
        app.coordinator.messenger.hide(); app.coordinator.close(app.coordinator.mode);
        capsule.services = Object.assign({}, bar.services, {notifications: noticeState});
        noticeState.targetMonitor = bar.monitorName; noticeState.visible = true;
        compare(capsule.targetMode, "notification");
        verify(!bar.dimming.centralRequestsDimming); verify(!backdrop.shown);
        noticeState.visible = false;
        verify(!bar.dimming.requested); verify(!backdrop.shown);
      } finally {
        noticeState.visible = false;
        capsule.services = Qt.binding(() => bar.services);
      }
    }
    function test_dictation_does_not_dim_while_recording_or_transcribing() {
      const bar = app.bars[0], capsule = bar.capsule, dictation = app.services.dictation;
      const backdrop = findChild(bar.contentItem, "panelBackdrop");
      const oldState = dictation.state, oldTarget = app.coordinator.dictationTargetMonitor;
      verify(!dictation.enabled, "Only exercise the disabled test controller, never a microphone");
      try {
        app.coordinator.messenger.hide(); app.coordinator.close(app.coordinator.mode);
        for (const state of ["recording", "streaming", "transcribing"]) {
          dictation.setState(state);
          app.coordinator.dictationTargetMonitor = bar.monitorName;
          compare(capsule.targetMode, "dictation");
          verify(!bar.dimming.centralRequestsDimming); verify(!backdrop.shown);
        }
      } finally {
        dictation.setState(oldState);
        app.coordinator.dictationTargetMonitor = oldTarget;
      }
    }
    function verifyBoundedContentScale(view, surface) {
      compare(view.transform.length, 1, "Every central widget uses the shared two-axis transform");
      const zoom = view.transform[0];
      const fitX = surface.width / view.width, fitY = surface.height / view.height;
      fuzzyCompare(zoom.xScale, Math.max(0.5, Math.min(2, fitX)), 0.001);
      fuzzyCompare(zoom.yScale, Math.max(0.5, Math.min(2, fitY)), 0.001);
      verify(zoom.xScale >= 0.5 && zoom.xScale <= 2 && zoom.yScale >= 0.5 && zoom.yScale <= 2);
      verify(surface.clip, "The surface must mask content when the minimum zoom exceeds its size");
      const topLeft = view.mapToItem(surface, 0, 0);
      const bottomRight = view.mapToItem(surface, view.width, view.height);
      fuzzyCompare(bottomRight.x - topLeft.x, view.width * zoom.xScale, 0.01);
      fuzzyCompare(bottomRight.y - topLeft.y, view.height * zoom.yScale, 0.01);
    }
    function verifyNonOverlappingSurfaces(bar, surfaces) {
      const bounds = surfaces.map(item => {
        verify(item !== null && item.visible);
        const position = item.mapToItem(bar.contentItem, 0, 0);
        return {name: item.objectName, x: position.x, y: position.y, width: item.width, height: item.height};
      });
      fixture.stage = "surface bounds: " + JSON.stringify(bounds);
      for (let i = 0; i < bounds.length; ++i) {
        const a = bounds[i];
        verify(a.x >= 0 && a.x + a.width <= bar.contentItem.width + 0.5,
          a.name + " must fit in the " + bar.contentItem.width + "px bar");
        for (let j = i + 1; j < bounds.length; ++j) {
          const b = bounds[j];
          verify(a.x + a.width <= b.x + 0.5 || b.x + b.width <= a.x + 0.5
            || a.y + a.height <= b.y + 0.5 || b.y + b.height <= a.y + 0.5,
            a.name + " overlaps " + b.name);
        }
      }
    }
    function fictionalReadings(bar) {
      const services = app.services;
      const previous = {
        cpu: services.system.cpuUsage, memory: services.system.memoryUsage,
        gpu: services.system.gpuText, disk: services.system.diskUsage,
        systemSnapshot: services.system.telemetry.system, gpuSnapshot: services.system.telemetry.gpu,
        usbDevices: services.system.telemetry.usbDevices, hidppBatteries: services.system.telemetry.hidppBatteries,
        systemUpdatedAt: services.system.telemetry.systemUpdatedAt, gpuUpdatedAt: services.system.telemetry.gpuUpdatedAt,
        battery: services.power.battery, onBattery: services.power.onBattery,
        keyboards: services.power.bluetoothDevices, brightness: services.brightness.values,
        phoneName: services.power.phoneName, phoneSnapshot: services.power.phoneRelay.snapshot,
        earbudsSnapshot: services.power.earbudsData.snapshot,
        weather: services.calendar.weather.snapshot,
        claude: services.usage.claude.snapshot, codex: services.usage.codex.snapshot,
        gemini: services.usage.gemini.snapshot
      };
      services.power.phoneRelay.invalidate();
      services.power.earbudsData.invalidate();
      services.system.cpuUsage = 23; services.system.memoryUsage = 51;
      services.system.gpuText = "17%"; services.system.diskUsage = 42;
      services.system.telemetry.acceptSystem({cpu: 23, memory: 51});
      services.system.telemetry.acceptGpu({gpu: {poweredOn: true, usage: 17,
        memoryUsedBytes: 1073741824, memoryTotalBytes: 4294967296}});
      services.power.battery = {ready: true, isPresent: true, percentage: 0.63};
      services.power.onBattery = true;
      services.power.bluetoothDevices = [{icon: "input-keyboard", address: "00:00:00:00:00:01",
        connected: true, batteryAvailable: true, battery: 0.84}];
      services.brightness.values = {[bar.monitorName]: 80};
      const day = Qt.formatDateTime(services.calendar.today, "yyyy-MM-dd");
      services.calendar.weather.snapshot = {version: 2, updatedAt: Date.now() / 1000,
        location: {name: "Preview"}, temperatureC: 19, days: {[day]: {code: 1}}};
      const future = services.usage.now + 86400000;
      services.usage.claude.snapshot = {resetCredits: 2, limits: [
        {window: "five_hour", label: "Session en cours", percent: 20, resetsAt: future},
        {window: "seven_day", label: "Semaine · tous les modèles", percent: 34, resetsAt: future},
        {label: "Semaine · modèle", percent: 99, resetsAt: future}
      ]};
      services.usage.codex.snapshot = {resetCredits: 1, limits: [{label: "Semaine", minutes: 10080, percent: 46, resetsAt: future}]};
      services.usage.gemini.snapshot = {limits: [
        {window: "five_hour", label: "Session en cours", percent: 10, resetsAt: future},
        {window: "seven_day", label: "Semaine", percent: 25, resetsAt: future}]};
      previewAudio.volume = 65; previewAudio.muted = false; previewAudio.microphoneMuted = false;
      bar.services = Object.assign({}, services, {audio: previewAudio});
      return () => {
        services.system.cpuUsage = previous.cpu; services.system.memoryUsage = previous.memory;
        services.system.gpuText = previous.gpu; services.system.diskUsage = previous.disk;
        services.system.telemetry.system = previous.systemSnapshot;
        services.system.telemetry.gpu = previous.gpuSnapshot;
        services.system.telemetry.usbDevices = previous.usbDevices;
        services.system.telemetry.hidppBatteries = previous.hidppBatteries;
        services.system.telemetry.systemUpdatedAt = previous.systemUpdatedAt;
        services.system.telemetry.gpuUpdatedAt = previous.gpuUpdatedAt;
        services.power.battery = previous.battery; services.power.onBattery = previous.onBattery;
        services.power.bluetoothDevices = previous.keyboards;
        services.power.phoneName = previous.phoneName;
        services.power.phoneRelay.invalidate();
        services.power.phoneRelay.snapshot = previous.phoneSnapshot;
        services.power.earbudsData.snapshot = previous.earbudsSnapshot;
        services.brightness.values = previous.brightness;
        services.calendar.weather.snapshot = previous.weather;
        services.usage.claude.snapshot = previous.claude; services.usage.codex.snapshot = previous.codex;
        services.usage.gemini.snapshot = previous.gemini;
        bar.services = Qt.binding(() => app.services);
      };
    }
    function test_grouped_bar_preserves_readings_without_overlap() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar);
      try {
        app.coordinator.close(app.coordinator.mode);
        wait(450);
        const expectedHeight = fixture.theme.barGroupHeight;
        const expectedTop = fixture.theme.barTopInset;
        const expectedReserved = expectedHeight + expectedTop;
        const dialPitch = fixture.theme.barSize(32) + fixture.theme.barSize(4);
        fixture.stage = "bar geometry: " + JSON.stringify({top: bar.reservedTop,
          capsuleTop: bar.capsuleTopInset, capsuleY: bar.capsule.y,
          messengerTop: bar.capsule.messengerHost.barTop});
        compare(bar.reservedTop, expectedReserved);
        compare(bar.capsuleTopInset, expectedTop);
        compare(bar.capsule.y, bar.capsuleTopInset);
        compare(bar.capsule.messengerHost.barTop, bar.capsuleTopInset);
        compare(bar.capsule.messengerHost.workAreaTop, bar.reservedTop);
        const notch = findChild(bar.contentItem, "calendarNotch");
        compare(notch.mapToItem(bar.contentItem, 0, notch.height).y, bar.height);
        compare(notch.height, bar.blockHeight);
        compare(notch.corner, bar.capsule.radius);
        verify(notch.attachedToBottom); verify(!notch.attachedToTop);
        fuzzyCompare(notch.mapToItem(bar.contentItem, notch.width / 2, 0).x, bar.width / 2, 0.5);
        fuzzyCompare(bar.capsule.mapToItem(bar.contentItem, bar.capsule.width / 2, 0).x, bar.width / 2, 0.5);
        compare(bar.capsule.height, expectedHeight);
        compare(bar.capsule.y + bar.capsule.height, bar.reservedTop);
        const blocks = ["systemBlock", "batteryBlock", "connectivityBlock", "levelsBlock", "usageBlock"]
          .map(name => findChild(bar.contentItem, name));
        for (const block of blocks) {
          fixture.stage = "block geometry: " + (block ? block.objectName + " " + block.width + "x" + block.height : "missing");
          verify(block !== null); verify(block.visible);
          compare(block.height, expectedHeight);
          compare(bar.capsule.height, block.height, "All compact widgets share one row");
          compare(block.mapToItem(bar.contentItem, 0, 0).y, expectedTop);
        }
        const cellGroups = [["systemPill", "memoryPill", "gpuPill", "vramPill"], ["batteryPill", "keyboardBatteryPill"],
          ["microphonePill", "doNotDisturbPill", "bluetoothPill", "wifiPill"],
          ["brightnessPill", "volumePill"], ["gptUsageDial", "claudeUsageDial", "geminiUsageDial"]];
        for (let group = 0; group < cellGroups.length; ++group) {
          const block = blocks[group];
          for (const [index, name] of cellGroups[group].entries()) {
            const cell = findChild(block, name);
            fixture.stage = "single-row alignment: " + name;
            verify(cell !== null && cell.visible);
            const center = cell.mapToItem(block, cell.width / 2, cell.height / 2);
            fixture.stage += " " + JSON.stringify({center, blockWidth: block.width, blockHeight: block.height});
            if (block.objectName === "usageBlock") {
              // Dual-ring dials stack two countdowns; the column is centred on the dial.
              const countdown = findChild(block, name + "Countdowns");
              fixture.stage = "quota grid " + name + ": " + JSON.stringify({center,
                caption: countdown.mapToItem(block, 0, 0), bottom: cell.mapToItem(block, 0, cell.height), index});
              verify(countdown !== null && countdown.visible);
              const caption = countdown.mapToItem(block, 0, 0);
              verify(caption.x >= cell.mapToItem(block, cell.width, 0).x);
              fuzzyCompare(caption.y + countdown.height / 2, center.y, 0.5);
              compare(cell.scale, 1);
              compare(cell.width, findChild(bar.contentItem, "systemPill").width);
              if (index === 0) fuzzyCompare(center.x, expectedHeight / 2, 0.5);
              else {
                const previous = findChild(block, cellGroups[group][index - 1]).parent;
                verify(cell.mapToItem(block, 0, 0).x >=
                  previous.mapToItem(block, previous.width, 0).x + fixture.theme.barSize(4));
              }
              fuzzyCompare(center.y, expectedHeight / 2, 0.01);
              continue;
            }
            compare(center.x, expectedHeight / 2 + index * dialPitch);
            compare(center.y, expectedHeight / 2);
          }
        }
        fixture.stage = "group accents and live readings";
        compare(findChild(bar.contentItem, "volumePill").accent.toString(), "#eed49f");
        compare(findChild(bar.contentItem, "brightnessPill").accent.toString(), "#eed49f");
        for (const name of ["storageBlock", "storagePill"])
          compare(findChild(bar.contentItem, name).accent.toString(), "#c6a0f6");
        for (const name of ["systemBlock", "systemPill", "memoryPill", "gpuPill", "vramPill"])
          compare(findChild(bar.contentItem, name).accent.toString(), "#91d7e3");
        for (const value of [app.services.calendar.timeText, notch.dateText, "19°"])
          verify(visibleText(notch).includes(value), "Missing visible reading: " + value);
        for (const [name, value] of [["systemPill", 23], ["gpuPill", 17], ["vramPill", 25], ["memoryPill", 51],
            ["batteryPill", 63], ["keyboardBatteryPill", 84],
            ["volumePill", 65], ["brightnessPill", 80], ["storagePill", 42]]) {
          const cell = findChild(bar.contentItem, name);
          fixture.stage = "dial reading: " + name;
          verify(cell !== null && cell.visible);
          compare(cell.value, value);
          compare(cell.fraction, value / 100);
          compare(cell.tooltipText, value + "%");
          verify(findChild(cell, "dialIcon") !== null);
          verify(!visibleText(cell).includes("%"), "The percentage stays in the tooltip");
        }
        const surfaces = blocks.concat([notch, bar.capsule,
          findChild(bar.contentItem, "storageBlock"), findChild(bar.contentItem, "updatesPill")]);
        verifyNonOverlappingSurfaces(bar, surfaces);
        const row = findChild(bar.contentItem, "topLeftBarModules");
        const children = Array.from(row.children).filter(item => item.visible && item.width > 0);
        compare(children.map(item => item.objectName).join(","),
          "batteryBlock,usageBlock");
        for (let i = 1; i < children.length; ++i)
          compare(children[i].x - children[i - 1].x - children[i - 1].width, row.spacing);
        compare(row.mapToItem(bar.contentItem, 0, 0).x, 10);
        compare(row.y, expectedTop);
        compare(row.spacing, row.y, "Group gaps match the top margin");
        const right = findChild(bar.contentItem, "topRightBarModules");
        compare(Array.from(right.children).filter(item => item.visible && item.width > 0)
          .map(item => item.objectName).join(","), "updatesPill,connectivityBlock,storageBlock,levelsBlock,systemBlock");
        fuzzyCompare(right.mapToItem(bar.contentItem, right.width, 0).x, bar.width - 10, 0.5);
        compare(right.y, row.y);
        compare(right.spacing, row.spacing);
        const updates = findChild(right, "updatesPill"), connectivity = findChild(right, "connectivityBlock");
        const storage = findChild(right, "storageBlock"), levels = findChild(right, "levelsBlock");
        compare(updates.parent, right);
        compare(storage.parent, right);
        compare(connectivity.x - updates.x - updates.width, row.y);
        compare(storage.x - connectivity.x - connectivity.width, row.y);
        compare(levels.x - storage.x - storage.width, row.y);
        compare(storage.height, expectedHeight);
        compare(row.y + row.height, bar.reservedTop);
        app.services.system.cpuUsage = 100; app.services.system.memoryUsage = 100;
        app.services.system.gpuText = "100%"; app.services.system.diskUsage = 100;
        app.services.system.telemetry.acceptSystem({cpu: 100, memory: 100});
        app.services.system.telemetry.acceptGpu({gpu: {poweredOn: true, usage: 100}});
        for (const mode of ["workspaces", "system", "calendar"]) {
          app.coordinator.open(mode, bar.monitorName);
          wait(450);
          compare(bar.reservedTop, expectedReserved);
          if (mode !== "workspaces") compare(bar.capsule.width, mode === "calendar" ? 460 : 340);
          verifyNonOverlappingSurfaces(bar, surfaces);
        }
      } finally { app.coordinator.close(app.coordinator.mode); restore(); }
    }
    function test_top_batteries_extend_horizontally_on_one_row() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar);
      const battery = findChild(bar.contentItem, "batteryBlock");
      const expectedHeight = fixture.theme.barGroupHeight;
      const expectedReserved = expectedHeight + fixture.theme.barTopInset;
      const sixDialWidth = 6 * fixture.theme.barSize(32) + 5 * fixture.theme.barSize(4)
        + (expectedHeight - fixture.theme.barSize(32));
      try {
        app.coordinator.close(app.coordinator.mode);
        app.coordinator.messenger.hide();
        wait(450);
        compare(battery.height, expectedHeight);
        const keyboards = app.services.power.bluetoothDevices;
        app.services.power.bluetoothDevices = Array.from({length: 5}, (_, index) =>
          Object.assign({}, keyboards[0], {address: "00:00:00:00:00:0" + index}));
        tryCompare(battery, "width", sixDialWidth);
        compare(battery.height, expectedHeight);
        compare(bar.reservedTop, expectedReserved);
        wait(20);
        verifyNonOverlappingSurfaces(bar, [findChild(bar.contentItem, "topLeftBarModules"),
          findChild(bar.contentItem, "topRightBarModules"), findChild(bar.contentItem, "calendarNotch"), bar.capsule]);
        app.services.power.bluetoothDevices = [];
        tryCompare(battery, "height", expectedHeight);
        tryCompare(battery, "width", expectedHeight);
        tryCompare(bar, "reservedTop", expectedReserved);
      } finally { restore(); }
    }
    function test_system_dials_keep_unknown_distinct_from_zero() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar);
      const telemetry = app.services.system.telemetry;
      const cpu = findChild(bar.contentItem, "systemPill"), gpu = findChild(bar.contentItem, "gpuPill");
      const vram = findChild(bar.contentItem, "vramPill");
      const memory = findChild(bar.contentItem, "memoryPill");
      try {
        app.services.system.gpuText = "--";
        compare(gpu.value, 17, "Use the numeric GPU measurement, not its old text label");
        telemetry.acceptSystem({cpu: 0, memory: 0});
        compare(vram.value, 25);
        telemetry.acceptGpu({gpu: {poweredOn: true, usage: 0, memoryUsedBytes: 0, memoryTotalBytes: 4294967296}});
        for (const dial of [cpu, gpu, vram, memory]) {
          verify(dial.known); compare(dial.value, 0); compare(dial.tooltipText, "0%");
        }
        telemetry.acceptGpu({gpu: {poweredOn: true, usage: 0, memoryUsedBytes: 0, memoryTotalBytes: 0}});
        verify(gpu.known); verify(!vram.known); compare(vram.tooltipText, "—");
        telemetry.acceptGpu({gpu: {poweredOn: true, usage: 12}});
        verify(gpu.known); verify(!vram.known);
        telemetry.acceptGpu({gpu: {poweredOn: false}});
        verify(!gpu.known); compare(gpu.value, null); verify(!vram.known);
        telemetry.systemUpdatedAt = telemetry.now - 6000;
        verify(!cpu.known); verify(!memory.known);
        compare(cpu.value, null); compare(memory.value, null);
      } finally { restore(); }
    }
    function test_mouse_battery_follows_keyboard_and_shares_battery_states() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar), power = app.services.power;
      const originalPowerDevices = power.powerDevices, keyboards = power.bluetoothDevices;
      const mouse = {icon: "input-mouse", address: "MOUSE", dbusPath: "/mouse", deviceName: "MX Anywhere 3S",
        connected: true, batteryAvailable: true, battery: 0.35};
      try {
        power.bluetoothDevices = keyboards.concat([mouse]);
        tryVerify(() => findChild(bar.contentItem, "mouseBatteryPill") !== null);
        const dial = findChild(bar.contentItem, "mouseBatteryPill"), keyboard = findChild(bar.contentItem, "keyboardBatteryPill");
        tryVerify(() => dial.y > keyboard.y || dial.y === keyboard.y && dial.x > keyboard.x);
        compare(dial.parent, keyboard.parent); compare(dial.width, keyboard.width); compare(dial.height, keyboard.height);
        compare(dial.iconName, "mouse"); compare(dial.value, 35); compare(dial.tooltipText, "35%");
        compare(dial.accent.toString(), keyboard.accent.toString());
        power.bluetoothDevices = keyboards.concat([Object.assign({}, mouse, {battery: 0.12})]);
        compare(dial.value, 12); compare(dial.accent.toString(), "#ed8796");
        power.powerDevices = [{ready: true, isPresent: true, type: UPowerDeviceType.Mouse,
          model: "MX Anywhere 3S", nativePath: "hidpp_battery_0", state: UPowerDeviceState.Charging}];
        verify(dial.charging); compare(dial.accent.toString(), "#a6da95");
        power.powerDevices = [];
        power.bluetoothDevices = keyboards.concat([Object.assign({}, mouse, {connected: false})]);
        tryVerify(() => findChild(bar.contentItem, "mouseBatteryPill") === null);
        verify(keyboard.visible);
      } finally { power.powerDevices = originalPowerDevices; restore(); }
    }
    function relaySample(percent, pluggedIn = false, charging = false) {
      const relay = app.services.power.phoneRelay, time = Date.now();
      verify(relay.accept({event: "relay", mode: "passive", available: true,
        phone: {percent, pluggedIn, charging, updatedAt: time + 2000}, fitbit: null,
        observedAt: time, receivedAt: time}));
    }
    function earbudSample(percent, charging = false) {
      const source = app.services.power.earbudsData, time = Date.now();
      // A missing case value may coexist with known earbuds. An entirely
      // unknown provider is unavailable and must not produce a dial.
      const budLevel = percent === null ? 100 : percent;
      verify(source.accept({event:"earbuds",mode:"passive",available:true,observedAt:time,receivedAt:time,
        case:{percent,charging},left:{percent:budLevel,charging},right:{percent:budLevel,charging}
      }));
    }
    function test_phone_battery_shares_the_accessory_dial_and_connection_states() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar), power = app.services.power;
      try {
        power.phoneName = "Pixel 8 Pro";
        relaySample(95);
        tryVerify(() => findChild(bar.contentItem, "phoneBatteryPill") !== null);
        const dial = findChild(bar.contentItem, "phoneBatteryPill");
        const keyboard = findChild(bar.contentItem, "keyboardBatteryPill");
        const block = findChild(bar.contentItem, "batteryBlock");
        tryVerify(() => dial.y > keyboard.y || dial.y === keyboard.y && dial.x > keyboard.x);
        compare(dial.parent, keyboard.parent); compare(dial.width, keyboard.width); compare(dial.height, keyboard.height);
        compare(dial.iconName, "smartphone"); compare(dial.value, 95); compare(dial.tooltipText, "95%");
        compare(dial.lowThreshold, 40); verify(!dial.interactive); compare(dial.actionHint, "");
        compare(dial.accent.toString(), keyboard.accent.toString());
        verify(dial.accessibleText.includes("Pixel 8 Pro"));
        relaySample(40); compare(dial.accent.toString(), "#f4dbd6"); verify(!block.warning);
        relaySample(39); compare(dial.value, 39); compare(dial.accent.toString(), "#ed8796"); verify(block.warning);
        relaySample(39, true, true);
        verify(dial.charging); compare(dial.accent.toString(), "#a6da95");
        verify(!block.warning); verify(block.pluggedIn);
        relaySample(null, true, false);
        verify(dial.pluggedIn); verify(!dial.known); compare(dial.tooltipText, "—");
        relaySample(null, null, null);
        verify(!dial.pluggedIn); verify(!dial.known); verify(!block.warning);
        relaySample(0); verify(dial.known); compare(dial.tooltipText, "0%");
        power.phoneRelay.accept({event: "relay", mode: "passive", available: false});
        tryVerify(() => findChild(bar.contentItem, "phoneBatteryPill") === null);
        verify(keyboard.visible); verify(!block.pluggedIn); verify(!block.warning);
        relaySample(96);
        tryVerify(() => findChild(bar.contentItem, "phoneBatteryPill") !== null);
        compare(findChild(bar.contentItem, "phoneBatteryPill").value, 96);
        power.phoneRelay.invalidate(); // EOF/stale: never retain the last green dial.
        tryVerify(() => findChild(bar.contentItem, "phoneBatteryPill") === null);
      } finally { restore(); }
    }
    function test_fitbit_follows_phone_and_shows_only_the_percentage() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar), relay = app.services.power.phoneRelay;
      try {
        relaySample(80);
        const sync = Date.now() - 15 * 60000;
        const report = {event: "relay", mode: "passive", available: true, phone: relay.snapshot.phone,
          fitbit: {percent: 42, updatedAt: sync}, observedAt: Date.now(), receivedAt: Date.now()};
        verify(relay.accept(report));
        tryVerify(() => findChild(bar.contentItem, "fitbitBatteryPill") !== null);
        const dial = findChild(bar.contentItem, "fitbitBatteryPill");
        const phone = findChild(bar.contentItem, "phoneBatteryPill");
        tryVerify(() => dial.x > phone.x);
        compare(dial.parent, phone.parent); compare(dial.width, phone.width); compare(dial.height, phone.height);
        compare(dial.iconName, "watch"); compare(dial.value, 42); compare(dial.lowThreshold, 20);
        compare(dial.tooltipText, "42%"); compare(dial.actionHint, "");
        verify(!dial.charging); verify(!dial.interactive);
        verify(relay.accept(Object.assign({}, report, {fitbit: {percent: 19, updatedAt: sync}})));
        compare(dial.accent.toString(), "#ed8796");
        verify(relay.accept(Object.assign({}, report, {fitbit: {percent: 100, updatedAt: sync}})));
        verify(!dial.charging); compare(dial.accent.toString(), "#f4dbd6");
        relay.accept(Object.assign({}, report, {fitbit: null}));
        tryVerify(() => findChild(bar.contentItem, "fitbitBatteryPill") === null);
        verify(findChild(bar.contentItem, "phoneBatteryPill") !== null);
      } finally { relay.invalidate(); restore(); }
    }
    function test_one_earbud_dial_shows_case_and_warns_for_low_buds() {
      const bar = app.bars[0], restore = fictionalReadings(bar), power = app.services.power;
      try {
        relaySample(90);
        const source = power.earbudsData, time = Date.now();
        const event = {event:"earbuds", mode:"passive", available:true, observedAt:time, receivedAt:time,
          left:{percent:73, charging:false}, right:{percent:42, charging:true}, case:{percent:80, charging:false}
        };
        verify(source.accept(event));
        tryVerify(() => findChild(bar.contentItem, "earbudBatteryPill") !== null);
        const dial = findChild(bar.contentItem, "earbudBatteryPill");
        verify(findChild(bar.contentItem, "earbudBatteryPill1") === null);
        compare(dial.iconName,"headphones"); compare(dial.value,80);
        compare(dial.tooltipText,"Boîtier : 80%\nGauche : 73%\nDroite : 42%");
        verify(!dial.charging); verify(!dial.interactive); verify(!dial.warning);
        event.left = {percent:19, charging:false}; verify(source.accept(event));
        compare(dial.value,80); verify(dial.warning); compare(dial.indicatorColor.toString(),"#ed8796");
        verify(findChild(bar.contentItem,"batteryBlock").warning);
        event.case = {percent:80, charging:true}; verify(source.accept(event));
        verify(dial.charging); compare(dial.indicatorColor.toString(),"#ed8796");
        event.case = {percent:null, charging:null}; verify(source.accept(event));
        verify(!dial.known); compare(dial.indicatorColor.toString(),"#ed8796");
        event.left = {percent:20, charging:false}; verify(source.accept(event));
        verify(!dial.warning);
        event.right = {percent:18, charging:false}; verify(source.accept(event));
        compare(dial.tooltipText,"Boîtier : —\nGauche : 20%\nDroite : 18%"); verify(dial.warning);
        power.bluetoothDevices = [{name:"Pixel Buds Pro 2", address:"AUDIO", connected:true, batteryAvailable:true, battery:1}];
        const unknown = {percent:null,charging:null};
        verify(source.accept({event:"earbuds",mode:"passive",available:false,observedAt:null,receivedAt:time,
          case:unknown,left:unknown,right:unknown}));
        tryVerify(() => findChild(bar.contentItem, "earbudBatteryPill") === null);
        verify(findChild(bar.contentItem, "phoneBatteryPill") !== null);
      } finally { power.phoneRelay.invalidate(); restore(); }
    }
    function test_all_battery_widgets_share_unknown_powered_and_low_states() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar), power = app.services.power;
      const previousPowerDevices = power.powerDevices;
      const accessories = [
        {icon: "input-keyboard", address: "KEYBOARD", dbusPath: "/keyboard", connected: true, batteryAvailable: false},
        {icon: "input-mouse", address: "MOUSE", dbusPath: "/mouse", name: "Test mouse", connected: true, batteryAvailable: false}
      ];
      const dialNames = ["batteryPill", "keyboardBatteryPill", "mouseBatteryPill", "earbudBatteryPill", "phoneBatteryPill"];
      try {
        power.powerDevices = [];
        power.battery = {ready: true, isPresent: true, percentage: null}; power.onBattery = true;
        power.bluetoothDevices = accessories; relaySample(null, null, null);
        earbudSample(null, null);
        tryVerify(() => dialNames.every(name => findChild(bar.contentItem, name) !== null));
        const dials = dialNames.map(name => findChild(bar.contentItem, name));
        const block = findChild(bar.contentItem, "batteryBlock");
        compare(power.batteries.length, 5); verify(!block.warning); verify(!block.pluggedIn);
        for (const dial of dials) {
          verify(dial.visible); verify(!dial.known);
          compare(dial.tooltipText, dial.objectName === "earbudBatteryPill" ? "Boîtier : —\nGauche : 100%\nDroite : 100%" : "—");
          compare(dial.indicatorColor.toString(), dials[0].indicatorColor.toString());
          compare(dial.width, dials[0].width); compare(dial.height, dials[0].height);
        }
        power.onBattery = false;
        power.powerDevices = accessories.map(device => ({ready: true, isPresent: true,
          nativePath: device.dbusPath, state: UPowerDeviceState.Charging}));
        relaySample(null, true, false);
        earbudSample(null, true);
        verify(block.pluggedIn); verify(!block.warning);
        for (const dial of dials) {
          verify(dial.pluggedIn); verify(!dial.known);
          compare(dial.tooltipText, dial.objectName === "earbudBatteryPill" ? "Boîtier : —\nGauche : 100%\nDroite : 100%" : "—");
          compare(dial.indicatorColor.toString(), "#a6da95");
          verify(dial.accessibleText.includes("Powered")); verify(!dial.accessibleText.includes("Charging"));
        }
        power.onBattery = true; power.powerDevices = [];
        for (const level of [100, 40, 20, 12, 0]) {
          power.battery = {ready: true, isPresent: true, percentage: level / 100};
          power.bluetoothDevices = accessories.map(device => Object.assign({}, device, {batteryAvailable: true, battery: level / 100}));
          relaySample(level);
          earbudSample(level);
          compare(block.warning, level < 40); verify(!block.pluggedIn);
          for (const dial of dials) {
            verify(dial.known);
            compare(dial.tooltipText, dial.objectName === "earbudBatteryPill"
              ? "Boîtier : " + level + "%\nGauche : " + level + "%\nDroite : " + level + "%" : level + "%");
            verify(!dial.pluggedIn);
            const threshold = dial.objectName === "phoneBatteryPill" ? 40 : 20;
            compare(dial.lowThreshold, threshold);
            compare(dial.indicatorColor.toString(), level < threshold ? "#ed8796" : "#f4dbd6");
          }
        }
        power.bluetoothDevices = accessories.map(device => Object.assign({}, device, {connected: false}));
        power.phoneRelay.invalidate();
        verify(findChild(bar.contentItem, "earbudBatteryPill") !== null, "Phone shutdown does not hide Fast Pair");
        power.earbudsData.invalidate();
        tryVerify(() => dialNames.slice(1).every(name => findChild(bar.contentItem, name) === null));
        compare(power.batteries.length, 1); verify(findChild(bar.contentItem, "batteryPill").visible);
      } finally { power.powerDevices = previousPowerDevices; restore(); }
    }
    function test_dials_render_a_full_circle_and_preserve_battery_states() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar);
      const dial = findChild(bar.contentItem, "brightnessPill");
      const renderedDial = findChild(bar.contentItem, "storagePill");
      try {
        app.coordinator.close(app.coordinator.mode);
        // The left-hand storage dial stays inside the nested output even when
        // the full preview surface extends beyond its tiled parent's width.
        app.services.system.diskUsage = 100;
        wait(450);
        fixture.stage = "full dial fraction: " + renderedDial.fraction;
        compare(renderedDial.fraction, 1);
        compare(renderedDial.displayedFraction, 1);
        waitForRendering(renderedDial);
        // QtTest.grabImage returns transparent pixels for this layer surface.
        // Capture natively, as for the full bar preview, to inspect the seam
        // and all four quadrants at 100% without substituting a different view.
        const destination = Quickshell.env("QS_BAR_SCREENSHOT");
        if (destination) {
          let captured = false, saved = false;
          verify(renderedDial.grabToImage(result => {
            saved = result.saveToFile(destination.replace(/\.png$/, "-full.png"));
            captured = true;
          }));
          tryVerify(() => captured, 3000); verify(saved);
        }
        app.services.system.diskUsage = 25;
        wait(250);
        fixture.stage = "clockwise filling starts with the upper-right quarter";
        const arc = findChild(renderedDial, "dialLevelArc");
        verify(arc !== null);
        compare(arc.startAngle, -90); compare(arc.sweepAngle, 90);
        if (destination) {
          let captured = false, saved = false;
          verify(renderedDial.grabToImage(result => {
            saved = result.saveToFile(destination.replace(/\.png$/, "-quarter.png"));
            captured = true;
          }));
          tryVerify(() => captured, 3000); verify(saved);
        }
        app.services.system.diskUsage = 0;
        app.services.brightness.values = {[bar.monitorName]: 0};
        wait(250);
        fixture.stage = "empty dial";
        verify(dial.known); compare(dial.fraction, 0);
        compare(renderedDial.displayedFraction, 0);
        app.services.brightness.values = {};
        fixture.stage = "unknown dial";
        verify(!dial.known); compare(dial.value, null);
        compare(dial.tooltipText, "—"); verify(dial.accessibleText.includes("Unavailable"));

        const laptop = findChild(bar.contentItem, "batteryPill");
        const keyboard = findChild(bar.contentItem, "keyboardBatteryPill");
        app.services.power.battery = {ready: true, isPresent: true, percentage: 0.12};
        fixture.stage = "low laptop battery, normal keyboard battery";
        compare(laptop.accent.toString(), "#ed8796");
        compare(keyboard.accent.toString(), "#f4dbd6");
        app.services.power.onBattery = false;
        fixture.stage = "charging laptop battery";
        verify(laptop.charging); compare(laptop.accent.toString(), "#a6da95");
        compare(keyboard.accent.toString(), "#f4dbd6");

        const volume = findChild(bar.contentItem, "volumePill");
        previewAudio.muted = true;
        fixture.stage = "muted volume";
        compare(volume.value, 65);
        verify(volume.muted); compare(volume.tooltipText, "65%"); verify(volume.accessibleText.includes("Muted"));
        app.services.system.diskUsage = 42;
        fixture.stage = "dial hover tooltip";
        mouseMove(renderedDial, 16, 16);
        const tooltip = findChild(renderedDial, "dialTooltip");
        tryCompare(tooltip, "opened", true, 1500);
        compare(tooltip.text, "42%");
        verify(tooltip.y >= renderedDial.height, "Top widgets show their tooltips below the dial");
        const tooltipShape = findChild(tooltip.background, "dialTooltipGlassShape");
        verify(tooltipShape !== null, "Tooltips outside the capsules need their own compositor geometry");
        verify(tooltipShape.visible && tooltipShape.width > 0 && tooltipShape.height > 0);
        if (Quickshell.env("QS_TEST_GLASS_PLUGIN")) verify(tooltipShape.enabled);
        if (Quickshell.env("QS_TOOLTIP_DIAGNOSTIC")) {
          const tip = findChild(renderedDial, "dialTooltip");
          const hoverPoint = renderedDial.mapToItem(bar.contentItem, 16, 16);
          fixture.tooltipPointerExit = -1;
          fixture.stage = "native pointer " + JSON.stringify(hoverPoint);
          tooltipPointer.exec(["hyprctl", "dispatch", "hl.dsp.cursor.move({x="
            + Math.round((bar.screen.x || 0) + bar.margins.left + hoverPoint.x) + ",y=" + Math.round((bar.screen.y || 0) + hoverPoint.y) + "})"]);
          tryCompare(fixture, "tooltipPointerExit", 0, 3000);
          wait(900);
          console.log("Tooltip diagnostic", JSON.stringify({visible: tip.visible, opened: tip.opened,
            width: tip.width, height: tip.height, opacity: tip.opacity, popupType: tip.popupType,
            itemVisible: tip.contentItem.visible, position: tip.contentItem.mapToItem(bar.contentItem, 0, 0)}));
          fixture.tooltipCaptureExit = -1;
          tooltipCapture.running = true;
          tryCompare(fixture, "tooltipCaptureExit", 0, 3000);
        }
        compare(bar.reservedTop, fixture.theme.barGroupHeight + fixture.theme.barTopInset);
      } finally {
        mouseMove(bar.contentItem, bar.contentItem.width / 2, 100);
        previewAudio.muted = false;
        restore();
      }
    }
    function test_dial_blocks_have_concentric_ends_and_round_singletons() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar);
      function verifyEnds(blockName, firstName, lastName) {
        fixture.stage = "concentric ends: " + blockName;
        const block = findChild(bar.contentItem, blockName);
        const first = findChild(block, firstName), last = findChild(block, lastName);
        verify(block !== null && first !== null && last !== null);
        const firstCenter = first.mapToItem(block, first.width / 2, first.height / 2);
        const lastCenter = last.mapToItem(block, last.width / 2, last.height / 2);
        fixture.stage += " " + JSON.stringify({firstCenter, lastCenter, width: block.width, height: block.height});
        const half = fixture.theme.barGroupHeight / 2;
        compare(firstCenter.x, half);
        compare(firstCenter.y, half);
        compare(lastCenter.x, block.width - half);
        compare(lastCenter.y, block.height - half);
        if (first === last) compare(block.width, block.height);
      }
      try {
        wait(50);
        verifyEnds("storageBlock", "storagePill", "storagePill");
        verifyEnds("systemBlock", "systemPill", "vramPill");
        verifyEnds("connectivityBlock", "microphonePill", "wifiPill");
        verifyEnds("batteryBlock", "batteryPill", "keyboardBatteryPill");
        verifyEnds("levelsBlock", "brightnessPill", "volumePill");
        const keyboards = app.services.power.bluetoothDevices;
        app.services.power.bluetoothDevices = [];
        wait(50);
        verifyEnds("batteryBlock", "batteryPill", "batteryPill");
        app.services.power.battery = null;
        app.services.power.bluetoothDevices = keyboards;
        wait(50);
        verifyEnds("batteryBlock", "keyboardBatteryPill", "keyboardBatteryPill");
      } finally { restore(); }
    }
    function test_block_icons_and_inset_outlines_match_dials() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar);
      try {
        wait(50);
        for (const [name, iconName] of [
            ["updatesPill", "pill-icon"], ["microphonePill", "barCellIcon"], ["doNotDisturbPill", "barCellIcon"],
            ["bluetoothPill", "barCellIcon"], ["wifiPill", "dialIcon"],
            ["storagePill", "dialIcon"], ["batteryPill", "dialIcon"], ["keyboardBatteryPill", "dialIcon"],
            ["volumePill", "dialIcon"], ["brightnessPill", "dialIcon"], ["systemPill", "dialIcon"],
            ["memoryPill", "dialIcon"], ["gpuPill", "dialIcon"], ["vramPill", "dialIcon"],
            ["gptUsageDial", "dialLogo"], ["claudeUsageDial", "dialLogo"], ["geminiUsageDial", "dialLogo"]]) {
          const icon = findChild(findChild(bar.contentItem, name), iconName);
          verify(icon !== null, name);
          // Dual-ring usage dials shrink the logo to clear their inner ring.
          const size = name === "claudeUsageDial" || name === "geminiUsageDial"
            ? fixture.theme.barSize(13) : fixture.theme.barIconSize;
          compare(icon.width, size, name);
          compare(icon.height, size, name);
        }
        for (const [name, outlineName] of [["updatesPill", "pill-outline"]]) {
          const block = findChild(bar.contentItem, name), outline = findChild(block, outlineName);
          verify(outline.visible);
          verify(block.fadedOutline);
          compare(outline.border.color, Qt.alpha(block.accent, fixture.theme.barTrackOpacity));
          fuzzyCompare(outline.x, fixture.theme.barOutlineInset(), 0.001);
          fuzzyCompare(outline.y, fixture.theme.barOutlineInset(), 0.001);
          fuzzyCompare(outline.width, block.width - 2 * outline.x, 0.001);
          fuzzyCompare(outline.height, 28 * fixture.theme.barScale, 0.001);
          fuzzyCompare(outline.border.width, fixture.theme.barOutlineWidth, 0.001);
          compare(outline.radius, outline.height / 2);
        }
        const connectivity = findChild(bar.contentItem, "connectivityBlock");
        fixture.stage = "connectivity has no shared outline";
        verify(!findChild(connectivity, "barBlockOutline").visible);
        for (const name of ["microphonePill", "doNotDisturbPill", "bluetoothPill"]) {
          const cell = findChild(connectivity, name), ring = findChild(cell, "barCellOutline");
          fixture.stage = "connectivity ring " + name + ": " + JSON.stringify({x: ring.x, y: ring.y,
            width: ring.width, height: ring.height, radius: ring.radius, stroke: ring.border.width,
            faded: cell.fadedOutline, cellWidth: cell.width, cellHeight: cell.height});
          verify(ring.visible);
          verify(cell.fadedOutline);
          fuzzyCompare(ring.width, 28 * fixture.theme.barScale, 0.001);
          compare(ring.height, ring.width);
          compare(ring.radius, ring.width / 2);
          fuzzyCompare(ring.x + ring.width / 2, cell.width / 2, 0.001);
          fuzzyCompare(ring.y + ring.height / 2, cell.height / 2, 0.001);
          fuzzyCompare(ring.border.width, fixture.theme.barOutlineWidth, 0.001);
        }
        const wifiDial = findChild(connectivity, "wifiPill");
        verify(findChild(wifiDial, "dialLevelArc") !== null);
        compare(wifiDial.width, fixture.theme.barSize(32));
        compare(wifiDial.height, fixture.theme.barSize(32));
        for (const name of ["timePill", "datePill", "weatherPill"]) {
          const cell = findChild(bar.contentItem, name), label = findChild(cell, "notchLabel");
          fixture.stage = "calendar label " + name + ": " + label.font.pixelSize;
          compare(label.font.pixelSize, name === "timePill" ? fixture.theme.barSize(14.4)
            : name === "weatherPill" ? fixture.theme.barSize(12) : fixture.theme.barSize(11.2));
          compare(label.font.bold, name === "timePill");
          verify(findChild(cell, "barCellOutline") === null);
        }
      } finally { restore(); }
    }
    function test_calendar_has_one_hover_and_click_target_including_padding() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], block = findChild(bar.contentItem, "calendarNotch");
      const cells = ["timePill", "datePill", "weatherPill"].map(name => findChild(block, name));
      try {
        app.coordinator.close(app.coordinator.mode);
        mouseMove(block, block.corner + 8, block.height / 2);
        tryCompare(block, "hovered", true);
        verify(findChild(block, "barBlockOutline") === null, "The notch has no border");
        compare(block.accent, fixture.theme.electricCyan);
        compare(block.accent.toString(), "#00f5ff");
        compare(findChild(block, "timePill").color, block.accent);
        compare(findChild(findChild(block, "timePill"), "notchLabel").color.toString(), "#000000");
        mouseClick(block, block.corner + 8, block.height / 2);
        compare(app.coordinator.mode, "calendar");
        app.coordinator.close("calendar");
        for (const cell of cells) {
          mouseMove(cell, cell.width / 2, cell.height / 2);
          verify(block.hovered);
          mouseClick(cell);
          compare(app.coordinator.mode, "calendar");
          app.coordinator.close("calendar");
        }
        mouseMove(bar.contentItem, bar.contentItem.width / 2, 100);
        tryCompare(block, "hovered", false);
      } finally { app.coordinator.close(app.coordinator.mode); }
    }
    function test_workspaces_and_bottom_calendar_are_centered_on_each_screen() {
      app.coordinator.close(app.coordinator.mode);
      app.coordinator.messenger.hide();
      wait(450);
      for (const bar of app.bars) {
        const notch = findChild(bar.contentItem, "calendarNotch");
        fuzzyCompare(bar.capsule.mapToItem(bar.contentItem, bar.capsule.width / 2, 0).x,
          bar.width / 2, 0.5);
        fuzzyCompare(notch.mapToItem(bar.contentItem, notch.width / 2, 0).x, bar.width / 2, 0.5);
        compare(notch.mapToItem(bar.contentItem, 0, notch.height).y, bar.height);
        compare(bar.reservedTop, fixture.theme.barGroupHeight + fixture.theme.barTopInset, "The bottom notch adds no reserved space");
      }
    }
    function test_connectivity_selects_individual_circles() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], block = findChild(bar.contentItem, "connectivityBlock");
      const cells = ["microphonePill", "doNotDisturbPill", "bluetoothPill", "wifiPill"].map(name => findChild(block, name));
      try {
        app.coordinator.close(app.coordinator.mode);
        verify(block.circularContent); verify(!block.interactive);
        for (const cell of cells) {
          const highlight = findChild(cell, "barCellHighlight") || findChild(cell, "dialHighlight");
          if (cell.objectName !== "wifiPill") verify(cell.circular);
          compare(cell.width, fixture.theme.barSize(32)); compare(cell.height, fixture.theme.barSize(32));
          compare(highlight.radius, cell.height / 2);
          mouseMove(cell, 16, 16);
          tryCompare(cell, "hovered", true); verify(!block.hovered);
          for (const other of cells) if (other !== cell) verify(!other.hovered);
        }
        app.coordinator.open("wifi", bar.monitorName);
        mouseMove(bar.contentItem, bar.contentItem.width / 2, 100);
        verify(cells[3].hovered); verify(!cells[2].hovered); verify(!block.hovered);
      } finally {
        app.coordinator.close(app.coordinator.mode);
        mouseMove(bar.contentItem, bar.contentItem.width / 2, 100);
      }
    }
    function test_connectivity_dims_off_states_without_disabling_controls() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], services = app.services;
      const previous = {devices: services.network.devices, wifiEnabled: services.network.wifiEnabled,
        bluetooth: services.bluetooth.nativeDevices, bluetoothAdapter: services.bluetooth.adapter,
        dnd: services.notifications.doNotDisturb,
        microphoneAvailable: previewAudio.microphoneAvailable, microphoneMuted: previewAudio.microphoneMuted};
      function check(name, dimmed, iconName) {
        fixture.stage = "connectivity state " + name + ": " + iconName + ", dimmed=" + dimmed;
        const cell = findChild(bar.contentItem, name), icon = findChild(cell, "barCellIcon");
        const ring = findChild(cell, "barCellOutline");
        compare(cell.dimmed, dimmed); compare(cell.iconName, iconName);
        const color = dimmed ? Qt.alpha(cell.accent, fixture.theme.barDimmedOpacity) : cell.accent;
        const ringColor = Qt.alpha(color, fixture.theme.barTrackOpacity);
        compare(icon.color, color); compare(ring.border.color, ringColor);
        verify(cell.visible && cell.interactive && ring.visible && cell.fadedOutline);
        compare(cell.width, fixture.theme.barSize(32));
        compare(cell.height, fixture.theme.barSize(32));
        cell.forceHovered = true;
        tryCompare(findChild(cell, "barCellHighlight"), "color",
          Qt.alpha(cell.accent, fixture.theme.barSelectionOpacity));
        compare(icon.color, color); compare(ring.border.color, ringColor);
        cell.forceHovered = false;
      }
      function checkWifi(dimmed, iconName, expectedValue, expectedTooltip) {
        fixture.stage = "connectivity wifi state: " + iconName + ", dimmed=" + dimmed + ", value=" + expectedValue;
        const dial = findChild(bar.contentItem, "wifiPill"), icon = findChild(dial, "dialIcon");
        compare(dial.dimmed, dimmed); compare(dial.iconName, iconName);
        compare(dial.known, expectedValue !== null);
        compare(dial.value, expectedValue);
        compare(dial.fraction, expectedValue === null ? 0 : expectedValue / 100);
        compare(dial.tooltipText, expectedTooltip);
        const color = dimmed ? Qt.alpha(dial.accent, fixture.theme.barDimmedOpacity) : dial.accent;
        compare(icon.color, color);
        verify(dial.visible && dial.interactive);
        compare(dial.width, fixture.theme.barSize(32));
        compare(dial.height, fixture.theme.barSize(32));
        dial.forceHovered = true;
        tryCompare(findChild(dial, "dialHighlight"), "color",
          Qt.alpha(dial.accent, fixture.theme.barSelectionOpacity));
        compare(icon.color, color);
        dial.forceHovered = false;
      }
      function wifiDevice(connected, strength) {
        return {type: DeviceType.Wifi, networks: {values: [{name: "Preview", connected: connected,
          signalStrength: strength, security: WifiSecurityType.Open, known: true}]}};
      }
      try {
        app.coordinator.close(app.coordinator.mode);
        bar.services = Object.assign({}, services, {audio: previewAudio});
        services.bluetooth.adapter = previewBluetoothAdapter;
        previewBluetoothAdapter.enabled = false;
        services.bluetooth.nativeDevices = [];
        check("bluetoothPill", true, "bluetooth-off");
        previewBluetoothAdapter.enabled = true;
        check("bluetoothPill", false, "bluetooth");
        services.bluetooth.nativeDevices = [{address: "00:00:00:00:00:02", name: "Preview",
          connected: true, paired: true}];
        check("bluetoothPill", false, "bluetooth");
        services.bluetooth.nativeDevices = [];
        check("bluetoothPill", false, "bluetooth");
        previewBluetoothAdapter.enabled = false;
        check("bluetoothPill", true, "bluetooth-off");

        services.network.wifiEnabled = false; services.network.devices = [];
        checkWifi(true, "wifi-off", null, "—");
        services.network.wifiEnabled = true;
        services.network.devices = [wifiDevice(false, 0.9)];
        checkWifi(true, "wifi-off", null, "—");
        services.network.devices = [wifiDevice(true, 0.9)];
        checkWifi(false, "wifi", 90, "90%");
        services.network.devices = [wifiDevice(true, 0.1)];
        checkWifi(false, "wifi-zero", 10, "10%");
        services.network.wifiEnabled = false;
        services.network.devices = [{type: DeviceType.Wired, name: "eth-preview", connected: true}];
        checkWifi(false, "ethernet-port", 100, "Ethernet");
        services.network.devices = [];
        checkWifi(true, "wifi-off", null, "—");

        previewAudio.microphoneAvailable = true; previewAudio.microphoneMuted = false;
        check("microphonePill", false, "mic");
        previewAudio.microphoneMuted = true;
        check("microphonePill", true, "mic-off");
        previewAudio.microphoneMuted = false; previewAudio.microphoneAvailable = false;
        check("microphonePill", true, "mic-off");
        previewAudio.microphoneAvailable = true;
        check("microphonePill", false, "mic");

        services.notifications.doNotDisturb = false;
        check("doNotDisturbPill", false, "bell");
        services.notifications.doNotDisturb = true;
        check("doNotDisturbPill", true, "bell-off");
        services.notifications.doNotDisturb = false;
        check("doNotDisturbPill", false, "bell");
      } finally {
        services.network.devices = previous.devices; services.network.wifiEnabled = previous.wifiEnabled;
        services.bluetooth.nativeDevices = previous.bluetooth;
        services.bluetooth.adapter = previous.bluetoothAdapter;
        services.notifications.doNotDisturb = previous.dnd;
        previewAudio.microphoneAvailable = previous.microphoneAvailable;
        previewAudio.microphoneMuted = previous.microphoneMuted;
        // Restore the forceHovered bindings after the synthetic hover checks.
        const block = findChild(bar.contentItem, "connectivityBlock");
        findChild(block, "bluetoothPill").forceHovered = Qt.binding(() => app.coordinator.isOpen("bluetooth", bar.monitorName));
        findChild(block, "wifiPill").forceHovered = Qt.binding(() => app.coordinator.isOpen("wifi", bar.monitorName));
        findChild(block, "microphonePill").forceHovered = Qt.binding(() => app.coordinator.microphoneFeedbackActive
          && bar.monitorName === app.coordinator.microphoneFeedbackTargetMonitor);
        findChild(block, "doNotDisturbPill").forceHovered = Qt.binding(() => services.notifications.dndFeedbackActive
          && services.notifications.dndFeedbackTargetMonitor === bar.monitorName);
        bar.services = Qt.binding(() => app.services);
      }
    }
    function test_updates_selection_is_inset_and_does_not_move() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], pill = findChild(bar.contentItem, "updatesPill");
      const background = findChild(pill, "pill-background"), highlight = findChild(pill, "pill-selection");
      try {
        app.coordinator.close(app.coordinator.mode);
        // The preceding chat test leaves its closing animation in flight.
        // Wait for its input region to disappear before hovering the left row.
        tryCompare(bar.capsule.messengerHost, "presented", false, 1000);
        wait(450);
        fixture.stage = "updates hover";
        mouseMove(pill, pill.width / 2, pill.height / 2);
        tryCompare(pill, "hovered", true);
        fixture.stage = "updates highlight color";
        tryCompare(highlight, "color", Qt.alpha(pill.accent, fixture.theme.barSelectionOpacity));
        fixture.stage = "updates highlight geometry";
        compare(highlight.x, fixture.theme.barSelectionInset());
        compare(highlight.y, fixture.theme.barSelectionInset());
        compare(highlight.width, fixture.theme.barSize(32)); compare(highlight.height, fixture.theme.barSize(32));
        compare(background.transform.length, 0);
        compare(background.mapToItem(pill, 0, 0).y, 0);
      } finally {
        mouseMove(bar.contentItem, bar.contentItem.width / 2, 100);
      }
    }
    function test_volume_and_brightness_highlight_only_their_own_dial() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar);
      const block = findChild(bar.contentItem, "levelsBlock");
      const volume = findChild(block, "volumePill"), brightness = findChild(block, "brightnessPill");
      const volumeHighlight = findChild(volume, "dialHighlight");
      const brightnessHighlight = findChild(brightness, "dialHighlight");
      const selection = Qt.alpha(block.accent, fixture.theme.barSelectionOpacity);
      function check(volumeActive, brightnessActive) {
        compare(volume.forceHovered, volumeActive);
        compare(brightness.forceHovered, brightnessActive);
        tryCompare(volumeHighlight, "color", volumeActive ? selection : Qt.rgba(0, 0, 0, 0));
        tryCompare(brightnessHighlight, "color", brightnessActive ? selection : Qt.rgba(0, 0, 0, 0));
        verify(!block.hovered);
        tryCompare(findChild(block, "barBlockSelection"), "color", Qt.rgba(0, 0, 0, 0));
      }
      try {
        app.coordinator.close(app.coordinator.mode);
        mouseMove(bar.contentItem, bar.contentItem.width / 2, 100);
        check(false, false);
        fixture.stage = "volume feedback is local to the volume dial";
        app.coordinator.showVolume(bar.monitorName); check(true, false);
        fixture.stage = "brightness feedback replaces only the active dial";
        app.coordinator.showBrightness(bar.monitorName, false); check(false, true);
        fixture.stage = "audio selector highlights only volume";
        app.coordinator.open("audio", bar.monitorName); check(true, false);
        fixture.stage = "feedback on another monitor does not highlight this bar";
        app.coordinator.open("volume", "other-preview-monitor"); check(false, false);
        app.coordinator.open("brightness", "other-preview-monitor"); check(false, false);
        app.coordinator.close(app.coordinator.mode); check(false, false);
      } finally { app.coordinator.close(app.coordinator.mode); restore(); }
    }
    function test_grouped_controls_keep_independent_actions() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar);
      const oldDnd = app.services.notifications.doNotDisturb;
      try {
        for (const [name, mode] of [["systemPill", "system"], ["gpuPill", "system"], ["vramPill", "system"], ["memoryPill", "system"],
            ["wifiPill", "wifi"], ["bluetoothPill", "bluetooth"],
            ["volumePill", "audio"], ["updatesPill", "updates"]]) {
          const cell = findChild(bar.contentItem, name);
          verify(cell !== null && cell.interactive && cell.visible);
          cell.leftClicked();
          compare(app.coordinator.mode, mode);
          compare(app.coordinator.targetMonitor, bar.monitorName);
          compare(previewAudio.microphoneMuted, false);
          compare(app.services.notifications.doNotDisturb, oldDnd);
          app.coordinator.close(mode);
        }
        const microphone = findChild(bar.contentItem, "microphonePill");
        verify(microphone !== null && microphone.interactive && microphone.visible);
        microphone.leftClicked();
        compare(previewAudio.microphoneMuted, true);
        compare(app.coordinator.mode, "workspaces");
        const notifications = findChild(bar.contentItem, "doNotDisturbPill");
        notifications.leftClicked();
        compare(app.services.notifications.doNotDisturb, !oldDnd);
        compare(previewAudio.microphoneMuted, true);
        compare(app.coordinator.mode, "workspaces");
        const brightness = findChild(bar.contentItem, "brightnessPill");
        brightness.wheelUp();
        compare(app.services.brightness.value(bar.monitorName), 85);
        compare(previewAudio.volume, 65);
        compare(app.coordinator.mode, "brightness");
        findChild(bar.contentItem, "volumePill").wheelDown();
        compare(previewAudio.volume, 60);
        compare(app.services.brightness.value(bar.monitorName), 85);
        compare(app.coordinator.mode, "volume");
      } finally {
        app.coordinator.close(app.coordinator.mode);
        app.services.notifications.doNotDisturb = oldDnd;
        app.services.brightness.reset();
        restore();
      }
    }
    function test_single_line_central_capsules_match_the_bar_height() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], capsule = bar.capsule;
      try {
        app.coordinator.messenger.hide();
        tryCompare(capsule.messengerHost, "presented", false, 1000);
        for (const [mode, name] of [["volume", "volumeIndicator"],
            ["brightness", "brightnessIndicator"], ["media", "nowPlayingIndicator"],
            ["bluetooth", "bluetoothSelector"], ["wifi", "wifiSelector"], ["updates", "updateSelector"]]) {
          fixture.stage = "compact central capsule: " + mode;
          app.coordinator.open(mode, bar.monitorName);
          const view = findChild(capsule, name);
          compare(view.implicitHeight, bar.blockHeight);
          compare(capsule.targetHeight, bar.blockHeight);
          tryCompare(capsule, "height", bar.blockHeight, 1000);
          compare(capsule.y, bar.capsuleTopInset);
          compare(capsule.radius, Math.min(bar.blockHeight / 2, fixture.theme.barSize(18)));
          verify(capsule.width <= 340);
        }
        compare(findChild(capsule, "voiceDictationIndicator").implicitHeight, bar.blockHeight);
        compare(capsule.panelWidth, 340, "Keep the detailed panels within the compact width limit");
        compare(capsule.calendarPanelWidth, 460, "The calendar alone gets a wider agenda layout");
        for (const mode of ["calendar", "system", "storage", "audio"]) {
          app.coordinator.open(mode, bar.monitorName);
          verify(capsule.targetHeight > bar.blockHeight);
          compare(capsule.maximumWidth, 340);
          compare(capsule.targetWidth <= capsule.modeMaximumWidth(mode), true);
        }
      } finally { app.coordinator.close(app.coordinator.mode); }
    }
    function test_search_results_resize_without_moving_the_search_field() {
      const bar = app.bars[0], capsule = bar.capsule;
      const apps = app.services.appLauncher;
      const previous = {applications: apps.applications, appQuery: apps.query};
      const names = Array.from({length: 30}, (_, index) => "Result " + String(index).padStart(2, "0"));
      try {
        app.coordinator.messenger.hide();
        tryCompare(capsule.messengerHost, "presented", false, 1000);
        apps.applications = names.map(name => ({id: name + ".desktop", name, noDisplay: false,
          genericName: "", keywords: [], comment: "", startupClass: "", icon: "application-x-executable", actions: []}));
        const mode = "launcher";
        const controller = apps;
        const view = capsule.contentViews[mode];
        const field = findChild(view, "appSearchInput");
        const list = findChild(view, "appResults");
        controller.setQuery("");
        app.coordinator.targetMonitor = bar.monitorName;
        app.coordinator.mode = mode;
        tryCompare(capsule, "visualTargetMode", mode, 1000);
        tryCompare(capsule, "height", 398, 1000);
        tryCompare(capsule, "transitionProgress", 1, 1000);
        tryCompare(field, "activeFocus", true);
        function stableSearch() {
          fixture.stage = mode + ": stable search geometry " + JSON.stringify({
            capsuleHeight: capsule.height, targetHeight: capsule.targetHeight, viewHeight: view.height,
            scale: view.scale, opacity: view.opacity, fieldY: field.mapToItem(capsule, 0, 0).y,
            viewport: list.height, focus: field.activeFocus});
          compare(view.height, capsule.height);
          compare(view.transform[0].xScale, 1);
          compare(view.transform[0].yScale, 1);
          compare(view.opacity, 1);
          fuzzyCompare(field.mapToItem(capsule, 0, 0).y, 7, 0.01);
          fuzzyCompare(list.height, capsule.height - 56, 0.01);
          verify(field.activeFocus);
        }
        fixture.stage = mode + ": shrink to a single result";
        controller.setQuery("Result 09");
        fixture.stage = mode + ": one result target " + capsule.targetHeight;
        compare(capsule.targetHeight, 98);
        let lastHeight = capsule.height;
        for (let frame = 0; frame < 5; ++frame) {
          wait(16);
          fixture.stage = mode + ": shrinking frame " + frame + ", height=" + capsule.height + ", previous=" + lastHeight;
          verify(capsule.height <= lastHeight && capsule.height >= 98);
          stableSearch();
          lastHeight = capsule.height;
        }
        verify(capsule.height > 98 && capsule.height < 398, "Resize must animate, not snap");
        fixture.stage = mode + ": reverse mid-resize";
        const interruptedHeight = capsule.height;
        controller.setQuery("");
        compare(capsule.targetHeight, 398);
        fuzzyCompare(capsule.height, interruptedHeight, 0.01, "Continue from the displayed size");
        wait(48);
        verify(capsule.height > interruptedHeight && capsule.height < 398);
        stableSearch();
        fixture.stage = mode + ": compact empty state";
        controller.setQuery("no-such-result");
        compare(capsule.targetHeight, 114);
        tryCompare(capsule, "height", 114, 1000);
        stableSearch();
        fixture.stage = mode + ": restore full results";
        controller.setQuery("");
        tryCompare(capsule, "height", 398, 1000);
        stableSearch();
      } finally {
        app.coordinator.close(app.coordinator.mode);
        apps.applications = previous.applications; apps.setQuery(previous.appQuery);
      }
    }
    function test_registry_and_real_bar_bindings() {
      wait(150);
      compare(app.coordinator.mode, "workspaces");
      verify(!app.services.system.enabled); verify(!app.services.dictation.enabled);
      verify(!app.services.auth.serviceEnabled); verify(!app.services.updates.autoCheckEnabled);
      verify(!app.services.network.active); verify(!app.services.bluetooth.active);
      verify(!app.services.usage.enabled);
      verify(app.coordinator.messenger.beeperData.demo);
      tryVerify(() => app.bars.length > 0);
      const capsule = app.bars[0].capsule;
      verify(capsule !== null, "The actual Bar must instantiate its central capsule");
      compare(capsule.services.audio, app.services.audio);
      compare(capsule.coordinator, app.coordinator);
      verify(capsule.messengerHost !== null);
      verify(capsule.width > 0); verify(capsule.width <= capsule.maximumWidth);
      verify(capsule.visible);
    }
    function test_native_picker_hides_chat_and_restores_draft() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], host = bar.capsule.messengerHost;
      const composer = findChild(host, "beeperComposer");
      const panel = findChild(host, "beeperBubble").contentItem.children.find(item => typeof item.focusNavigation === "function");
      const model = app.coordinator.messenger.beeperData;
      try {
        app.coordinator.messenger.show(bar.monitorName);
        tryCompare(host, "active", true); wait(450);
        composer.forceActiveFocus(); composer.text = "Keep the draft";
        const layer = bar.WlrLayershell.layer;
        verify(layer === WlrLayer.Top || layer === WlrLayer.Overlay);
        // These are the real signals emitted for selection, cancel and failure.
        panel.nativeDialogOpened();
        verify(!host.wantsKeyboard); verify(!host.active); verify(host.presented);
        verify(!panel.attachmentPickerReady);
        tryCompare(host, "presented", false, 1000);
        verify(panel.attachmentPickerReady);
        verify(!composer.visible); compare(bar.WlrLayershell.layer, layer);
        compare(model.draftText, "Keep the draft");
        panel.nativeDialogClosed();
        verify(host.active); verify(host.presented);
        compare(bar.WlrLayershell.layer, layer); verify(host.wantsKeyboard);
        panel.compose(); tryCompare(composer, "activeFocus", true);
        compare(model.draftText, "Keep the draft");
      } finally {
        host.nativeDialogOpen = false;
        app.coordinator.messenger.hide();
      }
    }
    function test_workspace_switch_closes_chat_and_preserves_draft() {
      const messenger = app.coordinator.messenger;
      tryVerify(() => messenger.targetWorkspaceId !== 0 || Hyprland.focusedWorkspace !== null);
      const bar = app.bars[0], host = bar.capsule.messengerHost;
      const composer = findChild(host, "beeperComposer");
      const originalWorkspace = Hyprland.focusedWorkspace.id;
      const destination = originalWorkspace === 2 ? 3 : 2;
      const model = messenger.beeperData;
      try {
        messenger.show(bar.monitorName);
        tryCompare(host, "active", true); wait(450);
        composer.forceActiveFocus(); composer.text = "Draft before switching workspace";
        const chatID = model.currentChatID;
        Hyprland.dispatch("hl.dsp.focus({ workspace = " + destination + " })");
        tryCompare(messenger, "targetWorkspaceId", destination);
        tryCompare(messenger, "visible", false);
        verify(!host.wantsKeyboard);
        tryCompare(host, "presented", false, 1000);
        messenger.show(bar.monitorName);
        tryCompare(host, "active", true);
        compare(model.currentChatID, chatID);
        compare(composer.text, "Draft before switching workspace");
      } finally {
        messenger.hide();
        Hyprland.dispatch("hl.dsp.focus({ workspace = " + originalWorkspace + " })");
        tryCompare(messenger, "targetWorkspaceId", originalWorkspace);
      }
    }
    function test_bar_brightness_uses_its_monitor_reading() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], brightness = app.services.brightness;
      const pill = findChild(bar.contentItem, "brightnessPill");
      verify(pill !== null);
      compare(brightness.monitors, app.coordinator.monitors);
      brightness.sample = 30;
      brightness.values = {};
      compare(pill.value, null); verify(!pill.known);
      brightness.values = {[bar.monitorName]: 80, "eDP-1": 30};
      compare(pill.value, 80); compare(pill.iconName, brightness.icon(bar.monitorName));
      brightness.sample = 45;
      compare(pill.value, 80);
      brightness.values = {[bar.monitorName]: 0};
      compare(pill.value, 0); verify(pill.known);
      brightness.reset();
    }
    function test_chat_weather_handoff_has_one_material_and_one_endpoint() {
      fixture.stage = "chat handoff: initialize";
      tryVerify(() => app.bars.length > 0);
      const bar = app.bars[0], capsule = bar.capsule, host = capsule.messengerHost;
      const bubble = findChild(host, "beeperBubble"), animation = findChild(bubble, "beeperBubbleReveal");
      const capsuleGlass = findChild(capsule, "capsuleGlassShape");
      const chatGlass = findChild(bubble, "beeperGlassShape");
      try {
        bubble.animate = false;
        app.coordinator.messenger.show(bar.monitorName);
        fixture.stage = "chat handoff: open " + JSON.stringify({progress: bubble.progress,
          active: host.active, blocked: app.coordinator.messenger.blocked});
        compare(bubble.progress, 1);
        bubble.animate = true;
        app.coordinator.open("calendar", bar.monitorName);
        animation.pause();
        fixture.stage = "chat handoff: calendar target " + JSON.stringify({targetHeight: capsule.targetHeight,
          sourceWidth: bubble.capsuleWidth, sourceHeight: bubble.capsuleHeight,
          targetWidth: capsule.targetWidth, capsuleHeight: capsule.height, surfaceHeight: bubble.surfaceItem.height,
          presented: host.presented, active: host.active, bubbleVisible: bubble.visible,
          hostVisible: host.visible, frameVisible: bar.barContent.visible, windowVisible: bar.visible,
          handoff: capsule.chatHandoff, drawBackground: capsule.drawBackground});
        verify(capsule.targetHeight > 45);
        compare(bubble.capsuleWidth, capsule.targetWidth);
        compare(bubble.capsuleHeight, capsule.targetHeight);
        compare(capsule.height, bubble.surfaceItem.height);
        for (const progress of [1, 0.6, 0.3, 0.05, 0.002]) {
          bubble.progress = progress;
          fixture.stage = "chat handoff frame " + progress + " " + JSON.stringify({visible: bubble.visible,
            drawBackground: capsule.drawBackground, width: capsule.width, surfaceWidth: bubble.surfaceItem.width,
            height: capsule.height, surfaceHeight: bubble.surfaceItem.height,
            calendarHeight: capsule.contentViews.calendar.height, calendarWidth: capsule.contentViews.calendar.width,
            targetHeight: capsule.targetHeight, targetWidth: capsule.targetWidth,
            calendarOpacity: capsule.contentViews.calendar.opacity});
          verify(bubble.visible); verify(!capsule.drawBackground);
          verify(!capsuleGlass.enabled);
          verify(!(capsuleGlass.enabled && chatGlass.enabled));
          verify(bubble.surfaceItem.height >= capsule.targetHeight);
          compare(capsule.width, bubble.surfaceItem.width);
          compare(capsule.height, bubble.surfaceItem.height);
          const calendar = capsule.contentViews.calendar;
          compare(calendar.width, capsule.targetWidth);
          compare(calendar.height, capsule.targetHeight);
          compare(calendar.opacity, 1, "The chat transition must be the widget's only fade");
          verifyBoundedContentScale(calendar, capsule);
        }
        bubble.progress = 0; animation.stop();
        verify(!bubble.visible); verify(capsule.drawBackground);
        compare(bubble.surfaceItem.width, capsule.width);
        compare(bubble.surfaceItem.height, capsule.height);
        compare(bubble.surfaceItem.y, capsule.y);
        const settledHeight = capsule.height;
        wait(80); compare(capsule.height, settledHeight, "No old height animation may finish after the handoff");

        // Reopen from weather, then reverse mid-morph toward a different panel.
        app.coordinator.messenger.show(bar.monitorName); animation.pause();
        verify(!capsule.drawBackground, "Opening from another widget must immediately share one surface");
        compare(bubble.capsuleHeight, settledHeight);
        compare(capsule.contentViews.calendar.opacity, 1, "Keep the outgoing widget during the chat opening");
        compare(capsule.contentViews.workspaces.opacity, 0, "Do not replace the outgoing widget with workspaces");
        bubble.progress = 0.45;
        const before = bubble.surfaceItem.height, y = bubble.surfaceItem.y;
        const calendar = capsule.contentViews.calendar;
        const alpha = calendar.opacity * capsule.opacity;
        const xScale = calendar.transform[0].xScale, yScale = calendar.transform[0].yScale;
        app.coordinator.open("wifi", bar.monitorName); animation.pause();
        fixture.stage = "interrupted chat handoff: " + JSON.stringify({
          alphaBefore: alpha, alphaAfter: calendar.opacity * capsule.opacity,
          xBefore: xScale, xAfter: calendar.transform[0].xScale,
          yBefore: yScale, yAfter: calendar.transform[0].yScale, progress: bubble.progress});
        compare(bubble.surfaceItem.height, before); compare(bubble.surfaceItem.y, y);
        fuzzyCompare(calendar.opacity * capsule.opacity, alpha, 0.001, "Interrupted handoff preserves the outgoing content");
        fuzzyCompare(calendar.transform[0].xScale, xScale, 0.001, "Interrupted handoff preserves horizontal zoom");
        fuzzyCompare(calendar.transform[0].yScale, yScale, 0.001, "Interrupted handoff preserves vertical zoom");
        compare(bubble.capsuleHeight, capsule.targetHeight);
        verify(!capsule.drawBackground);
        bubble.progress = 0; animation.stop();
        compare(bubble.surfaceItem.height, capsule.height);
      } finally {
        animation.stop(); bubble.animate = false;
        app.coordinator.messenger.hide(); app.coordinator.close(app.coordinator.mode);
        bubble.animate = true;
      }
    }
    function test_compact_widget_changes_keep_bounded_zoom_and_a_fixed_baseline() {
      tryVerify(() => app.bars.length > 0);
      const bar = app.bars[0], capsule = bar.capsule;
      try {
        app.coordinator.messenger.hide();
        tryCompare(capsule.messengerHost, "presented", false, 1000);
        app.coordinator.open("workspaces", bar.monitorName);
        wait(450);
        let sawWidthChange = false, sawCompression = false, sawExpansion = false;
        const initialWidth = capsule.width;
        for (const mode of ["bluetooth", "workspaces", "bluetooth"]) {
          app.coordinator.open(mode, bar.monitorName);
          for (let frame = 0; frame < 8; frame++) {
            wait(16);
            fixture.stage = "compact transition to " + mode + ", frame " + frame
              + ": " + JSON.stringify({height: capsule.height, top: capsule.y, targetTop: bar.capsuleTopInset});
            compare(capsule.height, bar.blockHeight);
            compare(capsule.y, bar.capsuleTopInset, "The capsule stays aligned with the bar throughout the morph");
            if (Math.abs(capsule.width - initialWidth) > 1) sawWidthChange = true;
            for (const name of ["workspaces", "bluetooth"]) {
              const view = capsule.contentViews[name];
              const center = view.mapToItem(capsule, view.width / 2, view.height / 2);
              fixture.stage = "compact transition " + mode + " / " + name + ", frame " + frame
                + ": " + JSON.stringify({centerY: center.y, height: capsule.height, width: view.width,
                  natural: Math.min(view.implicitWidth, capsule.maximumWidth), zoom: [view.transform[0].xScale, view.transform[0].yScale]});
              fuzzyCompare(center.y, capsule.height / 2, 0.01, name + " follows the center of the morphing surface");
              fuzzyCompare(view.width, Math.min(view.implicitWidth, capsule.maximumWidth), 0.01,
                name + " keeps its layout while the transform follows the moving edges");
              verifyBoundedContentScale(view, capsule);
              if (view.transform[0].xScale < 0.99) sawCompression = true;
              if (view.transform[0].xScale > 1.01) sawExpansion = true;
            }
          }
          // Reverse before completion, while both contents can still be visible.
        }
        verify(sawWidthChange, "Exercise a real change in length");
        verify(sawCompression && sawExpansion, "Both entering and leaving content must zoom horizontally");
        wait(450);
        compare(capsule.contentViews.bluetooth.transform[0].xScale, 1);
        compare(capsule.contentViews.bluetooth.transform[0].yScale, 1);
      } finally {
        app.coordinator.close(app.coordinator.mode);
      }
    }
    function test_special_workspace_addition_preserves_existing_buttons_through_reversals() {
      tryVerify(() => app.bars.length > 0);
      const bar = app.bars[0], capsule = bar.capsule;
      const widget = capsule.contentViews.workspaces;
      const slot = findChild(widget, "specialWorkspaceSlot");
      const reveal = findChild(widget, "specialWorkspaceReveal");
      const animation = findChild(widget, "specialWorkspaceTransition");
      try {
        app.coordinator.messenger.hide();
        tryCompare(capsule.messengerHost, "presented", false, 1000);
        app.coordinator.open("workspaces", bar.monitorName);
        widget.setSpecialWorkspace("", false);
        wait(450);
        compare(animation.duration, 220, "The special slot uses the common morph timing");
        const first = findChild(widget, "workspace-" + widget.workspaceIds[0]);
        const last = findChild(widget, "workspace-" + widget.workspaceIds[widget.workspaceCount - 1]);
        const buttonWidth = first.width;
        // Include reversal in both directions and a change of label width.
        for (const step of [
          {name: "Chat", frames: 18}, {name: "", frames: 18},
          {name: "Terminal", frames: 5}, {name: "", frames: 3},
          {name: "Chat", frames: 18}, {name: "Terminal", frames: 18},
          {name: "", frames: 18}
        ]) {
          const beforeWidth = capsule.width, beforeLayout = widget.width;
          const beforeAlpha = slot.opacity;
          const beforePosition = first.mapToItem(bar.contentItem, 0, 0).x;
          widget.setSpecialWorkspace(step.name ? "special:" + step.name : "");
          fixture.stage = "special workspace immediate change: " + step.name;
          fuzzyCompare(capsule.width, beforeWidth, 0.01);
          fuzzyCompare(widget.width, beforeLayout, 0.01, "No instantaneous layout resize");
          fuzzyCompare(slot.opacity, beforeAlpha, 0.001, "Interrupted fades resume from the displayed alpha");
          fuzzyCompare(first.mapToItem(bar.contentItem, 0, 0).x, beforePosition, 0.01);
          const growing = capsule.targetWidth > beforeWidth;
          let previousWidth = beforeWidth;
          for (let frame = 0; frame < step.frames; frame++) {
            wait(16);
            fixture.stage = "special workspace " + step.name + ", frame " + frame;
            const left = first.mapToItem(capsule, 0, 0).x;
            const right = first.mapToItem(capsule, first.width, 0).x;
            fuzzyCompare(right - left, buttonWidth, 0.01, "Existing buttons must not compress or stretch");
            fuzzyCompare(widget.width, capsule.width, 0.01, "Slot layout and surface share the same motion");
            verify(growing ? capsule.width >= previousWidth - 0.01 : capsule.width <= previousWidth + 0.01,
              "The capsule must approach its new size monotonically");
            previousWidth = capsule.width;
            fuzzyCompare(reveal.mapToItem(widget, 0, 0).x,
              last.mapToItem(widget, last.width, 0).x, 0.01, "Reveal the bubble outside the existing row");
          }
          if (step.frames === 18) {
            compare(capsule.width, capsule.targetWidth);
            compare(slot.opacity, step.name ? 1 : 0);
            compare(reveal.visible, step.name !== "");
          }
        }
      } finally {
        widget.setSpecialWorkspace("", false);
        app.coordinator.close(app.coordinator.mode);
      }
    }
    function test_horizontal_resize_can_turn_into_chat_without_layout_jump() {
      tryVerify(() => app.bars.length > 0);
      const bar = app.bars[0], capsule = bar.capsule, host = capsule.messengerHost;
      const bubble = findChild(host, "beeperBubble"), animation = findChild(bubble, "beeperBubbleReveal");
      try {
        app.coordinator.messenger.hide();
        tryCompare(host, "presented", false, 1000);
        app.coordinator.open("workspaces", bar.monitorName); wait(450);
        app.coordinator.open("bluetooth", bar.monitorName); wait(120);
        const view = capsule.contentViews.bluetooth;
        const width = view.width, height = view.height, alpha = view.opacity * capsule.opacity;
        const xScale = view.transform[0].xScale, yScale = view.transform[0].yScale;
        app.coordinator.messenger.show(bar.monitorName); animation.pause();
        fixture.stage = "horizontal resize enters chat: " + JSON.stringify({
          before: {width, height, alpha}, after: {width: view.width, height: view.height,
            alpha: view.opacity * capsule.opacity, xScale: view.transform[0].xScale, yScale: view.transform[0].yScale},
          sourceWidths: capsule.chatSourceWidths, sourceWeights: capsule.chatSourceOpacities,
          surface: {width: bubble.surfaceItem.width, height: bubble.surfaceItem.height}});
        fuzzyCompare(view.width, width, 0.01);
        compare(view.height, height);
        fuzzyCompare(view.opacity * capsule.opacity, alpha, 0.001);
        fuzzyCompare(view.transform[0].xScale, xScale, 0.001);
        fuzzyCompare(view.transform[0].yScale, yScale, 0.001);
        bubble.progress = 0.25;
        fixture.stage = "horizontal source during chat morph: " + JSON.stringify({width: view.width,
          expectedWidth: width, xScale: view.transform[0].xScale, yScale: view.transform[0].yScale,
          alpha: view.opacity * capsule.opacity});
        fuzzyCompare(view.width, width, 0.01, "Keep the layout captured during the horizontal resize");
        verifyBoundedContentScale(view, capsule);
        verify(view.transform[0].xScale > 1 && view.transform[0].yScale > 1,
          "Small outgoing content follows growth on both axes, just like large panels");
        const before = bubble.surfaceItem.width, sourceAlpha = view.opacity * capsule.opacity;
        app.coordinator.open("wifi", bar.monitorName); animation.pause();
        fixture.stage = "chat reverses toward a compact widget";
        fuzzyCompare(bubble.surfaceItem.width, before, 0.01);
        fuzzyCompare(view.width, width, 0.01);
        fuzzyCompare(view.opacity * capsule.opacity, sourceAlpha, 0.001);
        verifyBoundedContentScale(view, capsule);
      } finally {
        animation.stop(); bubble.animate = false;
        app.coordinator.messenger.hide(); app.coordinator.close(app.coordinator.mode);
        bubble.animate = true;
      }
    }
    function test_every_central_content_keeps_final_layout_and_shared_motion() {
      fixture.stage = "shared content: initialize";
      tryVerify(() => app.bars.length > 0);
      const bar = app.bars[0], capsule = bar.capsule;
      const animation = findChild(capsule, "capsuleContentTransition");
      compare(animation.duration, 220);
      try {
        app.coordinator.messenger.hide();
        tryCompare(capsule.messengerHost, "presented", false, 1000);
        app.coordinator.open("calendar", bar.monitorName);
        wait(450);
        // All views participate, including hidden notifications/dictation and
        // outgoing widgets whose layout must not follow the new outer width.
        const sizes = {};
        for (const mode of capsule.contentModes) {
          const view = capsule.contentViews[mode];
          sizes[mode] = {width: view.opacity > 0.001 ? view.width
            : Math.min(view.implicitWidth, capsule.maximumWidth), height: view.height};
        }
        app.coordinator.showVolume(bar.monitorName);
        wait(0); animation.pause();
        let sawResize = false;
        for (let frame = 0; frame < 20; frame++) {
          wait(16);
          capsule.transitionProgress = frame / 19;
          if (Math.abs(capsule.width - capsule.targetWidth) > 0.1
              || Math.abs(capsule.height - capsule.targetHeight) > 0.1) sawResize = true;
          for (const mode of capsule.contentModes) {
            const view = capsule.contentViews[mode];
            const center = view.mapToItem(capsule, view.width / 2, view.height / 2);
            fixture.stage = "shared content " + mode + " frame " + frame + ": " + JSON.stringify({
              width: view.width, height: view.height, expected: sizes[mode], scale: view.scale,
              opacity: view.opacity, parentOpacity: capsule.opacity, centerX: center.x, centerY: center.y,
              surfaceWidth: capsule.width, surfaceHeight: capsule.height});
            fuzzyCompare(view.width, sizes[mode].width, 0.01, mode + " keeps its layout width");
            fuzzyCompare(view.height, sizes[mode].height, 0.01, mode + " keeps its layout height");
            verifyBoundedContentScale(view, capsule);
            fuzzyCompare(center.x, capsule.width / 2, 0.6, mode + " stays horizontally centered");
            fuzzyCompare(center.y, capsule.height / 2, 0.6, mode + " stays centered in the growing surface");
          }
        }
        fixture.stage = "shared content: observed resize=" + sawResize;
        verify(sawResize, "Exercise a moving surface, not only its final frame");
      } finally {
        animation.stop();
        app.coordinator.close(app.coordinator.mode);
      }
    }
    function test_system_notifications_stay_in_bar_without_stealing_chat_focus() {
      tryVerify(() => app.bars.length > 0);
      const bar = app.bars[0], capsule = bar.capsule, host = capsule.messengerHost;
      const services = capsule.services;
      capsule.services = Object.assign({}, services, {notifications: noticeState});
      app.coordinator.services = capsule.services;
      try {
        fixture.stage = "focus chat";
        app.coordinator.messenger.show(bar.monitorName);
        tryCompare(host, "active", true);
        verify(app.services.notifications.suppressChatBanners);
        wait(30); // Let the host's explicit deferred focus request settle.
        const composer = findChild(host, "beeperComposer");
        verify(composer !== null);
        composer.forceActiveFocus();
        tryCompare(composer, "activeFocus", true);
        composer.text = "Keep this draft";
        wait(450);
        const panelWidth = host.surfaceItem.width, panelHeight = host.surfaceItem.height;
        noticeState.targetMonitor = bar.monitorName; noticeState.visible = true;
        fixture.stage = "notification enters";
        tryCompare(capsule, "targetMode", "notification");
        const popup = findChild(capsule, "barNotification");
        tryVerify(() => popup !== null && popup.enabled && popup.opacity > 0.99, 1000);
        fixture.stage = "notification geometry and focus";
        compare(findChild(host, "barNotification"), null);
        compare(capsule.y, bar.capsuleTopInset); verify(capsule.width <= capsule.maximumWidth);
        compare(host.surfaceItem.width, panelWidth); compare(host.surfaceItem.height, panelHeight);
        verify(host.active); verify(composer.activeFocus); compare(composer.text, "Keep this draft");
        compare(capsule.contentOpacity("workspaces"), 0);
        // A volume/brightness request takes the same bar slot, never the chat.
        app.coordinator.showVolume(bar.monitorName);
        fixture.stage = "volume";
        verify(!noticeState.visible); compare(capsule.targetMode, "volume"); verify(host.active);
        noticeState.visible = true;
        app.coordinator.showBrightness(bar.monitorName, false);
        fixture.stage = "brightness";
        verify(!noticeState.visible); compare(capsule.targetMode, "brightness"); verify(host.active);
        app.coordinator.close("brightness");
        wait(250); compare(capsule.contentOpacity("workspaces"), 0);
        verify(composer.activeFocus); compare(composer.text, "Keep this draft");
        fixture.stage = "dictation recording over chat";
        verify(!app.services.dictation.enabled, "The composition test must never open a microphone");
        app.services.dictation.setState("recording");
        app.coordinator.dictationTargetMonitor = bar.monitorName;
        tryCompare(capsule, "targetMode", "dictation");
        const waveform = findChild(capsule, "dictationWaveform");
        tryVerify(() => waveform !== null && waveform.visible && waveform.opacity > 0.99, 1000);
        compare(findChild(host, "voiceDictationIndicator"), null);
        verify(!visibleText(host).includes("Dictation"));
        verify(host.active); verify(composer.activeFocus); compare(composer.text, "Keep this draft");
        fixture.stage = "dictation transcription over chat";
        app.services.dictation.setState("transcribing");
        compare(capsule.targetMode, "dictation"); verify(host.active);
        verify(composer.activeFocus); compare(composer.text, "Keep this draft");
        app.services.dictation.setState("stopped");
        app.coordinator.dictationTargetMonitor = "";
        wait(250); compare(capsule.contentOpacity("workspaces"), 0);
        app.coordinator.open("audio", bar.monitorName);
        fixture.stage = "audio replacement";
        verify(!host.active); compare(app.coordinator.mode, "audio");
        verify(!app.services.notifications.suppressChatBanners);
        app.coordinator.messenger.show(bar.monitorName);
        compare(app.coordinator.mode, "workspaces"); tryCompare(host, "active", true);
        compare(composer.text, "Keep this draft");
        app.coordinator.open("calendar", bar.monitorName);
        fixture.stage = "calendar replacement";
        verify(!host.active); compare(app.coordinator.mode, "calendar");
        app.coordinator.messenger.show(bar.monitorName);
        compare(app.coordinator.mode, "workspaces"); compare(composer.text, "Keep this draft");
      } finally {
        noticeState.visible = false;
        app.services.dictation.setState("stopped");
        app.coordinator.dictationTargetMonitor = "";
        app.coordinator.messenger.hide();
        app.coordinator.mode = "workspaces";
        capsule.services = Qt.binding(() => app.services);
        app.coordinator.services = Qt.binding(() => app.services);
      }
    }
    function test_usage_dials_replace_the_panel_without_starting_clis_in_preview() {
      fixture.stage = "usage hover-only setup";
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], capsule = bar.capsule, usage = app.services.usage;
      const restore = fictionalReadings(bar);
      const block = findChild(bar.contentItem, "usageBlock");
      const controllerBinding = block.controller;
      try {
        verify(findChild(capsule, "usagePanel") === null);
        verify(block !== null && block.visible);
        usageHoverProbe.claude = usage.claude; usageHoverProbe.codex = usage.codex;
        usageHoverProbe.gemini = usage.gemini;
        usageHoverProbe.now = usage.now; usageHoverProbe.refreshCalls = 0;
        block.controller = usageHoverProbe;
        // Adding the fixture's battery block repositions this right-anchored row.
        wait(50);
        for (const [name, remaining, weekly, badge] of [["gptUsageDial", 54, null, "1"],
            ["claudeUsageDial", 80, 66, "2"], ["geminiUsageDial", 90, 75, ""]]) {
          const dial = findChild(block, name);
          fixture.stage = "usage reading " + name + " " + dial.value;
          verify(dial !== null && dial.visible);
          compare(dial.value, remaining); compare(dial.badgeText, "");
          compare(dial.dualRing, weekly !== null);
          if (weekly !== null) {
            compare(dial.innerValue, weekly);
            compare(dial.tooltipText, "5 h : " + remaining + "%\nSemaine : " + weekly + "%");
          } else compare(dial.tooltipText, remaining + "%");
          verify(dial.accessibleText.includes("Réinitialisation"));
          const logo = findChild(dial, "dialLogo");
          fixture.stage = "usage logo: " + JSON.stringify({visible: logo.visible, status: logo.status,
            y: logo.y, height: logo.height, dialHeight: dial.height, source: logo.source});
          verify(logo.visible); tryCompare(logo, "status", Image.Ready);
          compare(logo.y + logo.height / 2, dial.height / 2);
          compare(logo.width, weekly !== null ? fixture.theme.barSize(13) : fixture.theme.barIconSize);
          const counter = findChild(dial, "resetCreditsBadge");
          verify(counter !== null);
          compare(counter.visible, badge !== "");
          compare(findChild(counter, "resetCreditsCount").text, badge);
          fixture.stage = "usage pointer " + name;
          verify(!dial.interactive);
          compare(findChild(dial, "dialPointer").cursorShape, Qt.ArrowCursor);
          mouseMove(dial, 16, 16);
          fixture.stage = "usage hover " + name;
          tryCompare(findChild(dial, "dialTooltip"), "opened", true, 1500);
          fixture.stage = "usage ignore click " + name;
          mouseClick(dial); dial.leftClicked();
          fixture.stage = "usage no action " + name;
          compare(usageHoverProbe.refreshCalls, 0);
          compare(app.coordinator.mode, "workspaces");
        }
        app.coordinator.open("usage", bar.monitorName);
        compare(app.coordinator.mode, "workspaces");
        verify(!usage.enabled); verify(!usage.active); verify(!usage.loading);
        compare(usage.claude.run, 0); compare(usage.codex.run, 0);
        const claudeDial = findChild(block, "claudeUsageDial");
        const count = findChild(claudeDial, "resetCreditsCount");
        const counter = findChild(claudeDial, "resetCreditsBadge");
        usage.claude.snapshot = Object.assign({}, usage.claude.snapshot, {resetCredits: 0});
        verify(!counter.visible); compare(count.text, "");
        usage.claude.snapshot = Object.assign({}, usage.claude.snapshot, {resetCredits: null});
        verify(!counter.visible); compare(count.text, "");
        usage.claude.snapshot = Object.assign({}, usage.claude.snapshot, {resetCredits: 1});
        verify(counter.visible); compare(count.text, "1");
      } finally {
        block.controller = Qt.binding(() => controllerBinding);
        mouseMove(bar.contentItem, bar.contentItem.width / 2, 100);
        restore();
      }
    }
    function test_storage_opens_from_the_pill_without_starting_a_scan_in_preview() {
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], capsule = bar.capsule, storage = app.services.storage;
      const pill = findChild(bar.contentItem, "storagePill");
      const panel = findChild(capsule, "storagePanel");
      verify(pill !== null); verify(panel !== null); verify(pill.interactive);
      try {
        pill.leftClicked();
        tryCompare(capsule, "targetMode", "storage");
        verify(capsule.keyboardSelectorActive);
        compare(capsule.targetWidth, capsule.maximumWidth);
        compare(capsule.targetHeight, panel.implicitHeight);
        tryCompare(capsule, "height", panel.implicitHeight, 1000);
        tryVerify(() => panel.opacity > 0.99, 1000);
        verify(storage.active); verify(!storage.enabled); verify(!storage.loading);
        compare(storage.scanCount, 0);
        pill.leftClicked();
        compare(app.coordinator.mode, "workspaces"); verify(!storage.active);
      } finally { app.coordinator.close("storage"); }
    }
    function test_scrolling_history_does_not_resize_the_top_bar_or_panel() {
      tryVerify(() => app.bars.length > 0);
      const bar = app.bars[0], capsule = bar.capsule, host = capsule.messengerHost;
      const model = app.coordinator.messenger.beeperData;
      app.coordinator.messenger.show(bar.monitorName);
      tryCompare(host, "active", true); wait(450);
      const width = capsule.width, height = capsule.height;
      const panelWidth = host.surfaceItem.width, panelHeight = host.surfaceItem.height;
      const list = findChild(host, "beeperMessages");
      try {
        for (let i = 0; i < 6; ++i) {
          mouseWheel(list, list.width / 2, list.height / 2, 0, i < 3 ? 120 : -120, Qt.NoButton);
          wait(40);
          compare(capsule.width, width); compare(capsule.height, height);
          compare(host.surfaceItem.width, panelWidth); compare(host.surfaceItem.height, panelHeight);
        }
      } finally { app.coordinator.messenger.hide(); }
    }
    function test_z_optional_grouped_bar_screenshot() {
      const destination = Quickshell.env("QS_BAR_SCREENSHOT");
      if (!destination) return;
      tryVerify(() => app.bars.length > 0 && app.bars[0].monitorName !== "");
      const bar = app.bars[0], restore = fictionalReadings(bar);
      let capture = null;
      let children = [];
      try {
        app.coordinator.messenger.hide();
        app.coordinator.close(app.coordinator.mode);
        wait(500);
        // Quickshell's native contentItem has no QML engine for grabToImage.
        // A temporary wrapper preserves the production layout while providing
        // a QML-owned capture root; restore every child before disposing it.
        children = Array.from(bar.contentItem.children);
        capture = Qt.createQmlObject("import QtQuick; Item { width: parent.width; height: parent.height }", bar.contentItem);
        for (const child of children) child.parent = capture;
        wait(50);
        let finished = false, saved = false;
        verify(capture.grabToImage(result => {
          saved = result.saveToFile(destination);
          finished = true;
        }));
        tryVerify(() => finished, 3000);
        verify(saved, "Could not save grouped bar preview: " + destination);
        console.log("Grouped bar preview:", destination);
      } finally {
        for (const child of children) child.parent = bar.contentItem;
        if (capture) capture.destroy();
        restore();
      }
    }
  }
}
