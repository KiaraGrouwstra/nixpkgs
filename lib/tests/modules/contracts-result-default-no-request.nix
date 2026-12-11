# No option of the consumer has a contract instance, thus the default provider gets no request.
{ config, lib, ... }:
{
  consumer = lib.genAttrs [ "routed" "partial" "manual" "unrouted" "noProvider" ] (
    _: lib.mkForce null
  );

  contracts.number.defaultProvider = config.contracts.number.providers.increment;
}
