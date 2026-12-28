# ziglint for `nix run github:baskingspot/ziglint`. The source is the whole
# tree, because `build.zig test` reads `src/docs/rules/*.md` as well as `src`.
#
# The Zig dependencies are one directory from the shared `zigPackages`
# fixed-output derivation: `zig build --fetch=all` assembles it, and one hash
# covers every dependency. `just nix-hash` prints the new hash after a bump.
#
# The version is passed in from build.zig.zon, which release-prep.py rewrites:
# a Nix build has no `.git`, so `git describe` cannot answer. If that line ever
# stops matching, this evaluation fails instead of shipping a stale version.
{
  lib,
  stdenv,
  zig_0_17,
  zigPackages,
}:
let
  version = lib.head (
    builtins.match ''[ ]*\.version = "([^"]+)".*'' (
      lib.findFirst (line: lib.hasInfix ".version = " line) "" (
        lib.splitString "\n" (builtins.readFile ../build.zig.zon)
      )
    )
  );
  packageSet = zigPackages {
    zig = zig_0_17;
    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        ../build.zig
        ../build.zig.zon
      ];
    };
    hash = "sha256-KDWJz26xgWHq9CnyOC6LkwZ6Iiy7qPazdvglY2cse+M=";
  };
in
stdenv.mkDerivation {
  pname = "ziglint";
  inherit version;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../src
    ];
  };
  nativeBuildInputs = [ zig_0_17.hook ];
  zigBuildFlags = [
    "-Dversion=${version}"
    "--system"
    "${packageSet}"
  ];
  meta = {
    description = "A linter for Zig, to keep an agent on the house style";
    homepage = "https://github.com/baskingspot/ziglint";
    license = lib.licenses.mit;
    mainProgram = "ziglint";
    platforms = lib.platforms.unix;
  };
}
