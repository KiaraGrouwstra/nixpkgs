# A test in Rewind VM with two machines, each in a VM of its own, and a
# container. The container runs in the VM of node 0, and the three reach
# each other on VLAN 1.
{ lib, ... }:
{
  name = "rewind-vms-containers";
  meta.maintainers = [ ];
  # Hydra builders do not have the system feature `rewind-<vendor>`.
  meta.hydraPlatforms = [ ];

  rewind.nodesAs = "vms";
  rewindvms.a = { };
  rewindvms.b = { };
  containers.c = { };

  testScript = ''
    start_all()
    a.wait_for_unit("multi-user.target")
    b.wait_for_unit("multi-user.target")
    c.wait_for_unit("multi-user.target")
    a.wait_for_unit("network.target")
    a.succeed("ip -4 addr show eth1 | grep -q 192.168.1.1/24")
    for src, dst in [(a, "c"), (b, "c"), (c, "a"), (c, "b"), (a, "b"), (b, "a")]:
        src.succeed(f"ping -c1 -W5 {dst}")
  '';
}
