# The systemd settings that `security.capabilities` and `security.profile`
# give. The options are declared in `lib/services/security.nix`; their
# descriptions give the settings.
#
# NixOS modules use this function through
# `utils.systemdUtils.lib.securitySettings`; the systemd backend of modular
# services imports this file.
{ lib }:

/**
  The `serviceConfig` settings of a systemd service that
  `security.capabilities` and `security.profile` give.

  The settings have a priority that a definition in `serviceConfig`
  overrides. The entries of `SystemCallFilter` have the normal priority, and
  are merged with the entries of the service.
  The result is a `lib.mkMerge` value. Use `lib.mkMerge`, not `//`, to add
  other settings.

  # Type

  ```
  securitySettings :: {
    security :: { capabilities :: null | AttrSet; profile :: null | AttrSet; },
    allowUserNamespaces :: Bool,
    notify :: Bool,
  } -> Module value
  ```

  # Inputs

  `security`
  : An attribute set with the options `capabilities` and `profile` of
    `lib/services/security.nix`. The options that it does not set get their
    defaults.

  `allowUserNamespaces`
  : Whether the system allows user namespaces, as
    `config.security.allowUserNamespaces`. Default `true`.

  `notify`
  : Whether the service uses `sd_notify`, thus needs `AF_UNIX`.
    Default `false`.

  # Example

  ```nix
  systemd.services.foo.serviceConfig = lib.mkMerge [
    (utils.systemdUtils.lib.securitySettings {
      security = cfg.package.security;
      inherit (config.security) allowUserNamespaces;
    })
    { ExecStart = "..."; }
  ];
  ```
*/
{
  security ? { },
  allowUserNamespaces ? true,
  notify ? false,
}:
let
  # Fill in the defaults of the options that `security` does not set.
  config =
    (lib.evalModules {
      modules = [
        ../../lib/services/security.nix
        { inherit security; }
      ];
    }).config;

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
    ++ lib.optional notify "AF_UNIX"
  );
  # The names of the namespace types that are `true`.
  namespaceTypes = lib.attrNames (lib.filterAttrs (_: v: v) profile.namespaces);
in
lib.mkMerge [
  capabilitySettings
  profileSettings
]
