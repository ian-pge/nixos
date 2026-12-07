{
  programs.google-chrome = {
    enable = true;
    commandLineArgs = ["--use-angle=vulkan"];
    extensions = [
      "gighmmpiobklfepjocnamgkkbiglidom" # AdBlock
      # Catppuccin's Chrome theme, macchiato flavor (same ID as catppuccin/nix,
      # whose module only targets Chromium, Brave, and Vivaldi).
      "cmpdlhmnmjhihmcfnigoememnffkimlk" # Catppuccin Macchiato
    ];
    # Surfingkeys injects an iframe into every page, which breaks the Chrome
    # DevTools MCP of the Gemini chat. Navigation Vim replaces it.
    policies.ExtensionInstallBlocklist = [
      "gfbliohnnapiefjpjlpjnehglfpaknnc" # Surfingkeys
    ];
  };
}
