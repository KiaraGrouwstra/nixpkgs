# A consumer sends its full contract options to `want`, and sets the default of each `result` from `results`.
# Thus the user sets only the `request`.
{
  config,
  lib,
  options,
  ...
}:

let
  inherit (lib) mkOption types;
  inherit (config.contracts) number;

  consumerOption =
    name:
    mkOption {
      type = types.nullOr (
        types.either types.path (
          config.contractDefinitions.number.mkContract {
            request.value.default = 42;
            result.value.default = number.results.app.${name}.value;
          }
        )
      );
      default = null;
    };
in
{
  imports = [ lib.contract.module ];

  options = {
    meta = mkOption {
      type = types.attrs;
      default = { };
    };

    consumer = lib.genAttrs [
      "routed"
      "partial"
      "manual"
      "unrouted"
      "noProvider"
      "path"
      "unset"
    ] consumerOption;

    increment = mkOption {
      type = number.mkProviderType {
        fulfill = request: { value = request.value + 1; };
      };
      default = number.providerRequests.increment;
    };
  };

  config = {
    contractDefinitions.number = {
      meta = {
        description = "A number.";
        maintainers = [ ];
      };
      interface = {
        request.value = mkOption {
          description = "Input value.";
          type = types.int;
        };
        result.value = mkOption {
          description = "Output value.";
          type = types.int;
        };
      };
    };

    consumer = {
      routed.request.value = 5;
      partial = { };
      # The definition of the user replaces the default.
      manual = {
        request.value = 1;
        result.value = 100;
      };
      unrouted = {
        request.value = 1;
        result.value = 100;
      };
      noProvider.request.value = 1;
      path = "/some/path";
    };

    contracts.number = {
      want.app = lib.mapAttrs (_: v: lib.mkIf (lib.contract.isInstance v) v) config.consumer;
      providers.increment = {
        module = options.increment;
        contract = [ ];
      };
      # An explicit route replaces the route to the default provider.
      instances = lib.mkIf (number.defaultProvider == null) {
        app = {
          routed = number.providers.increment;
          partial = number.providers.increment;
          manual = number.providers.increment;
        };
      };
    };
  };
}
