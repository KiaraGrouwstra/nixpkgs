# Runs a NixOS test in Rewind VM, a deterministic VM, so that a run gives
# the same result each time for the same VM settings. The VM boots the
# system of node 0, and the driver runs in that system. With
# `rewind.nodesAs = "vms"`, each other machine boots in a VM of its own, a
# peer, on the network of Rewind VM. With `rewind.driverVM`, node 0 is a
# VM of its own that runs only the driver, and each machine is a peer.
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
  vms = cfg.nodesAs == "vms";
  names = lib.attrNames config.rewindvms;
  # Node 0: the machine whose VM runs the driver.
  name = if cfg.driverVM then "driver" else cfg.driverNode;
  node = if cfg.driverVM then cfg.driver else config.rewindvms.${name};
  peers = if cfg.driverVM then names else lib.filter (n: n != name) names;

  interfacesOf = m: lib.attrValues m.virtualisation.allInterfaces;
  vlansOf = m: map (i: i.vlan) (interfacesOf m);
  # Rewind VM gives each NIC the MAC of its VLAN and of this number, as
  # `qemuNicMac` does. The machine finds its NICs by MAC, see the
  # `rewind-vlans` service in `nodes.nix`.
  # Node 0 also has a NIC on each VLAN of the containers, see
  # `virtualisation.rewind.bridgeVlans`. Each VM also has a NIC on the
  # control VLAN, see `virtualisation.rewind.controlVlan`.
  nodeOf = m: {
    vlans = lib.unique (
      vlansOf m ++ m.virtualisation.rewind.bridgeVlans ++ [ m.virtualisation.rewind.controlVlan ]
    );
    number = m.virtualisation.test.nodeNumber;
  };
  # The number of NICs that a VM of Rewind VM can have.
  maxNics = 8;
  vmMachines = lib.optional cfg.driverVM cfg.driver ++ lib.attrValues config.rewindvms;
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
      The NixOS configuration of the machines that run in Rewind VM, a deterministic VM.
      Without [{option}`rewind.nodesAs`](#test-opt-rewind.nodesAs) `= "vms"`, it must have exactly one attribute, because the VM runs one system.
      The test can then have no [{option}`nodes`](#test-opt-nodes).
      The [{option}`containers`](#test-opt-containers) of the test run in the VM, or in the VM of node 0 with `rewind.nodesAs = "vms"`.

      The VM boots this system, and the test script runs as root in this system.
      With `rewind.nodesAs = "vms"`, each machine boots in a VM of its own. The test script runs in the VM of node 0: the machine of [{option}`rewind.fromNodes`](#test-opt-rewind.fromNodes), or else the first name in alphabetical order.
      With [{option}`rewind.driverVM`](#test-opt-rewind.driverVM), node 0 is a VM of its own, and no machine of `rewindvms` runs the test script.
      The system has no kernel of its own: it runs the kernel of Rewind VM, which has no loadable modules. Thus {option}`boot.kernelPackages` has no effect, and the system does not load the modules in {option}`boot.kernelModules`. A value in these options gives a warning.
      With one machine, the VM has no network device: each interface of the machine is a veth, connected to the bridge of its VLAN, where the containers connect too.
      With `rewind.nodesAs = "vms"`, each interface is a network device of the VM, on the network of its VLAN.
      When the test has containers, node 0 has a network device on each VLAN of node 0 and of the containers, as a port of the bridge of the VLAN. Each interface of node 0 is then a veth on that bridge.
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
        This machine moves to [{option}`rewindvms`](#test-opt-rewindvms), and the other machines of `nodes` move to [{option}`containers`](#test-opt-containers), or to `rewindvms` with [{option}`rewind.nodesAs`](#test-opt-rewind.nodesAs) `= "vms"`.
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

    nodesAs = mkOption {
      type = types.enum [
        "containers"
        "vms"
      ];
      default = "containers";
      example = "vms";
      description = ''
        How the other machines of [{option}`rewind.fromNodes`](#test-opt-rewind.fromNodes) run, and how many machines [{option}`rewindvms`](#test-opt-rewindvms) can have.

        - `"containers"`: `rewindvms` has one machine. The other machines of `nodes` are containers in its VM.
        - `"vms"`: each machine of `rewindvms` boots in a VM of its own, and `nodes` move to `rewindvms`. The `containers` of the test run in the VM of node 0.
          The driver runs in the VM of node 0: the machine of `rewind.fromNodes`, or else the first name of `rewindvms` in alphabetical order.
          With [{option}`rewind.driverVM`](#test-opt-rewind.driverVM), node 0 is the VM of [{option}`rewind.driver`](#test-opt-rewind.driver).
          The driver sends the commands for another machine through TCP, on a VLAN that only the driver and the backdoors use. Thus the machines need no VLAN in common with node 0, and the network of the test cannot stop the commands of the driver.
          Each VM can have at most ${toString (maxNics - 1)} VLANs, with the VLANs of the containers on node 0. The test cannot use VLAN 255.
          Rewind VM records each machine: node 0 in the run, and each other machine in `peers/<i>` of the run. The network has a fixed latency.
          Only node 0 has a Nix database.
      '';
    };

    driverNode = mkOption {
      type = types.nullOr types.str;
      default =
        if cfg.fromNodes != null then
          cfg.fromNodes
        else if names == [ ] then
          null
        else
          lib.head names;
      defaultText = lib.literalMD "[{option}`rewind.fromNodes`](#test-opt-rewind.fromNodes), or else the first name of [{option}`rewindvms`](#test-opt-rewindvms)";
      internal = true;
      description = "The machine of `rewindvms` whose VM runs the driver: node 0. Not used with `rewind.driverVM`.";
    };

    driverVM = mkOption {
      type = types.bool;
      default = false;
      example = true;
      description = ''
        Whether the driver runs in a VM of its own, node 0, which boots the system of [{option}`rewind.driver`](#test-opt-rewind.driver).
        Each machine of [{option}`rewindvms`](#test-opt-rewindvms) is then a peer, and the driver sends the commands for each machine through TCP.
        Thus the test script does not run in a machine of the test, and no machine of the test has the Nix database of node 0.
        Needs [{option}`rewind.nodesAs`](#test-opt-rewind.nodesAs) `= "vms"`.
      '';
    };

    driver = mkOption {
      type = config.rewindNode.type;
      default = { };
      visible = "shallow";
      description = ''
        The NixOS configuration of node 0 with [{option}`rewind.driverVM`](#test-opt-rewind.driverVM).
        The machine has the name `driver`, an interface on each VLAN of the machines of [{option}`rewindvms`](#test-opt-rewindvms), and the node number after the node numbers of these machines.
        The test script has no machine object for it.

        The configuration is augmented by the [`defaults`](#test-opt-defaults) option.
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
            default = hostPkgs.config.rewindvmClock;
            defaultText = lib.literalExpression "hostPkgs.config.rewindvmClock";
            description = ''
              What moves the clock of the VM in addition to exits: the branch counter of the builder (`"branches"`), or nothing (`"exits"`).
              `"exits"` needs no performance counter on the builder.
              With `"exits"`, the clock stops while the VM runs without exits. Thus a program that spins until a time passes hangs the test, and a program that measures time between two points with no exit between them can see no time pass.
              `"branches"` needs the performance counters of the builder in the sandbox, and the test builds only on a builder with the system feature `rewind-branches`, see [Running tests in Rewind VM](#ssec-nixos-test-rewind).
              The evaluation cannot find the system features of the builder, thus set this option, or the nixpkgs configuration option `rewindvmClock` for all tests.
            '';
          };
          preempt = mkOption {
            type = types.bool;
            default = false;
            description = ''
              Whether to stop a vCPU at a branch count, also when it runs without exits (`--experimental-preempt`).
              Without this, a vCPU that spins in a loop with no exits holds the scheduler, and the other vCPUs and nodes do not run. For example, the Go runtime of k3s spins in this manner.
              Needs `clock = "branches"`.
              With this, the hardware breakpoints and single steps of the guest do not work: Rewind VM gets each debug exception.
            '';
          };
          mem = mkOption {
            type = types.ints.positive;
            default =
              let
                # The containers run in the VM of node 0. A machine that moves
                # from `nodes` has a `virtualisation.memorySize`, a container
                # of the test does not.
                containerMem = c: c.virtualisation.memorySize or 1024;
              in
              if names == [ ] then
                3072
              else
                lib.foldl' (sum: c: sum + containerMem c) (
                  node.virtualisation.rewind.memory + 2048
                ) (lib.attrValues config.containers);
            defaultText = lib.literalMD ''
              The `virtualisation.rewind.memory` of node 0 (a machine of `rewindvms`, or `rewind.driver`) plus 2048.
              Plus, for each machine of `containers`, its `virtualisation.memorySize`, or 1024 if it has none.
            '';
            description = ''
              The memory of the VM of node 0 in MiB.
              The default is the `virtualisation.rewind.memory` of the machine plus 2048, because the build directory is in the memory of the VM too.
              `virtualisation.rewind.memory` is the {option}`virtualisation.memorySize` of the machine, plus its {option}`virtualisation.diskSize` when the test sets it, because the root file system is in the memory of the VM.
              With [{option}`rewind.nodesAs`](#test-opt-rewind.nodesAs) `= "vms"`, the VM of each other machine has the `virtualisation.rewind.memory` of that machine.
              The containers run in the VM of node 0, thus the default also adds the memory of each machine of `containers`: its `virtualisation.memorySize` (a machine that moves from `nodes` with [{option}`rewind.fromNodes`](#test-opt-rewind.fromNodes)), or 1024.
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
            default = hostPkgs.config.rewindvmVendor;
            defaultText = lib.literalExpression "hostPkgs.config.rewindvmVendor";
            description = ''
              The CPU vendor of the builder.
              A run on the CPU of a different vendor gives a different result, thus the vendor is part of the test derivation, and the test builds only on a builder with the system feature `rewind-<vendor>`.
              The evaluation cannot find the CPU of the builder, thus set this option, or the nixpkgs configuration option `rewindvmVendor` for all tests, to the vendor of the builder.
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
      rewindvms = nodeDefinitions (n: vms || n == cfg.fromNodes);
      containers = lib.mkIf (!vms) (
        lib.mkMerge [
          (nodeDefinitions (n: n != cfg.fromNodes))
          (lib.mapAttrs (_: _: containerFromNode) (removeAttrs config.nodes [ cfg.fromNodes ]))
        ]
      );
    })
    (lib.mkIf (config.rewindvms != { }) {
      assertions = [
        {
          assertion = vms || lib.length names == 1;
          message = "`rewindvms` must have exactly one machine, because Rewind VM runs one system. It has: ${lib.concatStringsSep ", " names}. Set `rewind.nodesAs = \"vms\"` to boot each machine in a VM of its own.";
        }
        {
          assertion = cfg.driverVM -> vms;
          message = "`rewind.driverVM` needs `rewind.nodesAs = \"vms\"`.";
        }
        {
          assertion = cfg.driverVM -> !(config.rewindvms ? driver);
          message = "With `rewind.driverVM`, the machine of the driver has the name `driver`, thus `rewindvms` cannot have a machine with this name.";
        }
        {
          assertion = cfg.driverVM -> lib.length names < 254;
          message = "With `rewind.driverVM`, the driver has a node number after the machines of `rewindvms`, thus `rewindvms` can have at most 253 machines.";
        }
        {
          assertion = vms && !cfg.driverVM -> config.rewindvms ? ${name};
          message = "Node 0 is `${name}`, but `rewindvms` has no such machine. It has: ${lib.concatStringsSep ", " names}.";
        }
      ]
      ++ lib.optionals vms (
        lib.concatMap (
          m:
          let
            n = m.virtualisation.test.nodeName;
            inherit (m.virtualisation.rewind) controlVlan;
          in
          [
            {
              assertion = !lib.elem controlVlan (vlansOf m ++ m.virtualisation.rewind.bridgeVlans);
              message = "`${n}` uses VLAN ${toString controlVlan}, but in Rewind VM this VLAN connects the driver to the machines.";
            }
            {
              assertion = lib.length (nodeOf m).vlans <= maxNics;
              message = "`${n}` has ${
                toString (lib.length (nodeOf m).vlans - 1)
              } VLANs, but a VM of Rewind VM has at most ${toString maxNics} network devices, and one of them is on the VLAN that connects the driver to the machines.";
            }
          ]
        ) vmMachines
      )
      ++ [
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

      # `inRewind` packs the closure of the attributes of the derivation, thus
      # `rewindBoot` must be one of them. With `rewind.driverVM`, no other
      # attribute has the system of node 0.
      rawTestDerivation = lib.mkForce (
        cfg.package.lib.inRewind cfg.vm (
          hostPkgs.stdenv.mkDerivation (
            lib.extends (_: _: { rewindBoot = init; }) (
              if node.nix.enable then registerPaths else config.rawTestDerivationArg
            )
          )
        )
      );

      # With `rewind.driverVM`, the test script has no machine object for
      # node 0.
      driverConfiguration.rewind = lib.optionalAttrs (!cfg.driverVM) {
        ${name} = {
          inherit name;
          # The VM starts the system, not the driver.
          start_script = init;
        };
      };
    })
    (lib.mkIf cfg.driverVM {
      rewind.driver = {
        virtualisation.rewind.role = "driver";
        # The driver needs only the control VLAN.
        virtualisation.vlans = [ ];
      };
    })
    (lib.mkIf (config.rewindvms != { } && vms) {
      rewind.vm.nodes = [
        (nodeOf node)
      ]
      ++ map (
        n:
        let
          m = config.rewindvms.${n};
        in
        nodeOf m
        // {
          boot = "${m.system.build.toplevel}/init";
          mem = m.virtualisation.rewind.memory;
        }
      ) peers;

      driverConfiguration.rewind_peers = lib.genAttrs peers (n: {
        name = n;
        address = config.rewindvms.${n}.virtualisation.rewind.controlAddress;
        port = config.rewindvms.${n}.virtualisation.rewind.backdoorPort;
        # A peer boots the system directly, as node 0, but it has no
        # builder that registers the closure. The driver does it before it
        # starts the machine. `nix-daemon` does not run yet, thus the
        # command uses the local store.
        register_command =
          let
            m = config.rewindvms.${n};
            peerRegInfo = hostPkgs.closureInfo { rootPaths = [ m.system.build.toplevel ]; };
          in
          if m.nix.enable then
            "NIX_REMOTE=local ${lib.getExe' m.nix.package.out "nix-store"} --load-db < ${peerRegInfo}/registration"
          else
            null;
      });
    })
  ];
}
