# Runs a NixOS test in Rewind VM, a deterministic VM, so that a run gives
# the same result each time for the same VM settings. The VM boots the
# system of the one node, and the driver runs in that system.
{
  config,
  hostPkgs,
  lib,
  ...
}:
let
  inherit (lib) types mkOption;
  cfg = config.rewind;
  names = lib.attrNames config.rewindvms;
  name = lib.head names;
  node = config.rewindvms.${name};
  init = "${node.system.build.toplevel}/init";
in
{
  options.rewindvms = mkOption {
    type = types.lazyAttrsOf config.rewindNode.type;
    default = { };
    visible = "shallow";
    description = ''
      The NixOS configuration of the machine that runs in Rewind VM, a deterministic VM.
      It must have exactly one attribute, because the VM runs one system.
      The test can then have no [{option}`nodes`](#test-opt-nodes).
      The [{option}`containers`](#test-opt-containers) of the test run in the VM.

      The VM boots this system, and the test script runs as root in this system.
      The system has no kernel of its own: it runs the kernel of Rewind VM, which has no loadable modules. Thus {option}`boot.kernelPackages` has no effect, and the system does not load the modules in {option}`boot.kernelModules`. A value in these options gives a warning.
      The VM has no network device: each interface of the machine is a veth, connected to the bridge of its VLAN, where the containers connect too.
      The builder must have the system features `kvm` and `rewind-<vendor>`, where `<vendor>` is [{option}`rewind.vm.vendor`](#test-opt-rewind.vm.vendor).

      The configuration is augmented by the [`defaults`](#test-opt-defaults) option.
    '';
  };

  options.rewind = {
    package = lib.mkPackageOption hostPkgs "rewindvm" { };

    vm = mkOption {
      description = ''
        The machine of the VM, as given to `rewindvm.lib.inRewind`.
        The machine is part of the test derivation, so two machines give two derivations.
      '';
      example = lib.literalExpression ''
        {
          seed = 1;
          vendor = "intel";
        }
      '';
      default = { };
      type = types.submodule {
        freeformType = types.attrsOf types.raw;
        options = {
          epoch = mkOption {
            type = types.int;
            default = 1790985600;
            description = "The wall clock of the VM at boot, in seconds since the Unix epoch.";
          };
          clock = mkOption {
            type = types.enum [
              "branches"
              "exits"
            ];
            default = "exits";
            description = ''
              What moves the clock of the VM in addition to exits: the branch counter of the builder (`"branches"`), or nothing (`"exits"`).
              `"exits"` needs no performance counter on the builder.
              With `"exits"`, the clock stops while the VM runs without exits. Thus a program that spins until a time passes hangs the test.
              `"branches"` needs the performance counters of the builder in the sandbox, see [Running tests in Rewind VM](#ssec-nixos-test-rewind).
            '';
          };
          mem = mkOption {
            type = types.ints.positive;
            default = if names == [ ] then 3072 else node.virtualisation.memorySize + 2048;
            defaultText = lib.literalExpression "virtualisation.memorySize + 2048";
            description = ''
              The memory of the VM in MiB.
              The default is the {option}`virtualisation.memorySize` of the machine plus 2048, because the build directory is in the memory of the VM too.
            '';
          };
          cores = mkOption {
            type = types.ints.positive;
            default = 1;
            description = "The number of CPUs that the VM reports. The VM has one vCPU, thus with a higher value a program can start more threads than can run, and a thread that spins while it waits for another hangs the test.";
          };
          vendor = mkOption {
            type = types.enum [
              "amd"
              "intel"
            ];
            default = "amd";
            description = ''
              The CPU vendor of the builder.
              A run on the CPU of a different vendor gives a different result, thus the vendor is part of the test derivation, and the test builds only on a builder with the system feature `rewind-<vendor>`.
              The evaluation cannot find the CPU of the builder, thus set this option to the vendor of the builder.
            '';
          };
        };
      };
    };
  };

  config = lib.mkIf (config.rewindvms != { }) {
    assertions = [
      {
        assertion = lib.length names == 1;
        message = "`rewindvms` must have exactly one machine, because Rewind VM runs one system. It has: ${lib.concatStringsSep ", " names}.";
      }
      {
        assertion = config.nodes == { };
        message = "A test with `rewindvms` cannot have `nodes`.";
      }
    ];

    # The driver runs as root in the VM, thus systemd-nspawn needs no `uid-range` sandbox.
    # Rewind VM cannot boot a system in that sandbox.
    requiredFeatures.uid-range = lib.mkDefault false;

    rawTestDerivation = lib.mkForce (
      lib.overrideDerivation
        (cfg.package.lib.inRewind cfg.vm (hostPkgs.stdenv.mkDerivation config.rawTestDerivationArg))
        (_: {
          rewindBoot = init;
        })
    );

    driverConfiguration.rewind = lib.mapAttrs (n: _: {
      name = n;
      # The VM starts the system, not the driver.
      start_script = init;
    }) config.rewindvms;
  };
}
