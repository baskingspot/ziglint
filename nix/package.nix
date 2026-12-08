# ziglint for `nix run github:baskingspot/ziglint`. The source is the whole
# tree, because `build.zig test` reads `src/docs/rules/*.md` as well as `src`.
#
# The Zig dependencies come from build.zig.zon.nix (`just zon2nix` regenerates
# it after a dependency bump), so the build needs no network.
#
# The version is passed in from build.zig.zon, which release-prep.py rewrites:
# a Nix build has no `.git`, so `git describe` cannot answer. If that line ever
# stops matching, this evaluation fails instead of shipping a stale version.
{
  lib,
  stdenv,
  callPackage,
  zig_0_17,
}:
let
  version = lib.head (
    builtins.match ''[ ]*\.version = "([^"]+)".*'' (
      lib.findFirst (line: lib.hasInfix ".version = " line) "" (
        lib.splitString "\n" (builtins.readFile ../build.zig.zon)
      )
    )
  );
  zigPackages = callPackage ../build.zig.zon.nix { };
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
    "${zigPackages}"
  ];
  meta = {
    description = "A linter for Zig, to keep an agent on the house style";
    homepage = "https://github.com/baskingspot/ziglint";
    license = lib.licenses.mit;
    mainProgram = "ziglint";
    platforms = lib.platforms.unix;
  };
}
