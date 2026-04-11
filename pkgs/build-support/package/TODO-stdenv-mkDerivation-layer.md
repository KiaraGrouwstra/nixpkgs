# TODO: `layers.stdenvMkDerivation` follow-ups

Status: initial layer landed, see `make-package.nix`. Shim reduced.
Remaining work tracked below.

## What's done

- `layers.stdenvMkDerivation` exists as a native mkPackage layer,
  implementing name/version wiring, `makeDerivationArgument`,
  `drvOutAttrs`, `validity`, commonMeta enrichment, per-output
  wrapping, plus the three mkDerivation-specific semantics that live
  *outside* `makeDerivationArgument`: `env` (top-level merge +
  `__structuredAttrs.env` nesting), `cmakeFlags` / `mesonFlags`,
  and `NIX_MAIN_PROGRAM` from `meta.mainProgram`.
- `mkDerivationAsPackage` (in `mk-derivation.nix`) is now a thin
  argument-shape adapter: it parses the `argsOrFn` shape, wires up
  `finalAttrs` via `lib.fix`, and forwards everything else through
  `stdenvArgs`. No more hand-rolled env / cmake / meson duplication.
- `layers.derivation` is deliberately left as the minimal
  `makeDerivationArgument`-only layer, so packages like `hello` that
  are already locked into a specific drvPath in the single-fixpoint
  series don't see any behavioural change.

## What's left

1. **Share code with `stdenv/generic/make-derivation.nix`.**
   `layers.stdenvMkDerivation` still re-derives its env handling,
   cmakeFlags, and NIX_MAIN_PROGRAM logic inline. Upstream
   `make-derivation.nix` does the same work in the same way; the two
   could share a helper file that both `mkDerivation` and
   `layers.stdenvMkDerivation` import, rather than maintaining the
   logic in two places. The extraction needs to be bit-identical and
   covered by `tests.mk-derivation-as-package` before landing.

## Follow-up steps

1. **Share env / cmakeFlags / mesonFlags / NIX_MAIN_PROGRAM logic with
   `make-derivation.nix`.**
   Upstream `pkgs/stdenv/generic/make-derivation.nix` does the same
   work the new layer does — the two are source-identical duplicates.
   Extract the shared pieces into a helper file (maybe
   `pkgs/stdenv/generic/mk-derivation-extras.nix`) that both
   `mkDerivation` and `layers.stdenvMkDerivation` import, and verify
   drvPath parity against `tests.mk-derivation-as-package` before
   landing.

2. **Retire `buildHelperAsPackage`'s `stdenv` override.**
   Once language helpers can compose `layers.stdenvMkDerivation`
   natively, the `helper.override { stdenv = stdenv // { mkDerivation
   = mkDerivationAsPackage stdenv; }; }` incantation can be replaced
   with proper layer composition. `buildHelperAsPackage` either stays
   as a compat shim for legacy `extendMkDerivation`-based helpers, or
   gets removed once the canary packages migrate.

3. **Port canaries off the `buildHelperAsPackage` escape hatch.**
   `write-good` currently routes through
   `buildNpmPackageAsPackage = buildHelperAsPackage buildNpmPackage`,
   which is a stopgap. A full migration would produce a
   `layers.buildNpmPackage`-style native layer that composes on top
   of `layers.stdenvMkDerivation`, and drop the override trick.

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

- `pkgs/stdenv/generic/make-derivation.nix` — the source to share
  with.
- `pkgs/build-support/package/make-package.nix` —
  `layers.stdenvMkDerivation` lives here; its env / cmakeFlags /
  mesonFlags / NIX_MAIN_PROGRAM block is the piece that needs to
  become a shared helper.
- `pkgs/build-support/package/mk-derivation.nix` — the shim is now
  just the argument-shape adapter, which is what callers see.
- `pkgs/test/mk-derivation-as-package.nix` — regression suite
  covering plain / finalAttrs / env / structuredAttrs / overrideAttrs
  forms. Any extraction must keep these green.
