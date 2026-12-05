# Runs a NixOS test in Rewind VM, a deterministic VM, so that a run gives
# the same result each time for the same VM settings. The VM boots the
# system of the one node, and the driver runs in that system.
{
  config,
  hostPkgs,
  lib,
  options,
  ...
}:
let
  inherit (lib) types mkOption;
  cfg = config.rewind;
  names = lib.attrNames config.rewindvms;
  name = lib.head names;
  node = config.rewindvms.${name};
  init = "${node.system.build.toplevel}/init";

  # The VM has the store of the test, but no Nix database. The builder runs
  # as root in the system of the machine, thus it registers the closure of
  # the system before the driver starts. A QEMU VM does this in the
  # `register-nix-paths` service, with a path on the kernel command line,
  # but Rewind VM sets no command line. A reference from the system to the
  # registration would make a cycle. The services of the system start at
  # the same time as the builder, thus a service that uses the database
  # early in boot can see it empty.
  regInfo = hostPkgs.closureInfo { rootPaths = [ node.system.build.toplevel ]; };
  registerPaths = lib.extends (_: prev: {
    buildCommand = ''
      ${lib.getExe' node.nix.package.out "nix-store"} --load-db < ${regInfo}/registration
    ''
    + prev.buildCommand;
  }) config.rawTestDerivationArg;

  # The definitions of `nodes`, with their files, but only the machines
  # that `keep` accepts.
  nodeDefinitions =
    keep:
    lib.mkMerge (
      map (
        d:
        lib.mkDefinition {
          inherit (d) file;
          value = lib.filterAttrs (n: _: keep n) d.value;
        }
      ) options.nodes.definitionsWithLocations
    );

  # A QEMU node has `eth0` with user-mode networking, and some tests use
  # it. A container has no `eth0`. A test can also set the QEMU options of
  # the node.
  containerFromNode =
    {
      config,
      options,
      pkgs,
      ...
    }:
    let
      # As for the machine, see `qemuUsesDHCP` in `nodes.nix`.
      qemuUsesDHCP =
        config.networking.useDHCP
        || options.networking.useDHCP.highestPrio >= (lib.mkDefault null).priority;
    in
    {
      imports = [ ../../modules/testing/rewind-qemu-compat.nix ];
      networking.useHostResolvConf = lib.mkOverride 999 false;
      # systemd-nspawn removes some capabilities that a QEMU node has. The
      # container shares the kernel of the VM, and the VM is only for the
      # test, thus give them back:
      # - `CAP_SYS_TIME`: a node can set its clock, for example with an NTP
      #   daemon.
      # - `CAP_BPF` and `CAP_IPC_LOCK`: a node can load BPF programs, for
      #   example for XDP. The seccomp filter of systemd-nspawn permits
      #   `bpf` only with `CAP_BPF`.
      virtualisation.systemd-nspawn.options = [
        "--capability=CAP_SYS_TIME,CAP_BPF,CAP_IPC_LOCK"
      ];
      services.openssh.startWhenNeeded = lib.mkOverride 999 false;
      # In QEMU with DHCP, `dhcpcd` sets each interface up, also when the
      # interface has no static address. The container has no DHCP, thus
      # this service sets the interfaces up, and the kernel adds the IPv6
      # link-local and SLAAC addresses.
      systemd.services.rewind-eth0 = lib.mkIf (!config.networking.usePredictableInterfaceNames) {
        description = "Add the eth0 of a QEMU node";
        wantedBy = [ "sysinit.target" ];
        before = [
          "sysinit.target"
          "network-pre.target"
        ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = [ pkgs.iproute2 ];
        script = ''
          ip link add eth0 address 52:54:00:12:34:56 type dummy
          ip link set eth0 up
          ${lib.optionalString qemuUsesDHCP (
            lib.concatMapStrings (i: "ip link set ${lib.escapeShellArg i.name} up\n") (
              lib.attrValues config.virtualisation.allInterfaces
            )
          )}
        '';
      };
    };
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
    fromNodes = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "machine";
      description = ''
        A machine of [{option}`nodes`](#test-opt-nodes) to run in Rewind VM.
        This machine moves to [{option}`rewindvms`](#test-opt-rewindvms), and the other machines of `nodes` move to [{option}`containers`](#test-opt-containers).
        Thus a test that is written for QEMU VMs can run in Rewind VM without changes:

        ```nix
        nixosTests.docker.extend {
          modules = [
            {
              rewind.fromNodes = "docker";
              rewind.vm.vendor = "intel";
            }
          ];
        }
        ```

        The machines keep their names, and the test reads them from the `nodes` module argument as before.
        The machines that move get [{option}`defaults`](#test-opt-defaults), but not the options that the test framework gives only to QEMU VMs.
        A machine that moves to `containers` gets an `eth0` with no addresses when {option}`networking.usePredictableInterfaceNames` is false, as a QEMU VM has one.
        A test that needs a feature of QEMU, for example a disk or a boot loader, can fail.
      '';
    };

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
            description = ''
              The wall clock of the VM at boot, in seconds since the Unix epoch.
              A certificate that a derivation makes is valid from the time of the build. If this time is after the epoch, the certificate is not valid yet in the VM. Then set a later epoch, see [Running tests in Rewind VM](#ssec-nixos-test-rewind).
            '';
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
            default =
              let
                # Only the machines that move from `nodes`: other containers
                # have no `virtualisation.memorySize`.
                fromNodes = lib.optionals (cfg.fromNodes != null) (
                  map (n: config.containers.${n}) (lib.attrNames (removeAttrs config.nodes [ cfg.fromNodes ]))
                );
              in
              if names == [ ] then
                3072
              else
                lib.foldl' (sum: c: sum + c.virtualisation.memorySize) (
                  node.virtualisation.memorySize + 2048
                ) fromNodes;
            defaultText = lib.literalMD ''
              The `virtualisation.memorySize` of the machine in `rewindvms` plus 2048.
              With `rewind.fromNodes`, plus the `virtualisation.memorySize` of each machine that moves to `containers`.
            '';
            description = ''
              The memory of the VM in MiB.
              The default is the {option}`virtualisation.memorySize` of the machine plus 2048, because the build directory is in the memory of the VM too.
              With [{option}`rewind.fromNodes`](#test-opt-rewind.fromNodes), the default also adds the `virtualisation.memorySize` of each machine that moves to `containers`.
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

  config = lib.mkMerge [
    (lib.mkIf (cfg.fromNodes != null) {
      assertions = [
        {
          assertion = config.nodes ? ${cfg.fromNodes};
          message = "`rewind.fromNodes` is `${cfg.fromNodes}`, but `nodes` has no such machine. It has: ${lib.concatStringsSep ", " (lib.attrNames config.nodes)}.";
        }
      ];
      qemuNodes = { };
      rewindvms = nodeDefinitions (n: n == cfg.fromNodes);
      containers = lib.mkMerge [
        (nodeDefinitions (n: n != cfg.fromNodes))
        (lib.mapAttrs (_: _: containerFromNode) (removeAttrs config.nodes [ cfg.fromNodes ]))
      ];
    })
    (lib.mkIf (config.rewindvms != { }) {
      assertions = [
        {
          assertion = lib.length names == 1;
          message = "`rewindvms` must have exactly one machine, because Rewind VM runs one system. It has: ${lib.concatStringsSep ", " names}.";
        }
        {
          assertion = config.qemuNodes == { };
          message = "A test with `rewindvms` cannot have `nodes`.";
        }
      ];

      # The driver runs as root in the VM, thus systemd-nspawn needs no `uid-range` sandbox.
      # Rewind VM cannot boot a system in that sandbox.
      requiredFeatures.uid-range = lib.mkDefault false;

      # The containers run in the VM, not in the build sandbox, thus PAM works.
      # Higher priority than the `mkDefault` of the containers, lower than a definition in the test.
      containerDefaults.services.openssh.settings.UsePAM = lib.mkOverride 900 true;

      rawTestDerivation = lib.mkForce (
        lib.overrideDerivation
          (cfg.package.lib.inRewind cfg.vm (
            hostPkgs.stdenv.mkDerivation (
              if node.nix.enable then registerPaths else config.rawTestDerivationArg
            )
          ))
          (_: {
            rewindBoot = init;
          })
      );

      driverConfiguration.rewind = lib.mapAttrs (n: _: {
        name = n;
        # The VM starts the system, not the driver.
        start_script = init;
      }) config.rewindvms;
    })
  ];
}
