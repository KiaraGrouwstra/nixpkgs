# TODO: `layers.stdenvMkDerivation` follow-ups

Status: layer landed, shim reduced, shared helper introduced,
canaries migrated off the override hatch. Remaining work tracked
below.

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
  `makeDerivationArgument`-only layer, so packages like `hello` and
  `netlify-cli` that are locked into a specific drvPath in the
  single-fixpoint series don't see any behavioural change.
- `pkgs/build-support/lib/mk-derivation-extras.nix` is the shared
  helper used by both `stdenv/generic/make-derivation.nix` and
  `layers.stdenvMkDerivation` for `makeCMakeFlags`, `makeMesonFlags`,
  and the `envWithMainProgram` NIX_MAIN_PROGRAM overlay.
- `buildHelperAsPackage` and `buildNpmPackageAsPackage` (the override
  hatch and its pre-applied variant) have been removed — `write-good`
  is on the native `layers.buildNpmPackage` composition, so the
  escape hatch had no remaining callers.

## Follow-up steps

1. **Share `envWithMainProgram` / `makeCMakeFlags` / `makeMesonFlags`
   between `make-derivation.nix` and `layers.stdenvMkDerivation`.**
   *Done.* See `pkgs/build-support/lib/mk-derivation-extras.nix`.
   Both code paths now import from the same helper, so adding new
   mkDerivation-level semantics only has to land in one place.

2. **Retire `buildHelperAsPackage`'s `stdenv` override and its
   `buildNpmPackageAsPackage` pre-applied variant.** *Done.*
   `write-good` is now on the native `layers.buildNpmPackage`
   composition alongside `netlify-cli`, so the override hatch and the
   pre-applied wrapper both got removed.

3. **Remaining sharing: extract `checkedEnv` / `env` validation.**
   Upstream `make-derivation.nix` has a `checkedEnv` block that
   (a) rejects `env` overlapping with derivation-arg keys and
   (b) type-checks the values. `layers.stdenvMkDerivation` doesn't
   validate env today. Move the validation into
   `mk-derivation-extras.nix` as a shared helper and call it from
   both sides, so the layer also catches mistakes. Requires growing
   `tests.mk-derivation-as-package` to cover a representative
   invalid-env case before landing, otherwise the behavior change is
   invisible.

## Risks and unknowns

- **Blast radius**: `make-derivation.nix` is ~900 lines and is used
  by every package in nixpkgs. Any further extraction has to stay
  bit-identical. The `tests.mk-derivation-as-package` regression
  suite (18+ cases including `__structuredAttrs` / `overrideAttrs`
  legacy shapes) plus a spot-check of hello / bash / coreutils /
  netlify-cli / write-good drvPaths are the smoke test. More
  coverage is wanted for fixed-output derivations and multi-output
  reference hygiene before further extractions.

- **Scope creep vs. "just a layer"**: the layer subsumes what
  `mk-derivation.nix` used to reimplement plus the bits that
  `make-derivation.nix` keeps around `makeDerivationArgument`. It
  deliberately does not try to replicate every feature of upstream
  `make-derivation.nix` — anything not yet reached is still handled
  by the ambient `stdenv.mkDerivation` for anyone who wants it.

## Starting points

- `pkgs/build-support/lib/mk-derivation-extras.nix` — the shared
  helper. Next work should extend it in place rather than forking.
- `pkgs/stdenv/generic/make-derivation.nix` — the upstream entry
  point, now importing from the shared helper.
- `pkgs/build-support/package/make-package.nix` —
  `layers.stdenvMkDerivation` lives here and imports from the same
  shared helper.
- `pkgs/build-support/package/mk-derivation.nix` — the shim is now
  just the argument-shape adapter, which is what callers see.
- `pkgs/test/mk-derivation-as-package.nix` — regression suite
  covering plain / finalAttrs / env / structuredAttrs / overrideAttrs
  forms. Any extraction must keep these green.
