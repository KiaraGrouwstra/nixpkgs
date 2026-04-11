{
  lib,
  pkgsBuildHost,
  fetchFromGitHub,
}:

# Canary: `buildNpmPackageAsPackage` routes `buildNpmPackage` through
# `mkDerivationAsPackage`, the mkPackage-based shim that reimplements
# `stdenv.mkDerivation`, exercising the single-fixpoint derivation layer
# against a real nixpkgs package.
#
# This file also serves as a worked example of the package-set-style
# dependency shape: instead of taking `buildNpmPackageAsPackage` as a
# spliced single-package argument, it is fetched out of `pkgsBuildHost`
# — the package set whose tools run at build time on the build machine.
# For a build helper that is (a) never referenced at runtime and
# (b) only ever needed as a build-time tool, this is the correct
# splicing regardless of cross-compilation direction, and it reads as
# such. The equivalent single-arg form
#     { buildNpmPackageAsPackage, ... }:
# produces bit-identical drvPaths under both native and cross
# compilation (locked in by `tests.mk-package-package-set-deps`), so
# the two styles are freely interchangeable — pick whichever reads
# better for the package at hand.
pkgsBuildHost.buildNpmPackageAsPackage rec {
  pname = "write-good";
  version = "1.0.8";

  src = fetchFromGitHub {
    owner = "btford";
    repo = "write-good";
    rev = "v${version}";
    hash = "sha256-cq3cj2BwoQMKqo3iU2l+PR/2bJIFMSTRsDGQJ06GWXk=";
  };

  npmDepsHash = "sha256-0M9RzyeINmUPYcLy654iI+/ehElKrhIAibpiSqlXD2A=";

  dontNpmBuild = true;

  postInstall = ''
    # Remove the .bin directory as it contains broken symlinks
    rm -rf $out/lib/node_modules/write-good/node_modules/.bin
  '';

  meta = {
    description = "Naive linter for English prose";
    homepage = "https://github.com/btford/write-good";
    license = lib.licenses.mit;
    mainProgram = "write-good";
    maintainers = [ ];
  };
}
