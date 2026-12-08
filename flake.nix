{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Generates build.zig.zon.nix (`just zon2nix`): the Zig dependencies,
    # transitive ones included, as fixed-output fetches for the package.
    zon2nix = {
      url = "github:jcollie/zon2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # imports and inputsFrom below mirror each other, including the
      # toolchain version: pick that once, in the import.
      imports = with inputs.baskingspot.flakeModules; [
        base
        docs
        zig."0.17"
      ];

      perSystem =
        {
          pkgs,
          system,
          config,
          ...
        }:
        {
          packages = rec {
            ziglint = pkgs.callPackage ./nix/package.nix { };
            default = ziglint;
          };

          devShells.default = pkgs.mkShell {
            inputsFrom = [
              config.devShells.base
              config.devShells.docs
              config.devShells."zig-0-17"
            ];
            # No ziglint here on purpose. A repo gets the released ziglint
            # from the flake module; this repo IS ziglint, so a stale release
            # on PATH would stand in for the source being edited. `just
            # ziglint` runs the one built from this tree, and `zig build test`
            # lints this source with it.
            packages = [ inputs.zon2nix.packages.${system}.zon2nix ];
          };
        };
    };
}
