{
  runCommand,
  librsvg,
}: let
  extensionId = builtins.replaceStrings ["\n"] [""] (builtins.readFile ../tools/vim-navigation/extension-id);
in
  runCommand "vim-navigation-extension" {
    nativeBuildInputs = [librsvg];
    passthru = {inherit extensionId;};
  } ''
    mkdir -p $out
    cp ${../tools/vim-navigation}/{manifest.json,background.js,content.js,popup.html} $out/
    for size in 16 32 48 128; do
      rsvg-convert -w $size -h $size ${../tools/vim-navigation/icon.svg} -o $out/icon-$size.png
    done
  ''
