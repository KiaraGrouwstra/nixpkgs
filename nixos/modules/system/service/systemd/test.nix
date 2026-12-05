# Run:
#   nix-build -A nixosTests.modularService

{
  evalSystem,
  runCommand,
  hello,
  ...
}:

let
  machine = evalSystem (
    { lib, ... }:
    let
      hello' = lib.getExe hello;
    in
    {

      # Test input

      system.services.foo = {
        process = {
          argv = [
            hello'
            "--greeting"
            "hoi"
          ];
        };
      };
      system.services.bar = {
        process = {
          argv = [
            hello'
            "--greeting"
            "hoi"
          ];
        };
        systemd.service = {
          serviceConfig.X-Bar = "lol crossbar whatever";
        };
        services.db = {
          process = {
            argv = [
              hello'
              "--greeting"
              "Hi, I'm a database, would you believe it"
            ];
          };
          systemd.service = {
            serviceConfig.RestartSec = "42";
          };
        };
      };

      # Test that systemd.mainExecStart overrides process.argv
      # and allows systemd's specifier and variable substitution
      system.services.argv-with-subst = {
        process = {
          argv = [
            hello'
            "--greeting"
            "This should be ignored"
          ];
        };
        systemd.mainExecStart = ''/bin/sh -c "echo %n and ''${HOME}"'';
      };

      # Test that process.argv escapes % and $ by default
      system.services.argv-escaped = {
        process = {
          argv = [
            "/bin/sh"
            "-c"
            "echo %n and \${HOME}"
          ];
        };
      };

      # Test extending process.argv with systemd specifiers
      system.services.argv-extended =
        { config, ... }:
        {
          process = {
            argv = [
              hello'
              "--greeting"
              "Fun $1 fact, remainder is often expressed as m%n"
            ];
          };
          systemd.mainExecStart =
            config.systemd.lib.escapeSystemdExecArgs config.process.argv + " --systemd-unit %n";
        };

      # Test the settings derived from `security.capabilities`
      system.services.caps-none = {
        process.argv = [ hello' ];
        security.capabilities = { };
      };
      system.services.caps-some = {
        process.argv = [ hello' ];
        security.capabilities.CAP_NET_BIND_SERVICE = true;
        # A capability that is `false` is not in the derived settings
        security.capabilities.CAP_NET_RAW = false;
        # A sub-service gets its own settings
        services.all = {
          process.argv = [ hello' ];
          security.capabilities = {
            CAP_SYS_ADMIN = true;
            CAP_SYS_BOOT = true;
            CAP_SYS_RAWIO = true;
            CAP_SYS_MODULE = true;
            CAP_SYSLOG = true;
          };
        };
      };
      # Definitions of the service override the derived settings
      system.services.caps-override = {
        process.argv = [ hello' ];
        security.capabilities = { };
        systemd.service.serviceConfig = {
          CapabilityBoundingSet = [ "CAP_CHOWN" ];
          PrivateUsers = false;
          SystemCallFilter = "@system-service";
        };
      };

      # Test the settings derived from `security.profile`
      system.services.profile-none = {
        process.argv = [ hello' ];
        security.profile = { };
      };
      system.services.profile-some = {
        process.argv = [ hello' ];
        security.profile = {
          writablePaths = [ "/var/cache/example" ];
          home = "read";
          addressFamilies.AF_NETLINK = true;
          kernelTunables = true;
          resourceControl = true;
          devices = {
            "/dev/net/tun" = "rw";
            "/dev/kmsg" = "r";
          };
        };
        security.capabilities = { };
        services.open = {
          process.argv = [ hello' ];
          security.profile = {
            home = "write";
            sharedTmp = true;
            otherProcesses = true;
            systemInformation = true;
            kernelTunables = true;
            controlGroups = true;
            otherSystemCalls = true;
            realtimeScheduling = true;
            sharedIPC = true;
            sharedFiles = true;
            otherArchitectures = true;
            namespaces = {
              net = true;
              user = true;
              pid = false;
            };
            privilegedPrograms = true;
            setuidFiles = true;
            writableExecutableMemory = true;
            addressFamilies = {
              AF_INET6 = true;
              AF_PACKET = false;
            };
          };
          security.capabilities.CAP_SYS_TIME = true;
          security.capabilities.CAP_SYS_ADMIN = true;
          notificationProtocol.systemd = true;
          systemd.service.serviceConfig.ProtectSystem = "full";
        };
      };
      # A process that changes its user does not get a dynamic user
      system.services.profile-setuid = {
        process.argv = [ hello' ];
        security.profile = { };
        security.capabilities.CAP_SETUID = true;
      };

      # irrelevant stuff
      system.stateVersion = "25.05";
      fileSystems."/" = {
        device = "/test/dummy";
        fsType = "auto";
      };
      boot.loader.grub.enable = false;
    }
  );

  inherit (machine.config.system.build) toplevel;

  # `PrivateUsers` needs user namespaces
  noUserNamespaces = machine.extendModules {
    modules = [
      {
        security.allowUserNamespaces = false;
        nix.settings.sandbox = false;
      }
    ];
  };
in
assert !(noUserNamespaces.config.systemd.services.caps-none.serviceConfig ? PrivateUsers);
assert noUserNamespaces.config.systemd.services.caps-none.serviceConfig.ProtectKernelLogs;
# Without user namespaces, all calls of the groups are denied, but `capset` and
# the calls that the kernel also allows without the capability
assert
  noUserNamespaces.config.systemd.services.caps-none.serviceConfig.SystemCallFilter == [
    "~@privileged:EPERM"
    "~@mount:EPERM"
    "capset"
    "@chown"
    "setfsuid"
    "setfsuid32"
    "setresuid"
    "setresuid32"
    "setreuid"
    "setreuid32"
    "setuid"
    "setuid32"
    "fanotify_init"
    "fanotify_mark"
    "quotactl"
    "quotactl_fd"
  ];
runCommand "test-modular-service-systemd-units"
  {
    passthru = {
      inherit
        machine
        noUserNamespaces
        toplevel
        ;
    };
  }
  ''
    echo ${toplevel}/etc/systemd/system/foo.service:
    cat -n ${toplevel}/etc/systemd/system/foo.service
    # `! grep` does not stop the script on a match, because `set -e` ignores it
    absent() {
      if grep -q "^$1=" "$2"; then echo "unexpected $1 in $2"; exit 1; fi
    }
    (
      set -x
      grep -F 'ExecStart="${hello}/bin/hello" "--greeting" "hoi"' ${toplevel}/etc/systemd/system/foo.service >/dev/null

      grep -F 'ExecStart="${hello}/bin/hello" "--greeting" "hoi"' ${toplevel}/etc/systemd/system/bar.service >/dev/null
      grep -F 'X-Bar=lol crossbar whatever' ${toplevel}/etc/systemd/system/bar.service >/dev/null

      grep    'ExecStart="${hello}/bin/hello" "--greeting" ".*database.*"' ${toplevel}/etc/systemd/system/bar-db.service >/dev/null
      grep -F 'RestartSec=42' ${toplevel}/etc/systemd/system/bar-db.service >/dev/null

      # Test that systemd.mainExecStart overrides process.argv
      # Note: %n and $HOME are NOT escaped, allowing systemd to substitute them
      grep -F 'ExecStart=/bin/sh -c "echo %n and ''${HOME}"' ${toplevel}/etc/systemd/system/argv-with-subst.service >/dev/null

      # Test that process.argv escapes % as %% and $ as $$
      # This prevents systemd from performing specifier/variable substitution
      grep -F 'ExecStart="/bin/sh" "-c" "echo %%n and $${HOME}"' ${toplevel}/etc/systemd/system/argv-escaped.service >/dev/null

      # Test extending process.argv with systemd specifiers
      # The base command should be escaped ($1 -> $$1, m%n -> m%%n), but the appended --systemd-unit %n should not be
      grep -F 'ExecStart="${hello}/bin/hello" "--greeting" "Fun $$1 fact, remainder is often expressed as m%%n" --systemd-unit %n' ${toplevel}/etc/systemd/system/argv-extended.service >/dev/null

      # Unknown capabilities: no derived settings
      for key in CapabilityBoundingSet AmbientCapabilities ProtectKernelModules ProtectKernelLogs SystemCallFilter PrivateUsers; do
        absent "$key" ${toplevel}/etc/systemd/system/foo.service
      done
      # Unknown profile: no derived settings
      for key in ProtectSystem ReadWritePaths ProtectHome PrivateTmp RestrictAddressFamilies PrivateNetwork IPAddressDeny PrivateDevices DevicePolicy DeviceAllow ProtectClock ProtectProc ProcSubset ProtectKernelTunables ProtectControlGroups SystemCallErrorNumber RestrictRealtime PrivateIPC RemoveIPC SystemCallArchitectures LockPersonality RestrictNamespaces ProtectHostname NoNewPrivileges RestrictSUIDSGID MemoryDenyWriteExecute UMask StateDirectoryMode CacheDirectoryMode LogsDirectoryMode RuntimeDirectoryMode DynamicUser; do
        absent "$key" ${toplevel}/etc/systemd/system/foo.service
      done

      # No capabilities
      unit=${toplevel}/etc/systemd/system/caps-none.service
      grep -qx 'CapabilityBoundingSet=' $unit
      grep -qx 'AmbientCapabilities=' $unit
      grep -qx 'ProtectKernelModules=true' $unit
      grep -qx 'ProtectKernelLogs=true' $unit
      grep -qx 'PrivateUsers=true' $unit
      absent ProtectClock $unit
      # User namespaces are allowed, so only the calls that a user namespace
      # does not allow are denied
      [[ "$(grep '^SystemCallFilter=' $unit)" == "$(printf 'SystemCallFilter=~%s:EPERM\n' \
        @clock @module @raw-io @reboot @swap _sysctl nfsservctl \
        acct bpf open_by_handle_at vhangup)" ]]

      # Some capabilities
      unit=${toplevel}/etc/systemd/system/caps-some.service
      grep -qx 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE' $unit
      grep -qx 'AmbientCapabilities=CAP_NET_BIND_SERVICE' $unit
      if grep -q CAP_NET_RAW $unit; then echo "unexpected CAP_NET_RAW in $unit"; exit 1; fi
      grep -qx 'ProtectKernelModules=true' $unit
      grep -qx 'ProtectKernelLogs=true' $unit
      [[ $(grep -c '^SystemCallFilter=' $unit) == 11 ]]
      absent PrivateUsers $unit

      # The capabilities that the derived settings remove
      unit=${toplevel}/etc/systemd/system/caps-some-all.service
      grep -qx 'CapabilityBoundingSet=CAP_SYS_ADMIN' $unit
      for key in ProtectKernelModules ProtectKernelLogs PrivateUsers; do
        absent "$key" $unit
      done
      [[ "$(grep '^SystemCallFilter=' $unit)" == "$(printf 'SystemCallFilter=~%s:EPERM\n' \
        @clock acct bpf open_by_handle_at vhangup)" ]]

      # Overrides; the allow list comes before the denied groups
      unit=${toplevel}/etc/systemd/system/caps-override.service
      grep -qx 'CapabilityBoundingSet=CAP_CHOWN' $unit
      grep -qx 'AmbientCapabilities=' $unit
      grep -qx 'PrivateUsers=false' $unit
      [[ "$(grep '^SystemCallFilter=' $unit | head -1)" == 'SystemCallFilter=@system-service' ]]
      [[ $(grep -c '^SystemCallFilter=' $unit) == 12 ]]

      # Empty profile
      unit=${toplevel}/etc/systemd/system/profile-none.service
      grep -qx 'ProtectProc=invisible' $unit
      grep -qx 'ProcSubset=pid' $unit
      grep -qx 'ProtectKernelTunables=true' $unit
      grep -qx 'ProtectControlGroups=true' $unit
      [[ "$(grep '^SystemCallFilter=' $unit)" == "$(printf '%s\n' \
        'SystemCallFilter=@system-service' \
        'SystemCallFilter=~@resources:EPERM')" ]]
      grep -qx 'SystemCallErrorNumber=EPERM' $unit
      grep -qx 'RestrictRealtime=true' $unit
      grep -qx 'PrivateIPC=true' $unit
      grep -qx 'RemoveIPC=true' $unit
      grep -qx 'UMask=0077' $unit
      for key in StateDirectoryMode CacheDirectoryMode LogsDirectoryMode RuntimeDirectoryMode; do
        grep -qx "$key=0700" $unit
      done
      # Unknown capabilities: no `DynamicUser`
      absent DynamicUser $unit
      grep -qx 'SystemCallArchitectures=native' $unit
      grep -qx 'LockPersonality=true' $unit
      grep -qx 'RestrictNamespaces=true' $unit
      absent ProtectHostname $unit
      grep -qx 'NoNewPrivileges=true' $unit
      grep -qx 'RestrictSUIDSGID=true' $unit
      grep -qx 'MemoryDenyWriteExecute=true' $unit
      grep -qx 'ProtectSystem=strict' $unit
      grep -qx 'ProtectHome=true' $unit
      grep -qx 'PrivateTmp=true' $unit
      absent ReadWritePaths $unit
      grep -qx 'RestrictAddressFamilies=none' $unit
      grep -qx 'PrivateNetwork=true' $unit
      grep -qx 'IPAddressDeny=any' $unit
      grep -qx 'PrivateDevices=true' $unit
      absent DeviceAllow $unit
      # Unknown capabilities: no `ProtectClock`
      absent ProtectClock $unit
      # The profile does not derive capability settings
      absent CapabilityBoundingSet $unit

      # Some access
      unit=${toplevel}/etc/systemd/system/profile-some.service
      # `ProcSubset` would hide `/proc/sys`
      grep -qx 'ProtectProc=invisible' $unit
      absent ProcSubset $unit
      absent ProtectKernelTunables $unit
      grep -qx 'ProtectControlGroups=true' $unit
      [[ "$(grep '^SystemCallFilter=' $unit)" == "$(printf '%s\n' \
        'SystemCallFilter=@system-service' \
        'SystemCallFilter=~@privileged:EPERM' \
        'SystemCallFilter=~@mount:EPERM' \
        'SystemCallFilter=capset' \
        'SystemCallFilter=@chown' \
        'SystemCallFilter=setfsuid' \
        'SystemCallFilter=setfsuid32' \
        'SystemCallFilter=setresuid' \
        'SystemCallFilter=setresuid32' \
        'SystemCallFilter=setreuid' \
        'SystemCallFilter=setreuid32' \
        'SystemCallFilter=setuid' \
        'SystemCallFilter=setuid32')" ]]
      grep -qx 'RestrictNamespaces=true' $unit
      grep -qx 'ProtectHostname=true' $unit
      grep -qx 'ProtectSystem=strict' $unit
      grep -qx 'ReadWritePaths=/var/cache/example' $unit
      grep -qx 'ProtectHome=read-only' $unit
      grep -qx 'PrivateTmp=true' $unit
      grep -qx 'RestrictAddressFamilies=AF_NETLINK' $unit
      absent PrivateNetwork $unit
      grep -qx 'IPAddressDeny=any' $unit
      absent PrivateDevices $unit
      grep -qx 'DevicePolicy=closed' $unit
      [[ "$(grep '^DeviceAllow=' $unit)" == "$(printf '%s\n' 'DeviceAllow=/dev/kmsg r' 'DeviceAllow=/dev/net/tun rw')" ]]
      grep -qx 'ProtectClock=true' $unit
      grep -qx 'DynamicUser=true' $unit

      # Write access to the home and shared temporary directories; overrides
      unit=${toplevel}/etc/systemd/system/profile-some-open.service
      for key in ProtectProc ProcSubset ProtectKernelTunables ProtectControlGroups SystemCallErrorNumber RestrictRealtime PrivateIPC RemoveIPC UMask StateDirectoryMode DynamicUser; do
        absent "$key" $unit
      done
      # `CAP_SYS_TIME` and `CAP_SYS_ADMIN`; user namespaces are allowed
      [[ "$(grep '^SystemCallFilter=' $unit)" == "$(printf 'SystemCallFilter=~%s:EPERM\n' \
        @module @raw-io @reboot acct bpf open_by_handle_at vhangup)" ]]
      absent SystemCallArchitectures $unit
      absent LockPersonality $unit
      grep -qx 'RestrictNamespaces=net user' $unit
      absent ProtectHostname $unit
      absent NoNewPrivileges $unit
      absent RestrictSUIDSGID $unit
      absent MemoryDenyWriteExecute $unit
      grep -qx 'ProtectSystem=full' $unit
      [[ "$(grep '^ReadWritePaths=' $unit)" == "$(printf 'ReadWritePaths=%s\n' -/home -/root -/run/user /tmp /var/tmp)" ]]
      absent ProtectHome $unit
      absent PrivateTmp $unit
      grep -qx 'RestrictAddressFamilies=AF_INET6 AF_UNIX' $unit
      absent PrivateNetwork $unit
      absent IPAddressDeny $unit
      absent ProtectClock $unit

      # `CAP_SETUID`: no `DynamicUser`
      absent DynamicUser ${toplevel}/etc/systemd/system/profile-setuid.service

      [[ ! -e ${toplevel}/etc/systemd/system/foo.socket ]]
      [[ ! -e ${toplevel}/etc/systemd/system/bar.socket ]]
      [[ ! -e ${toplevel}/etc/systemd/system/bar-db.socket ]]
    )
    echo 🐬👍
    touch $out
  ''
