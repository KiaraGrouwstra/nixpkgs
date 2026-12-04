# This module creates a lightweight "container" from the NixOS configuration.
# Building the `config.system.build.nspawn` attribute gives you a command
# that starts a systemd-nspawn container running the NixOS configuration
# defined in `config`. By default, the Nix store is shared read-only with the
# host, which makes (re)building very efficient.
# This shares a lot in common with
# `nixos/modules/virtualisation/nixos-containers.nix`, but doesn't use systemd
# units.
# The networking options here match the options in
# `nixos/modules/virtualisation/nixos-containers.nix` which allows using these
# lightweight containers for nixos integration tests.

{
  config,
  pkgs,
  lib,
  ...
}:
let
  inherit (lib) types;
  cfg = config.virtualisation;

  # systemd-nspawn accepts only a valid host name as machine name, and a
  # host name cannot contain `_`. A test node name can contain it.
  machineName = lib.replaceStrings [ "_" ] [ "-" ] config.system.name;

  # The container gets the store of the host, but not its database. The
  # run script gives the registration of the system closure to the
  # container. A reference from the system to it would make a cycle.
  regInfo = pkgs.closureInfo { rootPaths = [ config.system.build.toplevel ]; };
  regInfoPath = "/run/nix-path-registration";
in
{
  imports = [
    ../credentials-options.nix
  ];

  options = {

    virtualisation.cmdline = lib.mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "systemd.unit=rescue.target"
        "systemd.log_level=debug"
        "systemd.log_target=console"
      ];
      description = ''
        Command line arguments to pass to the init process (likely systemd).
        Useful for debugging.
      '';
    };

    virtualisation.rootDir = lib.mkOption {
      type = types.str;
      default = "./${config.system.name}-root";
      defaultText = lib.literalExpression ''"./''${config.system.name}-root"'';
      description = ''
        Path to a directory for the root filesystem for the container.
        The directory will be created on startup if it does not
        exist.
      '';
    };

    virtualisation.systemd-nspawn = {

      package = lib.mkPackageOption pkgs "systemd" { };

      options = lib.mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "--bind=/home:/home" ];
        description = ''
          Options passed to systemd-nspawn.
          See [systemd-nspawn docs](https://www.freedesktop.org/software/systemd/man/latest/systemd-nspawn.html) for a complete list.
        '';
      };

      macAddresses = lib.mkOption {
        type = types.attrsOf types.str;
        default = { };
        example = {
          eth1 = "52:54:00:12:01:02";
        };
        description = ''
          The MAC address of each network interface in {option}`virtualisation.allInterfaces`, by interface name.
          An interface without an entry gets a random MAC address.
        '';
      };

    };
  };

  config = {
    boot.isNspawnContainer = true;

    assertions = [
      {
        assertion = config.specialisation == { };
        message = ''
          Setting 'specialisation' is disallowed for systemd-nspawn container configurations.
          Activating a specialisation requires creating SUID wrappers (e.g., for 'sudo'),
          which is prohibited within the Nix build sandbox where the test is run.
        '';
      }
    ];

    virtualisation.systemd-nspawn.options = [
      "--private-network"
      "--machine=${machineName}"
      "--bind-ro=/nix/store:/nix/store"

      # systemd-nspawn does some cleverness to mount a procfs and sysfs in an
      # unprivileged container, see
      # <https://github.com/systemd/systemd/blob/v258.2/src/nspawn/nspawn.c#L4341-L4349>.
      # Unfortunately, this doesn't work in the Nix build sandbox as we do not
      # have permission to mount filesystems of type `sysfs` nor `procfs`.
      # Fortunately, the build sandbox does provide a `/proc` and `/sys` that
      # we can just forward onto the container.
      "--private-users=no"
      "--bind=/proc:/run/host/proc"
      "--bind=/sys:/run/host/sys"

      # From `man systemd-nspawn`:
      # > Use --keep-unit and --register=no in combination to disable any
      # > kind of unit allocation or registration with systemd-machined.
      "--keep-unit"
      "--register=no"

      # Send a READY=1 notification to a socket when the container is fully booted.
      "--notify-ready=yes"
    ]
    ++ lib.mapAttrsToList (name: cred: "--load-credential=${name}:${cred.source}") cfg.credentials;

    # Nix as root changes the owner of `/nix/store` to the build users
    # group. In the Nix build sandbox, `/nix/store` is owned by a user that
    # is not mapped, and this change fails. With no build users group, Nix
    # does not change the owner, and builds run as root.
    nix.settings.build-users-group = lib.mkDefault "";

    # Like `register-nix-paths` of `qemu-vm.nix`.
    systemd.services.register-nix-paths = lib.mkIf config.nix.enable {
      unitConfig = {
        DefaultDependencies = false;
        ConditionPathExists = regInfoPath;
      };
      wantedBy = [ "sysinit.target" ];
      before = [
        "sysinit.target"
        "shutdown.target"
        "nix-daemon.socket"
        "nix-daemon.service"
      ];
      after = [ "local-fs.target" ];
      conflicts = [ "shutdown.target" ];
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = lib.mkIf (config.nix.daemonUser != "root") config.nix.daemonUser;
        Group = lib.mkIf (config.nix.daemonGroup != "root") config.nix.daemonGroup;
      };
      # `closureInfo` uses `exportReferencesGraph`, which also adds the
      # outputs of the derivations in the graph that are valid on the build
      # host. These outputs are not inputs of the build, thus the store of
      # the container can be without them (for example in Rewind VM). The
      # script registers only the paths that exist, so that Nix does not
      # think that an absent path is valid. The references of a path that
      # exists also exist.
      script = ''
        while IFS= read -r path; do
          IFS= read -r hash
          IFS= read -r size
          IFS= read -r deriver
          IFS= read -r n
          refs=()
          for ((i = 0; i < n; i++)); do
            IFS= read -r ref
            refs+=("$ref")
          done
          if [ -e "$path" ] || [ -L "$path" ]; then
            printf '%s\n' "$path" "$hash" "$size" "$deriver" "$n" "''${refs[@]}"
          fi
        done < ${regInfoPath} | ${lib.getExe' config.nix.package.out "nix-store"} --load-db
      '';
    };

    # Like the udev rule of `networking.tempAddresses`. A container has no
    # udev, and its interfaces exist before `systemd-sysctl` sets the
    # default value, so that the default value does not apply to them. The
    # interfaces in `networking.interfaces` get their value from
    # `systemd-sysctl`.
    systemd.services.nspawn-ipv6-tempaddr = lib.mkIf (!config.systemd.network.enable) {
      description = "Set use_tempaddr on the interfaces of the container";
      unitConfig.DefaultDependencies = false;
      wantedBy = [ "sysinit.target" ];
      after = [ "systemd-sysctl.service" ];
      before = [
        "sysinit.target"
        "network-pre.target"
        "shutdown.target"
      ];
      conflicts = [ "shutdown.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        [ -e /proc/sys/net/ipv6/conf/default/use_tempaddr ] || exit 0
        value=$(cat /proc/sys/net/ipv6/conf/default/use_tempaddr)
        for dir in /proc/sys/net/ipv6/conf/*; do
          case "''${dir##*/}" in
            all | default ${
              lib.concatMapStrings (name: "| ${lib.escapeShellArg name} ") (
                lib.attrNames config.networking.interfaces
              )
            }) ;;
            *) echo "$value" > "$dir/use_tempaddr" ;;
          esac
        done
      '';
    };

    system.build.nspawn =
      let
        run-nspawn = pkgs.callPackage ./run-nspawn { };
        commandLineOptions = lib.cli.toCommandLineShellGNU { } {
          container-name = config.system.name;
          root-dir = cfg.rootDir;
          interfaces-json = builtins.toJSON (
            map (
              interface: interface // { macAddress = cfg.systemd-nspawn.macAddresses.${interface.name} or null; }
            ) (lib.attrValues cfg.allInterfaces)
          );
          init = "${config.system.build.toplevel}/init";
          cmdline-json = builtins.toJSON cfg.cmdline;
        };
      in
      pkgs.writers.writeDashBin "run-${config.system.name}-nspawn" ''
        exec ${lib.getExe run-nspawn} ${commandLineOptions} ${
          lib.escapeShellArgs (
            config.virtualisation.systemd-nspawn.options
            ++ lib.optional config.nix.enable "--bind-ro=${regInfo}/registration:${regInfoPath}"
          )
        } "$@"
      '';
  };
}
