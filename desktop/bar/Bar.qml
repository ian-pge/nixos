import Quickshell
import Quickshell.Hyprland
import Quickshell.Wayland
import QtQuick

import "../ui/Theme.js" as Theme
import "../shell"
import "../ui"

PanelWindow {
  id: window
  objectName: "desktopBar"
  readonly property Item capsule: centerMorph
  readonly property Item barContent: contentFrame
  readonly property QtObject dimming: dimmingPolicy

  required property var modelData
  required property var services
  required property var coordinator
  required property var messenger
  required property var assistant

  property bool entered: false
  readonly property bool beeperActive: messengerSurface.active
  readonly property int barTopInset: Theme.barTopInset
  readonly property int blockHeight: Theme.barSize(36)
  readonly property int capsuleTopInset: barTopInset
  readonly property int reservedTop: Theme.barGroupHeight + barTopInset
  readonly property var hyprlandMonitor: Hyprland.monitorFor(window.screen)
    ?? Hyprland.monitors.values.find(monitor => monitor.name === window.modelData.name)
    ?? null
  readonly property string monitorName: hyprlandMonitor !== null
    ? hyprlandMonitor.name : ""
  // A visible special workspace covers the regular active workspace. Match
  // IPC addresses/names: named workspaces no longer have numeric IDs.
  readonly property string visibleWorkspaceAddress: {
    const state = hyprlandMonitor?.lastIpcObject;
    return state?.specialWorkspace?.address || state?.specialWorkspace?.name
      || state?.activeWorkspace?.address || state?.activeWorkspace?.name || "";
  }
  // hasFullscreen also includes maximized windows. Only the compositor's
  // fullscreen bit (2), not maximized (1), should hide the resting bar.
  readonly property bool fullscreenActive: visibleWorkspaceAddress !== ""
    && Hyprland.toplevels.values.some(client => {
      const state = client.lastIpcObject;
      return state?.monitor === hyprlandMonitor?.id
        && (state?.workspace?.address || state?.workspace?.name) === visibleWorkspaceAddress
        && ((state?.fullscreen ?? 0) & 2) !== 0;
    })
  readonly property bool keyboardSelectorActive: centerMorph.keyboardSelectorActive

  screen: modelData

  anchors {
    top: true
    left: true
    right: true
  }

  margins {
    top: 0
    left: 0
    right: 0
  }

  // Keep the layer surface geometry fixed so expanding the update card cannot
  // nudge the other bar modules. The mask leaves the unused area click-through.
  // Keep the top inset inside the same stable surface.
  implicitHeight: screen.height
  color: "transparent"
  // Render against the full screen; an empty surface reserves the top edge.
  exclusionMode: ExclusionMode.Ignore
  // Raise this monitor's entire bar while a central widget is open. Keep it
  // mapped through the closing morph. A Top surface hidden by fullscreen stops
  // receiving frames, so changing its layer can stall before reaching Wayland.
  // Keep a stable Overlay surface and unmap it while fullscreen is undisturbed.
  WlrLayershell.layer: WlrLayer.Overlay
  visible: !fullscreenActive
    || centerMorph.interactionVisible || messengerSurface.active
    || messengerSurface.presented || bottomNotch.presented || fullscreenHideDelay.running
  WlrLayershell.namespace: "quickshell-top-bar"
  WlrLayershell.keyboardFocus: keyboardSelectorActive
    ? WlrKeyboardFocus.Exclusive : messengerSurface.wantsKeyboard || bottomNotch.wantsKeyboard
    ? WlrKeyboardFocus.OnDemand : WlrKeyboardFocus.None

  function restoreCenterFocus() {
    if (window.contentItem.Window.active) centerMorph.restoreFocus();
  }

  mask: Region {
    Region { item: topModules }
    Region { item: rightModules }
    Region { item: bottomNotch }
    Region { item: centerMorph.visible ? centerMorph : null }
    Region { item: messengerSurface.presented ? messengerSurface.surfaceItem : null }
  }

  Component.onCompleted: entered = true

  PanelWindow {
    screen: window.screen
    anchors { top: true; left: true; right: true }
    implicitHeight: window.reservedTop
    exclusiveZone: window.reservedTop
    exclusionMode: ExclusionMode.Normal
    color: "transparent"
    mask: Region {}
    WlrLayershell.namespace: "quickshell-top-reserve"
  }

  Timer {
    id: fullscreenHideDelay
    interval: 360
  }

  DimmingPolicy {
    id: dimmingPolicy
    centralMode: centerMorph.targetMode
    chatOpen: messengerSurface.active || bottomNotch.active
    specialWorkspaceOpen: (window.hyprlandMonitor?.lastIpcObject?.specialWorkspace?.id ?? 0) < 0
    opaqueTheme: !GlassState.enabled
  }

  PanelBackdrop {
    id: panelBackdrop
    objectName: "panelBackdrop"
    shown: dimmingPolicy.shellBackdropWanted
    suppressed: dimmingPolicy.shellSuppressed
  }

  Item {
    id: contentFrame
    objectName: "barContent"
    anchors.fill: parent
    anchors.leftMargin: 10
    anchors.rightMargin: 10
    z: 1
  }

  // The messenger's photo viewer, shared with the images of the chat notch.
  MessengerPhotoWindow {
    id: assistantPhotoWindow
    screen: window.screen
    open: bottomNotch.viewerOpen
    beeperData: window.messenger.beeperData
    attachment: bottomNotch.viewerAttachment
  }

  BottomNotch {
    id: bottomNotch
    parent: contentFrame
    z: 2
    anchors.horizontalCenter: parent.horizontalCenter
    anchors.bottom: parent.bottom
    calendar: services.calendar
    assistant: window.assistant
    photoWindow: assistantPhotoWindow
    panelWindow: window
    monitorName: window.monitorName
    windowFocused: window.contentItem.Window.active
    availableWidth: parent.width
    availableHeight: parent.height - window.reservedTop
    calendarOpen: coordinator.isOpen("calendar", window.monitorName)
    onCalendarRequested: coordinator.toggle("calendar", window.monitorName)
    onReturnFocusRequested: window.restoreCenterFocus()
    opacity: window.entered ? 1 : 0
    Behavior on opacity { NumberAnimation { duration: 240 } }
  }

  CentralCapsule {
    id: centerMorph
    parent: contentFrame
    services: window.services
    coordinator: window.coordinator
    messengerHost: messengerSurface
    monitorName: window.monitorName
    monitor: window.hyprlandMonitor
    entered: window.entered
    barTopInset: window.capsuleTopInset
    onInteractionVisibleChanged: {
      if (interactionVisible) fullscreenHideDelay.stop();
      else if (window.fullscreenActive) fullscreenHideDelay.restart();
    }
  }

  MessengerHost {
    id: messengerSurface
    parent: contentFrame
    anchors.fill: parent
    controller: window.messenger
    corrector: services.assistant
    panelWindow: window
    monitorName: window.monitorName
    windowFocused: window.contentItem.Window.active
    keyboardSelectorActive: window.keyboardSelectorActive
    dictating: services.dictation.active
      && window.monitorName === coordinator.dictationTargetMonitor
    barTop: window.capsuleTopInset
    workAreaTop: window.reservedTop
    sourceWidth: presented ? centerMorph.targetWidth : centerMorph.width
    sourceHeight: presented ? centerMorph.targetHeight : centerMorph.height
    onAboutToOpen: centerMorph.captureChatSource()
    onReturnFocusRequested: window.restoreCenterFocus()
  }

  Row {
    id: rightModules
    objectName: "topRightBarModules"
    parent: contentFrame
    z: 2
    anchors.right: parent.right
    y: window.barTopInset
    spacing: window.barTopInset
    opacity: window.entered ? 1 : 0
    Behavior on opacity { NumberAnimation { duration: 240 } }

    Pill {
      objectName: "updatesPill"
      outlined: true
      fadedOutline: true
      iconOnly: true
      iconName: services.updates.displayedIcon
      accent: Theme.sideUpdates
      forceHovered: coordinator.isOpen("updates", window.monitorName)
      interactive: true
      onLeftClicked: coordinator.toggle("updates", window.monitorName)
      onRightClicked: services.updates.forceStatus()
    }

    BarBlock {
      id: connectivityBlock
      objectName: "connectivityBlock"
      circularContent: true
      accent: Theme.sideConnectivity
      Row {
        spacing: Theme.barSize(4)
        BarCell {
          objectName: "microphonePill"
          outlined: true
          fadedOutline: true
          iconOnly: true
          circular: true
          iconName: !services.audio.microphoneAvailable || services.audio.microphoneMuted ? "mic-off" : "mic"
          dimmed: !services.audio.microphoneAvailable || services.audio.microphoneMuted
          accent: connectivityBlock.accent
          forceHovered: coordinator.microphoneFeedbackActive
            && window.monitorName === coordinator.microphoneFeedbackTargetMonitor
          interactive: true
          onLeftClicked: {
            if (services.audio.toggleMicrophoneMute()) coordinator.showMicrophoneFeedback(window.monitorName);
          }
          onRightClicked: coordinator.toggle("audio", window.monitorName)
        }
        BarCell {
          objectName: "doNotDisturbPill"
          outlined: true
          fadedOutline: true
          iconOnly: true
          circular: true
          iconName: services.notifications.doNotDisturb ? "bell-off" : "bell"
          dimmed: services.notifications.doNotDisturb
          accent: connectivityBlock.accent
          forceHovered: services.notifications.dndFeedbackActive
            && services.notifications.dndFeedbackTargetMonitor === window.monitorName
          interactive: true
          onLeftClicked: services.notifications.toggleDoNotDisturb(window.monitorName)
          onRightClicked: Quickshell.execDetached([
            "hyprctl", "eval", "quickshell_toggle_internal_keyboard()"
          ])
        }
        BarCell {
          objectName: "bluetoothPill"
          outlined: true
          fadedOutline: true
          iconOnly: true
          circular: true
          iconName: services.bluetooth.powered ? "bluetooth" : "bluetooth-off"
          dimmed: !services.bluetooth.powered
          accent: connectivityBlock.accent
          forceHovered: coordinator.isOpen("bluetooth", window.monitorName)
          interactive: true
          onLeftClicked: coordinator.toggle("bluetooth", window.monitorName)
        }
        BarDial {
          objectName: "wifiPill"
          readonly property bool connected: services.network.type === "wifi"
            || services.network.type === "ethernet"
          iconName: services.network.icon()
          label: services.network.type === "ethernet" ? "Ethernet" : "Wi-Fi"
          value: connected ? services.network.strength : null
          dimmed: !connected
          tooltipOverride: services.network.type === "ethernet" ? "Ethernet" : ""
          accent: connectivityBlock.accent
          forceHovered: coordinator.isOpen("wifi", window.monitorName)
          interactive: true
          onLeftClicked: coordinator.toggle("wifi", window.monitorName)
        }
      }
    }

    BarBlock {
      objectName: "storageBlock"
      circularContent: true
      accent: Theme.sideSystem
      forceHovered: coordinator.isOpen("storage", window.monitorName)
      BarDial {
        objectName: "storagePill"
        iconName: "hard-drive"
        label: "Storage used"
        value: services.system.diskUsage
        accent: Theme.sideSystem
        forceHovered: coordinator.isOpen("storage", window.monitorName)
        interactive: true
        onLeftClicked: coordinator.toggle("storage", window.monitorName)
      }
    }

    BarBlock {
      id: levelsBlock
      objectName: "levelsBlock"
      circularContent: true
      accent: Theme.sideVolume
      Row {
        spacing: Theme.barSize(4)
        BarDial {
          objectName: "brightnessPill"
          iconName: services.brightness.icon(window.monitorName)
          label: "Brightness"
          value: services.brightness.value(window.monitorName)
          accent: levelsBlock.accent
          forceHovered: coordinator.isOpen("brightness", window.monitorName)
          interactive: true
          onLeftClicked: coordinator.showBrightness(window.monitorName, false)
          onWheelUp: services.brightness.change(5, window.monitorName)
          onWheelDown: services.brightness.change(-5, window.monitorName)
        }
        BarDial {
          objectName: "volumePill"
          iconName: services.audio.icon()
          label: "Volume"
          value: services.audio.volume
          muted: services.audio.muted
          accent: levelsBlock.accent
          forceHovered: coordinator.isOpen("volume", window.monitorName)
            || coordinator.isOpen("audio", window.monitorName)
          interactive: true
          onLeftClicked: coordinator.toggle("audio", window.monitorName)
          onWheelUp: {
            services.audio.setVolume(services.audio.volumeStep);
            coordinator.showVolume(window.monitorName);
          }
          onWheelDown: {
            services.audio.setVolume(-services.audio.volumeStep);
            coordinator.showVolume(window.monitorName);
          }
        }
      }
    }

    BarBlock {
      id: systemBlock
      objectName: "systemBlock"
      circularContent: true
      readonly property var telemetry: services.system.telemetry
      accent: Theme.sideDisk
      forceHovered: coordinator.isOpen("system", window.monitorName)
      Row {
        spacing: Theme.barSize(4)
        BarDial {
          objectName: "systemPill"
          iconName: "cpu"
          label: "CPU"
          value: systemBlock.telemetry.systemFresh ? systemBlock.telemetry.system.cpu : null
          accent: systemBlock.accent
          interactive: true
          onLeftClicked: coordinator.toggle("system", window.monitorName)
        }
        BarDial {
          objectName: "memoryPill"
          iconName: "memory-stick"
          label: "RAM"
          value: systemBlock.telemetry.systemFresh ? systemBlock.telemetry.system.memory : null
          accent: systemBlock.accent
          interactive: true
          onLeftClicked: coordinator.toggle("system", window.monitorName)
        }
        BarDial {
          objectName: "gpuPill"
          iconName: "gpu"
          label: "GPU"
          value: systemBlock.telemetry.gpuFresh ? systemBlock.telemetry.gpu.usage : null
          accent: systemBlock.accent
          interactive: true
          onLeftClicked: coordinator.toggle("system", window.monitorName)
        }
        BarDial {
          objectName: "vramPill"
          iconName: "microchip"
          label: "VRAM"
          value: {
            const gpu = systemBlock.telemetry.gpuFresh ? systemBlock.telemetry.gpu : null;
            if (!Number.isFinite(gpu?.memoryUsedBytes) || !Number.isFinite(gpu?.memoryTotalBytes)
                || gpu.memoryTotalBytes <= 0) return null;
            return 100 * gpu.memoryUsedBytes / gpu.memoryTotalBytes;
          }
          accent: systemBlock.accent
          interactive: true
          onLeftClicked: coordinator.toggle("system", window.monitorName)
        }
      }
    }
  }

  Row {
    id: topModules
    objectName: "topLeftBarModules"
    parent: contentFrame
    z: 2
    anchors.left: parent.left
    y: window.barTopInset
    spacing: window.barTopInset
    opacity: window.entered ? 1 : 0
    Behavior on opacity { NumberAnimation { duration: 240 } }

    BarBlock {
      id: batteryBlock
      objectName: "batteryBlock"
      circularContent: true
      readonly property bool warning: services.power.batteries.some(device =>
          device.warning === true || !device.pluggedIn && device.percent !== null && device.percent < device.lowThreshold)
      readonly property bool pluggedIn: services.power.batteries.some(device => device.pluggedIn === true)
      visible: services.power.batteries.length > 0
      accent: warning ? Theme.error : pluggedIn ? Theme.batteryPluggedIn : Theme.sideBattery

      Row {
        spacing: Theme.barSize(4)
        BatteryDial {
          objectName: "batteryPill"
          visible: services.power.batteryAvailable
          iconName: "laptop"
          label: "Laptop battery"
          value: services.power.batteryPercent
          pluggedIn: services.power.batteryPluggedIn
        }
        Repeater {
          model: services.power.keyboardBatteries.length
          delegate: BatteryDial {
            required property int index
            readonly property var device: services.power.keyboardBatteries[index] ?? null
            objectName: index === 0 ? "keyboardBatteryPill" : "keyboardBatteryPill" + index
            iconName: "keyboard"
            label: "Keyboard battery" + (services.power.keyboardBatteries.length > 1 ? " " + (index + 1) : "")
            value: device?.percent ?? null
            pluggedIn: device?.pluggedIn === true
          }
        }
        Repeater {
          model: services.power.mouseBatteries.length
          delegate: BatteryDial {
            required property int index
            readonly property var device: services.power.mouseBatteries[index] ?? null
            objectName: index === 0 ? "mouseBatteryPill" : "mouseBatteryPill" + index
            iconName: "mouse"
            label: (device?.name || "Mouse") + " battery"
            value: device?.percent ?? null
            pluggedIn: device?.pluggedIn === true
          }
        }
        Repeater {
          model: services.power.earbudBatteries.length
          delegate: EarbudBatteryWidget {
            required property int index
            reading: services.power.earbudBatteries[index] ?? null
            dialName: index === 0 ? "earbudBatteryPill" : "earbudBatteryPill" + index
          }
        }
        Repeater {
          model: services.power.phoneBatteries.length
          delegate: BatteryDial {
            required property int index
            readonly property var device: services.power.phoneBatteries[index] ?? null
            objectName: index === 0 ? "phoneBatteryPill" : "phoneBatteryPill" + index
            iconName: "smartphone"
            label: (device?.name || "Phone") + " battery"
            value: device?.percent ?? null
            lowThreshold: device?.lowThreshold ?? 40
            pluggedIn: device?.pluggedIn === true
          }
        }
        Repeater {
          model: services.power.fitbitBatteries.length
          delegate: BatteryDial {
            required property int index
            readonly property var device: services.power.fitbitBatteries[index] ?? null
            objectName: index === 0 ? "fitbitBatteryPill" : "fitbitBatteryPill" + index
            iconName: "watch"
            label: "Fitbit battery"
            value: device?.percent ?? null
            lowThreshold: device?.lowThreshold ?? 20
            // The cloud API has no explicit plugged/charging state.
            pluggedIn: false
          }
        }
      }
    }

    UsageBlock {
      controller: services.usage
    }
  }
}
