{
  lib,
  buildGoModule,
  makeWrapper,
  antigravity-cli,
  pi-acp,
  coreutils,
  libsecret,
}:
buildGoModule {
  pname = "quickshell-assistant";
  version = "0.2.0";
  src = lib.fileset.toSource {
    root = ../../tools/quickshell/assistant;
    fileset =
      lib.fileset.fileFilter
      (file: file.hasExt "go" || builtins.elem file.name ["go.mod" "go.sum"])
      ../../tools/quickshell/assistant;
  };
  # Computed from `go mod vendor`; if Nix reports a mismatch, use its value.
  vendorHash = "sha256-8zBX8NEzRfduIYJ2QZMSMwlCUlQaPGxzRfcB6zMhtuc=";
  subPackages = ["."];
  nativeBuildInputs = [makeWrapper];
  postInstall = ''
    makeWrapper "$out/bin/quickshell-assistant" "$out/bin/quickshell-spelling-native" \
      --add-flags --correction-native
    makeWrapper "$out/bin/quickshell-assistant" "$out/bin/quickshell-workspace-mcp" \
      --add-flags --workspace-mcp \
      --prefix PATH : ${lib.makeBinPath [libsecret]}
    # pi for the Qwen 4 conversation, with its own agent directory: the
    # files of ./pi-agent are copied over the persisted state at each start, and
    # extensions mirror them. The user's ~/.pi/agent stays untouched.
    makeWrapper ${lib.getExe pi-acp} "$out/bin/quickshell-pi-acp" \
      --run 'dir="''${XDG_STATE_HOME:-$HOME/.local/state}/quickshell-assistant/pi"' \
      --run '${coreutils}/bin/rm -rf "$dir/extensions"' \
      --run '${coreutils}/bin/mkdir -p "$dir/extensions"' \
      --run '${coreutils}/bin/install -m 600 ${./pi-agent}/models.json ${./pi-agent}/settings.json "$dir"' \
      --run '${coreutils}/bin/install -m 600 ${./pi-agent}/extensions/* "$dir/extensions"' \
      --run 'export PI_CODING_AGENT_DIR="$dir"'
    wrapProgram "$out/bin/quickshell-assistant" \
      --set QUICKSHELL_ASSISTANT_AGY ${lib.getExe antigravity-cli} \
      --set QUICKSHELL_ASSISTANT_PI_ACP "$out/bin/quickshell-pi-acp" \
      --set QUICKSHELL_ASSISTANT_QWEN_PERMISSIONS ${./pi-agent/permissions.json} \
      --prefix PATH : "$out/bin:${lib.makeBinPath [antigravity-cli]}"
  '';
  meta = {
    description = "Quickshell Gemini and Qwen 4 ACP chat and spelling correction";
    mainProgram = "quickshell-assistant";
    platforms = lib.platforms.linux;
  };
}
