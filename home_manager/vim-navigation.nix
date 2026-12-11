{
  config,
  lib,
  pkgs,
  localPackages,
  ...
}: {
  # Chrome canonicalizes an unpacked extension's path. A real directory
  # keeps it stable across Nix generations, unlike a link into the store.
  home.activation.vimNavigationExtension = lib.hm.dag.entryAfter ["linkGeneration"] ''
    vimNavigationDir=${lib.escapeShellArg "${config.xdg.dataHome}/vim-navigation-extension"}
    if [ -L "$vimNavigationDir" ]; then run ${pkgs.coreutils}/bin/rm "$vimNavigationDir"; fi
    run ${pkgs.coreutils}/bin/mkdir -p "$vimNavigationDir"
    # Mirror the package exactly: files it no longer ships must go too.
    run ${pkgs.findutils}/bin/find "$vimNavigationDir" -mindepth 1 -delete
    run ${pkgs.coreutils}/bin/install -m 644 -t "$vimNavigationDir" ${localPackages.vimNavigationExtension}/*
  '';
}
