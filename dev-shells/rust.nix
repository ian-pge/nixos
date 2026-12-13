{pkgs}: let
  # GPUI (typster) follows the latest stable Rust: use the toolchain nixpkgs
  # builds Zed with, which is newer than the default one.
  rust = pkgs.rustPackages_1_100;

  # Libraries GPUI applications load at run time rather than link.
  guiRuntimeLibraries = with pkgs; [
    libxkbcommon
    vulkan-loader
    wayland
  ];
in
  pkgs.mkShell {
    packages = [
      rust.cargo
      rust.clippy
      rust.rustc
      rust.rustfmt
      pkgs.dbus
      pkgs.pkg-config
      pkgs.rust-analyzer
      # typster's window tests run in a headless compositor, away from the
      # desktop (tools/typster/tests).
      pkgs.grim
      pkgs.jq
      pkgs.sway
      pkgs.wtype
    ];

    # GPUI's text system links fontconfig and freetype; Typst's package
    # downloads go through OpenSSL.
    buildInputs = with pkgs; [fontconfig freetype openssl] ++ guiRuntimeLibraries;

    LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath guiRuntimeLibraries;
  }
