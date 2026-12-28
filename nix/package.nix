# ziglint for `nix run github:baskingspot/ziglint`. The source is the whole
# tree, because `build.zig test` reads `src/docs/rules/*.md` as well as `src`.
#
# The Zig dependencies are one directory from the shared `zigPackages`
# fixed-output derivation: `zig build --fetch=all` assembles it, and one hash
# covers every dependency. `just nix-hash` prints the new hash after a bump.
{
  lib,
  zig_0_17,
  zigPackages,
  zigPackage,
}:
let
  packageSet = zigPackages {
    zig = zig_0_17;
    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        ../build.zig
        ../build.zig.zon
      ];
    };
    hash = "sha256-85RGgvoPrN8PUiVWzyVvgSi4/vHSVQ9hM+bXK8XJvJ8=";
  };
in
zigPackage {
  pname = "ziglint";
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../src
    ];
  };
  zig = zig_0_17;
  inherit packageSet;
  passVersion = true;
  meta = {
    description = "A linter for Zig, to keep an agent on the house style";
    homepage = "https://github.com/baskingspot/ziglint";
    license = lib.licenses.mit;
    mainProgram = "ziglint";
  };
}
