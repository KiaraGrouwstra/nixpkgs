# A test in Rewind VM. The VM boots the system of the machine, and the test
# script runs in that system.
{ lib, ... }:
{
  name = "rewind";
  meta.maintainers = [ ];
  # Hydra builders do not have the system feature `rewind-<vendor>`.
  meta.hydraPlatforms = [ ];

  rewindvms.machine = { };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    # systemd is PID 1 of the VM: there is no container manager.
    machine.succeed("test \"$(readlink /proc/1/exe)\" = \"$(readlink -f /run/current-system/systemd/lib/systemd/systemd)\"")
    machine.fail("systemd-detect-virt --container")
    assert machine.succeed("systemctl is-system-running").strip() == "running"
  '';
}
