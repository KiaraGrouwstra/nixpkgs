# Options of the QEMU VM that many tests set. Rewind VM has no QEMU, but the
# options are declared so that these tests can run in it.
# This module is a file and not an inline module: the manual of the guest
# then reads its options in a separate evaluation, without `qemu-vm.nix`,
# which declares the same options.
{
  config,
  lib,
  options,
  pkgs,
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
    tpm.deviceModel = null;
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
  # `useEFIBoot` is not here: without `useBootLoader`, QEMU boots the kernel
  # directly with UEFI firmware, and a test that does not read the firmware
  # can run.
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
    [ "useBIOSBoot" ]
    [ "useBootLoader" ]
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

  # The root file system is in the memory of the VM. When the test sets
  # `diskSize`, it has this size, and the VM gets this memory in addition
  # to `memorySize`. Without it, the kernel gives the root file system
  # half of the memory.
  rootSize =
    if options.virtualisation.diskSize.highestPrio < 1500 && lib.isInt cfg.diskSize then
      cfg.diskSize
    else
      null;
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
            The VM of the machine has {option}`virtualisation.rewind.memory`.
          '';
        };
        rewind.memory = lib.mkOption {
          type = lib.types.ints.positive;
          default = cfg.memorySize + (if rootSize == null then 0 else rootSize);
          defaultText = lib.literalMD "{option}`virtualisation.memorySize`, plus {option}`virtualisation.diskSize` when the test sets it to a number";
          readOnly = true;
          internal = true;
          description = ''
            The memory of the VM of the machine, in MiB.
            Rewind VM has no block devices, thus the root file system is in the memory of the VM.
            When the test sets {option}`virtualisation.diskSize` to a number, the root file system has that size, and the VM has that memory in addition to {option}`virtualisation.memorySize`.
            Otherwise the root file system can use half of the memory.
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
        tpm.enable = lib.mkEnableOption ''
          a TPM 2.0 device in the machine.
          The machine runs `swtpm` with the vTPM proxy of the kernel, thus the device is {file}`/dev/tpm0`, with the resource manager {file}`/dev/tpmrm0`.
          The state of the TPM is in {file}`/run/swtpm`, thus the machine gets a new TPM each time it boots
        '';
        tpm.package = lib.mkOption {
          type = lib.types.raw;
          default = null;
          description = ''
            Has no effect: `swtpm` runs in the machine, from `pkgs`.
            The value is not evaluated, because in QEMU it is a package of {option}`virtualisation.host.pkgs`.
          '';
        };
        tpm.provisioning = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Script to provision the TPM.
            It runs in the machine when the device exists, before `tpm2.target`.
            `TPM2TOOLS_TCTI` and `TCTI` are set to the resource manager {file}`/dev/tpmrm0`, and `tpm2-tools` is in `PATH`.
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

    # The kernel gives the root file system (`rootfs`, a tmpfs) half of the
    # memory. Before the services start, this sets it to the size of the
    # disk.
    system.activationScripts.rewindRootSize = lib.mkIf (rootSize != null) ''
      ${lib.getExe' pkgs.util-linux "mount"} -o remount,size=${toString rootSize}m /
    '';

    # The kernel makes the device when `swtpm` opens `/dev/vtpmx`. The unit
    # starts before `sysinit.target`, so that a unit that reads the device
    # without a dependency on it finds it.
    systemd.services.rewind-swtpm = lib.mkIf cfg.tpm.enable {
      description = "TPM 2.0 device (swtpm with the vTPM proxy)";
      wantedBy = [ "sysinit.target" ];
      before = [
        "sysinit.target"
        "tpm2.target"
      ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "exec";
        RuntimeDirectory = "swtpm";
        RuntimeDirectoryPreserve = true;
        ExecStart = "${lib.getExe' pkgs.swtpm "swtpm"} chardev --vtpm-proxy --tpm2 --tpmstate dir=/run/swtpm";
        ExecStartPost = pkgs.writeShellScript "rewind-swtpm-ready" ''
          until [ -c /dev/tpmrm0 ]; do ${pkgs.coreutils}/bin/sleep 0.1; done
          ${lib.optionalString (cfg.tpm.provisioning != null) ''
            (
              export TPM2TOOLS_TCTI=device:/dev/tpmrm0 TCTI=device:/dev/tpmrm0
              export PATH=${lib.makeBinPath [ pkgs.tpm2-tools ]}:$PATH
              ${cfg.tpm.provisioning}
            )
          ''}
        '';
        TimeoutStartSec = 60;
      };
    };

    # The root file system of the machine is the initramfs (`rootfs`), which
    # has no block device. The kubelet stops when it cannot find the device
    # of the root file system, unless local storage capacity isolation is
    # off.
    # The kernel of Rewind VM has no CFS bandwidth control, thus the cgroups
    # have no `cpu.max`. runc cannot start a container with a CPU limit,
    # unless the kubelet does not set a CPU quota.
    services.k3s = lib.mkIf (config.services.k3s.enable or false) {
      extraKubeletConfig = {
        localStorageCapacityIsolation = false;
        cpuCFSQuota = false;
      };
    };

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
          "A machine in Rewind VM does not get the credentials in `virtualisation.credentials`: ${lib.concatStringsSep ", " (lib.attrNames cfg.credentials)}";
  };
}
