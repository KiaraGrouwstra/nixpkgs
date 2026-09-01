# The `nixos` producer: a whole NixOS system as a multikernel instance.
#
# The outer QEMU node is the multikernel host and the single instance is the
# subject. The driver has no way into an instance, so the instance reports over
# its console and the host reads the capture, as in `store.nix`.
#
# This is the smallest instance the producer accepts. The node, the pool and the
# console plumbing are the ones `store.nix` uses, so the two differ only in the
# instances they declare and a difference in outcome is a difference in the
# instance rather than in the host. `store.nix` adds a second instance, a read
# only store arm and a larger closure on top of the boot this test covers.
#
# A `nixos` instance always shares the store, because its own system closure is
# there and it has no other filesystem to read `init` from. The module asserts
# this, so the producer and the store arrive together and no test can hold one
# of them still while it moves the other.
#
# The test is not in `all-tests.nix`. It needs the spike to be green first.
# Run it by hand:
#   nix-build -E 'with import ./. { }; testers.runNixOSTest ./nixos/tests/multikernel/nixos-producer.nix'
{ lib, ... }:

let
  bootProbe = {
    systemd.services.multikernel-boot-probe = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # The console of an instance is `mktty0`, which the host reads through
        # a descriptor on `/dev/mktty` bound to the id of the instance.
        StandardOutput = "journal+console";
        StandardError = "journal+console";
      };
      script = ''
        report() {
          echo "BOOT-PROBE $1 $2"
        }

        # The path that `/run/current-system` resolves to says which system
        # the instance booted, which the driver compares against the system
        # the host built. A unit that `multi-user.target` wants reports it, so
        # the report also shows the instance got that far.
        #
        # A command substitution in an argument does not trip `set -e`, so a
        # failing `readlink` would report an empty field and still leave the
        # unit green. Name that case instead, so it fails as itself.
        system=$(readlink -f /run/current-system) || system=""
        report system "''${system:-<unresolved>}"

        report done .
      '';
    };
  };
in
{
  name = "multikernel-nixos-producer";

  meta.maintainers = [ ];

  # `-cpu host` needs a real accelerator, and an instance drives APIC INIT/SIPI
  # at ring 0, which software emulation does not answer. Fail loudly instead of
  # falling back to TCG.
  qemu.forceAccel = true;

  nodes.host =
    { pkgs, ... }:
    {
      boot.kernelPackages = pkgs.linuxPackages_multikernel;

      # The node gives 4 GiB to the pool and 2 GiB to the store region, which
      # the default `store.pmem` puts at 4-6 GiB. That region sits in the
      # middle of the physical address space, so it splits the rest into two
      # islands, and the pool takes its 4 GiB from one of them as a single
      # unbroken run. The node is sized to leave one island with room to spare
      # rather than to hold the total.
      virtualisation.cores = 4;
      virtualisation.memorySize = 16384;
      virtualisation.qemu.options = [ "-cpu host,host-phys-bits=on" ];

      virtualisation.multikernel = {
        enable = true;

        # QEMU numbers the APIC IDs of a flat `-smp 4` topology 0 to 3, so
        # these are the last two virtual CPUs of the node.
        pool = {
          cpus = [
            2
            3
          ];
          memory = "4GB";
        };

        instances.probe = {
          id = 1;
          cpuCount = 1;
          memory = "1GB";
          nixos.config = {
            imports = [ bootProbe ];
            system.stateVersion = lib.trivial.release;
          };
        };
      };
    };

  testScript =
    { nodes, ... }:
    ''
      from test_driver.multikernel import (
          console_errors,
          instance_console,
          wait_for_console_bind,
      )

      LOG = "/var/log/mktty1.log"

      # The system the host built for the instance. Comparing against it shows
      # the instance booted that closure out of the shared store; asserting only
      # that the path starts with `/nix/store/` would hold for any NixOS system
      # booted from any filesystem, and so would show nothing.
      EXPECTED = "${nodes.host.virtualisation.multikernel.instances.probe.nixos.path}"

      # A console line is not the line the unit printed. It carries a printk
      # timestamp and the name and pid of the unit, as in
      #   [    9.299558] multikernel-boot-probe[464]: BOOT-PROBE done .
      # so a pattern anchored at the start of the line never matches, and every
      # read of a report that did arrive fails. Match the marker where it sits,
      # and cut the line at the marker rather than counting fields from the left.
      MARKER = "BOOT-PROBE"

      def report(check):
          """Read one line of the report the instance printed to its console."""
          line = host.succeed(f"grep -m1 '{MARKER} {check} ' {LOG}").strip()
          return line.split(f"{MARKER} {check} ", 1)[1].strip()

      def wait_for_report():
          """Wait for the instance to finish its report.

          An instance has no channel to the driver other than its console, so
          show that console when the report does not arrive. Without it the
          failure is a timeout on an empty file and says nothing about how far
          the instance got. The pump keeps its own errors, which say whether the
          console was ever bound.
          """
          try:
              host.wait_until_succeeds(f"grep -q '{MARKER} done' {LOG}")
          except Exception:
              _, console = host.execute(f"cat {LOG}", check_return=False)
              host.log(f"console of the instance:\n{console}")
              host.log(f"console pump errors:\n{console_errors(host, 1)}")
              raise

      # The pump starts before the instance unit, so it loses none of the boot. It
      # can only bind once that unit has created the instance, so the wait for the
      # binding comes after the unit rather than before it.
      host.wait_for_unit("multikernel-pool.service")
      instance_console(host, 1, LOG, wait=False)

      host.wait_for_unit("multikernel-probe.service")
      wait_for_console_bind(host, 1, LOG)
      wait_for_report()

      # The unit reaching `active` says only that `kerf exec` returned, so the
      # console is what shows the system behind it came up.
      with subtest("the instance boots its NixOS system out of the shared store"):
          system = report("system")
          assert system == EXPECTED, f"booted {system}, expected {EXPECTED}"
    '';
}
