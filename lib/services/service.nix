# Non-module arguments
# These are separate from the module arguments to avoid implicit dependencies.
# This makes service modules self-contains, allowing mixing of Nixpkgs versions.
{ pkgs }:

# The module
{
  lib,
  config,
  options,
  ...
}:
let
  inherit (lib) mkEnableOption mkOption types;

  # Paths are interpolated rather than `toString`ed on purpose: interpolation
  # copies the path into the store, so the resulting argument still resolves on
  # the machine that runs the service. `toString` would yield the path of the
  # source tree the configuration was evaluated from, which is not there at
  # runtime.
  pathOrStr = types.coercedTo types.path (x: "${x}") types.str;

  # `argv` and `flags` share a single `lib.mkOrder` space, so flags need a
  # priority. This one sits between `lib.modules.defaultOrderPriority` (1000,
  # what an unadorned `argv` definition gets) and `lib.mkAfter` (1500): plain
  # flags follow plain `argv` entries, while `lib.mkAfter` on `argv` still lands
  # after the flags. See the `flags` option description.
  unadornedFlagPriority = 1250;

  # The capabilities of capabilities(7), with a short description of each.
  # These are the names of the kernel (`linux/capability.h`); systemd, libcap
  # and other tools use the same names.
  capabilities = {
    CAP_AUDIT_CONTROL = "Change the kernel audit rules and get the audit status.";
    CAP_AUDIT_READ = "Read the audit log through a multicast netlink socket.";
    CAP_AUDIT_WRITE = "Write records to the kernel audit log.";
    CAP_BLOCK_SUSPEND = "Prevent system suspend (`EPOLLWAKEUP`, `/proc/sys/wake_lock`).";
    CAP_BPF = "Use privileged BPF operations.";
    CAP_CHECKPOINT_RESTORE = "Use the checkpoint and restore functions of the kernel.";
    CAP_CHOWN = "Change the owner and the group of any file.";
    CAP_DAC_OVERRIDE = "Ignore the read, write and execute permissions of files.";
    CAP_DAC_READ_SEARCH = "Ignore the read permissions of files and the search permissions of directories.";
    CAP_FOWNER = "Ignore the checks that the process owns a file, for example to change its permissions.";
    CAP_FSETID = "Keep the set-user-ID and set-group-ID bits when the process changes a file.";
    CAP_IPC_LOCK = "Lock memory (`mlock`, `mlockall`, `mmap` with `MAP_LOCKED`).";
    CAP_IPC_OWNER = "Ignore the permissions of System V IPC objects.";
    CAP_KILL = "Send signals to processes of other users.";
    CAP_LEASE = "Make leases on any file.";
    CAP_LINUX_IMMUTABLE = "Set the append-only and immutable flags of files.";
    CAP_MAC_ADMIN = "Change the mandatory access control configuration.";
    CAP_MAC_OVERRIDE = "Ignore the mandatory access control.";
    CAP_MKNOD = "Make device files with `mknod`.";
    CAP_NET_ADMIN = "Change the network configuration, for example interfaces, routes and firewall rules.";
    CAP_NET_BIND_SERVICE = "Bind to ports below 1024.";
    CAP_NET_BROADCAST = "Send broadcasts and listen to multicasts (not used by the kernel).";
    CAP_NET_RAW = "Use raw and packet sockets, and bind to any address for transparent proxying.";
    CAP_PERFMON = "Use performance monitoring (`perf_event_open`) and some BPF operations.";
    CAP_SETFCAP = "Set the capabilities of files.";
    CAP_SETGID = "Change the group IDs of the process.";
    CAP_SETPCAP = "Change the capability sets of the process.";
    CAP_SETUID = "Change the user IDs of the process.";
    CAP_SYS_ADMIN = "Do many administration operations, for example `mount`, `swapon` and `sethostname`.";
    CAP_SYS_BOOT = "Restart the system and load a new kernel (`reboot`, `kexec_load`).";
    CAP_SYS_CHROOT = "Use `chroot` and change the mount namespace with `setns`.";
    CAP_SYS_MODULE = "Load and unload kernel modules.";
    CAP_SYS_NICE = "Increase the priority of processes and change their scheduling and CPU affinity.";
    CAP_SYS_PACCT = "Turn process accounting on or off (`acct`).";
    CAP_SYS_PTRACE = "Trace and examine any process (`ptrace`, `process_vm_readv`).";
    CAP_SYS_RAWIO = "Do I/O port operations (`iopl`, `ioperm`) and access raw devices.";
    CAP_SYS_RESOURCE = "Ignore and increase resource limits and disk quotas.";
    CAP_SYS_TIME = "Set the system clock and the real-time clock.";
    CAP_SYS_TTY_CONFIG = "Use `vhangup` and some privileged terminal operations.";
    CAP_SYSLOG = "Use privileged `syslog` operations and read kernel addresses.";
    CAP_WAKE_ALARM = "Set timers that wake up the system.";
  };

  # Address families of address_families(7), with a short description of each.
  # These are the names of the kernel (`linux/socket.h`).
  addressFamilies = {
    AF_ALG = "Use the crypto functions of the kernel.";
    AF_BLUETOOTH = "Use Bluetooth.";
    AF_CAN = "Use a Controller Area Network.";
    AF_INET = "Use IPv4.";
    AF_INET6 = "Use IPv6.";
    AF_NETLINK = "Communicate with the kernel, for example to read or change network interfaces and routes.";
    AF_PACKET = "Send and receive raw packets at the device level.";
    AF_UNIX = "Communicate with other processes on the same system, for example through a socket file.";
    AF_VSOCK = "Communicate between a virtual machine and its host.";
    AF_XDP = "Use XDP (express data path) sockets.";
  };

  # `attrListWith` re-emits every flag wrapped in `lib.mkOrder`, using
  # `lib.modules.defaultOrderPriority` for flags that carried no ordering
  # property of their own. Rewrite exactly that priority; anything else is an
  # explicit `lib.mkOrder` from the user and is passed through verbatim.
  atFlagPriority =
    def:
    if def.value._type or null == "order" && def.value.priority == lib.modules.defaultOrderPriority then
      def // { value = lib.mkOrder unadornedFlagPriority def.value.content; }
    else
      def;
