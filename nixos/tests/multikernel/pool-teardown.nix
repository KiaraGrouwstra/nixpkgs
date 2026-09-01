# Teardown of the multikernel resource pool.
#
# `kerf init` reconciles the pool against a request, so a request for nothing
# hands every pooled CPU back to the host. This test covers the unit wiring that
# makes `systemctl stop multikernel-pool` do that safely: the instance stops
# first, and the pool refuses to empty while an instance still holds a CPU.
#
# The test is not in `all-tests.nix`. It needs the spike to be green first.
# Run it by hand:
#   nix-build -E 'with import ./. { }; testers.runNixOSTest ./nixos/tests/multikernel/pool-teardown.nix'
{ pkgs, ... }:

let
  probe = import ./probe.nix { inherit pkgs; };

  instanceName = "probe";

  # The last virtual CPU of the node. The pool takes it and gives it back.
  poolCpu = 3;
in
{
  name = "multikernel-pool-teardown";

  meta.maintainers = [ ];

  # `-cpu host` needs a real accelerator, and an instance drives APIC INIT/SIPI
  # at ring 0, which software emulation does not answer. Fail loudly instead of
  # falling back to TCG.
  qemu.forceAccel = true;

  nodes.host =
    { config, pkgs, ... }:
    {
      boot.kernelPackages = pkgs.linuxPackages_multikernel;

      # The node gives 2 GiB to the pool and keeps the rest for itself.
      virtualisation.cores = 4;
      virtualisation.memorySize = 6144;
      virtualisation.qemu.options = [ "-cpu host,host-phys-bits=on" ];

      # The teardown subtests drive `kerf` by hand, the way an operator would.
      environment.systemPackages = [ pkgs.kerf-multikernel ];

      virtualisation.multikernel = {
        enable = true;

        # QEMU numbers the APIC IDs of a flat `-smp 4` topology 0 to 3, so this
        # is the last virtual CPU of the node.
        pool = {
          cpus = [ poolCpu ];
          memory = "2GB";
        };

        # The instance boots the kernel of the host over a busybox initrd, the
        # way the spike does. It only has to hold its CPU, not run a system.
        instances.${instanceName} = {
          id = 1;
          cpuCount = 1;
          memory = "1GB";
          raw = {
            kernel = config.virtualisation.multikernel.defaultKernel;
            initrd = probe.initrd;
          };
        };
      };
    };

  testScript = ''
    from test_driver.multikernel import wait_for_instance

    INSTANCE = ${builtins.toJSON instanceName}
    ONLINE = "/sys/devices/system/cpu/cpu${toString poolCpu}/online"

    def unit_list(name, prop):
        """One dependency property of a running unit, as a list."""
        return host.succeed(
            f"systemctl show --property={prop} --value {name}"
        ).split()

    host.wait_for_unit("multikernel-pool.service")
    host.wait_for_unit(f"multikernel-{INSTANCE}.service")
    # The instance unit is a `oneshot` with `RemainAfterExit`, so it reaches
    # `active` when `kerf exec` returns rather than when the instance runs. The
    # status file is what says the instance is up.
    wait_for_instance(host, INSTANCE)

    with subtest("the instance stops before the pool"):
        # `Requires` on its own orders nothing, so read both properties off the
        # running unit rather than taking them from the module source.
        unit = f"multikernel-{INSTANCE}.service"
        after = unit_list(unit, "After")
        requires = unit_list(unit, "Requires")
        assert "multikernel-pool.service" in after, after
        assert "multikernel-pool.service" in requires, requires

    with subtest("the pool refuses to empty under a live instance"):
        # The guard is in `kerf init`, which names the instances to delete.
        out = host.fail("kerf init --cpus=none --memory=none --devices=none 2>&1")
        # Match the refusal itself, not the instance name alone, so that an
        # unrelated failure that happens to mention the name does not pass.
        assert "delete instances" in out, out
        assert INSTANCE in out, out
        # The refusal stranded nothing: the instance runs and the host is whole.
        host.succeed(f"test -d /sys/fs/multikernel/instances/{INSTANCE}")
        host.succeed('test "$(nproc)" = 3')
        host.succeed("systemctl is-system-running --wait")

    with subtest("stopping the pool gives the CPU back"):
        # `Requires` propagates the stop to the instance and `After` runs it
        # first, so the pool's `ExecStop` finds no instance holding a CPU.
        host.succeed("systemctl stop multikernel-pool.service")
        host.fail(f"test -d /sys/fs/multikernel/instances/{INSTANCE}")
        host.wait_until_succeeds('test "$(nproc)" = 4')
        # The CPU is an ordinary hotpluggable CPU of this kernel again, which it
        # was not while the pool held it.
        host.succeed(f"echo 0 > {ONLINE}")
        host.succeed(f"echo 1 > {ONLINE}")
        host.succeed("systemctl is-system-running --wait")
  '';
}
