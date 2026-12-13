{
  lib,
  crane,
  pkgs,
  rustPackages_1_100,
  makeWrapper,
  pkg-config,
  fontconfig,
  freetype,
  libglvnd,
  libxkbcommon,
  openssl,
  tinymist,
  vulkan-loader,
  wayland,
}: let
  # GPUI follows the latest stable Rust: build with the toolchain nixpkgs uses
  # for Zed rather than the default one.
  craneLib = (crane.mkLib pkgs).overrideScope (_: _: {
    inherit (rustPackages_1_100) cargo clippy rustc rustfmt;
  });

  common = {
    pname = "typster";
    version = "0.1.0";
    src = lib.fileset.toSource {
      root = ../tools/typster;
      fileset = lib.fileset.unions [
        ../tools/typster/Cargo.toml
        ../tools/typster/Cargo.lock
        ../tools/typster/src
      ];
    };
    strictDeps = true;
    nativeBuildInputs = [pkg-config];
    # OpenSSL serves Typst's downloads of packages (@preview/...).
    buildInputs = [fontconfig freetype libxkbcommon openssl wayland];
    # The tests run with `cargo test` while typster is worked on: building
    # them again here would add a release build of their own.
    doCheck = false;
  };

  # The crates typster depends on, built on their own: Nix keeps them as long
  # as Cargo.lock and Cargo.toml do not change, so a change to the code only
  # builds typster itself. `cargo check` would only feed clippy.
  cargoArtifacts = craneLib.buildDepsOnly (common
    // {
      cargoCheckCommand = "true";
    });
in
  craneLib.buildPackage (common
    // {
      inherit cargoArtifacts;
      nativeBuildInputs = common.nativeBuildInputs ++ [makeWrapper];

      # Zed's Typst extension starts the first `tinymist` on the PATH. This one
      # starts the real tinymist and passes every message along unchanged, and
      # also hands the texts being edited to the previews, which show them as
      # they are typed.
      postInstall = ''
        makeWrapper $out/bin/typster $out/bin/tinymist \
          --add-flags relay \
          --set TYPSTER_TINYMIST ${lib.getExe tinymist}
      '';

      # GPUI opens Vulkan (or EGL as a fallback), Wayland and fontconfig at run
      # time, the way nixpkgs' Zed package does.
      postFixup = ''
        patchelf $out/bin/typster --add-rpath ${lib.makeLibraryPath [fontconfig libglvnd vulkan-loader wayland]}
      '';

      meta = {
        description = "Live preview of Typst documents edited in Zed, with notes anchored in the source";
        mainProgram = "typster";
        platforms = lib.platforms.linux;
      };
    })
