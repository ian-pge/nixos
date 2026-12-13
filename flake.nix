{
  description = "NixOS configuration (minimal & robust)";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    impermanence = {
      url = "github:nix-community/impermanence";
      # We only use the NixOS module. These inputs are for upstream development.
      inputs.nixpkgs.follows = "";
      inputs.home-manager.follows = "";
    };
    nix-flatpak.url = "github:gmodena/nix-flatpak/?ref=latest";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    catppuccin = {
      url = "github:catppuccin/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Keep the dependency versions tested and cached by llm-agents.
    llm-agents.url = "github:numtide/llm-agents.nix";
    # Builds Rust packages in two steps, the dependencies apart, so that a
    # change to typster's code does not rebuild its 800 crates.
    crane.url = "github:ipetkov/crane";
  };

  outputs = inputs @ {nixpkgs, ...}: let
    inherit (nixpkgs) lib;
    system = "x86_64-linux";
    pkgs = import nixpkgs {
      inherit system;
      config.allowUnfree = true;
    };
    localPackages = import ./packages {inherit inputs pkgs;};
  in {
    packages.${system} = localPackages // {default = localPackages.hyprlockAge;};

    devShells.${system} = {
      rust = import ./dev-shells/rust.nix {inherit pkgs;};
      go = import ./dev-shells/go.nix {inherit pkgs;};
      android = import ./dev-shells/android.nix {inherit pkgs;};
      desktop = import ./dev-shells/desktop.nix {inherit pkgs localPackages;};
    };

    nixosConfigurations = {
      nixos = lib.nixosSystem {
        inherit system;
        specialArgs = {inherit inputs localPackages;};

        modules = [
          ./system
        ];
      };
    };
  };
}
