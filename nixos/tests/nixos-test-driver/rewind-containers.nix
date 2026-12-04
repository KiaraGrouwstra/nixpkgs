# A test in Rewind VM with a container. The container runs in the VM, and
# the machine and the container reach each other on VLAN 1.
{ lib, ... }:
{
  name = "rewind-containers";
  meta.maintainers = [ ];
  # Hydra builders do not have the system feature `rewind-<vendor>`.
  meta.hydraPlatforms = [ ];

  rewindvms.machine = { };
  containers.c = { };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    c.start()
    c.wait_for_unit("multi-user.target")
    machine.wait_for_unit("network.target")
    machine.succeed("ip -4 addr show eth1 | grep -q 192.168.1.2/24")
    machine.succeed("ping -c1 -W5 c")
    c.succeed("ping -c1 -W5 machine")
  '';
}
