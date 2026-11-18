{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";

    zig = {
      url = "github:silversquirl/zig-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    zls = {
      url = "github:zigtools/zls";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.zig-flake.follows = "zig";
    };
  };

  outputs = { nixpkgs, zig, zls, ... }: let
    openocdMaster = pkgs: pkgs.openocd.overrideAttrs (old: {
      version = "0.12.0-unstable-2026-11-14";
      src = pkgs.fetchFromGitHub {
        owner = "openocd-org";
        repo = "openocd";
        rev = "4900bcdfc82848e9cfa7f895b39aca6b9ca4b911";
        hash = "sha256-bApUyE7+4bnczReVD2SRlKTRmEZTCqiad1LpESpLc1Q=";
      };
      nativeBuildInputs = old.nativeBuildInputs ++ [
        pkgs.autoconf
        pkgs.automake
        pkgs.libtool
        pkgs.texinfo
        pkgs.which
      ];
      preConfigure = ''
        ./bootstrap nosubmodule
      '';
    });

    forAllSystems = f:
      builtins.mapAttrs
      (system: pkgs: f pkgs zig.packages.${system}.nightly zls.packages.${system}.zls)
      nixpkgs.legacyPackages;
  in {
    devShells = forAllSystems (pkgs: zigPkg: zlsPkg: {
      default = pkgs.mkShell {
        name = "kbd";
        packages = [
          zigPkg
          zigPkg.zls
          pkgs.gdb
          pkgs.minicom

          (openocdMaster pkgs)
        ];
      };
    });
  };
}

