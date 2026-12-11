# A consumer sends its full contract options to `want`, and not only the `request` of each option.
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

  consumerOption = mkOption {
    type = types.nullOr (config.contractTypes.number.mkContract { });
    default = null;
  };
in
{
  imports = [ lib.contract.module ];

  options = {
    consumer = {
      routed = consumerOption;
      alias = consumerOption;
      manual = consumerOption;
      unset = consumerOption;
    };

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

    providerEntryNames = mkOption {
      type = types.str;
      default = lib.concatStringsSep "," (lib.attrNames number.providerRequests.increment.app.manual);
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
      requestAliases = [ (lib.mkRenamedOptionModule [ "oldValue" ] [ "value" ]) ];
    };

    consumer = {
      routed = {
        request.value = 5;
        response = number.results.app.routed;
      };
      alias = {
        request.oldValue = 7;
        response = number.results.app.alias;
      };
      # This response does not come from the provider.
      manual = {
        request.value = 1;
        response.value = 100;
      };
    };

    increment = number.providerRequests.increment;

    contracts.number = {
      want.app = lib.mapAttrs (_: v: lib.mkIf (v != null) v) config.consumer;
      providers.increment = {
        module = options.increment;
        contract = [ ];
      };
      defaultProvider = number.providers.increment;
    };
  };
}
