{
  runCommand,
  librsvg,
  quickshellAssistant,
}: let
  source = ../../tools/quickshell/spelling-extension;
  extensionId = builtins.replaceStrings ["\n"] [""] (builtins.readFile (source + "/extension-id"));
  host = builtins.toJSON {
    name = "com.quickshell.spelling";
    description = "Gemini and local Qwen spelling correction";
    path = "${quickshellAssistant}/bin/quickshell-spelling-native";
    type = "stdio";
    allowed_origins = ["chrome-extension://${extensionId}/"];
  };
in
  runCommand "quickshell-spelling-extension" {
    nativeBuildInputs = [librsvg];
    passthru = {inherit extensionId;};
  } ''
    mkdir -p $out/extension $out/native-messaging
    cp ${source}/{manifest.json,background.js,editor.js,content.js,popup.html} $out/extension/
    for size in 16 32 48 128; do
      rsvg-convert -w $size -h $size ${source}/icon.svg -o $out/extension/icon-$size.png
    done
    cat > $out/native-messaging/com.quickshell.spelling.json <<'JSON'
    ${host}
    JSON
  ''
