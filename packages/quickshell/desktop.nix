{
  lib,
  runCommand,
  writeShellApplication,
  coreutils,
  ghostty,
  yazi,
  jq,
  pipewire,
  sound-theme-freedesktop,
  quickshellSystemStats,
  quickshellWeather,
  quickshellAgenda,
  quickshellVoiceSpectrum,
  quickshellBeeper,
  quickshellAssistant,
  quickshellMath,
  batteryRelayReceiver,
  claude-code,
  nodejs,
  codex,
  antigravity-cli,
  systemd,
}: let
  antigravityUsage = writeShellApplication {
    name = "quickshell-antigravity-usage";
    runtimeInputs = [systemd antigravity-cli];
    text = builtins.readFile ../../tools/quickshell/usage/antigravity-usage.sh;
  };
  attachmentPicker = writeShellApplication {
    name = "quickshell-beeper-pick-file";
    runtimeInputs = [coreutils ghostty yazi jq];
    text = builtins.readFile ../../tools/quickshell/pick-attachment.sh;
  };
  source = lib.cleanSourceWith {
    src = ../../desktop;
    filter = path: type: let
      name = baseNameOf path;
    in
      if type == "directory"
      then !(builtins.elem name ["tests" "docs" "previews"])
      else if builtins.elem name ["glass-test.qml" "pill-test.qml" "selection-test.qml"]
      then false
      else
        name
        == "qmldir"
        || name == "LICENSE"
        || lib.any (extension: lib.hasSuffix extension name) [
          ".qml"
          ".js"
          ".svg"
          ".png"
          ".jpg"
          ".webp"
          ".gif"
          ".ttf"
          ".otf"
          ".qsb"
        ];
  };
in
  runCommand "quickshell-desktop" {} ''
    cp -R ${source} "$out"
    chmod -R u+w "$out"
    substituteInPlace "$out/features/dictation/DictationController.qml" \
      --replace-fail '"quickshell-voice-spectrum"' '"${quickshellVoiceSpectrum}/bin/quickshell-voice-spectrum"'
    substituteInPlace "$out/features/system/SystemController.qml" \
      --replace-fail '"quickshell-system-stats"' '"${quickshellSystemStats}/bin/quickshell-system-stats"'
    substituteInPlace "$out/features/power/BatteryRelayData.qml" \
      --replace-fail '"battery-relay-receiver"' '"${batteryRelayReceiver}/bin/battery-relay-receiver"'
    substituteInPlace "$out/features/power/FastPairBatteryData.qml" \
      --replace-fail '"fast-pair-battery"' '"${batteryRelayReceiver}/bin/fast-pair-battery"'
    substituteInPlace "$out/features/storage/StorageController.qml" \
      --replace-fail '["systemctl",' '["${systemd}/bin/systemctl",' \
      --replace-fail '["cat",' '["${coreutils}/bin/cat",'
    substituteInPlace "$out/features/calendar/AgendaData.qml" \
      --replace-fail '"quickshell-agenda"' '"${quickshellAgenda}/bin/quickshell-agenda"'
    substituteInPlace "$out/features/calendar/WeatherData.qml" \
      --replace-fail '"quickshell-weather"' '"${quickshellWeather}/bin/quickshell-weather"'
    substituteInPlace "$out/features/messenger/BeeperData.qml" \
      --replace-fail '"quickshell-beeper"' '"${quickshellBeeper}/bin/quickshell-beeper"'
    substituteInPlace "$out/features/assistant/AssistantData.qml" \
      --replace-fail '"quickshell-assistant"' '"${quickshellAssistant}/bin/quickshell-assistant"'
    substituteInPlace "$out/features/assistant/AssistantMath.qml" \
      --replace-fail '"quickshell-math"' '"${quickshellMath}/bin/quickshell-math"'
    substituteInPlace "$out/features/messenger/BeeperAttachmentPicker.qml" \
      --replace-fail 'property var command: ["bash", Qt.resolvedUrl("../../../tools/quickshell/pick-attachment.sh").toString().replace(/^file:\/\//, "")]' \
        'property var command: ["${attachmentPicker}/bin/quickshell-beeper-pick-file"]'
    # The same CLI builds as the user's profile, so they share its sign-in state.
    substituteInPlace "$out/features/usage/UsageController.qml" \
      --replace-fail 'claudeCommand: ["node", Qt.resolvedUrl("../../../tools/quickshell/usage/claude-usage.mjs").toString().replace(/^file:\/\//, ""), "claude",' \
        'claudeCommand: ["${nodejs}/bin/node", "${../../tools/quickshell/usage/claude-usage.mjs}", "${claude-code}/bin/claude",' \
      --replace-fail 'codexCommand: ["codex",' 'codexCommand: ["${codex}/bin/codex",' \
      --replace-fail 'geminiCommand: ["bash", Qt.resolvedUrl("../../../tools/quickshell/usage/antigravity-usage.sh").toString().replace(/^file:\/\//, "")]' \
        'geminiCommand: ["${lib.getExe antigravityUsage}"]'
    substituteInPlace "$out/features/audio/AudioAvailability.qml" \
      --replace-fail '"pw-dump"' '"${pipewire}/bin/pw-dump"'
    substituteInPlace "$out/features/notifications/NotificationData.qml" \
      --replace-fail '"pw-play"' '"${pipewire}/bin/pw-play"' \
      --replace-fail '"/run/current-system/sw/share/sounds/freedesktop/stereo/message-new-instant.oga"' \
        '"${sound-theme-freedesktop}/share/sounds/freedesktop/stereo/message-new-instant.oga"'
  ''
