{
  config,
  pkgs,
  localPackages,
  ...
}: let
  markdownTheme = import ./markdown-theme.nix;
  markdownThemeOverrides =
    (pkgs.formats.json {}).generate
    "zed-markdown-theme-overrides.json"
    markdownTheme;
in {
  xdg.configFile."zed/themes/catppuccin-markdown.json".source =
    pkgs.runCommand "zed-catppuccin-markdown.json" {
      nativeBuildInputs = [pkgs.jq];
    } ''
      jq --slurpfile custom ${markdownThemeOverrides} '
        .name = $custom[0].name
        | .themes = [
            .themes[]
            | select(.name == "Catppuccin Macchiato (sapphire)")
            | . * $custom[0]
          ]
        | if (.themes | length) == 1 then .
          else error("Catppuccin Macchiato base theme not found") end
      ' ${config.xdg.configFile."zed/themes/catppuccin.json".source} > "$out"
    '';

  programs.zed-editor = {
    enable = true;
    package = pkgs.zed-editor;

    # Keep Zed's generated JSON fully declarative.
    mutableUserSettings = false;
    mutableUserKeymaps = false;
    mutableUserTasks = false;

    userSettings = import ./settings.nix;
    userKeymaps = import ./keymaps.nix;
    userTasks = [
      {
        # Shows the place under the cursor in typster's preview, opening
        # the preview first if needed (bound in keymaps.nix).
        label = "typster : montre-moi ici";
        command = "typster";
        args = ["show" "$ZED_FILE" "$ZED_ROW" "$ZED_COLUMN"];
        reveal = "never";
        hide = "on_success";
      }
    ];
  };

  # Live preview of Typst documents (tools/typster), which opens source
  # positions with `zeditor`. It also provides the `tinymist` that Zed's
  # Typst extension starts: a relay to the real one, through which the
  # preview gets the text as it is typed.
  home.packages = [localPackages.typster];
}
