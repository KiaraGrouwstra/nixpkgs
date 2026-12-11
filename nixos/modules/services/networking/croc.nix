{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  inherit (lib) types;
  cfg = config.services.croc;
  rootDir = "/run/croc";
in
{
  options.services.croc = {
    enable = lib.mkEnableOption "croc relay";
    ports = lib.mkOption {
      type = with types; listOf port;
      default = [
        9009
        9010
        9011
        9012
        9013
      ];
      description = "Ports of the relay.";
    };
    pass = lib.mkOption {
      type = with types; either path str;
      default = "pass123";
      description = "Password or passwordfile for the relay.";
    };
    openFirewall = lib.mkEnableOption "opening of the peer port(s) in the firewall";
    debug = lib.mkEnableOption "debug logs";
  };

  config = lib.mkIf cfg.enable {
    systemd.services.croc = {
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = lib.mkMerge [
        (utils.systemdUtils.lib.securitySettings {
          inherit (pkgs.croc) security;
          inherit (config.security) allowUserNamespaces;
        })
        {
          ExecStart = "${pkgs.croc}/bin/croc --pass '${cfg.pass}' ${lib.optionalString cfg.debug "--debug"} relay --ports ${
            lib.concatMapStringsSep "," toString cfg.ports
          }";
          MountAPIVFS = true;
          PrivateMounts = true;
          RootDirectory = rootDir;
          # Avoid mounting rootDir in the own rootDir of ExecStart='s mount namespace.
          InaccessiblePaths = [ "-+${rootDir}" ];
          BindReadOnlyPaths = [
            builtins.storeDir
          ]
          ++ lib.optional (types.path.check cfg.pass) cfg.pass;
          # This is for BindReadOnlyPaths=
          # to allow traversal of directories they create in RootDirectory=.
          UMask = "0066";
          # Create rootDir in the host's mount namespace.
          RuntimeDirectory = [ (baseNameOf rootDir) ];
          # The relay does not use these system calls. These entries come after
          # the entries of `securitySettings`, which allow some calls of
          # `@privileged` again.
          SystemCallFilter = lib.mkOrder 1600 [
            "~@aio"
            "~@keyring"
            "~@memlock"
            "~@privileged"
            "~@setuid"
            "~@sync"
            "~@timer"
          ];
        }
      ];
    };

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall cfg.ports;
  };

  meta.maintainers = with lib.maintainers; [
    hax404
    julm
  ];
}
