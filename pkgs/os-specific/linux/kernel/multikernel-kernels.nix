{
  lib,
  stdenv,
  fetchFromGitHub,
  buildLinux,
  ...
}@args:

let
  # Default priority is 100 for common kernel options (see common-config.nix
  # file), we need something lower to override them, but we still want users to
  # override options if they need using lib.mkForce (that has 50 priority)
  mkKernelOverride = lib.mkOverride 90;

  suffix = "mk2";
in

buildLinux (
  args
  // rec {
    version = "7.0.0";
    pname = "linux-multikernel";
    # The fork carries a `localversion-mk` file holding "-mk2", so the release
    # string is the base version with the suffix appended.
    modDirVersion = lib.versions.pad 3 "${version}-${suffix}";

    src = fetchFromGitHub {
      owner = "multikernel";
      repo = "linux";
      tag = "v${lib.versions.majorMinor version}-${suffix}";
      sha256 = "1gmg6rp807ln81dzyygnbw7pj10yvbffwb1wwsi7z8n6ghw8ph5l";
    };

    # Lets the NixOS module select this kernel by capability instead of by name,
    # so an out-of-tree rebuild of the fork also satisfies the assertion.
    features.multikernel = true;

    kernelPatches = [
      {
        # The fork made the same change in `445091260d51`, which is later than
        # the tag packaged here. Remove this at the first tag that has it.
        name = "multikernel-vsock-stream-allow";
        patch = ./multikernel-vsock-stream-allow.patch;
      }
      {
        name = "multikernel-fs-dax-empty-entry";
        patch = ./multikernel-fs-dax-empty-entry.patch;
      }
    ];

    structuredExtraConfig = with lib.kernel; {
      # Core multikernel support. MULTIKERNEL selects LIBFDT and depends on
      # KEXEC_CORE, so neither has to be named here.
      #
      # The multikernel IPI uses vector 0xea, which the fork puts one below
      # FIRST_SYSTEM_VECTOR without moving that boundary
      # (arch/x86/include/asm/irq_vectors.h). The legacy IDT path installs the
      # vector anyway, but the FRED path dispatches only vectors at or above
      # FIRST_SYSTEM_VECTOR and has no multikernel row in its sysvec_table
      # (arch/x86/entry/entry_fred.c), so the IPI does not arrive on a
      # FRED-capable CPU. X86_FRED cannot be turned off from here, because
      # KVM_INTEL selects it (arch/x86/kvm/Kconfig:99). The fix belongs in the
      # fork.
      MULTIKERNEL = yes;

      # Host <-> instance console. The host gets one device, /dev/mktty, and
      # selects an instance by writing its id to a descriptor on it. The
      # spawned kernel gets /dev/mktty0.
      MKTTY = yes;

      # Read-only filesystem over a raw physical memory region, mounted with
      # `-o phys=<addr>,size=<len>`. The NixOS module does not use it: it shares
      # the store as an erofs image over a pmem region instead, and every
      # producer supplies an initrd. It is here so that an instance kernel can
      # still mount the daxfs rootfs that kerf builds when driven by hand.
      DAXFS = yes;

      # Cross-kernel AF_VSOCK transport. Built in rather than a module, because
      # a consumer in an instance must be able to use it before anything in
      # that instance has had a chance to load modules.
      VSOCKETS = yes;
      MULTIKERNEL_VSOCKETS = yes;

      # An instance runs on CPUs the host has offlined.
      HOTPLUG_CPU = yes;

      # An instance is declared as a flattened device tree, which
      # kernel/multikernel/instance_dt.c parses and drivers/of/fdt.c reads
      # during early boot. The fork does not state the dependency in its
      # Kconfig. OF_EARLY_FLATTREE is a def_bool on OF and selects the
      # OF_FLATTREE that builds fdt.o, so naming it here asserts that it
      # resolved rather than sets it.
      OF = mkKernelOverride yes;
      OF_EARLY_FLATTREE = yes;

      # include/linux/kexec.h only defines KEXEC_MULTIKERNEL when KEXEC_JUMP is
      # set, so kexec_file_load(2) cannot carry the multikernel flag without it.
      KEXEC_JUMP = mkKernelOverride yes;

      # Contiguous memory for instance memory pools. The reservation is made at
      # runtime by lazy_cma, so no static CMA area is needed.
      CMA = yes;
      CMA_SIZE_MBYTES = freeform "0";
      DMABUF_HEAPS = yes;
      DMABUF_HEAPS_CMA = yes;
      DMABUF_HEAPS_SYSTEM = yes;

      # Persistent-memory DAX, which carries the shared /nix/store image into
      # an instance through a `memmap=` region.
      LIBNVDIMM = yes;
      BLK_DEV_PMEM = yes;
      NVDIMM_DAX = yes;
      DEV_DAX = yes;
      DEV_DAX_PMEM = yes;
      X86_PMEM_LEGACY = yes;
      ZONE_DEVICE = yes;
      FS_DAX = mkKernelOverride yes;

      # kerf loads an instance kernel with kexec_file_load(2). Signature
      # enforcement would reject the unsigned images a NixOS system builds.
      KEXEC_FILE = mkKernelOverride yes;
      KEXEC_SIG = no;

      # Built in so that an instance can mount a shared store image without a
      # module set in its initrd.
      EROFS_FS = mkKernelOverride yes;
      OVERLAY_FS = mkKernelOverride yes;
    };

    extraMeta = {
      branch = "master";
      homepage = "https://multikernel.io/";
      description = "Linux fork that boots independent kernel instances on offlined CPUs of the same machine";
      maintainers = with lib.maintainers; [ kiara ];
      teams = [ ];
      # arch/x86/multikernel/ is the only architecture backend in the fork.
      platforms = [ "x86_64-linux" ];
      broken = !stdenv.hostPlatform.isx86_64;
    };
  }
  // (args.argsOverride or { })
)
