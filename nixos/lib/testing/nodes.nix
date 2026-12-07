testModuleArgs@{
  config,
  lib,
  hostPkgs,
  options,
  ...
}:

let
  inherit (lib)
    literalExpression
    literalMD
    mapAttrs
    mkIf
    mkMerge
    mkRemovedOptionModule
    mkOption
    optionalAttrs
    types
    ;

  inherit (hostPkgs.stdenv) hostPlatform;

  guestSystem =
    if hostPlatform.isLinux then
      hostPlatform.system
    else
      let
        hostToGuest = {
          "aarch64-darwin" = "aarch64-linux";
        };

        supportedHosts = lib.concatStringsSep ", " (lib.attrNames hostToGuest);

        message = "NixOS Test: don't know which VM guest system to pair with VM host system: ${hostPlatform.system}. Perhaps you intended to run the tests on a Linux host, or one of the following systems that may run NixOS tests: ${supportedHosts}";
      in
      hostToGuest.${hostPlatform.system} or (throw message);

  baseOS =
    extraBaseModules:
    import ../eval-config.nix {
      inherit lib;
      system = null; # use modularly defined system
      inherit (config.node) specialArgs;
      modules = [ config.defaults ];
      baseModules =
        (import ../../modules/module-list.nix)
        ++ [
          ./nixos-test-base.nix
          {
            key = "nodes";
            _module.args = {
              inherit (config) containers;
              nodes = config.nodesCompat;
            };
          }
          (
            { options, ... }:
            {
              key = "nodes.nix-pkgs";
              config = optionalAttrs (!config.node.pkgsReadOnly) (
                mkIf (!options.nixpkgs.pkgs.isDefined) {
                  # TODO: switch to nixpkgs.hostPlatform and make sure containers-imperative test still evaluates.
                  nixpkgs.system = guestSystem;
                }
              );
            }
          )
          testModuleArgs.config.extraBaseModules
        ]
        ++ extraBaseModules;
    };
  baseQemuOS = baseOS [
    ../../modules/virtualisation/qemu-vm.nix
    testModuleArgs.config.extraBaseNodeModules
    config.nodeDefaults
    {
      key = "base-qemu";
      virtualisation.qemu = {
        inherit (testModuleArgs.config.qemu) package forceAccel;
      };
      virtualisation.host.pkgs = hostPkgs;
    }
  ];
  # Settings for a NixOS system that runs without its own kernel, in the
  # build sandbox or in the VM of Rewind.
  containerTestModule = (
    { pkgs, ... }:
    {
      key = "container-test";

      # Networking for tests is statically configured by default.
      # dhcpcd times out after blocking for a long time, which slows down tests.
      # See https://github.com/NixOS/nixpkgs/pull/478109#discussion_r2867570799
      networking.useDHCP = lib.mkDefault false;

      # Disable Info manual directory generation to prevent build failures.
      #
      # Context: 'install-info' (from texinfo) is triggered during system-path
      # generation to index manuals, but it requires 'gzip' in the $PATH to
      # decompress them.
      # When 'networking.useDHCP' is set to false, transitive dependencies
      # (like dhcpcd or other network tools) that normally pull 'gzip' into
      # the system environment are removed. This leaves 'install-info'
      # stranded without 'gzip', causing the 'system-path' derivation to fail.
      # Since nspawn containers are typically minimal, disabling 'info'
      # is a cleaner fix than explicitly adding 'gzip' to systemPackages.
      documentation.info.enable = lib.mkDefault false;

      # Gross, insecure hack to make login work. See above.
      security.pam.services.login = {
        text = ''
          auth sufficient ${pkgs.linux-pam}/lib/security/pam_permit.so
          account sufficient ${pkgs.linux-pam}/lib/security/pam_permit.so
          password sufficient ${pkgs.linux-pam}/lib/security/pam_permit.so
          session sufficient ${pkgs.linux-pam}/lib/security/pam_permit.so
        '';
      };
    }
  );
  baseNspawnOS = baseOS [
    ../../modules/virtualisation/nspawn-container
    config.containerDefaults
    containerTestModule
    {
      key = "base-nspawn";
      # PAM requires setuid and doesn't work in the build sandbox.
      # https://github.com/NixOS/nix/blob/959c244a1265f4048390f3ad21679219d7b27a99/src/libstore/unix/build/linux-derivation-builder.cc#L63
      # A default, because a test can set this option on a node.
      services.openssh.settings.UsePAM = lib.mkDefault false;
    }
  ];
  baseRewindOS = baseOS [
    containerTestModule
    {
      key = "base-rewind";
      # The system runs as PID 1 of the VM, with no kernel of its own: the
      # VM has the kernel of Rewind. The mounts of an nspawn container are
      # also the mounts that the init of Rewind makes.
      boot.isNspawnContainer = true;
      # The driver writes `$out` in the store.
      boot.nixStoreMountOpts = [
        "nodev"
        "nosuid"
      ];
      # The VM has one vCPU, and a thread gives it up only at a step of
      # Rewind. Go sets `GOMAXPROCS` to the CPU count of the VM
      # (`rewind.vm.cores`), and above 1 its threads spin while they wait
      # for each other, thus the run hangs.
      systemd.globalEnvironment.GOMAXPROCS = lib.mkDefault "1";
      environment.variables.GOMAXPROCS = lib.mkDefault "1";
      # `container-config.nix` sets this to true with `mkDefault`. But no
      # host gives the VM a `resolv.conf`, and with this option
      # `services.resolved` cannot be enabled. The priority is between
      # `mkDefault` and a normal definition.
      networking.useHostResolvConf = lib.mkOverride 999 false;
      # `container-config.nix` also sets this to true with `mkDefault`. A
      # QEMU node has `sshd.service`, and tests wait for that unit.
      services.openssh.startWhenNeeded = lib.mkOverride 999 false;
    }
    (
      { pkgs, ... }:
      let
        # containerd starts each shim with `GOMAXPROCS=2`, and the shim
        # starts itself again with `GOMAXPROCS=4`. These values come after
        # the inherited environment, thus they replace `GOMAXPROCS=1` and
        # the start of a container hangs. Set both values to 1.
        patchContainerd =
          containerd:
          containerd.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace core/runtime/v2/command.go \
                --replace-fail '"GOMAXPROCS=2"' '"GOMAXPROCS=1"'
              substituteInPlace cmd/containerd-shim-runc-v2/manager/manager_linux.go \
                --replace-fail '"GOMAXPROCS=4"' '"GOMAXPROCS=1"'
            '';
          });
      in
      {
        # `apply` changes the package that the node sets, thus a node can
        # still select a containerd or Docker version.
        options.virtualisation.containerd.package = lib.mkOption {
          apply = patchContainerd;
        };
        options.virtualisation.docker.package = lib.mkOption {
          apply =
            package:
            if package ? override && lib.functionArgs package.override ? containerd then
              package.override { containerd = patchContainerd pkgs.containerd; }
            else
              package;
        };
      }
    )
    (
      { config, options, ... }:
      {
        # The VM boots the kernel of Rewind, with no loadable modules. Thus
        # the system cannot change the kernel or load modules. Tests set a
        # kernel for a feature that the kernel of Rewind VM can also have,
        # and modules of NixOS add kernel modules, for example the bridge of
        # Docker. Thus these are warnings and not assertions.
        warnings =
          lib.optional (options.boot.kernelPackages.highestPrio < 1500)
            "A machine in `rewindvms` runs the kernel of Rewind VM, thus `boot.kernelPackages` has no effect. A feature that needs this kernel works only if the kernel of Rewind VM has it."
          ++
            lib.optional (config.boot.kernelModules != [ ])
              "A machine in `rewindvms` cannot load kernel modules, because the kernel of Rewind VM has none. The system starts without these modules: ${lib.concatStringsSep ", " config.boot.kernelModules}. A feature that needs one of them works only if the kernel of Rewind VM has it built in."
          ++
            lib.optional (config.boot.extraModulePackages != [ ])
              "A machine in `rewindvms` cannot load kernel modules, thus `boot.extraModulePackages` has no effect: ${
                lib.concatMapStringsSep ", " lib.getName config.boot.extraModulePackages
              }. A feature that needs one of these modules does not work.";
      }
    )
    ../../modules/testing/rewind-qemu-compat.nix
    {
      # `vmVariant` adds `qemu-vm.nix`, which declares the same options as
      # `rewind-qemu-compat.nix`.
      virtualisation.vmVariant.disabledModules = [ ../../modules/testing/rewind-qemu-compat.nix ];
    }
    (
      {
        config,
        options,
        pkgs,
        ...
      }:
      let
        qemu-common = import ../qemu-common.nix { inherit (pkgs) lib stdenv; };
        # `containerTestModule` disables DHCP with `mkDefault`, but in QEMU
        # the machine uses DHCP unless the test disables it.
        qemuUsesDHCP =
          config.networking.useDHCP
          || options.networking.useDHCP.highestPrio >= (lib.mkDefault null).priority;
        interfaces = lib.attrValues config.virtualisation.allInterfaces;
        # Services start at about one second of virtual time, while the
        # link-local address of an interface is still tentative (DAD). A
        # service that binds this address (for example `ntpd`) fails with
        # `EADDRNOTAVAIL`. In QEMU, the boot takes longer than DAD. The
        # test network has no duplicate addresses, thus disable DAD before
        # the interface comes up.
        noDad = name: ''
          if [ -e /proc/sys/net/ipv6/conf/${name}/accept_dad ]; then
            echo 0 > /proc/sys/net/ipv6/conf/${name}/accept_dad
          fi
        '';
        vlans = lib.unique (map (i: i.vlan) interfaces);
        inherit (config.virtualisation.rewind)
          role
          bridgeVlans
          controlVlan
          controlAddress
          ;
        # With containers, each interface is a veth on a bridge, also when
        # the VM has network devices.
        bridged = role == "only" || bridgeVlans != [ ];
        allVlans = lib.unique (vlans ++ bridgeVlans);
        nicMac = vlan: lib.toLower (qemu-common.qemuNicMac vlan config.virtualisation.test.nodeNumber);
        mac = i: nicMac i.vlan;
        # Finds the network device with the MAC address `m`, and gives it the name `name`.
        findNic = m: what: name: ''
          dev=
          for f in /sys/class/net/*/address; do
            if [ "$(cat "$f")" = ${m} ]; then
              dev=$(basename "$(dirname "$f")")
            fi
          done
          if [ -z "$dev" ]; then
            echo "No network device has the MAC address ${m} of ${what}" >&2
            exit 1
          fi
          ip link set "$dev" name ${name}
        '';
      in
      {
        # With `role = "only"`, the VM has no network device. Each interface of the test is one
        # end of a veth pair, and the other end is in the bridge `rewind-br<vlan>`,
        # where the containers of the test connect to the same VLAN.
        # Each interface has the MAC address that QEMU gives to it.
        # The bridge has no address, thus the containers reach the machine
        # at its own address. The name has a prefix, because a test can
        # create a bridge such as `br1` in the machine.
        # In QEMU, the first network device `eth0` is the user-mode network
        # of QEMU. Some tests use `eth0` but send no traffic through it, thus
        # `eth0` here is a dummy device with the MAC address that QEMU gives
        # to its first network device.
        # With DHCP, the machine gets an address and default routes from the
        # user-mode network of QEMU. The dummy device gets the same address and
        # routes, because some tests need a default route.
        # In QEMU with DHCP, `dhcpcd` sets each interface up, also when the
        # interface has no static address. Here the machine has no DHCP,
        # thus this service sets the interfaces up, and the kernel adds the
        # IPv6 link-local and SLAAC addresses.
        # In QEMU, the network devices exist when the kernel starts. Thus
        # this service runs before `sysinit.target`, and the interfaces
        # exist before services such as `odhcpd` start.
        # In QEMU, the bridges are not in the machine. Here they are, thus
        # the firewall of the machine must not filter the frames that go
        # through them. If it does, the reverse path filter drops the
        # packets that the machine sends to a container.
        # The test does not configure the device of the control VLAN, thus
        # the network managers and the firewall of the machine must not
        # touch it.
        networking = lib.mkIf (role != "only") {
          dhcpcd.denyInterfaces = [ "rewind-ctl" ];
          networkmanager.unmanaged = [ "interface-name:rewind-ctl" ];
          firewall.trustedInterfaces = [ "rewind-ctl" ];
        };
        systemd.network.networks."00-rewind-ctl" = lib.mkIf (role != "only") {
          matchConfig.Name = "rewind-ctl";
          linkConfig.Unmanaged = true;
        };
        boot.kernel.sysctl = lib.mkIf bridged (
          lib.genAttrs [
            "net.bridge.bridge-nf-call-arptables"
            "net.bridge.bridge-nf-call-iptables"
            "net.bridge.bridge-nf-call-ip6tables"
          ] (_: lib.mkDefault 0)
        );
        # Like the udev rule of `networking.tempAddresses`, and like
        # `nspawn-ipv6-tempaddr` in a container. The systemd module removes
        # `systemd-udev-trigger.service` from a container, thus udev does not
        # apply the rule to the interfaces. The interfaces exist before
        # `systemd-sysctl` sets the default value, so that the default value
        # does not apply to them. `rewind-vlans` gives the interfaces their
        # names, maybe after `systemd-sysctl` sets the value of each
        # interface in `networking.interfaces`, thus this unit also sets that
        # value.
        systemd.services.rewind-ipv6-tempaddr = lib.mkIf (!config.systemd.network.enable) {
          description = "Set use_tempaddr on the interfaces of the test";
          wantedBy = [ "sysinit.target" ];
          after = [
            "rewind-vlans.service"
            "systemd-sysctl.service"
          ];
          before = [
            "sysinit.target"
            "network-pre.target"
          ];
          unitConfig.DefaultDependencies = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            [ -e /proc/sys/net/ipv6/conf/default/use_tempaddr ] || exit 0
            value=$(cat /proc/sys/net/ipv6/conf/default/use_tempaddr)
            for dir in /proc/sys/net/ipv6/conf/*; do
              case "''${dir##*/}" in
                all | default) ;;
                *) echo "$value" > "$dir/use_tempaddr" ;;
              esac
            done
          ''
          + lib.concatMapStrings (
            i:
            let
              dir = "/proc/sys/net/ipv6/conf/${lib.replaceStrings [ "." ] [ "/" ] i.name}";
              value =
                {
                  disabled = "0";
                  enabled = "1";
                  default = "2";
                }
                .${i.tempAddress};
            in
            ''
              if [ -e ${lib.escapeShellArg dir} ]; then
                echo ${value} > ${lib.escapeShellArg "${dir}/use_tempaddr"}
              fi
            ''
          ) (lib.attrValues config.networking.interfaces)
          # `rewind-vlans` adds the SLAAC address of eth0 before this unit
          # sets `use_tempaddr`, thus the kernel did not make a temporary
          # address. A change of the address makes it do this again.
          + ''
            if ip -6 addr show dev eth0 2>/dev/null | grep -q 'fec0::5054:ff:fe12:3456/64'; then
              ip -6 addr change fec0::5054:ff:fe12:3456/64 dev eth0 mngtmpaddr
            fi
          '';
          path = [
            pkgs.iproute2
            pkgs.gnugrep
          ];
        };
        systemd.services.rewind-vlans = {
          description = "Connect the interfaces of the test to their VLANs";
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
          script = lib.concatLines (
            # With the role `"driver"` or `"peer"`, the VM has a network
            # device on the control VLAN, see
            # `virtualisation.rewind.controlVlan`.
            lib.optional (role != "only") ''
              ${findNic (nicMac controlVlan) "the control VLAN" "rewind-ctl"}
              ip addr add ${controlAddress}/24 dev rewind-ctl
              ip link set rewind-ctl up
            ''
            # The VM also has a network device for each interface, with the MAC address that QEMU gives to it. The
            # kernel names the devices `eth0`, `eth1` and so on, thus a
            # device can have the name of another interface of the test,
            # or the name of the dummy `eth0`. The script first gives each
            # device a temporary name, then the name of its interface.
            # With containers, the script gives each device a name from its
            # VLAN, and another MAC address: the veth of the interface has the
            # MAC address of the device, and the bridge delivers a frame to the
            # address of a port to the bridge itself, not to the veth.
            # The network of Rewind VM sends each frame to all the devices on
            # the VLAN, thus the device gets the frames to the veth.
            ++ lib.optionals (bridged && role != "only") (
              map (vlan: ''
                ${findNic (nicMac vlan) "VLAN ${toString vlan}" "rewind-nic${toString vlan}"}
                ip link set rewind-nic${toString vlan} address 52:54:01${lib.removePrefix "52:54:00" (nicMac vlan)}
              '') allVlans
            )
            ++ lib.optionals (!bridged) (
              lib.imap1 (n: i: findNic (mac i) i.name "rewind-nic${toString n}") interfaces
              ++ lib.imap1 (n: i: ''
                ip link set rewind-nic${toString n} name ${lib.escapeShellArg i.name}
                ${noDad (lib.escapeShellArg i.name)}
                ${lib.optionalString qemuUsesDHCP "ip link set ${lib.escapeShellArg i.name} up"}
              '') interfaces
            )
            ++ lib.optional (!config.networking.usePredictableInterfaceNames) ''
              ip link add eth0 address 52:54:00:12:34:56 type dummy
              ${noDad "eth0"}
              ip link set eth0 up
              ${lib.optionalString qemuUsesDHCP ''
                ip addr add 10.0.2.15/24 dev eth0
                ip route add default via 10.0.2.2 dev eth0
              ''}
              ${lib.optionalString (qemuUsesDHCP && config.networking.enableIPv6) ''
                # The user-mode network of QEMU announces the prefix
                # fec0::/64, thus eth0 has a SLAAC address, and a temporary
                # address when `use_tempaddr` is more than 0.
                ip -6 addr add fec0::5054:ff:fe12:3456/64 dev eth0 mngtmpaddr
                ip -6 route add default via fe80::2 dev eth0
              ''}
            ''
            ++ lib.optionals bridged (
              map (vlan: ''
                # A container that starts before this service creates the
                # bridge. The bridge and its ports have no addresses, also no
                # IPv6 link-local addresses, see `bridge_addresses` in the
                # test driver. The VM is the machine, thus a service such as
                # `ntpd` sees these interfaces.
                if ip link add rewind-br${toString vlan} type bridge; then
                  ip link set rewind-br${toString vlan} addrgenmode none
                fi
                ip link set rewind-br${toString vlan} up
              '') allVlans
              ++ lib.optionals (role != "only") (
                map (vlan: ''
                  ip link set rewind-nic${toString vlan} addrgenmode none
                  ip link set rewind-nic${toString vlan} master rewind-br${toString vlan} up
                '') allVlans
              )
              ++ lib.imap1 (n: i: ''
                ip link add ${lib.escapeShellArg i.name} address ${qemu-common.qemuNicMac i.vlan config.virtualisation.test.nodeNumber} type veth peer name rewind-veth${toString n}
                ip link set rewind-veth${toString n} addrgenmode none
                ${noDad (lib.escapeShellArg i.name)}
                ip link set rewind-veth${toString n} master rewind-br${toString i.vlan} up
                ${lib.optionalString qemuUsesDHCP "ip link set ${lib.escapeShellArg i.name} up"}
              '') interfaces
            )
          );
        };
      }
    )
    (
      {
        config,
        pkgs,
        ...
      }:
      let
        cfg = config.virtualisation.rewind;
        testRewind = testModuleArgs.config.rewind;
      in
      {
        options.virtualisation.rewind = {
          role = lib.mkOption {
            type = lib.types.enum [
              "only"
              "driver"
              "peer"
            ];
            default =
              if testRewind.nodesAs != "vms" then
                "only"
              else if !testRewind.driverVM && config.virtualisation.test.nodeName == testRewind.driverNode then
                "driver"
              else
                "peer";
            defaultText = lib.literalMD "from [{option}`rewind.nodesAs`](#test-opt-rewind.nodesAs) and [{option}`rewind.driverVM`](#test-opt-rewind.driverVM)";
            internal = true;
            description = ''
              The role of the machine in Rewind VM, from the settings of the test:
              - `"only"`: the VM runs only this machine and the driver. Each interface is a veth on a bridge in the VM.
              - `"driver"`: the VM of this machine runs the driver, and other VMs run the other machines. Each interface is a network device of the VM.
              - `"peer"`: as `"driver"`, but the driver runs in another VM, and sends commands through a TCP connection to {option}`virtualisation.rewind.backdoorPort`.
            '';
          };
          bridgeVlans = lib.mkOption {
            type = lib.types.listOf lib.types.ints.unsigned;
            default = lib.optionals (cfg.role == "driver") (
              lib.unique (
                lib.concatMap (c: map (i: i.vlan) (lib.attrValues c.virtualisation.allInterfaces)) (
                  lib.attrValues testModuleArgs.config.containers
                )
              )
            );
            defaultText = lib.literalMD "the VLANs of [{option}`containers`](#test-opt-containers) when the role is `\"driver\"`";
            internal = true;
            description = ''
              The VLANs of the containers of the test, when {option}`virtualisation.rewind.role` is `"driver"`. The containers run in the VM of node 0.
              The VM has a network device for each VLAN of the machine and of the containers. Each device is a port of the bridge of its VLAN, and each interface of the machine is a veth on that bridge.
            '';
          };
          controlVlan = lib.mkOption {
            type = lib.types.ints.u8;
            default = 255;
            internal = true;
            description = ''
              The VLAN that connects the driver to the other machines, when {option}`virtualisation.rewind.role` is `"driver"` or `"peer"`.
              Each VM has a network device on this VLAN, with the name `rewind-ctl` and the address {option}`virtualisation.rewind.controlAddress`.
              The interfaces of the test are not on this VLAN, thus the network of the test cannot stop the commands of the driver.
              The network managers of the machine do not manage this device, and the firewall accepts all packets from it.
            '';
          };
          controlAddress = lib.mkOption {
            type = lib.types.str;
            default = "169.254.255.${toString config.virtualisation.test.nodeNumber}";
            defaultText = lib.literalExpression ''"169.254.255.''${toString config.virtualisation.test.nodeNumber}"'';
            internal = true;
            description = ''
              The IPv4 address of the machine on {option}`virtualisation.rewind.controlVlan`, with the prefix length 24.
            '';
          };
          backdoorPort = lib.mkOption {
            type = lib.types.port;
            default = 9997;
            internal = true;
            description = ''
              The TCP port of the root shell that the driver connects to, when {option}`virtualisation.rewind.role` is `"peer"`.
              The root shell accepts connections only on {option}`virtualisation.rewind.controlAddress`.
            '';
          };
        };

        config = lib.mkMerge [
          {
            # The VM reports `rewind.vm.cores` CPUs, whatever the test sets
            # for QEMU. A module that reads this option, for example to set
            # the number of workers, then gets the true number.
            virtualisation.cores = lib.mkVMOverride testRewind.vm.cores;
          }
          # A peer has no `/dev/hvc0`: the backdoor is a root shell on a TCP
          # port. The protocol is the protocol of the backdoor of a QEMU node,
          # see `test-instrumentation.nix`. Each connection gets a new shell.
          #
          # A QEMU node does not boot before the test script starts it. A
          # peer boots with the run, thus `rewind-start` stops the boot
          # before `sysinit.target` until the driver starts the machine:
          # the driver writes a line to the FIFO `/run/rewind-start`. The
          # backdoor has no default dependencies, thus the driver can
          # connect before `sysinit.target`.
          (lib.mkIf (cfg.role == "peer") {
            systemd.services.rewind-start = {
              description = "Wait until the test driver starts the machine";
              wantedBy = [ "sysinit.target" ];
              before = [ "sysinit.target" ];
              after = [
                "rewind-vlans.service"
                "rewind-backdoor.socket"
              ];
              unitConfig.DefaultDependencies = false;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                TimeoutStartSec = "infinity";
              };
              script = ''
                rm -f /run/rewind-start
                mkfifo -m 600 /run/rewind-start
                read -r _ < /run/rewind-start
              '';
            };
            systemd.sockets.rewind-backdoor = {
              description = "Root shell of the test driver";
              wantedBy = [ "sockets.target" ];
              before = [ "sockets.target" ];
              # `rewind-vlans` adds the address.
              after = [ "rewind-vlans.service" ];
              unitConfig.DefaultDependencies = false;
              listenStreams = [ "${cfg.controlAddress}:${toString cfg.backdoorPort}" ];
              socketConfig.Accept = true;
            };
            systemd.services."rewind-backdoor@" = {
              description = "Root shell of the test driver";
              unitConfig.DefaultDependencies = false;
              serviceConfig = {
                StandardInput = "socket";
                StandardOutput = "socket";
                StandardError = "journal";
                KillSignal = "SIGHUP";
              };
              script = ''
                export USER=root
                export HOME=/root
                if [[ -e /etc/profile ]]; then
                  set +o nounset
                  # shellcheck disable=SC1091
                  source /etc/profile
                  set -o nounset
                fi
                # A command must not start a pager.
                export PAGER=
                # Standard error goes to the journal, as it goes to the
                # console of a QEMU node. A command can open `/dev/stderr`
                # on a pipe, but not on the socket of the journal.
                exec 2> >(exec cat >&2)
                cd /tmp
                # The driver waits for this line, see `RewindPeerMachine`.
                echo "Spawning backdoor root shell..."
                PS1="" exec ${pkgs.bashNonInteractive}/bin/bash --norc
              '';
            };
          })
        ];
      }
    )
  ];

  # TODO (lib): Dedup with run.nix, add to lib/options.nix
  mkOneUp = opt: f: lib.mkOverride (opt.highestPrio - 1) (f opt.value);

