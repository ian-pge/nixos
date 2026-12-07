{
  lib,
  buildGoModule,
  makeBinaryWrapper,
  libsecret,
  xdg-utils,
}:
buildGoModule {
  pname = "quickshell-agenda";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../tools/quickshell/agenda;
    fileset = lib.fileset.fileFilter
      (file: file.hasExt "go" || file.name == "go.mod")
      ../../tools/quickshell/agenda;
  };
  # Standard library only.
  vendorHash = null;
  nativeBuildInputs = [makeBinaryWrapper];
  postInstall = ''
    wrapProgram "$out/bin/quickshell-agenda" \
      --prefix PATH : ${lib.makeBinPath [libsecret xdg-utils]}
  '';
  meta = {
    description = "Read-only Google Calendar and Google Tasks feed for the Quickshell calendar";
    mainProgram = "quickshell-agenda";
    platforms = lib.platforms.linux;
  };
}
