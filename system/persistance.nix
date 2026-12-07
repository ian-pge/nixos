{
  fileSystems."/persist".neededForBoot = true;
  # Populate Chrome's unpacked extension only after its persistent directory
  # is mounted, including when this mount first appears during a switch.
  systemd.services.home-manager-ian.unitConfig.RequiresMountsFor = [
    "/home/ian/.local/share/quickshell-spelling-extension"
    "/home/ian/.local/share/vim-navigation-extension"
  ];
  environment.persistence."/persist/system" = {
    hideMounts = true;
    directories = [
      "/var/log"
      "/var/lib/bluetooth"
      "/var/lib/nixos"
      "/var/lib/systemd"
      "/var/lib/docker"
      "/var/lib/libvirt"
      "/var/lib/tailscale"
      "/var/lib/NetworkManager"
      "/var/lib/flatpak"
      "/etc/NetworkManager/system-connections"
      {
        directory = "/var/lib/ollama";
        user = "ollama";
        group = "ollama";
        mode = "0700";
      }
      {
        directory = "/var/lib/colord";
        user = "colord";
        group = "colord";
        mode = "u=rwx,g=rx,o=";
      }
    ];
    files = [
      "/etc/machine-id"
      {
        file = "/var/keys/secret_file";
        parentDirectory = {mode = "u=rwx,g=,o=";};
      }
    ];
  };

  environment.persistence."/persist" = {
    hideMounts = true;
    users.ian = {
      directories = [
        "Music"
        "Documents"
        "Videos"
        "PhD"
        "Perso"
        "Pictures"
        "Downloads"

        ".config/nixos"
        ".config/t3code"
        ".config/T3 Code (Alpha)"
        ".local/share/zed"
        ".local/share/direnv"
        ".local/share/systemd/timers"
        ".t3"
        ".config/gh"
        ".ssh"
        ".devpod"
        ".runpod"
        ".config/google-chrome"
        ".local/share/quickshell-spelling-extension"
        ".local/share/vim-navigation-extension"
        ".local/share/applications"
        ".local/share/icons"
        ".config/BambuStudio"
        ".local/share/bambu-studio"
        ".var/app/com.bambulab.BambuStudio"
        ".local/share/lutris"
        ".config/Code"
        ".vscode"
        ".config/obsidian"
        ".config/obs-studio"
        ".docker"
        ".local/share/oculante"
        ".config/cosmic"
        ".config/history"
        ".zotero"
        ".config/dconf"
        ".cache"
        ".config/herdr"
        ".local/state/herdr"
        ".herdr"
        ".local/share/keyrings"
        ".local/share/chezmoi"
        ".config/pika-backup"
        ".local/share/DaVinciResolve"
        ".config/chezmoi"
        ".local/state/wireplumber"
        {
          directory = ".local/state/battery-relay";
          mode = "0700";
        }
        ".config/gcloud"
        ".config/Antigravity"
        ".config/discord"
        ".config/BeeperTexts"
        {
          directory = ".local/state/quickshell-beeper";
          mode = "0700";
        }
        {
          directory = ".local/state/quickshell-assistant";
          mode = "0700";
        }
        ".antigravity"
        ".gemini"
        ".claude"
        ".codex"
      ];
      files = [
        ".config/monitors.xml"
        ".config/access-token"
      ];
    };
  };

  programs.fuse.userAllowOther = true;

  # systemd.tmpfiles.rules = [
  #   "d /persist/home 0777 root root -"
  #   "d /persist/home/ian 0700 ian users -"
  # ];
}
