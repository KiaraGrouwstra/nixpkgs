# A test in Rewind VM with two machines, each in a VM of its own. The driver
# runs in a third VM, and sends the commands for each machine through the
# network.
{ lib, ... }:
{
  name = "rewind-vms-driver-vm";
  meta.maintainers = [ ];
  # Hydra builders do not have the system feature `rewind-<vendor>`.
  meta.hydraPlatforms = [ ];

  rewind.nodesAs = "vms";
  rewind.driverVM = true;
  rewindvms.a = { };
  rewindvms.b = { };

  testScript = ''
    start_all()
    a.wait_for_unit("multi-user.target")
    b.wait_for_unit("multi-user.target")
    a.succeed("ip -4 addr show eth1 | grep -q 192.168.1.1/24")
    assert a.succeed("hostname").strip() == "a"
    a.succeed("ping -c1 -W5 b")
    b.succeed("ping -c1 -W5 a")
    # The driver is node 3. It is only on the control VLAN.
    a.succeed("ping -c1 -W5 169.254.255.3")
    a.fail("ping -c1 -W1 192.168.1.3")
    a.fail("false")
  '';
}
