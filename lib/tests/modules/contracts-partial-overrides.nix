# Coexistence check for `providerOptions` and consumer wants on the same instance.
#
# With `providerOptions` nested under its own submodule key, a deployer write
# at `instances.<name>.providerOptions.<opt>` and a consumer `want` on
# `instances.<name>.request.<field>` are siblings under the instance submodule
# rather than peers under a flat `nestedAttrsOf` submodule, so leaf-priority
# filtering can't drop one because of the other. This test exercises that:
# a consumer overrides one request field and leaves another at its default,
# while the deployer writes a `providerOptions.extra` value at the same
# instance -- the resolved instance must reflect both request fields and the
# provider option.
{
  lib,
  config,
  options,
  ...
}:
let
  inherit (lib) mkOption types;

  wantForwardingInterface = {
    meta = {
      description = "Contract for providerOptions coexistence tests.";
      maintainers = [ ];
    };
    interface = {
      request.a = mkOption {
        description = "First addend; consumer overrides this.";
        type = types.int;
        default = 1;
      };
      request.b = mkOption {
        description = "Second addend; consumer leaves at default.";
        type = types.int;
        default = 2;
      };
      result.value = mkOption {
        description = "Sum of request fields.";
        type = types.int;
      };
    };
  };

in
{
  imports = [ lib.contract.module ];

  options.meta = mkOption {
    type = types.attrs;
    default = { };
  };

  options.services.myProvider.wantForwarding = mkOption {
    type = (lib.contract.forModule config).wantForwarding.mkProviderType {
      providerOptions.extra = mkOption {
        description = "Provider-specific leaf set by the deployer.";
        type = types.int;
      };
      fulfill = request: {
        value = request.a + request.b;
      };
    };
  };

  config = {
    contractDefinitions.wantForwarding = wantForwardingInterface;

    services.myProvider.wantForwarding = lib.mkMerge [
      config.contracts.wantForwarding.defaultRequest
      # Deployer write at the provider-specific leaf, under `providerOptions`.
      { consumer.instance.providerOptions.extra = 999; }
    ];

    # Consumer overrides `a`, leaves `b` at its default of 2.
    contracts.wantForwarding.want.consumer.instance.request.a = 10;

    # Register the provider and select it as the default.
    contracts.wantForwarding.providers.myProvider.module = options.services.myProvider.wantForwarding;
    contracts.wantForwarding.defaultProvider = config.contracts.wantForwarding.providers.myProvider;
  };
}
