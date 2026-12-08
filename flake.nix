{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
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
        { pkgs, config, ... }:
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
            # The released ziglint, pointed at this toolchain's std, for
            # `ziglint --explain` and for linting a tree that is not this one.
            # This repo's own source is linted from source by `zig build test`,
            # so a rule change is felt before it ships.
            packages = [ config.packages."ziglint-0-17" ];
          };
        };
    };
}