in

{
  imports = [
    (mkRemovedOptionModule [ "sshBackdoor" "vsockOffset" ] ''
      The option `sshBackdoor.vsockOffset` has been removed from the testing framework.
      The functionality provided by it is not needed anymore.
    '')
  ];

  options = {
    sshBackdoor = {
      enable = mkOption {
        default = config.enableDebugHook;
        defaultText = lib.literalExpression "config.enableDebugHook";
        type = types.bool;
        description = "Whether to turn on the VSOCK-based access to all VMs. This provides an unauthenticated access intended for debugging.";
      };
    };

    node.type = mkOption {
      type = types.raw;
      default = baseQemuOS.type;
      internal = true;
    };

    nodes = mkOption {
      type = types.lazyAttrsOf config.node.type;
      default = { };
      visible = "shallow";
      description = ''
        An attribute set of NixOS configuration modules representing QEMU vms that can be started during a test.

        The configurations are augmented by the [`defaults`](#test-opt-defaults) option.

        They are assigned network addresses according to the `nixos/lib/testing/network.nix` module.

        A few special options are available, that aren't in a plain NixOS configuration. See [Configuring virtual machines](#ssec-nixos-test-qemu-vms)
      '';
    };

    container.type = mkOption {
      type = types.raw;
      default = baseNspawnOS.type;
      internal = true;
    };

    rewindNode.type = mkOption {
      type = types.raw;
      default = baseRewindOS.type;
      internal = true;
    };

    containers = mkOption {
      type = types.lazyAttrsOf config.container.type;
      default = { };
      visible = "shallow";
      description = ''
        An attribute set of NixOS configuration modules representing systemd-nspawn containers that can be started during a test.

        The configurations are augmented by the [`defaults`](#test-opt-defaults) option.

        They are assigned network addresses according to the `nixos/lib/testing/network.nix` module.

        A few special options are available, that aren't in a plain NixOS configuration. See [Configuring containers](#ssec-nixos-test-nspawn-containers)
      '';
    };

    allMachines = mkOption {
      readOnly = true;
      internal = true;
      description = ''
        Basically a merge of [{option}`nodes`](#test-opt-nodes), [{option}`containers`](#test-opt-containers) and [{option}`rewindvms`](#test-opt-rewindvms).

        This ensures that there are no name collisions between these machines.
      '';
      default =
        let
          kinds = {
            nodes = config.qemuNodes;
            inherit (config) containers rewindvms;
          };
          kindsOf = name: lib.attrNames (lib.filterAttrs (_: machines: machines ? ${name}) kinds);
          overlaps = lib.filter (name: lib.length (kindsOf name) > 1) (
            lib.concatMap lib.attrNames (lib.attrValues kinds)
          );
        in
        lib.throwIfNot (overlaps == [ ])
          "The following names are used in more than one of `nodes`, `containers` and `rewindvms`: ${lib.concatStringsSep ", " (lib.unique overlaps)}"
          (config.qemuNodes // config.containers // config.rewindvms);
    };

    defaults = mkOption {
      description = ''
        NixOS configuration that is applied to all [{option}`nodes`](#test-opt-nodes), [{option}`containers`](#test-opt-containers) and [{option}`rewindvms`](#test-opt-rewindvms).
      '';
      type = types.deferredModule;
      default = { };
    };

    nodeDefaults = mkOption {
      description = ''
        NixOS configuration that is applied to all [{option}`nodes`](#test-opt-nodes).
      '';
      type = types.deferredModule;
      default = { };
    };

    containerDefaults = mkOption {
      description = ''
        NixOS configuration that is applied to all [{option}`containers`](#test-opt-containers).
      '';
      type = types.deferredModule;
      default = { };
    };

    extraBaseModules = mkOption {
      description = ''
        NixOS configuration that, like [{option}`defaults`](#test-opt-defaults), is applied to all [{option}`nodes`](#test-opt-nodes), [{option}`containers`](#test-opt-containers) and [{option}`rewindvms`](#test-opt-rewindvms) and can not be undone with [`specialisation.<name>.inheritParentConfig`](https://search.nixos.org/options?show=specialisation.%3Cname%3E.inheritParentConfig&from=0&size=50&sort=relevance&type=packages&query=specialisation).
      '';
      type = types.deferredModule;
      default = { };
    };

    extraBaseNodeModules = mkOption {
      description = ''
        NixOS configuration that, like [{option}`defaults`](#test-opt-defaults), is applied to all [{option}`nodes`](#test-opt-nodes) and can not be undone with [`specialisation.<name>.inheritParentConfig`](https://search.nixos.org/options?show=specialisation.%3Cname%3E.inheritParentConfig&from=0&size=50&sort=relevance&type=packages&query=specialisation).
      '';
      type = types.deferredModule;
      default = { };
    };

    node.pkgs = mkOption {
      description = ''
        The Nixpkgs to use for the nodes and containers.

        Setting this will make the `nixpkgs.*` options read-only, to avoid mistakenly testing with a Nixpkgs configuration that diverges from regular use.
      '';
      type = types.nullOr types.pkgs;
      default = null;
      defaultText = literalMD ''
        `null`, so construct `pkgs` according to the `nixpkgs.*` options as usual.
      '';
    };

    node.pkgsReadOnly = mkOption {
      description = ''
        Whether to make the `nixpkgs.*` options read-only. This is only relevant when [`node.pkgs`](#test-opt-node.pkgs) is set.

        Set this to `false` when any of the [`nodes`](#test-opt-nodes) or [{option}`containers`](#test-opt-containers) need to configure any of the `nixpkgs.*` options. This will slow down evaluation of your test a bit.
      '';
      type = types.bool;
      default = config.node.pkgs != null;
      defaultText = literalExpression "node.pkgs != null";
    };

    node.specialArgs = mkOption {
      type = types.lazyAttrsOf types.raw;
      default = { };
      description = ''
        An attribute set of arbitrary values that will be made available as module arguments during the resolution of module `imports`.

        Note that it is not possible to override these from within the NixOS configurations. If you argument is not relevant to `imports`, consider setting {option}`defaults._module.args.<name>` instead.
      '';
    };

    qemuNodes = mkOption {
      type = types.lazyAttrsOf types.raw;
      default = config.nodes;
      defaultText = lib.literalExpression "nodes";
      internal = true;
      description = ''
        The machines of [{option}`nodes`](#test-opt-nodes) that run as QEMU VMs.
        [{option}`rewind.fromNodes`](#test-opt-rewind.fromNodes) sets this to `{ }`.
        The test reads its QEMU VMs from this option and not from `nodes`, because a test cannot remove the definitions of `nodes`.
      '';
    };

    nodesCompat = mkOption {
      internal = true;
      description = ''
        Basically `_module.args.nodes`, but with backcompat and warnings added.

        This will go away.
      '';
    };
  };

  config = {
    _module.args.containers = config.containers;
    _module.args.nodes = config.nodesCompat;
    # A name in `nodes` gives the machine that it is now, also when
    # `rewind.fromNodes` moved it to `rewindvms` or `containers`.
    nodesCompat = mapAttrs (
      name: config:
      config
      // {
        config =
          lib.warnIf (lib.oldestSupportedReleaseIsAtLeast 2211)
            "Module argument `nodes.${name}.config` is deprecated. Use `nodes.${name}` instead."
            config;
      }
    ) (builtins.intersectAttrs config.nodes config.allMachines // config.rewindvms);

    passthru.nodes = config.nodesCompat;
    passthru.containers = config.containers;

    defaults = mkMerge [
      (mkIf config.node.pkgsReadOnly {
        nixpkgs.pkgs = config.node.pkgs;
        imports = [ ../../modules/misc/nixpkgs/read-only.nix ];
      })
      (mkIf config.sshBackdoor.enable {
        services.openssh = {
          enable = true;
          settings = {
            PermitRootLogin = "yes";
            PermitEmptyPasswords = "yes";
          };
        };

        security.pam.services.sshd = {
          allowNullPassword = true;
        };
      })
    ];

    # Docs: nixos/doc/manual/development/writing-nixos-tests.section.md
    /**
      See https://nixos.org/manual/nixos/unstable#sec-override-nixos-test
    */
    passthru.extendNixOS =
      {
        module,
        specialArgs ? { },
      }:
      config.passthru.extend {
        modules = [
          {
            extraBaseModules = module;
            node.specialArgs = mkOneUp options.node.specialArgs (_: specialArgs);
          }
        ];
      };

  };
}
