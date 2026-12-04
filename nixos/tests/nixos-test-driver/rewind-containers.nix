# A test in Rewind VM with a container. The container runs in the VM, and
# the machine reaches it over the bridge of its VLAN.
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
    machine.succeed("ping -c1 -W5 c")
    c.succeed("ping -c1 -W5 192.168.1.254")
  '';
}
