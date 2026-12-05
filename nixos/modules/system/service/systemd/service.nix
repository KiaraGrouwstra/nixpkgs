{
  lib,
  config,
  systemdPackage,
  allowUserNamespaces ? true,
  ...
}:
let
  inherit (lib)
    concatMapStringsSep
    isDerivation
    isInt
    isFloat
    isPath
    isString
    mkOption
    replaceStrings
    types
    ;
  inherit (builtins) toJSON;

  # Local copy of systemd exec argument escaping function.
  # TODO: This could perhaps be deduplicated, but it is unclear where it should go.
  #       Preferably, we don't create a hard dependency on NixOS here, so that this
  #       module can be reused in a non-NixOS context, such as mutaable services
  #       in /run/systemd/system.

  # Quotes an argument for use in Exec* service lines.
  # systemd accepts "-quoted strings with escape sequences, toJSON produces
  # a subset of these.
  # Additionally we escape % to disallow expansion of % specifiers. Any lone ;
  # in the input will be turned it ";" and thus lose its special meaning.
  # Every $ is escaped to $$, this makes it unnecessary to disable environment
  # substitution for the directive.
  escapeSystemdExecArg =
    arg:
    let
      s =
        if isPath arg then
          "${arg}"
        else if isString arg then
          arg
        else if isInt arg || isFloat arg || isDerivation arg then
          toString arg
        else
          throw "escapeSystemdExecArg only allows strings, paths, numbers and derivations";
    in
    replaceStrings [ "%" "$" ] [ "%%" "$$" ] (toJSON s);

  # Quotes a list of arguments into a single string for use in a Exec*
  # line.
  escapeSystemdExecArgs = concatMapStringsSep " " escapeSystemdExecArg;

  # Settings derived from `security.capabilities`. See its description.
  # `null`, or the names of the capabilities that are `true`.
  caps =
    if config.security.capabilities == null then
      null
    else
      lib.attrNames (lib.filterAttrs (_: v: v == true) config.security.capabilities);
  lacks = cap: !(lib.elem cap caps);
  # A process cannot make a user namespace, in which it would have all
  # capabilities.
  userNamespacesDenied =
    !allowUserNamespaces
    || (config.security.profile != null && !config.security.profile.namespaces.user);
  # The system calls of `@privileged` and `@mount`, with the capability that
  # each call needs. `userns`: a process can also make the call in a user
  # namespace that it owns, so the call is denied only when the process
  # cannot make a user namespace.
  chrootSyscalls = {
    calls = [ "chroot" ];
    cap = "CAP_SYS_CHROOT";
    userns = true;
  };
  pivotRootSyscalls = {
    calls = [ "pivot_root" ];
    cap = "CAP_SYS_ADMIN";
    userns = true;
  };
  privilegedSyscalls = [
    {
      calls = [ "@clock" ];
      cap = "CAP_SYS_TIME";
    }
    {
      calls = [ "@module" ];
      cap = "CAP_SYS_MODULE";
    }
    {
      calls = [ "@raw-io" ];
      cap = "CAP_SYS_RAWIO";
    }
    {
      calls = [ "@reboot" ];
      cap = "CAP_SYS_BOOT";
    }
    {
      calls = [ "@swap" ];
      cap = "CAP_SYS_ADMIN";
    }
    {
      calls = [
        "_sysctl"
        "nfsservctl"
      ];
      cap = "CAP_SYS_ADMIN";
    }
    {
      calls = [ "acct" ];
      cap = "CAP_SYS_PACCT";
    }
    {
      calls = [ "bpf" ];
      cap = "CAP_BPF";
    }
    chrootSyscalls
    {
      calls = [ "open_by_handle_at" ];
      cap = "CAP_DAC_READ_SEARCH";
    }
    pivotRootSyscalls
    {
      calls = [
        "setdomainname"
        "sethostname"
      ];
      cap = "CAP_SYS_ADMIN";
      userns = true;
    }
    {
      calls = [
        "setgroups"
        "setgroups32"
      ];
      cap = "CAP_SETGID";
      userns = true;
    }
    {
      calls = [ "vhangup" ];
      cap = "CAP_SYS_TTY_CONFIG";
    }
  ];
  mountSyscalls = [
    chrootSyscalls
    pivotRootSyscalls
    {
      calls = [
        "fsconfig"
        "fsmount"
        "fsopen"
        "fspick"
        "mount"
        "mount_setattr"
        "move_mount"
        "open_tree_attr"
        "umount"
        "umount2"
      ];
      cap = "CAP_SYS_ADMIN";
      userns = true;
    }
  ];
  # The calls of `@privileged` that are not in the table: the kernel also
  # allows these calls without the capability in some cases, for example a
  # `chown` to a group of the user, a `setuid` to the current user, or
  # `fanotify_init` since Linux 5.13. These calls are never denied. When the
  # filter denies the whole group, the entries after it allow these calls
  # again; the kernel then makes its usual checks.
  # Not `@setuid`: it also has `setgroups`, which always needs `CAP_SETGID`.
  unprivilegedSyscalls = [
    "@chown"
    "setfsuid"
    "setfsuid32"
    "setresuid"
    "setresuid32"
    "setreuid"
    "setreuid32"
    "setuid"
    "setuid32"
  ]
  # Not in `@system-service`, so an entry for these calls would add them to
  # the allow list of the profile.
  ++ lib.optionals (config.security.profile == null || config.security.profile.otherSystemCalls) [
    "fanotify_init"
    "fanotify_mark"
    "quotactl"
    "quotactl_fd"
  ];
  isDenied = entry: lacks entry.cap && (!(entry.userns or false) || userNamespacesDenied);
  # The whole group when all its calls are denied, so that a call that a
  # later systemd adds to the group is also denied. Else the denied calls.
  denyGroup =
    group: entries:
    if lib.all isDenied entries then
      [ group ]
    else
      lib.concatMap (entry: lib.optionals (isDenied entry) entry.calls) entries;
  denied = lib.unique (
    denyGroup "@privileged" privilegedSyscalls ++ denyGroup "@mount" mountSyscalls
  );
  # `capset` is not in the table: it must stay allowed. A process that is not
  # root loads the filter with `CAP_SYS_ADMIN` when the allow list has
  # `capget`, `capset` and `prctl`, and then drops its capabilities with
  # `capset`. A `~capset:EPERM` entry keeps `capset` in the allow list with
  # an error number, thus this drop fails. A later `capset` entry allows the
  # call again.
  deniedSyscalls =
    map (call: "~${call}:EPERM") denied
    ++ lib.optionals (lib.elem "@privileged" denied) ([ "capset" ] ++ unprivilegedSyscalls);
  capabilitySettings = lib.optionalAttrs (caps != null) {
    # An empty list writes no line, which systemd reads as all capabilities.
    CapabilityBoundingSet = lib.mkDefault (if caps == [ ] then "" else caps);
    AmbientCapabilities = lib.mkDefault (if caps == [ ] then "" else caps);
    ProtectKernelModules = lib.mkIf (lacks "CAP_SYS_MODULE") (lib.mkDefault true);
    ProtectKernelLogs = lib.mkIf (lacks "CAP_SYSLOG") (lib.mkDefault true);
    # Not `ProtectClock`: it adds `DeviceAllow=`, so the process cannot open
    # other devices, for example `/dev/net/tun`. The profile settings set it,
    # because `security.profile.devices` gives the devices.
    # Not `PrivateDevices`: it also hides `/dev`.
    # Normal priority and `mkAfter`: a `SystemCallFilter` from the service
    # does not remove these entries, and an allow list from the service
    # (for example `@system-service`) comes first, so these entries remove
    # calls from it.
    SystemCallFilter = lib.mkIf (deniedSyscalls != [ ]) (lib.mkAfter deniedSyscalls);
    # systemd stops the service when it cannot make the user namespace.
    PrivateUsers = lib.mkIf (caps == [ ] && allowUserNamespaces) (lib.mkDefault true);
  };

  # Settings derived from `security.profile`. See the descriptions of its
  # options.
  profile = config.security.profile;
  profileSettings = lib.optionalAttrs (profile != null) {
    ProtectSystem = lib.mkDefault "strict";
    # `ProtectSystem = "strict"` also makes the home directories and the
    # temporary directories read-only.
    ReadWritePaths = lib.mkDefault (
      profile.writablePaths
      ++ lib.optionals (profile.home == "write") [
        "-/home"
        "-/root"
        "-/run/user"
      ]
      ++ lib.optionals profile.sharedTmp [
        "/tmp"
        "/var/tmp"
      ]
    );
    ProtectHome = lib.mkIf (profile.home != "write") (
      lib.mkDefault (if profile.home == "read" then "read-only" else true)
    );
    PrivateTmp = lib.mkIf (!profile.sharedTmp) (lib.mkDefault true);
    RestrictAddressFamilies = lib.mkDefault (
      if families == [ ] then "none" else lib.concatStringsSep " " families
    );
    PrivateNetwork = lib.mkIf (lib.remove "AF_UNIX" families == [ ]) (lib.mkDefault true);
    PrivateDevices = lib.mkIf (profile.devices == { }) (lib.mkDefault true);
    DevicePolicy = lib.mkIf (profile.devices != { }) (lib.mkDefault "closed");
    DeviceAllow = lib.mkIf (profile.devices != { }) (
      lib.mkDefault (lib.mapAttrsToList (path: access: "${path} ${access}") profile.devices)
    );
    ProtectClock = lib.mkIf (caps != null && lacks "CAP_SYS_TIME") (lib.mkDefault true);
    IPAddressDeny = lib.mkIf (!lib.elem "AF_INET" families && !lib.elem "AF_INET6" families) (
      lib.mkDefault "any"
    );
    MemoryDenyWriteExecute = lib.mkIf (!profile.writableExecutableMemory) (lib.mkDefault true);
    NoNewPrivileges = lib.mkIf (!profile.privilegedPrograms) (lib.mkDefault true);
    RestrictSUIDSGID = lib.mkIf (!profile.setuidFiles) (lib.mkDefault true);
    RestrictNamespaces = lib.mkDefault (
      if namespaceTypes == [ ] then true else lib.concatStringsSep " " namespaceTypes
    );
    ProtectHostname = lib.mkIf (caps != null && lacks "CAP_SYS_ADMIN") (lib.mkDefault true);
    # Normal priority, as the `SystemCallFilter` of the capability settings.
    # `mkBefore`: the entries that remove calls come after it.
    # Realtime scheduling uses `sched_setscheduler` of `@resources`.
    SystemCallFilter = lib.mkMerge [
      (lib.mkIf (!profile.otherSystemCalls) (lib.mkBefore [ "@system-service" ]))
      (lib.mkIf (!profile.resourceControl && !profile.realtimeScheduling) [ "~@resources:EPERM" ])
    ];
    SystemCallArchitectures = lib.mkIf (!profile.otherArchitectures) (lib.mkDefault "native");
    LockPersonality = lib.mkIf (!profile.otherArchitectures) (lib.mkDefault true);
    ProtectProc = lib.mkIf (!profile.otherProcesses) (lib.mkDefault "invisible");
    # `ProcSubset` also hides `/proc/sys`.
    ProcSubset = lib.mkIf (!profile.systemInformation && !profile.kernelTunables) (lib.mkDefault "pid");
    ProtectKernelTunables = lib.mkIf (!profile.kernelTunables) (lib.mkDefault true);
    ProtectControlGroups = lib.mkIf (!profile.controlGroups) (lib.mkDefault true);
    SystemCallErrorNumber = lib.mkIf (!profile.otherSystemCalls) (lib.mkDefault "EPERM");
    RestrictRealtime = lib.mkIf (!profile.realtimeScheduling) (lib.mkDefault true);
    PrivateIPC = lib.mkIf (!profile.sharedIPC) (lib.mkDefault true);
    RemoveIPC = lib.mkIf (!profile.sharedIPC) (lib.mkDefault true);
    UMask = lib.mkIf (!profile.sharedFiles) (lib.mkDefault "0077");
    # systemd ignores these settings for a directory that the service does
    # not set.
    StateDirectoryMode = lib.mkIf (!profile.sharedFiles) (lib.mkDefault "0700");
    CacheDirectoryMode = lib.mkIf (!profile.sharedFiles) (lib.mkDefault "0700");
    LogsDirectoryMode = lib.mkIf (!profile.sharedFiles) (lib.mkDefault "0700");
    RuntimeDirectoryMode = lib.mkIf (!profile.sharedFiles) (lib.mkDefault "0700");
    # `DynamicUser` also sets `ProtectSystem = "strict"`, `ProtectHome =
    # "read-only"`, `PrivateTmp`, `RemoveIPC`, `NoNewPrivileges` and
    # `RestrictSUIDSGID`. Thus it is set only when the profile does not need
    # more access than these settings give.
    # A process that changes its user, or a process with unknown
    # capabilities, can need to start as `root`.
    DynamicUser = lib.mkIf (
      caps != null
      && lacks "CAP_SETUID"
      && lacks "CAP_SETGID"
      && profile.home != "write"
      && !profile.sharedTmp
      && !profile.sharedIPC
      && !profile.privilegedPrograms
      && !profile.setuidFiles
    ) (lib.mkDefault true);
  };
  # The names of the address families that are `true`.
  # `sd_notify` uses a unix socket.
  families = lib.unique (
    lib.attrNames (lib.filterAttrs (_: v: v == true) profile.addressFamilies)
    ++ lib.optional config.notificationProtocol.systemd "AF_UNIX"
  );
  # The names of the namespace types that are `true`.
  namespaceTypes = lib.attrNames (lib.filterAttrs (_: v: v) profile.namespaces);

