{
  pkgs,
  inputs,
  ...
}: {
  home.packages = with pkgs; [
    package-version-server
    nil
    nixpkgs-fmt
    alejandra
    texliveFull
    texlab
    texpresso
    typst
    # tinymist comes with typster (home_manager/zed), whose `tinymist`
    # relays to the real one.

    # zed-editor
    mermaid-cli
    tmux
    rapidraw
    vscode
    pavucontrol
    devbox
    devpod
    devcontainer
    # t3code
    orca-slicer
    ((bambu-studio.override {
        withNvidiaGLWorkaround = true;
      }).overrideAttrs (old: {
        env =
          (old.env or {})
          // {
            NIX_BUILD_CORES = "12";
          };
      }))
    # herdr
    kalker
    blender
    davinci-resolve
    nvd
    nix-output-monitor
    # zotero
    fastfetch
    obsidian
    # freecad-wayland
    # firefox
    # gyroflow
    wget
    pika-backup
    unrar
    mutagen
    antigravity-ide
    ffmpeg-full
    # f3d # disabled: pulls vtk -> pdal -> gdal-minimal, currently failing GDAL tests
    discord
    teams-for-linux
    krabby
    inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.codex
    inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-code
    inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.antigravity-cli
    runpodctl
    inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.opencode
    chezmoi
    ookla-speedtest
  ];

  programs = {
    lazydocker.enable = true;
    lazygit.enable = true;
    keepassxc.enable = true;
    obs-studio.enable = true;
  };
}
