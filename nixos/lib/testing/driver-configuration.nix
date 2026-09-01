{
  config,
  lib,
  hostPkgs,
  ...
}:
let
  inherit (lib) types;

  nodeConfigurationAttrs = lib.mkOption {
    internal = true;
    type = types.attrsOf (
      types.submodule {
        options = {
          name = lib.mkOption {
            internal = true;
            type = types.str;
          };
          start_script = lib.mkOption {
            internal = true;
            type = types.path;
          };
        };
      }
    );
  };
  multikernelInstanceConfigurationAttrs = lib.mkOption {
    internal = true;
    type = types.attrsOf (
      types.submodule {
        options = {
          name = lib.mkOption {
            internal = true;
            type = types.str;
          };
          host = lib.mkOption {
            internal = true;
            type = types.str;
          };
          instance_id = lib.mkOption {
            internal = true;
            type = types.ints.unsigned;
          };
          cpus = lib.mkOption {
            internal = true;
            type = types.nullOr types.str;
          };
          cpu_count = lib.mkOption {
            internal = true;
            type = types.nullOr types.ints.positive;
          };
          memory = lib.mkOption {
            internal = true;
            type = types.str;
          };
          kernel = lib.mkOption {
            internal = true;
            type = types.path;
          };
          initrd = lib.mkOption {
            internal = true;
            type = types.nullOr types.path;
          };
          cmdline = lib.mkOption {
            internal = true;
            type = types.str;
          };
        };
      }
    );
  };
in
{
  options = {
    driverConfiguration = lib.mkOption {
      description = "Configuration attribute set for test driver invocation";
      internal = true;
      type = types.submodule {
        options = {
          vms = nodeConfigurationAttrs;
          containers = nodeConfigurationAttrs;
          multikernel_instances = multikernelInstanceConfigurationAttrs;
          vlans = lib.mkOption {
            internal = true;
            type = types.listOf types.ints.unsigned;
          };
          global_timeout = lib.mkOption {
            internal = true;
            type = types.ints.unsigned;
          };
          enable_ssh_backdoor = lib.mkOption {
            internal = true;
            type = types.bool;
          };
          test_script = lib.mkOption {
            internal = true;
            type = types.path;
          };
        };
      };
    };
    driverConfigurationFile = lib.mkOption {
      internal = true;
      type = types.path;
    };
  };

  config = {
    driverConfiguration = {
      vms = lib.mapAttrs (name: value: {
        inherit name;
        start_script = lib.getExe value.system.build.vm;
      }) config.nodes;
      containers = lib.mapAttrs (name: value: {
        inherit name;
        start_script = lib.getExe value.system.build.nspawn;
      }) config.containers;
      multikernel_instances = lib.mapAttrs (name: value: {
        inherit name;
        inherit (value)
          host
          cpus
          memory
          kernel
          initrd
          cmdline
          ;
        instance_id = value.id;
        cpu_count = value.cpuCount;
      }) config.multikernelInstances;
      vlans = lib.unique (
        lib.concatMap (
          m: (m.virtualisation.vlans ++ (lib.mapAttrsToList (_: v: v.vlan) m.virtualisation.interfaces))
        ) (lib.attrValues config.nodes ++ lib.attrValues config.containers)
      );
      global_timeout = config.globalTimeout;
      test_script = hostPkgs.writeText "test-script" config.testScriptString;
      enable_ssh_backdoor = config.sshBackdoor.enable;
    };
    driverConfigurationFile = hostPkgs.writers.writeJSON "driverConfiguration.json" config.driverConfiguration;
  };
}
