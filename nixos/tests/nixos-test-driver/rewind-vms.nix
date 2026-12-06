# A test in Rewind VM with two machines, each in a VM of its own. The driver
# runs in the VM of `a`, and sends the commands for `b` through the network.
{ lib, ... }:
{
  name = "rewind-vms";
  meta.maintainers = [ ];
  # Hydra builders do not have the system feature `rewind-<vendor>`.
  meta.hydraPlatforms = [ ];

  rewind.nodesAs = "vms";
  rewindvms.a = { };
  rewindvms.b = { };

  testScript = ''
    start_all()
    a.wait_for_unit("multi-user.target")
    b.wait_for_unit("multi-user.target")
    b.succeed("ip -4 addr show eth1 | grep -q 192.168.1.2/24")
    assert b.succeed("hostname").strip() == "b"
    a.succeed("ping -c1 -W5 b")
    b.succeed("ping -c1 -W5 a")
    b.fail("false")
  '';
}
