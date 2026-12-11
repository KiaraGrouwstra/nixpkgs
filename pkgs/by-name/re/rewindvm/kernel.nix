# The guest kernel: Linux with the patches and the config of rewindvm.
# The kernel has no modules, so it does not use the kernel builder of
# nixpkgs. The `debug` output holds the DWARF of `vmlinux`, which
# `rewind gdb` gets on demand.
{
  lib,
  stdenv,
  buildPackages,
  fetchurl,
  bison,
  flex,
  perl,
  bc,
  openssl,
  elfutils,
  zstd,
  python3,
  hexdump,
  pahole,
  zlib,
  runCommand,
  cpio,
  src,
}:
let
  # Upstream pins this series. A guest kernel of a different version
  # gives different runs, so do not change it without upstream.
  version = "7.2.8";

  patches = map (name: "${src}/guest/linux/${name}.patch") [
    "rewind-guest"
    "rewind-dirents"
    "rewind-io"
    "rewind-xstate"
    "rewind-tlb"
    "rewind-switch"
    "rewind-trace"
    "rewind-path-lock"
    "rewind-time"
    "rewind-cpus"
    "rewind-net"
  ]
  # Not from rewindvm: for `nixos-tests.config`, for the kubelet, for pods
  # with a user namespace, and for a wakeup that the guest could lose.
  ++ [
    ./cpusets-up.patch
    ./cpuinfo-mhz.patch
    ./rootfs-idmap.patch
    ./idle-irqs-off.patch
  ];

  # The config of rewindvm, then `nixos-tests.config`. Remove from the
  # config of rewindvm each symbol that the fragment sets again, so that
  # the check in `configurePhase` reads one value for each symbol.
  config = runCommand "rewindvm-guest-config" { } ''
    fragment=${./nixos-tests.config}
    sed -nE 's/^(# )?(CONFIG_[A-Za-z0-9_]+)[= ].*/\2/p' $fragment > syms
    grep -vwFf syms ${src}/guest/linux/config > $out
    cat $fragment >> $out
  '';
in
stdenv.mkDerivation {
  pname = "rewindvm-guest-kernel";
  inherit version patches;
  separateDebugInfo = true;

  src = fetchurl {
    url = "mirror://kernel/linux/kernel/v7.x/linux-${version}.tar.xz";
    hash = "sha256-EujVqXPRrXxaXGmILkAisTHtcV23AD/c12Dd+MPlGUE=";
  };

  depsBuildBuild = [ buildPackages.stdenv.cc ];
  nativeBuildInputs = [
    bison
    flex
    perl
    bc
    openssl
    elfutils
    zstd
    python3
    hexdump
    cpio
    pahole
    zlib
  ];

  postPatch = ''
    patchShebangs scripts
  '';

  # A fixed build identity, so that the version banner is the same in
  # each build.
  env = {
    KBUILD_BUILD_USER = "rewind";
    KBUILD_BUILD_HOST = "rewind";
    KBUILD_BUILD_TIMESTAMP = "1970-01-01";
    # zstd compiles some functions with `target("bmi2")`. GCC then reads
    # the stack protector canary at `%gs:0x28`, not at the global
    # `__stack_chk_guard` that a kernel without SMP uses. The GS base of
    # the guest is 0, so each call of such a function causes an oops.
    KCFLAGS = "-DDYNAMIC_BMI2=0";
  };

  # `merge_config.sh` only warns when a symbol does not take. Fail if a
  # symbol of the config fragment is not in the final config as written.
  configurePhase = ''
    runHook preConfigure
    make x86_64_defconfig
    scripts/kconfig/merge_config.sh -m .config ${config}
    make olddefconfig

    failed=0
    while IFS= read -r line; do
      case "$line" in
        CONFIG_*=*)
          grep -qxF "$line" .config || { echo "config did not take: $line"; failed=1; } ;;
        "# CONFIG_"*" is not set")
          sym=''${line#\# }; sym=''${sym%% *}
          if grep -q "^$sym=" .config; then echo "config did not take: $line"; failed=1; fi ;;
      esac
    done < ${config}
    [ "$failed" = 0 ]
    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild
    make -j$NIX_BUILD_CORES vmlinux scripts_gdb
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out
    cp .config System.map vmlinux $out/
    (cd scripts/gdb && find . -name '*.py' -exec install -D -m 444 {} $out/scripts/gdb/{} \;)
    cp -L vmlinux-gdb.py $out/vmlinux-gdb.py
    runHook postInstall
  '';

  # The fixup phase moves the DWARF of `vmlinux` to `debug`, and keeps
  # the symbol table.
  stripDebugList = [ "vmlinux" ];

  # The source overlay of `debug` holds the files that the patches
  # change or add, so that gdb shows the source as built.
  postFixup = ''
    overlay=$debug/src/overlay/$sourceRoot
    rm -rf "$overlay"
    sed -n 's|^+++ b/||p' ${lib.concatStringsSep " " patches} | cut -f1 | sort -u |
      while read -r file; do
        install -D -m 444 "$file" "$overlay/$file"
      done
  '';

  meta = {
    description = "Linux for the guest of Rewind VM";
    homepage = "https://github.com/fzakaria/rewindvm";
    license = lib.licenses.gpl2Only;
    platforms = [ "x86_64-linux" ];
  };
}
