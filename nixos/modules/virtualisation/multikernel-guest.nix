# Guest side of a `nixos`-producer multikernel instance.
#
# The instance is a real kernel with its own root filesystem, so it is shaped
# like a virtual machine rather than like a container: `vm-base.nix` supplies
# the store image handling, the `regInfo` database load and the writable-store
# overlay, and this module supplies what is specific to multikernel.
{
  config,
  lib,
  pkgs,
  ...
}:

{
  imports = [ ./vm-base.nix ];

  config = {
    # An instance has memory and CPUs and nothing else. Root lives in RAM, and
    # the Nix store arrives through a shared persistent memory region.
    fileSystems."/" = lib.mkVMOverride {
      device = "none";
      fsType = "tmpfs";
      options = [ "mode=0755" ];
    };

    # Map the store image straight out of the shared memory region instead of
    # copying it through the page cache.
    #
    # Restate the whole mount, at a stronger priority than the `mkVMOverride`
    # that `vm-base.nix` puts on it. A definition of one attribute cannot add
    # to that mount: `attrsOf` selects the definitions of the entry by priority
    # before it merges what is inside them, so a per-attribute definition of a
    # lower priority is dropped whole and never reaches `options`.
    fileSystems."/nix/.ro-store" = lib.mkOverride 5 {
      device = "/dev/disk/by-label/nix-store";
      fsType = "erofs";
      neededForBoot = true;
      options = [
        "ro"
        "dax=always"
      ];
    };

    boot.initrd.availableKernelModules = [
      "nd_pmem"
      "dax_pmem"
      "erofs"
      "overlay"
    ];

    # The host loads the instance kernel with `kexec_file_load(2)`. Nothing
    # reads a boot sector, and there is no disk to write one to.
    boot.loader.grub.enable = lib.mkDefault false;
    system.build.installBootLoader = lib.mkDefault "${pkgs.coreutils}/bin/true";

    # Without an assigned physical device an instance has loopback and nothing
    # else, so a wait on an interface or on `network-online.target` never
    # finishes.
    networking.useDHCP = lib.mkDefault false;
    systemd.network.wait-online.enable = lib.mkDefault false;

    # There is no hardware clock and no route to a time server.
    services.timesyncd.enable = lib.mkVMOverride false;
  };
}
