# A consumer sets the default of its `response` from `results`, thus the user sets only the `request`.
{
  config,
  lib,
  options,
  ...
}:

let
  inherit (lib) mkOption types;
  inherit (config.contracts) number;

  intOption = mkOption {
    description = "Dummy value.";
    type = types.submodule {
      options.value = mkOption {
        description = "Dummy value.";
        type = types.int;
      };
    };
  };

  consumerOption =
    name:
    mkOption {
      type = types.nullOr (
        config.contractTypes.number.mkContract {
          response.value.default = number.results.app.${name}.value;
        }
      );
      default = null;
    };
in
{
  imports = [ lib.contract.module ];

  options = {
    consumer = lib.genAttrs [ "routed" "manual" "unrouted" "noProvider" "unset" ] consumerOption;

    increment = mkOption {
      type = config.contractTypes.number.mkProviderType {
        fulfill = request: { value = request.value + 1; };
      };
      default = { };
    };

    wantedNames = mkOption {
      type = types.str;
      default = lib.concatStringsSep "," (lib.attrNames number.requests.app);
    };
  };

  config = {
    contractTypes.number = {
      meta = {
        description = "A number.";
        maintainers = [ lib.maintainers.kiara ];
      };
      interface.options = {
        request = intOption;
        response = intOption;
      };
    };

    consumer = {
      routed.request.value = 5;
      # The definition of the user replaces the default.
      manual = {
        request.value = 1;
        response.value = 100;
      };
      unrouted = {
        request.value = 1;
        response.value = 100;
      };
      noProvider.request.value = 1;
    };

    increment = number.providerRequests.increment;

    contracts.number = {
      want.app = lib.mapAttrs (_: v: lib.mkIf (v != null) v) config.consumer;
      providers.increment = {
        module = options.increment;
        contract = [ ];
      };
      instances.app = {
        routed = number.providers.increment;
        manual = number.providers.increment;
        unrouted = null;
      };
    };
  };
}
