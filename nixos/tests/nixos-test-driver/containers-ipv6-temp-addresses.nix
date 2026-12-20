# An interface that is not in `networking.interfaces` gets an IPv6 temporary
# address in a container, because `networking.tempAddresses` is on by default.
{ lib, ... }:
{
  name = "containers-ipv6-temp-addresses";
  meta.maintainers = with lib.maintainers; [ kiara ];

  containers = {
    router.services.radvd = {
      enable = true;
      config = ''
        interface eth1 {
          AdvSendAdvert on;
          MinRtrAdvInterval 3;
          MaxRtrAdvInterval 5;
          prefix fd60:cc69:b537:1::/64 { };
        };
      '';
    };
    client.networking.interfaces = lib.mkForce { };
  };

  testScript = /* python */ ''
    start_all()
    router.wait_for_unit("radvd.service")
    client.wait_for_unit("network.target")
    client.succeed("ip link set eth1 up")

    with subtest("The client gets an address from the router"):
        client.wait_until_succeeds(
            "ip -o -6 addr show dev eth1 scope global | grep inet6", timeout=60
        )

    with subtest("The client gets a temporary address"):
        client.wait_until_succeeds(
            "ip -o -6 addr show dev eth1 scope global temporary | grep inet6", timeout=30
        )
  '';
}