in
{
  _class = "service";
  imports = [
    (lib.mkAliasOptionModule [ "systemd" "service" ] [ "systemd" "services" "" ])
    (lib.mkAliasOptionModule [ "systemd" "socket" ] [ "systemd" "sockets" "" ])
  ];
  options = {
    systemd.lib = mkOption {
      description = ''
        Library functions for working with systemd services.

        Available functions:

        - `escapeSystemdExecArgs`: Escapes a list of arguments for use in ExecStart.
          Prevents systemd's specifier (%) and variable ($) substitution by escaping
          them to %% and $$ respectively.

          Example: `escapeSystemdExecArgs [ "/bin/echo" "Unit %n" ]`
          produces `"/bin/echo" "Unit %%n"`
      '';
      type = types.lazyAttrsOf types.raw;
      readOnly = true;
    };

    systemd.mainExecStart = mkOption {
      description = ''
        Main command line for systemd's ExecStart with systemd's specifier and
        environment variable substitution enabled.

        This option sets the primary ExecStart entry. Additional ExecStart entries
        can be added via `systemd.service.serviceConfig.ExecStart` with `lib.mkBefore`
        or `lib.mkAfter`.

        This option allows you to use systemd specifiers like `%n` (unit name),
        `%i` (instance), `%t` (runtime directory), and environment variables using
        `''${VAR}` syntax in your command line.

        By default, this is set to the escaped version of {option}`process.argv`
        to prevent systemd substitution. Set this option explicitly to enable
        systemd's substitution features.

        To extend {option}`process.argv` with systemd specifiers, you can append
        to the escaped arguments:

        ```nix
        systemd.mainExecStart =
          config.systemd.lib.escapeSystemdExecArgs config.process.argv + " --systemd-unit %n";
        ```

        This pattern allows you to pass the unit name (or other systemd specifiers)
        as additional arguments while keeping the base command from {option}`process.argv`
        properly escaped.

        See {manpage}`systemd.service(5)` (section "COMMAND LINES") for details on
        variable substitution and {manpage}`systemd.unit(5)` (section "SPECIFIERS")
        for available specifiers like `%n`, `%i`, `%t`.
      '';
      type = types.str;
      default = config.systemd.lib.escapeSystemdExecArgs config.process.argv;
      defaultText = lib.literalExpression "config.systemd.lib.escapeSystemdExecArgs config.process.argv";
    };

    systemd.mainExecReload = mkOption {
      description = ''
        Main command line for systemd's ExecReload with systemd's specifier and
        environment variable substitution enabled.

        This option sets the primary ExecReload entry, and is the way to extend the
        command line derived from {option}`process.reloadCommand`.

        This option allows you to use systemd specifiers like `%n` (unit name),
        `%i` (instance), `%t` (runtime directory), and environment variables using
        `''${VAR}` syntax in your command line.

        By default, it is set to {option}`process.reloadCommand`. Because
        {option}`process.reloadCommand` is already a command line (not an argument
        list), it is used verbatim so that references like `$MAINPID` are preserved.

        When {option}`process.reloadCommand` is unset, this option is `null` and no
        `ExecReload` is emitted; a service may then set
        `systemd.service.serviceConfig.ExecReload` itself.

        To extend {option}`process.reloadCommand` with systemd specifiers, you can append
        to the command line:

        ```nix
        systemd.mainExecReload =
          config.process.reloadCommand + " --systemd-unit %n";
        ```

        This pattern allows you to pass the unit name (or other systemd specifiers)
        as additional arguments.

        See {manpage}`systemd.service(5)` (section "COMMAND LINES") for details on
        variable substitution and {manpage}`systemd.unit(5)` (section "SPECIFIERS")
        for available specifiers like `%n`, `%i`, `%t`.
      '';
      type = types.nullOr types.str;
      default = config.process.reloadCommand;
      defaultText = lib.literalExpression "config.process.reloadCommand";
    };

    systemd.services = mkOption {
      description = ''
        This module configures systemd services, with the notable difference that their unit names will be prefixed with the abstract service name.

        This option's value is not suitable for reading, but you can define a module here that interacts with just the unit configuration in the host system configuration.

        Note that this option contains _deferred_ modules.
        This means that the module has not been combined with the system configuration yet, no values can be read from this option.
        What you can do instead is define a module that reads from the module arguments (such as `config`) that are available when the module is merged into the system configuration.
      '';
      type = types.lazyAttrsOf (
        types.deferredModuleWith {
          staticModules = [
            # TODO: Add modules for the purpose of generating documentation?
          ];
        }
      );
      default = { };
    };
    systemd.sockets = mkOption {
      description = ''
        Declares systemd socket units. Names will be prefixed by the service name / path.

        See {option}`systemd.services`.
      '';
      type = types.lazyAttrsOf types.deferredModule;
      default = { };
    };

    # Also import systemd logic into sub-services
    # extends the portable `services` option
    services = mkOption {
      type = types.attrsOf (
        types.submoduleWith {
          class = "service";
          modules = [
            ./service.nix
          ];
          specialArgs = {
            inherit systemdPackage allowUserNamespaces;
          };
        }
      );
      # Rendered by the portable docs instead.
      visible = false;
    };
  };
  config = {
    systemd.lib = {
      inherit escapeSystemdExecArgs;
    };

    # Note that this is the systemd.services option above, not the system one.
    systemd.services."" = {
      # TODO description;
      wantedBy = lib.mkDefault [ "multi-user.target" ];
      serviceConfig = lib.mkMerge [
        capabilitySettings
        profileSettings
        {
          ExecReload = lib.mkIf (config.systemd.mainExecReload != null) config.systemd.mainExecReload;
          Type = lib.mkDefault (if config.notificationProtocol.systemd then "notify" else "simple");
          Restart = lib.mkDefault "always";
          RestartSec = lib.mkDefault "5";
          ExecStart = [
            config.systemd.mainExecStart
          ];
        }
      ];
    };
  };
}
