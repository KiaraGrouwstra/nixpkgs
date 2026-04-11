/**
  Experimental: rebase the `mkDerivation` interface on top of `mkPackage`.

  This reimplements a meaningful subset of `stdenv.mkDerivation`'s interface
  as a thin shim over `mkPackage`, demonstrating that the single-fixpoint
  package model can express the legacy interface.

  What is supported:

  - Plain attrset form: `mkDerivationAsPackage stdenv { pname = "foo"; ... }`
  - Fixed-point form:   `mkDerivationAsPackage stdenv (finalAttrs: { ... })`
  - `pname` / `version` / `name`
  - `passthru`           (merged into `public`, and exposed under `.passthru`)
  - `meta` (with `meta.mainProgram` → `NIX_MAIN_PROGRAM` env injection)
  - `env = { ... }` in non-structured-attrs mode (merged top-level into
    the derivation, matching `stdenv.mkDerivation`'s semantics)
  - `finalAttrs.finalPackage`, referencing the fully-realized package attrset
  - `.overrideAttrs` in all three legacy shapes — plain attrset,
    `prev: { ... }`, and `final: prev: { ... }` — with drvPath parity
    against `stdenv.mkDerivation`, inherited from mkPackage's
    `overrideAttrs` which dispatches through `lib.toExtension`.
  - All other attributes are forwarded to `stdenvArgs` (i.e. passed to
    `stdenv.makeDerivationArgument`), matching mkDerivation's "everything else
    goes to the derivation" behaviour.

  What is not (yet) supported:

  - Per-output reference hygiene beyond what `layers.derivation` already does
  - `__structuredAttrs` special handling beyond what
    `stdenv.makeDerivationArgument` already does

  This is enough to prove the approach, and enough to build e.g. hello's
  pre-mkPackage form through mkPackage without changing the drvPath.
*/
{
  lib,
  mkPackage,
}:

stdenv: argsOrFn:
let
  asFun =
    if lib.isFunction argsOrFn then argsOrFn else (_: argsOrFn);

  # Mirror stdenv.mkDerivation's built-in computation of cmakeFlags /
  # mesonFlags so mkDerivationAsPackage produces bit-identical drvPaths.
  inherit (import ../lib/cmake.nix { inherit lib stdenv; }) makeCMakeFlags;
  inherit (import ../lib/meson.nix { inherit lib stdenv; }) makeMesonFlags;

  reserved = [
    "pname"
    "version"
    "name"
    "passthru"
    "meta"
    "env"
  ];
in
mkPackage (
  { layers, ... }:
  [
    (layers.derivation { inherit stdenv; })
    (
      this: old:
      let
        # Legacy mkDerivation resolves `finalAttrs` via its own fixpoint
        # over the attrset itself, independent of the outer package layer
        # fixpoint. Mirror that so `finalAttrs.version` (and friends) are
        # readable from inside the user's function without tripping the
        # outer fixpoint (which only sees `version` *after* we've set it).
        attrs = lib.fix (
          finalAttrs: asFun (finalAttrs // { finalPackage = this.public; })
        );
        passthru = attrs.passthru or { };
        meta = attrs.meta or { };
        # Legacy mkDerivation special-cases `env`: in non-structured-attrs
        # mode the env vars are merged into the derivation as top-level
        # attributes (see `derivation (derivationArg // checkedEnv)` in
        # stdenv/generic/make-derivation.nix). Mirror that by extracting
        # `env` here and merging it into stdenvArgs, with mainProgram's
        # NIX_MAIN_PROGRAM injection on top.
        envAttrs =
          (attrs.env or { })
          // lib.optionalAttrs (meta ? mainProgram && meta.mainProgram != null) {
            NIX_MAIN_PROGRAM = meta.mainProgram;
          };
        forwarded = builtins.removeAttrs attrs reserved;
      in
      {
        # layers.derivation reconstructs `pname` from `this.name` when
        # `this ? version`, so store the bare pname here rather than the
        # conventional "${pname}-${version}" full name.
        name =
          if attrs ? name then
            attrs.name
          else
            attrs.pname or (throw "mkDerivationAsPackage: need name or pname");
      }
      // lib.optionalAttrs (attrs ? version) {
        inherit (attrs) version;
      }
      // {
        stdenvArgs = old.stdenvArgs or { } // forwarded // envAttrs // {
          cmakeFlags = makeCMakeFlags attrs;
          mesonFlags = makeMesonFlags attrs;
        };
        inherit meta;
        public = old.public // passthru // {
          inherit passthru;
        } // lib.optionalAttrs (attrs ? version) {
          # Legacy mkDerivation exposes `name = "${pname}-${version}"` on
          # the public package attrset. The package layer stores bare pname
          # in `this.name` (see note on the `name` attribute below), so
          # restore the conventional full name for the public surface.
          name = "${attrs.pname}-${attrs.version}";
        };
      }
    )
  ]
)
