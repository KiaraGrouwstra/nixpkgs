{
  lib,
  stdenv,
  rustPlatform,
  fetchFromGitHub,
  callPackage,
  makeWrapper,
  installShellFiles,
  pkg-config,
  zstd,
  cpio,
  erofs-utils,
  gnutar,
  gdb,
  nixseparatedebuginfod2,
}:
let
  rev = "5b82c91114a52809d9d2ab6acd66d14f8f6836bb";

  src = fetchFromGitHub {
    owner = "KiaraGrouwstra";
    repo = "rewindvm";
    inherit rev;
    # The build does not use the documentation. It quotes store paths, and
    # a fixed-output derivation cannot refer to a store path that exists.
    postFetch = ''
      rm -r $out/docs $out/site
    '';
    hash = "sha256-9zh1M0NcQBXtsDML4zV+8Jvo0ZHS0zpZtwNDpumWGfg=";
  };

  kernel = callPackage ./kernel.nix { inherit src; };
  guest = callPackage ./guest.nix { inherit src; };

  # Only `rewind gdb` uses these. They are not in the closure: the
  # command gets them the first time that it runs.
  kernelDebug = builtins.unsafeDiscardStringContext "${kernel.debug}";
  debuginfod = builtins.unsafeDiscardStringContext (lib.getExe nixseparatedebuginfod2);
in
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "rewindvm";
  version = "0.19.0-unstable-2026-12-03";
  inherit src;

  cargoHash = "sha256-FTDsvYWKk4mFX8+JbS+UHeh97aYtG5iMVktIAi3HT7Q=";

  cargoBuildFlags = [
    "--package"
    "rewind"
  ];
  cargoTestFlags = [ "--workspace" ];

  # For `rewind --version`.
  env.REWIND_COMMIT = builtins.substring 0 12 rev;

  nativeBuildInputs = [
    makeWrapper
    installShellFiles
    pkg-config
  ];

  # zstd-sys links the zstd of the system, found with pkg-config.
  buildInputs = [ zstd ];

  nativeCheckInputs = [
    cpio
    erofs-utils
  ];

  # `rewind build` finds the guest in `REWIND_RUNTIME`. Builds always use
  # this guest. Interactive runs can change it with the environment.
  postInstall = ''
    mkdir -p $out/share/rewind
    ln -s ${kernel}/vmlinux $out/share/rewind/vmlinux
    ln -s ${guest.initrd}/initrd $out/share/rewind/initrd
    wrapProgram $out/bin/rewind \
      --prefix PATH : ${
        lib.makeBinPath [
          erofs-utils
          gnutar
        ]
      } \
      --set REWIND_RUNTIME $out \
      --set-default REWIND_KERNEL ${kernel}/vmlinux \
      --set-default REWIND_INITRD ${guest.initrd}/initrd \
      --set-default REWIND_KERNEL_DEBUG ${kernelDebug} \
      --set-default REWIND_DEBUGINFOD ${debuginfod} \
      --set-default REWIND_GDB ${lib.getExe gdb}
  ''
  + lib.optionalString (stdenv.buildPlatform.canExecute stdenv.hostPlatform) ''
    installShellCompletion --cmd rewind \
      --bash <($out/bin/rewind generate completions bash) \
      --zsh <($out/bin/rewind generate completions zsh) \
      --fish <($out/bin/rewind generate completions fish)
    $out/bin/rewind generate man man
    installManPage man/*.1
  '';

  passthru = {
    inherit kernel guest;
    # Functions that run the builder of a derivation in the VM.
    lib = callPackage ./lib.nix {
      inherit src;
      rewindvm = finalAttrs.finalPackage;
    };
  };

  meta = {
    description = "Run Linux workloads in a deterministic VM, then scrub, rewind and fork them";
    homepage = "https://github.com/fzakaria/rewindvm";
    license = lib.licenses.mit;
    mainProgram = "rewind";
    maintainers = with lib.maintainers; [ kiara ];
    platforms = [ "x86_64-linux" ];
  };
})
