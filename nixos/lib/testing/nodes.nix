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
  baseNspawnOS = baseOS [
    ../../modules/virtualisation/nspawn-container
    config.containerDefaults
    (
      { pkgs, ... }:
      {
        key = "base-nspawn";

        # PAM requires setuid and doesn't work in the build sandbox.
        # https://github.com/NixOS/nix/blob/959c244a1265f4048390f3ad21679219d7b27a99/src/libstore/unix/build/linux-derivation-builder.cc#L63
        services.openssh.settings.UsePAM = false;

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

    multikernelInstances = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            host = mkOption {
              type = types.str;
              description = ''
                Name of the [{option}`node`](#test-opt-nodes) or [{option}`container`](#test-opt-containers) that runs the multikernel kernel.

                The test driver has neither the privileges nor the {file}`/sys` it would need to manage an instance itself, so it runs every {command}`kerf` command of the instance on that machine. The machine needs {option}`virtualisation.multikernel.enable`, and a pool that is large enough for every instance it hosts.
              '';
            };

            id = mkOption {
              type = types.ints.between 1 2047;
              description = ''
                Numeric identity of the instance. The host selects the console of the instance by writing this id to {file}`/dev/mktty`, and it is the vsock CID the instance answers on. It must be unique across instances.
              '';
            };

            cpus = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "132,134";
              description = ''
                CPUs to give the instance, as physical APIC ids rather than logical CPU numbers: one id such as `132`, a range such as `132-135`, or a list such as `132,134`. They come from the pool of the host, which the kernel of the host parks when it makes the pool.

                Set exactly one of {option}`cpus` and {option}`cpuCount`.
              '';
            };

            cpuCount = mkOption {
              type = types.nullOr types.ints.positive;
              default = 1;
              description = ''
                Number of CPUs to give the instance, letting {command}`kerf` take them from the pool of the host. A test that does not care which CPUs it gets needs nothing else.

                Set exactly one of {option}`cpus` and {option}`cpuCount`.
              '';
            };

            memory = mkOption {
              # `kerf` takes a number of bytes, or a number with a `KB`, `MB`,
              # `GB` or `TB` suffix. It rejects the bare `1G` form, and it does
              # so only when the instance starts, which is after the host has
              # booted. Reject it here instead.
              type = types.strMatching "[0-9]+(\\.[0-9]+)?([KkMmGgTt][Bb])?";
              default = "1GB";
              example = "2GB";
              description = ''
                Memory to give the instance, as a size {command}`kerf` accepts: `2GB`, `2048MB`, or a number of bytes. This is a contiguous physical region, reserved in full when the instance starts.
              '';
            };

            kernel = mkOption {
              type = types.path;
              description = ''
                Kernel image the instance boots. It needs the same multikernel support the host has.
              '';
            };

            initrd = mkOption {
              type = types.nullOr types.path;
              default = null;
              description = "Initrd the instance boots with.";
            };

            cmdline = mkOption {
              type = types.separatedString " ";
              default = "console=mktty0";
              description = ''
                Kernel command line of the instance.

                Keep `console=mktty0` in it: the driver talks to the instance over that console, because an instance only has a loopback network.
              '';
            };
          };
        }
      );
      default = { };
      description = ''
        An attribute set of multikernel instances that can be started during a test.

        An instance is an independent kernel that runs on parked CPUs of one of the other machines. It is not a NixOS configuration: the test names a kernel image and an initrd to boot, and the [{option}`host`](#test-opt-multikernelInstances) machine boots it with {command}`kerf`.

        **Lifecycle:** the test driver makes, boots and removes these instances. This is not the same lifecycle as [{option}`virtualisation.multikernel.instances`](#opt-virtualisation.multikernel.instances), which systemd starts on the host and which {command}`switch-to-configuration` keeps.

        **Name collisions:** a host must not declare {option}`virtualisation.multikernel.instances` with the name of one of its instances here. Both names go to the same {command}`kerf` pool, so the {command}`kerf create` of the driver fails against the unit of the host.
      '';
    };

    allMachines = mkOption {
      readOnly = true;
      internal = true;
      description = ''
        Basically a merge of [{option}`nodes`](#test-opt-nodes) and [{option}`containers`](#test-opt-containers).

        This ensures that there are no name collisions between nodes and containers.
      '';
      default =
        let
          overlappingNames = lib.intersectLists (lib.attrNames config.nodes) (
            lib.attrNames config.containers
          );
        in
        lib.throwIfNot (overlappingNames == [ ])
          "The following names are used in both `nodes` and `containers`: ${lib.concatStringsSep ", " overlappingNames}"
          (config.nodes // config.containers);
    };

    defaults = mkOption {
      description = ''
        NixOS configuration that is applied to all [{option}`nodes`](#test-opt-nodes) and [{option}`containers`](#test-opt-containers).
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
        NixOS configuration that, like [{option}`defaults`](#test-opt-defaults), is applied to all [{option}`nodes`](#test-opt-nodes) and [{option}`containers`](#test-opt-containers) and can not be undone with [`specialisation.<name>.inheritParentConfig`](https://search.nixos.org/options?show=specialisation.%3Cname%3E.inheritParentConfig&from=0&size=50&sort=relevance&type=packages&query=specialisation).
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
    nodesCompat = mapAttrs (
      name: config:
      config
      // {
        config =
          lib.warnIf (lib.oldestSupportedReleaseIsAtLeast 2211)
            "Module argument `nodes.${name}.config` is deprecated. Use `nodes.${name}` instead."
            config;
      }
    ) config.nodes;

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
