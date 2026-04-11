/**
  Route a legacy `stdenv.mkDerivation`-based build helper -- typically one
  built on top of `lib.extendMkDerivation` such as `buildNpmPackage`, through
  `mkDerivationAsPackage`, the `mkPackage`-based shim that reimplements
  `stdenv.mkDerivation`.

  Conceptually this is a one-liner: override the helper's `stdenv` so
  its inner `stdenv.mkDerivation` calls resolve to `mkDerivationAsPackage
  stdenv`. Factored out here so packages using the adapter (typically
  canaries exercising the single-fixpoint derivation layer) can share
  one reusable entry point instead of copy-pasting the override.

  # Example

  ```nix
  { buildNpmPackage, buildHelperAsPackage, fetchFromGitHub, ... }:
  (buildHelperAsPackage buildNpmPackage) {
    pname = "foo";
    version = "1.0";
    src = fetchFromGitHub { ... };
    npmDepsHash = "...";
  }
  ```

  The resulting `drvPath` and store path are bit-identical to what the
  legacy helper would produce directly, so adopting the adapter never
  causes rebuilds.
*/
{
  stdenv,
  mkDerivationAsPackage,
}:
helper:
helper.override {
  stdenv = stdenv // {
    mkDerivation = mkDerivationAsPackage stdenv;
  };
}
