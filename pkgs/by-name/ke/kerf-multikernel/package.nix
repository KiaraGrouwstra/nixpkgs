{
  lib,
  stdenv,
  fetchFromGitHub,
  python3Packages,
  musl,
  lz4,
  nix-update-script,
}:

let
  version = "0.2.0-unstable-2026-08-30";

  src = fetchFromGitHub {
    owner = "multikernel";
    repo = "kerf";
    rev = "49fd9444c2571805dd23160673c3ca4a2a3e3229";
    hash = "sha256-c7OUmEMOCeSCYudX82fDr29fBy7Chu+RZWrnuWswgpA=";
  };

  # src/init/init.c is a static PID 1 for an instance: it mounts /proc, /sys,
  # devtmpfs and devpts, then execs the value of kerf.entrypoint= from
  # /proc/cmdline. It is built separately so the NixOS module can use it as an
  # initrd /init without pulling in the Python application.
  init = stdenv.mkDerivation {
    pname = "kerf-init";
    inherit version src;

    # Upstream builds this with musl-gcc. musl supplies the static libc that
    # `-static` needs, and its headers leave write(2) without
    # warn_unused_result, which upstream's `-Werror` build relies on.
    buildInputs = [ musl ];

    makeFlags = [
      "-C"
      "src/init"
      "CC=${stdenv.cc.targetPrefix}cc"
    ];

    installPhase = ''
      runHook preInstall
      install -Dm555 src/init/kerf-init "$out/libexec/kerf/kerf-init"
      runHook postInstall
    '';

    meta = {
      description = "Static init used as PID 1 inside a multikernel instance";
      homepage = "https://github.com/multikernel/kerf";
      license = lib.licenses.asl20;
      maintainers = with lib.maintainers; [ kiara ];
      platforms = lib.platforms.linux;
      mainProgram = "kerf-init";
    };
  };
in

python3Packages.buildPythonApplication {
  pname = "kerf-multikernel";
  inherit version src;
  pyproject = true;

  patches = [
    # `kerf create` writes a "pci-id" property for every device of an
    # instance, and the parser of the kernel for that property takes a PCI
    # address only. A platform device then stops the transaction with
    # -EINVAL. Give the instance a "device-names" stringlist instead, which
    # is the format the kernel documents for an overlay, and keep the
    # "device-add" fragment for PCI devices.
    ./instance-platform-devices.patch
  ];

  build-system = with python3Packages; [ poetry-core ];

  dependencies = with python3Packages; [
    click
    libfdt
    pyudev
    pyyaml
    rdtsc
    # `kerf load` decompresses the payload of a bzImage. Every format except
    # zstd and lz4 comes from the standard library. zstandard keeps the zstd
    # case in process, which is the one NixOS hits, because `CONFIG_KERNEL_ZSTD`
    # is the default on x86_64.
    zstandard
  ];

  # An lz4 payload has no in-process reader, so kerf runs `lz4 -d -c`.
  makeWrapperArgs = [
    "--prefix"
    "PATH"
    ":"
    (lib.makeBinPath [ lz4 ])
  ];

  # `kerf load` reads the init binary through kerf.data.get_init_binary_path(),
  # which expects it next to that module. Upstream's top-level Makefile does the
  # same copy after building it.
  preBuild = ''
    install -Dm555 ${init}/libexec/kerf/kerf-init src/kerf/data/kerf-init
  '';

  nativeCheckInputs = with python3Packages; [ pytestCheckHook ];

  # The suite drives /sys/fs/multikernel and kexec_file_load(2), neither of
  # which exists in the build sandbox.
  doCheck = false;

  pythonImportsCheck = [
    "kerf"
    "kerf.cli"
  ];

  passthru = {
    inherit init;
    updateScript = nix-update-script { extraArgs = [ "--version=branch" ]; };
  };

  meta = {
    description = "Management CLI for multikernel instances";
    longDescription = ''
      `kerf` creates, loads, starts and tears down multikernel instances: it
      writes instance device trees to `/sys/fs/multikernel`, loads an instance
      kernel with `kexec_file_load(2)`, and starts it with `reboot(2)`.

      `passthru.init` holds the static PID 1 from `src/init`, which the NixOS
      module uses for instances built from a rootfs or an OCI image.
    '';
    homepage = "https://github.com/multikernel/kerf";
    license = lib.licenses.asl20;
    maintainers = with lib.maintainers; [ kiara ];
    mainProgram = "kerf";
    # kexec_file_load with KEXEC_MULTIKERNEL is x86-only in the kernel fork.
    platforms = [ "x86_64-linux" ];
  };
}
