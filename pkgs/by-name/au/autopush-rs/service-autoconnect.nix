#v Non-module dependencies (`importApply`)
{ pkgs }:

# Service module
{
  lib,
  options,
  config,
  ...
}:
let
  cfg = config.autoconnect;
  tomlFmt = pkgs.formats.toml { };
in
{
  _class = "service";
  options = {
    autoconnect = {
      package = lib.mkPackageOption pkgs "autopush-rs" { };
      settings = lib.mkOption {
        type = lib.types.submodule {
          freeformType = tomlFmt.type;
          options = {
            db_dsn = lib.mkOption {
              description = "Endpoint of the database server.";
              type = lib.types.str;
              default = "";
              example = lib.literalExpression "redis+socket://\${config.services.redis.servers.autopush-rs.port}";
            };
          };
        };
        default = { };
        description = "";
      };
    };
  };
  config =
    let
      configFile = tomlFmt.generate "autoconnect.toml" cfg.settings;
    in
    {
      security = cfg.package.security;

      process.argv = [
        "${cfg.package}/bin/autoconnect"
        "-c"
        (toString configFile)
      ];
    }
    // lib.optionalAttrs (options ? systemd) {
      systemd.service = {
        after = [ "network.target" ];
        wants = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Restart = "on-failure";
          RuntimeDirectoryMode = 755;
        };
      };
    };
}
