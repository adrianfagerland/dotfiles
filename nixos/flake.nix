{
  description = "Adrian's NixOS desktop install";

  nixConfig = {
    extra-substituters = [
      "https://cache.lantian.pub/lantian"
    ];
    extra-trusted-public-keys = [
      "lantian:WVGO7vsRMSEN+h7Lp7kv6SAmrkEXgUGbbXm7jMDjBuQ="
    ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Use the release branch so the CachyOS kernel is likely to be in binary cache.
    nix-cachyos-kernel.url = "github:xddxdd/nix-cachyos-kernel/release";

    claude-desktop = {
      url = "github:aaddrick/claude-desktop-debian";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs@{ nixpkgs, home-manager, nix-cachyos-kernel, claude-desktop, ... }: {
    nixosConfigurations.nixos = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        home-manager.nixosModules.home-manager
        ({ pkgs, ... }: {
          nixpkgs.overlays = [
            (import ./overlays/ai-cli.nix)
            claude-desktop.overlays.default
            (final: prev: {
              # Pin the official stable payload while the packaging input catches up.
              claude-desktop = prev.claude-desktop.overrideAttrs (_: rec {
                version = "18.57950.2";
                src = final.fetchurl {
                  url = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/claude-desktop_${version}_amd64.deb";
                  hash = "sha256-3kJgefRGIEh9FZs2jTEp69a9iNl1bvnc60EEiW27uPQ=";
                };
              });
            })
            nix-cachyos-kernel.overlays.pinned
          ];

          boot.kernelPackages = pkgs.cachyosKernels.linuxPackages-cachyos-latest;

          nix.settings.substituters = [
            "https://cache.lantian.pub/lantian"
          ];
          nix.settings.trusted-public-keys = [
            "lantian:WVGO7vsRMSEN+h7Lp7kv6SAmrkEXgUGbbXm7jMDjBuQ="
          ];

          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
          home-manager.users.adrian = import ./home.nix;
        })
      ];
    };
  };
}
