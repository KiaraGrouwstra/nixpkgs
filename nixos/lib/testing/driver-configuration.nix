{
  config,
  lib,
  hostPkgs,
  ...
}:
let
  inherit (lib) types;

  nodeConfigurationAttrs =
    extraOptions:
    lib.mkOption {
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
          }
          // extraOptions;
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
          vms = nodeConfigurationAttrs { };
          containers = nodeConfigurationAttrs {
            vnc = lib.mkOption {
              internal = true;
              default = null;
              type = types.nullOr (
                types.submodule {
                  options = {
                    x11vnc = lib.mkOption {
                      internal = true;
                      type = types.path;
                    };
                    tigervnc = lib.mkOption {
                      internal = true;
                      type = types.path;
                    };
                  };
                }
              );
            };
          };
          rewind = nodeConfigurationAttrs { } // {
            default = { };
          };
          # The machines in the other VMs of Rewind VM. The driver sends
          # their commands to a root shell on a TCP port.
          rewind_peers = lib.mkOption {
            internal = true;
            default = { };
            type = types.attrsOf (
              types.submodule {
                options = {
                  name = lib.mkOption {
                    internal = true;
                    type = types.str;
                  };
                  address = lib.mkOption {
                    internal = true;
                    type = types.str;
                  };
                  port = lib.mkOption {
                    internal = true;
                    type = types.port;
                  };
                  register_command = lib.mkOption {
                    internal = true;
                    default = null;
                    type = types.nullOr types.str;
                  };
                };
              }
            );
          };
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
      }) config.qemuNodes;
      containers = lib.mapAttrs (name: value: {
        inherit name;
        start_script = lib.getExe value.system.build.nspawn;
      }) config.containers;
      vlans = lib.unique (
        lib.concatMap (
          m: (m.virtualisation.vlans ++ (lib.mapAttrsToList (_: v: v.vlan) m.virtualisation.interfaces))
        ) (lib.attrValues config.qemuNodes ++ lib.attrValues config.containers)
      );
      global_timeout = config.globalTimeout;
      test_script = hostPkgs.writeText "test-script" config.testScriptString;
      enable_ssh_backdoor = config.sshBackdoor.enable;
    };
    driverConfigurationFile = hostPkgs.writers.writeJSON "driverConfiguration.json" config.driverConfiguration;
  };
}