in
{
  # https://nixos.org/manual/nixos/unstable/#modular-services
  _class = "service";
  imports = [
    ../modules/generic/meta-maintainers.nix
    ../modules/generic/assertions.nix
    (lib.modules.importApply ./config-data.nix { inherit pkgs; })
  ];
  options = {
    services = mkOption {
      type = types.attrsOf (
        types.submoduleWith {
          modules = [
            (lib.modules.importApply ./service.nix { inherit pkgs; })
          ];
        }
      );
      description = ''
        A collection of [modular services](https://nixos.org/manual/nixos/unstable/#modular-services) that are configured in one go.

        You could consider the sub-service relationship to be an ownership relation.
        It **does not** automatically create any other relationship between services (e.g. systemd slices), unless perhaps such a behavior is explicitly defined and enabled in another option.
      '';
      default = { };
      visible = "shallow";
    };
    security.capabilities = mkOption {
      type = types.nullOr (
        types.submodule {
          options = lib.mapAttrs (
            name: description:
            mkOption {
              type = types.bool;
              default = false;
              description = "Whether the process needs `${name}`. ${description}";
            }
          ) capabilities;
        }
      );
      default = null;
      example = {
        CAP_NET_BIND_SERVICE = true;
      };
      description = ''
        The Linux capabilities that the process needs, as names from
        {manpage}`capabilities(7)`.

        - `null` (the default): the capabilities are not known.
          The service manager does not derive settings from this option.
        - `{ }`: the process needs no capabilities.
        - An attribute set such as `{ CAP_NET_BIND_SERVICE = true; }`: the
          process needs the capabilities that are `true`, and no others.

        A service manager can use this value to limit the capabilities of the
        process and to derive more sandbox settings.
        The systemd backend derives these settings, at a priority that a
        definition in `systemd.service.serviceConfig` overrides:

        - `CapabilityBoundingSet` and `AmbientCapabilities`: the capabilities
          that are `true`. The process gets these capabilities also when it
          does not run as root.
        - `ProtectKernelModules`: when `CAP_SYS_MODULE` is not `true`.
        - `ProtectKernelLogs`: when `CAP_SYSLOG` is not `true`.
          This also makes `/dev/kmsg` inaccessible, also for writing.
        - `SystemCallFilter`: denies each call of the `@privileged` and
          `@mount` groups when the capability that the call needs is not
          `true`, for example `@clock` when `CAP_SYS_TIME` is not `true`.
          `capset` stays allowed, because systemd uses it to drop
          capabilities after it loads the filter.
          Some calls stay allowed, because the kernel also allows them
          without the capability in some cases: `@chown` (for example a
          `chown` to a group of the user), `setuid` and the related calls
          (for example to the current user), but not `setgroups`.
          Without an allow list of system calls (when
          {option}`security.profile` is `null` or
          {option}`security.profile.otherSystemCalls` is `true`), also
          `fanotify_init`, `fanotify_mark`, `quotactl` and `quotactl_fd`.
          The kernel then makes its usual checks.
          A process can also make some of these calls in a user namespace
          that it owns, for example `setuid` and `mount`. These calls are
          denied only when the process cannot make a user namespace: when
          {option}`security.profile.namespaces.user` is `false`, or when the
          system does not allow user namespaces.
          A denied call fails with `EPERM`, as it would without the capability.
          With a system call filter, systemd also sets `NoNewPrivileges` for a
          process that does not run as `root`; the process then cannot get
          privileges from setuid, setgid or file capabilities.
        - `PrivateUsers`: when no capability is `true` and the system allows
          user namespaces. The process then sees only `root`, its own user and
          its own group; it cannot use supplementary groups of other users to
          get access to files.
      '';
    };
    security.profile = mkOption {
      type = types.nullOr (
        types.submodule {
          options = {
            writablePaths = mkOption {
              type = types.listOf types.str;
              default = [ ];
              example = [ "/var/cache/example" ];
              description = ''
                The paths that the process writes to.
                The process can read the other paths of the file system, but
                cannot write to them.

                The directories that the service manager makes for the
                service, for example its state directory, do not need to be
                in this list.
                Each path must exist when the service starts.

                The systemd backend sets `ProtectSystem` to `"strict"` and
                `ReadWritePaths` to these paths.
              '';
            };
            home = mkOption {
              type = types.enum [
                "none"
                "read"
                "write"
              ];
              default = "none";
              description = ''
                The access of the process to the home directories of users
                (`/home`, `/root` and `/run/user`).

                - `"none"`: the process cannot access them.
                - `"read"`: the process can read them.
                - `"write"`: the process can read and write them.

                The systemd backend sets `ProtectHome` to `true` for `"none"`
                and to `"read-only"` for `"read"`.
                For `"write"`, it adds the home directories to
                `ReadWritePaths`.
              '';
            };
            addressFamilies = mkOption {
              type = types.submodule {
                options = lib.mapAttrs (
                  name: description:
                  mkOption {
                    type = types.bool;
                    default = false;
                    description = "Whether the process makes sockets of the family `${name}`. ${description}";
                  }
                ) addressFamilies;
              };
              default = { };
              example = {
                AF_INET = true;
                AF_INET6 = true;
              };
              description = ''
                The address families of the sockets that the process makes.
                These are the names of address_families(7).

                The process does not need the families of the sockets that it
                gets from the service manager, for example through socket
                activation.
                Name resolution through `nscd` needs only `AF_UNIX`.

                The systemd backend sets `RestrictAddressFamilies` to the
                families that are `true`, and adds `AF_UNIX` when the service
                uses the notification protocol of systemd.
                It sets `PrivateNetwork` when no family other than `AF_UNIX` is
                `true`.
                Then the process cannot connect to abstract unix sockets of the
                host.
                It sets `IPAddressDeny` to `"any"` when `AF_INET` and
                `AF_INET6` are not `true`.
              '';
            };
            devices = mkOption {
              type = types.attrsOf (
                types.enum [
                  "r"
                  "w"
                  "rw"
                ]
              );
              default = { };
              example = {
                "/dev/net/tun" = "rw";
              };
              description = ''
                The device files that the process opens, with the access: `"r"`
                to read, `"w"` to write, or `"rw"` to read and write.
                The process can always use the pseudo devices, for example
                `/dev/null`, `/dev/zero` and `/dev/urandom`.

                The systemd backend sets `PrivateDevices` when this is empty.
                Otherwise it sets `DevicePolicy` to `"closed"` and adds an
                entry to `DeviceAllow` for each device.

                The systemd backend sets `ProtectClock` when
                {option}`security.capabilities` is set and
                `CAP_SYS_TIME` is not `true`.
              '';
            };
            writableExecutableMemory = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process maps memory that it can write and execute, or
                changes memory that it wrote to executable. For example, a
                just-in-time compiler does this.

                The systemd backend sets `MemoryDenyWriteExecute` when this is `false`.
              '';
            };
            privilegedPrograms = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process runs programs that get more privileges when
                they start, for example programs with the set-user-ID bit, such as
                `sudo`, or programs with file capabilities.

                The systemd backend sets `NoNewPrivileges` when this is `false`.
              '';
            };
            setuidFiles = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process makes files with the set-user-ID or the
                set-group-ID bit.

                The systemd backend sets `RestrictSUIDSGID` when this is `false`.
              '';
            };
            namespaces = mkOption {
              type = types.submodule {
                options =
                  lib.genAttrs
                    [
                      "cgroup"
                      "ipc"
                      "mnt"
                      "net"
                      "pid"
                      "user"
                      "uts"
                    ]
                    (
                      name:
                      mkOption {
                        type = types.bool;
                        default = false;
                        description = "Whether the process makes namespaces of the type `${name}`.";
                      }
                    );
              };
              default = { };
              description = ''
                The types of namespaces that the process makes.
                See {manpage}`namespaces(7)`.

                The systemd backend sets `RestrictNamespaces` to these types,
                or to `true` when there are none.

                The systemd backend also sets `ProtectHostname` when
                {option}`security.capabilities` is set and `CAP_SYS_ADMIN` is
                not `true`. The process then does not see changes of the host name
                after it starts.
              '';
            };
            otherSystemCalls = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process makes system calls that system services do not
                usually make, for example to trace other processes, to load kernel
                modules or to mount file systems.

                The systemd backend sets `SystemCallFilter` to `@system-service`
                and `SystemCallErrorNumber` to `EPERM` when this is `false`.
                A system call that is not in this set then fails with `EPERM`.
              '';
            };
            otherArchitectures = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process makes system calls of an architecture that is
                not the native architecture, for example a 32-bit x86 program on a
                64-bit x86 kernel.

                The systemd backend sets `SystemCallArchitectures` to `native` and
                `LockPersonality` when this is `false`.
              '';
            };
            otherProcesses = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process reads information about processes of other
                users, for example in `/proc`.

                The systemd backend sets `ProtectProc` to `invisible` when this is
                `false`.
              '';
            };
            systemInformation = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process reads information about the system from the
                files in `/proc` that do not belong to a process, for example
                `/proc/meminfo`, `/proc/cpuinfo` and `/proc/sys`.

                The systemd backend sets `ProcSubset` to `pid` when this is `false`
                and {option}`security.profile.kernelTunables` is `false`.
              '';
            };
            kernelTunables = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process changes kernel settings, for example in
                `/proc/sys` or `/sys`.

                The systemd backend sets `ProtectKernelTunables` when this is
                `false`.
              '';
            };
            controlGroups = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process changes control groups, for example to manage
                the resources of other processes.

                The systemd backend sets `ProtectControlGroups` when this is
                `false`.
              '';
            };
            realtimeScheduling = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process uses realtime scheduling, for example
                `SCHED_FIFO` or `SCHED_RR`.

                The systemd backend sets `RestrictRealtime` when this is
                `false`.
              '';
            };
            resourceControl = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process changes its resource limits, scheduling
                priority, CPU affinity or memory policy, for example to raise
                the limit of open files.

                The systemd backend denies the `@resources` system calls when
                this is `false` and `realtimeScheduling` is `false`.
              '';
            };
            sharedFiles = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether other users read the files that the process creates, for
                example a unix socket for clients that run as other users.

                The systemd backend sets `UMask` to `0077`, and
                `StateDirectoryMode`, `CacheDirectoryMode`, `LogsDirectoryMode`
                and `RuntimeDirectoryMode` to `0700`, when this is `false`.
              '';
            };
            sharedIPC = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process shares System V IPC objects or POSIX message
                queues with other processes of the system.

                The systemd backend sets `PrivateIPC` and `RemoveIPC` when this
                is `false`.
                `RemoveIPC` removes the IPC objects of the user of the service
                when the service stops, if the user is not `root`.
              '';
            };
            sharedTmp = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Whether the process uses the `/tmp` and `/var/tmp` of the
                system, for example to share files with other processes.
                When `false`, the process gets its own empty `/tmp` and
                `/var/tmp`.

                The systemd backend sets `PrivateTmp` when this is `false`, and
                adds `/tmp` and `/var/tmp` to `ReadWritePaths` when this is
                `true`.
              '';
            };
          };
        }
      );
      default = null;
      example = lib.literalExpression ''
        {
          writablePaths = [ "/var/cache/example" ];
        }
      '';
      description = ''
        The resources and kernel functions that the process uses.

        - `null` (the default): they are not known.
          The service manager does not derive settings from this option.
        - An attribute set: the process uses only the resources and functions
          that the attribute set gives.
          Each option has a default that gives no access, so `{ }` means that
          the process uses none of them.

        A service manager can use this value to sandbox the process.
        The description of each option gives the settings that the systemd
        backend derives, at a priority that a definition in
        `systemd.service.serviceConfig` overrides.

        The systemd backend also sets `DynamicUser` when `security.capabilities`
        is not `null` and has neither `CAP_SETUID` nor `CAP_SETGID`, `home` is
        not `"write"`, and `sharedTmp`, `sharedIPC`, `privilegedPrograms` and
        `setuidFiles` are `false`.
        A dynamic user can write only to the directories that it owns, for
        example the state directory of the service, and to the paths in
        `writablePaths` that it can write to.
      '';
    };
    process = {
      argv = mkOption {
        type = types.listOf pathOrStr;
        example = lib.literalExpression ''[ (lib.getExe config.package) "--nobackground" ]'';
        description = ''
          Command filename and arguments for starting this service.
          This is a raw command-line that should not contain any shell escaping.
          If expansion of environmental variables is required then use
          a shell script or `importas` from `pkgs.execline`.

          When `flags` are set, the arguments rendered from them are merged into
          `argv`. See `flags` for how the two are ordered against each other.
        '';
      };

      flagFormat = mkOption {
        type = types.functionTo (types.attrsOf types.anything);
        default = name: {
          option = name;
          sep = null;
          explicitBool = false;
        };
        description = ''
          Function mapping flag names to option format specs
          for `lib.cli.toCommandLine`.

          Receives the flag name and returns `{ option, sep, explicitBool, formatArg? }`.
        '';
        example = lib.literalExpression ''
          name: {
            option = name;
            sep = "=";
            explicitBool = false;
          }
        '';
      };

      flags = mkOption {
        type = types.attrListWith {
          elemType = types.nullOr (
            types.oneOf [
              types.bool
              types.int
              # `pathOrStr`, not `types.path`: `lib.cli.toCommandLine` renders
              # values with `lib.generators.mkValueStringDefault`, which has no
              # case for paths and would abort.
              pathOrStr
            ]
          );
          asAttrs = true;
        };
        default = { };
        description = ''
          Flags to pass to the service process.
          The key is the flag name (e.g. `"--port"`), the value is the flag value.

          Each `name = value` pair is rendered via `lib.cli.toCommandLine`
          using `flagFormat`.

          - `null`: the flag is omitted (regardless of `flagFormat`)
          - bool: rendered per `flagFormat.explicitBool`
            - `explicitBool = false` (default): `true` emits the bare flag,
              `false` is omitted
            - `explicitBool = true`: both `true` and `false` are rendered as
              explicit arguments via `flagFormat.formatArg`
          - string / path / int: rendered as the option's argument, joined to the
            option name per `flagFormat.sep` and stringified by
            `flagFormat.formatArg`

          To pass the same flag multiple times, use the list form with
          repeated keys, e.g.
          `[ { "--host" = "a"; } { "--host" = "b"; } ]`.

          The rendered arguments are merged into `argv`, so `argv` and `flags`
          share a single `lib.mkOrder` space:

          - A flag with no ordering property of its own is placed at priority
            1250, between `lib.modules.defaultOrderPriority` (1000, which is
            what an unadorned `argv` definition gets) and `lib.mkAfter` (1500).
            Plain flags therefore follow the command name and any other plain
            `argv` arguments.
          - `lib.mkAfter` on `argv` still lands after the flags, which is how
            trailing positional arguments are expressed.
          - `lib.mkOrder` on a flag is honoured verbatim against `argv`, so a
            sub-command can be placed between two groups of flags.

          Because 1250 is substituted for flags that carry no ordering property,
          `lib.mkOrder 1000` on a flag is indistinguishable from leaving that
          flag unadorned. To order a flag around plain `argv` entries, pick a
          priority next to 1000, such as 999 or 1001.
        '';
        example = lib.literalExpression ''
          {
            "--port" = "8080";
            "--verbose" = true;
            # ordered ahead of the unadorned flags above
            "--config" = lib.mkOrder 1100 "/etc/foo.conf";
          }
          # or, for repeated flags:
          [
            { "--host" = "localhost"; }
            { "--host" = "0.0.0.0"; }
          ]
        '';
      };

      reloadSignal = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "HUP";
        description = ''
          Configures the reload signal to send to the service manager.
        '';
      };

      reloadCommand = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = lib.literalExpression ''"''${pkgs.coreutils}/bin/kill -HUP $MAINPID"'';

        description = ''
          Command used for reloading in the underlying service manager to reload.
        '';
      };
    };

    notificationProtocol = mkOption {
      type = types.submodule {
        options = {
          systemd = mkEnableOption "Whether the service supports systemd-notify.";
          s6 = mkEnableOption "Whether the service supports s6-notify.";
        };
      };
      description = ''
        Notification protocol that this service supports with the underlying service manager.
      '';
    };
  };

  config = {
    assertions = [
      {
        # `reloadSignal` derives `reloadCommand` at `mkDefault` priority below, so a
        # conflict only exists when the user *also* set `reloadCommand` explicitly.
        # An explicit (non-`mkDefault`) definition has `defaultOverridePriority`.
        assertion =
          !(
            config.process.reloadSignal != null
            && options.process.reloadCommand.highestPrio <= lib.modules.defaultOverridePriority
          );
        message = "reloadSignal conflicts with reloadCommand. Please either use reloadSignal or reloadCommand.";
      }
    ];

    process.reloadCommand = lib.mkIf (config.process.reloadSignal != null) (
      lib.mkDefault "${pkgs.coreutils}/bin/kill -${config.process.reloadSignal} $MAINPID"
    );

    process.argv = lib.modules.mapDefinitionValue (
      attr: lib.cli.toCommandLine config.process.flagFormat attr
    ) (lib.mkMerge (map atFlagPriority options.process.flags.valueMeta.definitions));
  };
}
