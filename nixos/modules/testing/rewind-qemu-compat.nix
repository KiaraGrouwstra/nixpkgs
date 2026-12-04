# Options of the QEMU VM that many tests set. Rewind VM has no QEMU, but the
# options are declared so that these tests can run in it.
# This module is a file and not an inline module: the manual of the guest
# then reads its options in a separate evaluation, without `qemu-vm.nix`,
# which declares the same options.
{ config, lib, ... }:
{
  options.virtualisation = {
    memorySize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1024;
      description = ''
        The memory that the system needs, in MiB.
        The default of [{option}`rewind.vm.mem`](#test-opt-rewind.vm.mem) is this value plus 2048, because the build directory is in the memory of the VM too.
      '';
    };
    cores = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = ''
        Has no effect, because Rewind VM has one vCPU.
        See [{option}`rewind.vm.cores`](#test-opt-rewind.vm.cores).
      '';
    };
    qemu.options = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Has no effect, because Rewind VM has no QEMU. A value gives a warning.";
    };
  };

  config.warnings =
    lib.optional (config.virtualisation.qemu.options != [ ])
      "A machine in `rewindvms` has no QEMU, thus `virtualisation.qemu.options` has no effect. The system starts without these options: ${lib.concatStringsSep " " config.virtualisation.qemu.options}";
}
