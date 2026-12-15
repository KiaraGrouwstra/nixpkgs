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
  rev = "04ab386cd3b3afa9306ad40b320375b6d3ca2028";

  src = fetchFromGitHub {
    owner = "KiaraGrouwstra";
    repo = "rewindvm";
    inherit rev;
    # The build does not use the documentation. It quotes store paths, and
    # a fixed-output derivation cannot refer to a store path that exists.
    postFetch = ''
      rm -r $out/docs $out/site
    '';
    hash = "sha256-WhiDTpcfXTczqdWxtfa6aTM0EFcfv2AEnocu+0PVoHw=";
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
  version = "0.19.0-unstable-2026-12-06";
  inherit src;

  # Not yet in rewindvm.
  patches = [
    # Under `--experimental-preempt`, KVM traps each #DB, so TF that a single
    # step leaves in a saved RFLAGS does not reach guest user space as SIGTRAP.
    ./preempt-stray-db.patch
    # A machine of a cluster that is parked at its horizon runs again when
    # it takes an interrupt. Before, the cluster could stall.
    ./parked-interrupt.patch
    # Under `--experimental-preempt`, the overflow is armed from the branch
    # count now, not from the count at the last step. Before, an exit that
    # is not a step could put the overflow past the preemption point.
    ./preempt-aim-count.patch
    # A guest with an interrupt that it has not taken is not idle. Before, a
    # cluster could stall. `idle-irqs-off.patch` is the part in the kernel.
    ./idle-pending.patch
    # The overflow is armed with a period of at least 128, and the branch
    # count is single-stepped when the target is closer than that. Before,
    # Linux refused a small period with EINVAL on some Intel CPUs, for
    # example Haswell.
    ./pmu-min-period.patch
    # Under `--experimental-preempt`, the overflow is armed 1 s of guest
    # time after the next event, and also when no event is ahead. Before, a
    # guest that computes stopped at each event, and a guest with a timer
    # that was due but not taken could run with no overflow.
    ./preempt-slack.patch
  ];

  cargoHash = "sha256-rr3zoOXT8xgQPQlINEHqI3Vb+YlbLaqAcZpu8IxkFSo=";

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
