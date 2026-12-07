# Options of the QEMU VM that many tests set. Rewind VM has no QEMU, but the
# options are declared so that these tests can run in it.
# This module is a file and not an inline module: the manual of the guest
# then reads its options in a separate evaluation, without `qemu-vm.nix`,
# which declares the same options.
{
  config,
  lib,
  options,
  ...
}:
let
  cfg = config.virtualisation;

  # Options that have no effect in Rewind VM, with the default of
  # `qemu-vm.nix`. A value that is not the default gives a warning.
  noEffect = {
    bios = null;
    bootLoaderDevice = "/dev/vda";
    bootPartition = null;
    diskImage = null;
    emptyDiskImages = [ ];
    forwardPorts = [ ];
    graphics = false;
    host.pkgs = null;
    installBootLoader = false;
    mountHostNixStore = false;
    resolution = {
      x = 1024;
      y = 768;
    };
    restrictNetwork = false;
    rootDevice = null;
    sharedDirectories = { };
    useBIOSBoot = false;
    useBootLoader = false;
    useDefaultFilesystems = true;
    useEFIBoot = false;
    useHostCerts = false;
    useNixStoreImage = false;
    writableStore = true;
    writableStoreUseTmpfs = true;
    directBoot = {
      enable = true;
      initrd = null;
    };
    efi = {
      firmware = null;
      keepVariables = false;
      variables = null;
    };
    tpm = {
      deviceModel = null;
      enable = false;
      provisioning = null;
    };
    qemu = {
      consoles = [ ];
      diskInterface = "virtio";
      drives = [ ];
      enableSharedMemory = false;
      forceAccel = false;
      guestAgent.enable = false;
      networkingOptions = [ ];
      package = null;
      virtioKeyboard = false;
    };
  };

  # An empty attribute set and `resolution` are values, not groups of
  # options.
  isGroup = v: lib.isAttrs v && v != { } && !(v ? x);
  mapLeaves = f: lib.mapAttrsRecursiveCond isGroup f noEffect;

  # A definition with `mkDefault` gives no warning: `test-instrumentation.nix`
  # sets `qemu.package` with it.
  setPaths = lib.filter (
    path:
    (lib.getAttrFromPath path options.virtualisation).highestPrio < 1000
    && lib.getAttrFromPath path cfg != lib.getAttrFromPath path noEffect
  ) (lib.collect lib.isList (mapLeaves (path: _: path)));
  showPath = path: "`virtualisation.${lib.concatStringsSep "." path}`";

  # Rewind VM boots the kernel directly, and a machine has no block
  # devices. A test that sets one of these options needs a boot loader, a
  # disk or firmware, thus it cannot run. These options give an error.
  needsQemu = [
    [ "bios" ]
    [ "bootPartition" ]
    [ "directBoot" "enable" ]
    [ "efi" "firmware" ]
    [ "efi" "keepVariables" ]
    [ "efi" "variables" ]
    [ "emptyDiskImages" ]
    [ "installBootLoader" ]
    [ "qemu" "drives" ]
    [ "tpm" "enable" ]
    [ "useBIOSBoot" ]
    [ "useBootLoader" ]
    [ "useEFIBoot" ]
  ];
  errorPaths = lib.filter (path: lib.elem path needsQemu) setPaths;
  warningPaths = lib.filter (path: !lib.elem path needsQemu) setPaths;

  # The kernel of Rewind VM has these file systems, and they need no
  # block device.
  networkFsTypes = [
    "cifs"
    "nfs"
    "nfs4"
  ];
  isNetworkFs = fs: lib.elem fs.fsType networkFsTypes;
  networkFileSystems = lib.filterAttrs (_: isNetworkFs) cfg.fileSystems;
  otherFileSystems = lib.filterAttrs (_: fs: !isNetworkFs fs) cfg.fileSystems;
in
{
  imports = [
    ../virtualisation/credentials-options.nix
    ../virtualisation/disk-size-option.nix
  ];

  options.virtualisation =
    lib.recursiveUpdate
      (mapLeaves (
        _: default:
        lib.mkOption {
          type = lib.types.anything;
          inherit default;
          visible = false;
          description = "Has no effect, because Rewind VM has no QEMU. A value gives a warning, or an error if the test cannot run without QEMU.";
        }
      ))
      {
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
          description = "Has no effect, because Rewind VM has no QEMU. A value gives a warning, or an error if the test cannot run without QEMU.";
        };
        additionalPaths = lib.mkOption {
          type = lib.types.listOf lib.types.path;
          default = [ ];
          description = ''
            Store paths to put in the store of the VM.
            The store of the VM has the closure of the test, thus these paths are added to {option}`system.extraDependencies`.
          '';
        };
        fileSystems = lib.mkOption {
          inherit (options.fileSystems) type;
          default = { };
          visible = false;
          description = ''
            File systems to mount.
            Rewind VM has no block devices, thus only network file systems (${lib.concatStringsSep ", " networkFsTypes}) are mounted.
            Another file system gives a warning.
          '';
        };
      };

  config = {
    system.extraDependencies = cfg.additionalPaths;
    fileSystems = networkFileSystems;

    assertions = [
      {
        assertion = errorPaths == [ ];
        message = "A machine in Rewind VM boots without a boot loader or firmware, and has no block devices. Thus a test that sets these options cannot run in Rewind VM: ${
          lib.concatMapStringsSep ", " showPath errorPaths
        }";
      }
    ];

    warnings =
      lib.optional (cfg.qemu.options != [ ])
        "A machine in Rewind VM has no QEMU, thus `virtualisation.qemu.options` has no effect. The system starts without these options: ${lib.concatStringsSep " " cfg.qemu.options}"
      ++
        lib.optional (warningPaths != [ ])
          "A machine in Rewind VM has no QEMU, thus these options have no effect: ${
            lib.concatMapStringsSep ", " showPath warningPaths
          }. A test that needs them can fail."
      ++
        lib.optional (otherFileSystems != { })
          "A machine in Rewind VM has no block devices, thus it mounts only the network file systems of `virtualisation.fileSystems`. The system starts without these file systems: ${lib.concatStringsSep ", " (lib.attrNames otherFileSystems)}"
      ++
        lib.optional (cfg.credentials != { })
          "A machine in Rewind VM does not get the credentials in `virtualisation.credentials`: ${lib.concatStringsSep ", " (lib.attrNames cfg.credentials)}"
      ++ lib.optional (
        options.virtualisation.diskSize.highestPrio < 1500
      ) "A machine in Rewind VM has no disk, thus `virtualisation.diskSize` has no effect.";
  };
}
