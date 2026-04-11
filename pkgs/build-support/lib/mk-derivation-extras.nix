/**
  Helpers for the three `stdenv.mkDerivation` semantics that live
  *outside* `makeDerivationArgument` — re-exported from the cross-aware
  cmake / meson helpers, plus a tiny `envWithMainProgram` that bakes
  `meta.mainProgram` into `NIX_MAIN_PROGRAM`.

  Shared between `pkgs/stdenv/generic/make-derivation.nix` (the legacy
  `stdenv.mkDerivation` code path) and
  `pkgs/build-support/package/make-package.nix`'s
  `layers.stdenvMkDerivation`, so both entry points compute the same
  thing from the same source instead of duplicating the logic.
*/
{ lib, stdenv }:

let
  inherit (import ./cmake.nix { inherit lib stdenv; }) makeCMakeFlags;
  inherit (import ./meson.nix { inherit lib stdenv; }) makeMesonFlags;
in
{
  inherit makeCMakeFlags makeMesonFlags;

  /**
    Given the user-supplied `env` attrset and the package's `meta`,
    return the effective env attrset with `NIX_MAIN_PROGRAM` overlaid
    from `meta.mainProgram` (if set).

    Both `stdenv.mkDerivation`'s internal `env'` and
    `layers.stdenvMkDerivation`'s `envAttrs` are exactly this
    computation.
  */
  envWithMainProgram =
    {
      env ? { },
      meta ? { },
    }:
    env
    // lib.optionalAttrs (meta.mainProgram or null != null) {
      NIX_MAIN_PROGRAM = meta.mainProgram;
    };
}
