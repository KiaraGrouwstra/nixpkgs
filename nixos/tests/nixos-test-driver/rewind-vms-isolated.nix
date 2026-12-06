# A test in Rewind VM where `b` has no VLAN in common with node 0, uses
# networkd and has an nftables firewall that opens no port. The driver
# sends the commands for `b` over the control VLAN.
{ lib, ... }:
{
  name = "rewind-vms-isolated";
  meta.maintainers = [ ];
  # Hydra builders do not have the system feature `rewind-<vendor>`.
  meta.hydraPlatforms = [ ];

  rewind.nodesAs = "vms";
  rewindvms.a = { };
  rewindvms.b = {
    virtualisation.vlans = [ 2 ];
    networking.useNetworkd = true;
    networking.nftables.enable = true;
    networking.firewall.enable = true;
  };

  testScript = ''
    start_all()
    a.wait_for_unit("multi-user.target")
    b.wait_for_unit("multi-user.target")
    assert b.succeed("hostname").strip() == "b"
    b.succeed("ip -4 addr show rewind-ctl | grep -q 169.254.255.2/24")
    b.succeed("ip -4 addr show eth1 | grep -q 192.168.2.2/24")
    b.succeed("networkctl list rewind-ctl | grep -q unmanaged")
    a.fail("ping -c1 -W1 192.168.2.2")
    b.fail("false")
  '';
}
