{
  lib,
  callPackage,
  runCommand,
  writeTextDir,
}:
let
  report = callPackage ../shh-profile/report.nix { };

  wrap = callPackage ../shh-profile/wrap.nix { } {
    mode = "standard";
    dataDir = "/run/shh-profile";
  };

  # The output of `shh merge-profile-data -m standard` for `nixosTests.snid`.
  profileData = writeTextDir "machine/snid" ''
    -------- Start of suggested service options for 5632ff5df919408880339173dcecf163 --------
    ProtectSystem=strict
    ProtectHome=true
    PrivateTmp=disconnected
    PrivateDevices=true
    ProtectKernelTunables=true
    ProtectControlGroups=true
    LockPersonality=true
    RestrictRealtime=true
    MemoryDenyWriteExecute=true
    RestrictAddressFamilies=AF_INET AF_INET6
    CapabilityBoundingSet=~CAP_BLOCK_SUSPEND CAP_BPF CAP_CHOWN CAP_IPC_LOCK CAP_KILL CAP_MKNOD CAP_NET_RAW CAP_PERFMON CAP_SYS_BOOT CAP_SYS_CHROOT CAP_SYS_MODULE CAP_SYS_NICE CAP_SYS_PACCT CAP_SYS_PTRACE CAP_SYS_TIME CAP_SYS_TTY_CONFIG CAP_SYSLOG CAP_WAKE_ALARM
    SystemCallFilter=~@aio:EPERM @chown:EPERM @clock:EPERM @cpu-emulation:EPERM @debug:EPERM @ipc:EPERM @keyring:EPERM @memlock:EPERM @module:EPERM @mount:EPERM @obsolete:EPERM @pkey:EPERM @privileged:EPERM @raw-io:EPERM @reboot:EPERM @resources:EPERM @sandbox:EPERM @setuid:EPERM @swap:EPERM
    -------- End of suggested service options for 5632ff5df919408880339173dcecf163 --------
  '';

  # More access than the run used: `CAP_KILL`, `AF_UNIX`, a shared `/tmp`.
  # shh does not deny `CAP_SYS_ADMIN`, thus the suggestion keeps it.
  originals.machine.snid = {
    CapabilityBoundingSet = [
      "CAP_KILL"
      "CAP_NET_BIND_SERVICE"
      "CAP_SYS_ADMIN"
    ];
    DynamicUser = false;
    ProtectHome = true;
    PrivateTmp = false;
    PrivateDevices = true;
    RestrictAddressFamilies = "AF_INET AF_INET6 AF_UNIX";
    ProtectProc = "invisible";
    ProcSubset = "pid";
  };

  check =
    mode: expected:
    let
      result = report {
        name = "shh-profile-test-${mode}";
        inherit mode profileData originals;
      };
    in
    runCommand "shh-profile-${mode}" { } ''
      diff -u ${builtins.toFile "profile.nix" expected.profile} ${result}/machine/snid/profile.nix
      diff -u ${builtins.toFile "unused.txt" expected.unused} ${result}/machine/snid/unused.txt
      touch $out
    '';
in
lib.recurseIntoAttrs {
  # The prefixes `-`, `:` and `!` stay in front of the wrapper.
  # systemd runs commands with `+` without the sandbox: they stay as they are.
  wrap =
    let
      inherit (wrap) script;
      actual = wrap.wrapCommands "foo" {
        ExecStartPre = [
          "-/bin/pre a"
          "+/bin/privileged"
        ];
        ExecStart = [
          ""
          ":!/bin/foo $x"
        ];
        ExecReload = "/bin/reload";
        ExecStop = null;
        Type = "simple";
      };
      expected = {
        ExecStartPre = [
          "-${script} foo/ExecStartPre-0 /bin/pre a"
          "+/bin/privileged"
        ];
        ExecStart = [
          ""
          ":!${script} foo/ExecStart-1 /bin/foo $x"
        ];
        ExecReload = [ "${script} foo/ExecReload-0 /bin/reload" ];
      };
      rejected = builtins.tryEval (
        builtins.deepSeq (wrap.wrapCommands "foo" { ExecStart = "@/bin/foo bar"; }) null
      );
      # String equality ignores the context. The wrapped command must keep the
      # store paths of the command, else they are not in the closure of the unit.
      kept = builtins.head (wrap.wrapCommands "foo" { ExecStart = "-${profileData}/bin/foo"; }).ExecStart;
    in
    assert actual == expected;
    assert !rejected.success;
    assert builtins.getContext kept ? ${builtins.unsafeDiscardStringContext profileData.drvPath};
    runCommand "shh-profile-wrap" { } "touch $out";
  standard = check "standard" {
    profile = ''
      {
        security.capabilities = { CAP_NET_BIND_SERVICE = true; CAP_SYS_ADMIN = true; };
        security.profile = {
          addressFamilies = { AF_INET = true; AF_INET6 = true; };
        };
        # Not measured: writablePaths, privilegedPrograms, setuidFiles, namespaces, sharedIPC, sharedFiles, otherProcesses, systemInformation.
      }
    '';
    unused = ''
      addressFamilies: allowed [ AF_INET AF_INET6 AF_UNIX ], used [ AF_INET AF_INET6 ]
      writableExecutableMemory: allowed true, used false
      otherSystemCalls: allowed true, used false
      otherArchitectures: allowed true, used false
      kernelTunables: allowed true, used false
      controlGroups: allowed true, used false
      resourceControl: allowed true, used false
      realtimeScheduling: allowed true, used false
      sharedTmp: allowed true, used false
      capabilities: allowed but not used [ CAP_KILL ]
    '';
  };
  # The generic mode of shh gives no `SystemCallFilter`, thus no `otherSystemCalls` and no `resourceControl`.
  generic = check "generic" {
    profile = ''
      {
        security.capabilities = { CAP_NET_BIND_SERVICE = true; CAP_SYS_ADMIN = true; };
        security.profile = {
          addressFamilies = { AF_INET = true; AF_INET6 = true; };
        };
        # Not measured: writablePaths, privilegedPrograms, setuidFiles, namespaces, sharedIPC, sharedFiles, otherProcesses, systemInformation, otherSystemCalls, resourceControl.
      }
    '';
    unused = ''
      addressFamilies: allowed [ AF_INET AF_INET6 AF_UNIX ], used [ AF_INET AF_INET6 ]
      writableExecutableMemory: allowed true, used false
      otherArchitectures: allowed true, used false
      kernelTunables: allowed true, used false
      controlGroups: allowed true, used false
      realtimeScheduling: allowed true, used false
      sharedTmp: allowed true, used false
      capabilities: allowed but not used [ CAP_KILL ]
    '';
  };
}
