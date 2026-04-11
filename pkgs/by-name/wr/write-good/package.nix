{
  lib,
  stdenv,
  buildNpmPackage,
  fetchFromGitHub,
  mkDerivationAsPackage,
}:

# Canary: route write-good through `mkDerivationAsPackage`, the mkPackage-
# based shim that reimplements `stdenv.mkDerivation`. This exercises the
# single-fixpoint derivation layer against a real nixpkgs package by
# overriding the `stdenv.mkDerivation` that `buildNpmPackage` (built on
# `extendMkDerivation`) calls internally.
let
  buildNpmPackage' = buildNpmPackage.override {
    stdenv = stdenv // {
      mkDerivation = mkDerivationAsPackage stdenv;
    };
  };
in
buildNpmPackage' rec {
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
