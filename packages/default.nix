{
  inputs,
  pkgs,
}: let
  liquidGlassClient = pkgs.callPackage ./quickshell/liquid-glass-client.nix {};
  quickshellRuntime = pkgs.callPackage ./quickshell/runtime.nix {inherit liquidGlassClient;};
  quickshellBeeper = pkgs.callPackage ./quickshell/beeper.nix {};
  llmAgents = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system};
  quickshellAssistant = pkgs.callPackage ./quickshell/assistant.nix {
    inherit (llmAgents) antigravity-cli pi-acp;
  };
  quickshellSpellingExtension = pkgs.callPackage ./quickshell/spelling-extension.nix {inherit quickshellAssistant;};
  quickshellMath = pkgs.callPackage ./quickshell/math.nix {};
  quickshellSystemStats = pkgs.callPackage ./quickshell/system-stats.nix {};
  quickshellWeather = pkgs.callPackage ./quickshell/weather.nix {};
  quickshellAgenda = pkgs.callPackage ./quickshell/agenda.nix {};
  quickshellVoiceSpectrum = pkgs.callPackage ./quickshell/voice-spectrum.nix {};
  batteryRelayReceiver = pkgs.callPackage ./battery-relay.nix {};
  quickshellDesktop = pkgs.callPackage ./quickshell/desktop.nix {
    inherit quickshellBeeper quickshellAssistant quickshellMath quickshellSystemStats quickshellWeather quickshellAgenda quickshellVoiceSpectrum batteryRelayReceiver;
    inherit (llmAgents) claude-code codex antigravity-cli;
  };
in
  {
    inherit liquidGlassClient quickshellRuntime quickshellDesktop quickshellBeeper quickshellAssistant quickshellSpellingExtension quickshellMath quickshellSystemStats quickshellWeather quickshellAgenda quickshellVoiceSpectrum batteryRelayReceiver;
    liquidGlass = pkgs.callPackage ./quickshell/liquid-glass.nix {};
    hyprlock = pkgs.writeShellApplication {
      name = "hyprlock";
      runtimeInputs = [pkgs.hyprland pkgs.jq pkgs.coreutils];
      text = ''
        # Select at launch: prefer the desk display, then any external output,
        # then the laptop. An IPC failure must never prevent locking.
        HYPRLOCK_MONITOR="$(timeout 2 hyprctl monitors -j | jq -r '
          [.[] | select(.disabled != true) | select((.mirrorOf // "none") == "none")]
          | sort_by([
              (if .name == "DP-2" then 0
               elif (.name | test("^(eDP|LVDS|DSI)-")) then 2
               else 1 end), .name
            ])
          | .[0].name // ""
        ')" || HYPRLOCK_MONITOR=""
        export HYPRLOCK_MONITOR
        exec ${pkgs.hyprlock}/bin/hyprlock "$@"
      '';
    };
    hyprlockAge = pkgs.callPackage ./hyprlock-age.nix {};
    quickshellBrightness = pkgs.callPackage ./quickshell/brightness.nix {};
    quickshellBeeperPreview = pkgs.callPackage ./quickshell/beeper-preview.nix {
      inherit quickshellRuntime quickshellDesktop;
    };
    quickshellNixCleaner = pkgs.callPackage ./quickshell/nix-cleaner.nix {};
    quickshellSpeedtest = pkgs.callPackage ./quickshell/speedtest.nix {};
    quickshellGpuMonitor = pkgs.callPackage ./quickshell/gpu-monitor.nix {};
    quickshellChromeMcp = pkgs.callPackage ./chrome-devtools-mcp.nix {};
    qwen4Gguf = pkgs.callPackage ./qwen4-gguf.nix {};
    vimNavigationExtension = pkgs.callPackage ./vim-navigation.nix {};
  }
  // import ./quickshell/update.nix {inherit pkgs;}
