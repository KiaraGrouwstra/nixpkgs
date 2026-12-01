# See https://nixos.org/manual/nixpkgs/unstable/#tester-shhProfile
# or doc/build-helpers/testers.chapter.md
{
  lib,
  callPackage,
  shh,
  bash,
}:
{
  test,
  units,
  mode ? "standard",
}:
let
  dataDir = "/run/shh-profile";

  # The settings that `security.profile` sets, with values that do not
  # restrict the process. `security.capabilities` stays.
  relaxed = {
    ProtectSystem = false;
    ProtectHome = false;
    PrivateTmp = false;
    RestrictAddressFamilies = [ ];
    PrivateNetwork = false;
    PrivateDevices = false;
    DevicePolicy = "auto";
    DeviceAllow = [ ];
    IPAddressDeny = [ ];
    MemoryDenyWriteExecute = false;
    SystemCallFilter = [ ];
    SystemCallErrorNumber = [ ];
    SystemCallArchitectures = [ ];
    LockPersonality = false;
    ProtectProc = "default";
    ProcSubset = "all";
    ProtectKernelTunables = false;
    ProtectControlGroups = false;
    RestrictRealtime = false;
    UMask = "0022";
  };

  # The settings of `serviceConfig` that the translation reads.
  keys = [
    "CapabilityBoundingSet"
    "DeviceAllow"
    "DevicePolicy"
    "DynamicUser"
    "LockPersonality"
    "MemoryDenyWriteExecute"
    "PrivateDevices"
    "PrivateTmp"
    "ProcSubset"
    "ProtectControlGroups"
    "ProtectHome"
    "ProtectKernelTunables"
    "ProtectProc"
    "RestrictAddressFamilies"
    "RestrictRealtime"
    "SystemCallArchitectures"
    "SystemCallFilter"
  ];

  originalConfig = node: unit: test.config.nodes.${node}.systemd.services.${unit}.serviceConfig;

  wrap =
    unit: index: command:
    let
      script = "exec ${lib.getExe shh} run -m ${mode} -p ${dataDir}/${unit}/\"$INVOCATION_ID\"-${toString index} -- \"$@\"";
    in
    "${lib.getExe bash} -c ${lib.escapeShellArg script} shh ${command}";

  unitModule =
    node: unit:
    let
      original = originalConfig node unit;
      type = original.Type or "simple";
    in
    {
      serviceConfig = lib.mapAttrs (_: lib.mkForce) (
        relaxed
        // {
          ExecStart = lib.imap0 (wrap unit) (lib.toList original.ExecStart);
          # `DynamicUser` implies `ProtectSystem = "strict"`.
          ReadWritePaths = lib.toList (original.ReadWritePaths or [ ]) ++ [ "${dataDir}/${unit}" ];
          # The main process is the process of shh.
          NotifyAccess = if type == "notify" then "all" else original.NotifyAccess or [ ];
          # shh does not fork into the background.
          Type = if type == "forking" then "simple" else type;
          # shh writes its data when its child processes stop.
          KillMode = "control-group";
        }
      );
    };

  profiled = test.extend {
    modules = [
      {
        nodes = lib.mapAttrs (node: nodeUnits: {
          environment.systemPackages = [ shh ];
          systemd.tmpfiles.rules = map (unit: "d ${dataDir}/${unit} 1777 root root -") nodeUnits;
          systemd.services = lib.genAttrs nodeUnits (unitModule node);
        }) units;
        testScript = lib.mkAfter (
          lib.concatStrings (
            lib.mapAttrsToList (
              node:
              lib.concatMapStrings (unit: ''
                ${node}.systemctl("stop ${unit}.service")
                ${node}.succeed("mkdir -p /tmp/shh-profile && shh merge-profile-data -m ${mode} ${dataDir}/${unit}/* > /tmp/shh-profile/${unit}")
                ${node}.copy_from_machine("/tmp/shh-profile/${unit}", "shh/${node}")
              '')
            ) units
          )
        );
      }
    ];
  };
in
callPackage ./report.nix { } {
  name = "shh-profile-${test.config.name}";
  inherit mode;
  profileData = "${profiled}/shh";
  originals = lib.mapAttrs (
    node:
    lib.flip lib.genAttrs (
      unit:
      let
        config = originalConfig node unit;
      in
      lib.filterAttrs (_: v: v != null) (lib.getAttrs (lib.filter (k: config ? ${k}) keys) config)
    )
  ) units;
  passthru = { inherit profiled; };
}
