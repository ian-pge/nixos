{
  lib,
  buildGoModule,
  makeWrapper,
  codex,
  codex-acp,
  antigravity-cli,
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
    wrapProgram "$out/bin/quickshell-assistant" \
      --set QUICKSHELL_ASSISTANT_AGY ${lib.getExe antigravity-cli} \
      --set QUICKSHELL_ASSISTANT_CODEX_ACP ${lib.getExe codex-acp} \
      --set CODEX_PATH ${lib.getExe codex} \
      --prefix PATH : "$out/bin:${lib.makeBinPath [codex antigravity-cli]}"
  '';
  meta = {
    description = "Quickshell Gemini ACP chat and spelling correction";
    mainProgram = "quickshell-assistant";
    platforms = lib.platforms.linux;
  };
}
