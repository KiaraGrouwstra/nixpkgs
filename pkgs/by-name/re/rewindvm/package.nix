{
  lib,
  stdenv,
  rustPlatform,
  fetchFromGitHub,
  callPackage,
  installShellFiles,
  makeBinaryWrapper,
  nix-update-script,
  pkg-config,
  versionCheckHook,
  cpio,
  erofs-utils,
  gdb,
  gnutar,
  nixseparatedebuginfod2,
  zstd,

  # Kconfig fragment merged over the guest kernel's config.
  guestKernelExtraConfig ? "",
}:

let
  # nix is taken from the user's PATH.
  runtimeTools = [
    erofs-utils
    gnutar
  ];
in
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "rewindvm";
  version = "0.20.0-unstable-2026-12-18";

  __structuredAttrs = true;

  # 0.20.0 with the network of a run with more than one machine, which is
  # not in a release.
  src = fetchFromGitHub {
    owner = "KiaraGrouwstra";
    repo = "rewindvm";
    rev = "25eb114a3a4d198e7d9d6bc5f7f5b9b12bd828dd";
    # docs and site quote store paths, which a fixed-output derivation
    # may not reference.
    postFetch = ''
      rm -r $out/docs $out/site
    '';
    hash = "sha256-EguHGlmWhiVhinApKd2tH+P0LIrLmtxr3OSbxt5JD20=";
  };

  cargoHash = "sha256-myUnEt4O7Ddg1Ifbx5ZUaPhBk/HsU2QyCnXt+RTKIN4=";

  # The desktop app in crates/rewind-app is a separate workspace and is
  # not packaged.
  cargoBuildFlags = [
    "--package"
    "rewind"
  ];
  cargoTestFlags = [ "--workspace" ];

  nativeBuildInputs = [
    installShellFiles
    makeBinaryWrapper
    pkg-config
  ];

  buildInputs = [ zstd ];

  nativeCheckInputs = [
    cpio
    erofs-utils
  ];

  postInstall = lib.optionalString (stdenv.buildPlatform.canExecute stdenv.hostPlatform) ''
    installShellCompletion --cmd rewind \
      --bash <($out/bin/rewind generate completions bash) \
      --zsh <($out/bin/rewind generate completions zsh) \
      --fish <($out/bin/rewind generate completions fish)

    $out/bin/rewind generate man man
    installManPage man/*.1
  '';

  postFixup =
    let
      inherit (finalAttrs.passthru) kernel guest;

      # Only `rewind gdb` uses these two paths, and realises them on first
      # use. Dropping the context keeps them out of the closure.
      kernelDebug = builtins.unsafeDiscardStringContext "${kernel.debug}";
      debuginfod = builtins.unsafeDiscardStringContext (lib.getExe nixseparatedebuginfod2);
    in
    ''
      # `rewind build` reads the guest from $REWIND_RUNTIME/share/rewind.
      mkdir -p $out/share/rewind
      ln -s ${kernel}/vmlinux $out/share/rewind/vmlinux
      ln -s ${guest.initrd}/initrd $out/share/rewind/initrd

      wrapProgram $out/bin/rewind \
        --prefix PATH : ${lib.makeBinPath runtimeTools} \
        --set REWIND_RUNTIME $out \
        --set-default REWIND_KERNEL ${kernel}/vmlinux \
        --set-default REWIND_INITRD ${guest.initrd}/initrd \
        --set-default REWIND_KERNEL_DEBUG ${kernelDebug} \
        --set-default REWIND_DEBUGINFOD ${debuginfod} \
        --set-default REWIND_GDB ${lib.getExe gdb}
    '';

  doInstallCheck = true;
  nativeInstallCheckInputs = [ versionCheckHook ];
  # `rewind --version` gives the release that the revision is based on.
  preVersionCheck = ''
    version=${lib.head (lib.splitString "-" finalAttrs.version)}
  '';

  passthru = {
    kernel = callPackage ./kernel.nix {
      rewindvmSrc = finalAttrs.src;
      extraConfig = guestKernelExtraConfig;
    };
    guest = callPackage ./guest.nix {
      rewindvmSrc = finalAttrs.src;
    };

    # Functions that run the builder of a derivation in the VM.
    lib = callPackage ./lib.nix {
      inherit (finalAttrs) src;
      rewindvm = finalAttrs.finalPackage;
    };

    tests.replay = callPackage ./test-replay.nix {
      rewindvm = finalAttrs.finalPackage;
    };

    # guest.init has its own cargoHash.
    updateScript = nix-update-script {
      extraArgs = [
        "--subpackage"
        "guest.init"
      ];
    };
  };

  meta = {
    description = "Deterministic Linux VMs whose runs can be scrubbed, rewound and forked";
    homepage = "https://rewindvm.dev/";
    changelog = "https://github.com/fzakaria/rewindvm/releases/tag/v0.20.0";
    license = lib.licenses.mit;
    maintainers = with lib.maintainers; [
      fzakaria
      kiara
    ];
    mainProgram = "rewind";
    platforms = [ "x86_64-linux" ];
  };
})
