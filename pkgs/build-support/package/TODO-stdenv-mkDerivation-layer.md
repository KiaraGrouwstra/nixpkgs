# TODO: native `layers.stdenvMkDerivation`

Status: planned, not started.

## Motivation

`mkDerivationAsPackage` (in `mk-derivation.nix`) currently reaches into
`stdenv.mkDerivation`'s internals by hand: it re-implements the
`env` top-level merge, `__structuredAttrs` nesting, `cmakeFlags` /
`mesonFlags` computation, and `NIX_MAIN_PROGRAM` injection, and it
forwards everything else to `stdenv.makeDerivationArgument` through
`layers.derivation`. Every semantic that lives in `make-derivation.nix`
has to be either duplicated here or slipped in via the
`buildHelperAsPackage` `stdenv // { mkDerivation = ... }` trick.

This is fragile: changes to `make-derivation.nix` (new built-in
attribute handling, new defaulted flags, …) are silently skipped by
the shim unless someone manually mirrors them.

The endgame is to make `layers.stdenvMkDerivation` a first-class
native mkPackage layer, with `mkDerivationAsPackage` reduced to a thin
user-facing API over it, and `buildHelperAsPackage` reduced to an
implementation detail (or removed entirely when language helpers
compose the layer natively).

## Concrete plan

1. **Extract attribute-manipulation from `pkgs/stdenv/generic/make-derivation.nix`.**
   The file today interleaves:
     - argument defaulting / normalisation
     - `meta` / `passthru` / `pos` / `env` handling
     - `makeCMakeFlags` / `makeMesonFlags` helpers
     - `__structuredAttrs` `checkedEnv` logic
     - `checkMeta` (`assertValidity`, `commonMeta`)
     - the `derivation` primop call
     - `overrideAttrs`, `finalPackage`, `passthru`, per-output wrapping

   Of these, everything up to the `derivation` call is pure attrset
   manipulation — that is what we want to re-expose as composable
   functions that a layer can call.

2. **Create `pkgs/build-support/package/layers/stdenv-mk-derivation.nix`.**
   Signature:

   ```nix
   { lib, stdenv, checkMeta, ... }: this: old:
     let
       # Read the user's attrs from this.stdenvArgs rather than being
       # passed them directly — that's how the layer composes with the
       # rest of the mkPackage fixpoint and how overrideAttrs continues
       # to work.
       attrs = this.stdenvArgs;
       envAttrs = ...;         # extracted from make-derivation.nix
       cmakeFlags = ...;
       mesonFlags = ...;
     in {
       validity = ...;
       drvAttrs = stdenv.makeDerivationArgument (...);
       drvOutAttrs = builtins.derivationStrict this.drvAttrs;
       public = old.public // {
         meta = checkMeta.commonMeta { ... };
         inherit (this) drvPath outPath;
         ...per-output wrapping...
       };
     };
   ```

   This layer subsumes today's `layers.derivation` (which just calls
   `makeDerivationArgument`) and incorporates the semantics currently
   handled in `mkDerivationAsPackage`.

3. **Reduce `mkDerivationAsPackage` to a thin wrapper.**
   After step 2 it can become:

   ```nix
   stdenv: argsOrFn:
     mkPackage ({ layers, ... }: [
       (layers.stdenvMkDerivation { inherit stdenv; })
       (this: old: {
         stdenvArgs = old.stdenvArgs // (asFun argsOrFn) ...;
         meta = (asFun argsOrFn).meta or { };
         public = old.public // { passthru = ...; };
       })
     ]);
   ```

   No more hand-maintained `env` / `cmakeFlags` / `NIX_MAIN_PROGRAM`
   handling — those live inside the layer, used for both the shim and
   anyone else who composes `layers.stdenvMkDerivation` directly.

4. **Retire `buildHelperAsPackage`'s `stdenv` override.**
   Once language helpers can compose `layers.stdenvMkDerivation`
   natively, the `helper.override { stdenv = stdenv // { mkDerivation
   = mkDerivationAsPackage stdenv; }; }` incantation can be replaced
   with proper layer composition. `buildHelperAsPackage` either stays
   as a compat shim for legacy `extendMkDerivation`-based helpers, or
   gets removed once the canary packages migrate.

## Risks and unknowns

- **`overrideAttrs` interaction**: `mkDerivation` has its own
  finalAttrs fixpoint; we'd need to make sure the outer mkPackage
  fixpoint and the `lib.fix` used by `mk-derivation.nix`'s
  `asFun`-plus-`finalAttrs` form still compose without double
  fixpointing or surprising reference semantics.

- **Blast radius**: `make-derivation.nix` is ~900 lines and is used by
  every package in nixpkgs. Extracting logic has to be bit-identical.
  The mk-derivation-as-package regression test suite (already in
  place, 17 tests at last count, including `__structuredAttrs`) is
  the right smoke-test for parity; likely needs to grow to cover
  more corner cases (fixed-output derivations, multi-output reference
  hygiene, …) before trusting the extraction.

- **Scope creep vs. "just a layer"**: the layer doesn't need to
  implement everything make-derivation.nix does on day one. A first
  cut can subsume just the pieces mkDerivationAsPackage currently
  reimplements, with explicit fall-through to the existing
  `stdenv.mkDerivation` for anything else, and grow from there.

## Starting points

- `pkgs/stdenv/generic/make-derivation.nix` — the source being
  extracted.
- `pkgs/build-support/package/mk-derivation.nix` — the current
  hand-rolled shim; its `env`, `__structuredAttrs`, `NIX_MAIN_PROGRAM`,
  and `cmakeFlags` / `mesonFlags` blocks are the exact surface area
  that needs to move into the layer.
- `pkgs/build-support/package/make-package.nix` — `layers.derivation`
  is the closest existing native layer; the new layer extends its
  shape with the extra make-derivation semantics.
- `pkgs/test/mk-derivation-as-package.nix` — existing regression suite
  covering plain / finalAttrs / env / structuredAttrs / overrideAttrs
  forms. Any layer rewrite must keep these all green.
