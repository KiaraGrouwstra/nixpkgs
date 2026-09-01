# Go/no-go probe for multikernel under nested virtualisation.
#
# The build sandbox has no capabilities and no `/sys`, so the test driver can
# never be the multikernel host. The outer QEMU node is the host instead: in
# there the driver has real root, real `/sys` and real CPU hotplug of the
# node's own virtual CPUs. What this test proves is that this nesting works,
# which is what every other multikernel test rests on.
#
# The test is not in `all-tests.nix`. Run it by hand:
#   nix-build -E 'with import ./. { }; testers.runNixOSTest ./nixos/tests/multikernel/spike.nix'
{ pkgs, lib, ... }:

let
  probe = import ./probe.nix { inherit pkgs; };

  instanceId = 1;
  instanceName = "probe";

  # The last virtual CPU of the node. It goes offline and the instance takes it.
  poolCpu = 3;
in
{
  name = "multikernel-spike";

  meta.maintainers = [ ];

  # `-cpu host` needs a real accelerator, and an instance drives APIC INIT/SIPI
  # at ring 0, which software emulation does not answer. Fail loudly instead of
  # falling back to TCG.
  qemu.forceAccel = true;

  nodes.host =
    { pkgs, ... }:
    {
      boot.kernelPackages = pkgs.linuxPackages_multikernel;

      # An instance owns whole physical CPUs and a contiguous memory region, so
      # the node has to have both to give away.
      virtualisation.cores = 4;
      virtualisation.memorySize = 8192;

      # An instance drives real APIC INIT/SIPI at ring 0, which an emulated CPU
      # model does not answer.
      virtualisation.qemu.options = [ "-cpu host,host-phys-bits=on" ];

      boot.extraModulePackages = [ pkgs.linuxPackages_multikernel.lazy-cma ];
      boot.kernelModules = [ "lazy_cma" ];

      # The control interface of the host kernel.
      systemd.mounts = [
        {
          description = "multikernel instance control filesystem";
          what = "multikernel";
          where = "/sys/fs/multikernel";
          type = "multikernel";
          wantedBy = [ "sysinit.target" ];
          before = [ "sysinit.target" ];
        }
      ];

      environment.systemPackages = [
        pkgs.kerf-multikernel
        pkgs.dtc
        probe.vsock
      ];

      # The instance boots from the store of the host, so the archive has to be
      # in the store of the node.
      virtualisation.additionalPaths = [ probe.initrd ];
    };

  testScript = ''
    import datetime as dt

    from test_driver.multikernel import (
        create_instance,
        exec_instance,
        init_pool,
        instance_console,
        load_kernel,
        stop_instance,
        wait_for_instance,
    )

    INSTANCE = ${builtins.toJSON instanceName}
    INSTANCE_ID = ${toString instanceId}
    POOL_CPU = ${toString poolCpu}
    INITRD = ${builtins.toJSON (toString probe.initrd)}
    CONSOLE_LOG = "/var/log/mktty${toString instanceId}.log"

    host.wait_for_unit("multi-user.target")

    with subtest("the kernel offers every interface an instance needs"):
        # `test -d /sys/fs/multikernel` passes on the bare mount point, which
        # sysfs creates whether or not the filesystem is mounted on it. Wait
        # for the mount and name the type, so the check fails when the
        # filesystem is absent.
        host.wait_for_unit("sys-fs-multikernel.mount")
        host.succeed("findmnt --kernel --type multikernel /sys/fs/multikernel")
        host.succeed("test -c /dev/lazy_cma")
        # `ls /dev/dma_heap` passes on an empty directory, so it passes in the
        # failure it exists to catch. Name the node instead. Only the system
        # heap is asserted: `CMA_SIZE_MBYTES` is 0, so there is no static CMA
        # area to register a CMA heap, and `lazy_cma` supplies its pools at
        # runtime.
        host.succeed("test -c /dev/dma_heap/system")

    online = f"/sys/devices/system/cpu/cpu{POOL_CPU}/online"

    with subtest("a CPU goes offline and comes back"):
        # An independent check that CPU hotplug works at all in this node,
        # before a failure of it can be read as a multikernel failure.
        host.succeed(f"echo 0 > {online}")
        host.succeed(f'test "$(cat {online})" = 0')
        host.succeed(f"echo 1 > {online}")
        host.succeed(f'test "$(cat {online})" = 1')

    # The pool is addressed by physical APIC ID, which is not the logical CPU
    # number, so read the mapping out of the host rather than assuming it.
    # `/proc/cpuinfo` only lists online CPUs, so this has to happen first.
    apic_id = host.succeed(
        "awk -F': ' '/^processor/ { p = $2 } "
        f"/^apicid/ {{ if (p == {POOL_CPU}) {{ print $2; exit }} }}' /proc/cpuinfo"
    ).strip()
    host.log(f"logical CPU {POOL_CPU} has APIC ID {apic_id}")

    with subtest("the host hands its spare CPU and memory to the pool"):
        init_pool(host, cpus=apic_id, memory="2GB")
        # The kernel parks a pool CPU itself; nothing writes to sysfs here.
        host.wait_until_succeeds(f'test "$(cat {online})" = 0')

    with subtest("the instance reaches ready"):
        create_instance(
            host,
            INSTANCE,
            cpus=apic_id,
            memory="1GB",
            extra_args=[f"--id={INSTANCE_ID}"],
        )
        wait_for_instance(
            host, INSTANCE, "ready", timeout=dt.timedelta(seconds=60)
        )

    with subtest("the instance boots its own kernel"):
        # Capture the console before the kernel runs, so no output is lost.
        instance_console(host, INSTANCE_ID, CONSOLE_LOG)
        load_kernel(
            host,
            instance_id=INSTANCE_ID,
            kernel="/run/current-system/kernel",
            initrd=INITRD,
            # `kerf load` composes `console=` itself out of `--console`.
            extra_args=["--console", "mktty0"],
        )
        exec_instance(host, INSTANCE)
        wait_for_instance(host, INSTANCE, "active")

    with subtest("the console of the instance carries its boot"):
        host.wait_until_succeeds(f"grep -q 'Linux version' {CONSOLE_LOG}")
        host.wait_until_succeeds(f"grep -q SPIKE-INIT-OK {CONSOLE_LOG}")

    with subtest("the instance has a working loopback stack"):
        host.wait_until_succeeds(f"grep -q SPIKE-READY {CONSOLE_LOG}")
        host.succeed(f"grep -q SPIKE-LOOPBACK-OK {CONSOLE_LOG}")

    with subtest("the host reaches the instance over vsock"):
        # The listener prints its marker before it can accept: an AF_VSOCK
        # socket bound to `VMADDR_CID_ANY` gets no transport until a peer
        # connects, so the marker says only that the program reached `accept`.
        # The round trip below proves the same thing and proves it end to end.
        payload = host.wait_until_succeeds(
            f"mk-vsock connect {INSTANCE_ID} 1234"
        )
        assert "SPIKE-VSOCK-PAYLOAD" in payload, payload

    with subtest("the host survives the teardown"):
        stop_instance(host, INSTANCE)
        host.fail(f"test -d /sys/fs/multikernel/instances/{INSTANCE}")
        # Deleting an instance gives its CPU back to the pool, not to the
        # host. `mk_pool_cpu_add` cleared the CPU out of `cpu_present_mask`
        # through `mk_do_cpu_remove` (kernel/multikernel/hotplug.c), and
        # `cpu_up` refuses a CPU that is not present, so this write fails with
        # EINVAL. Only a device tree overlay against the pool target takes a
        # CPU back, which reaches `mk_pool_cpu_remove` through
        # kernel/multikernel/overlay.c. Writing to `online` is not that path.
        # `fail` is satisfied by any nonzero status, including the file not
        # existing -- the mechanism the comment above denies. Show the file is
        # there, then read the error rather than only its status.
        host.succeed(f"test -f {online}")
        # Redirect the error out of the shell that does the write, not out of
        # the command line around it. A `> file 2>&1` on `echo` points stdout
        # at the file first and then points stderr at the file too, so the
        # message this reads goes into sysfs and the read gets nothing.
        err = host.fail(f"sh -c 'echo 1 > {online}' 2>&1")
        assert "Invalid argument" in err, err
        # The host still runs its own userland while the CPU stays parked.
        host.succeed('test "$(nproc)" = 3')
        host.succeed("systemctl is-system-running --wait")

    with subtest("the pool gives the CPU back"):
        # `kerf init` reconciles the pool against the request, so a request for
        # nothing empties it. This is the overlay path named above: it reaches
        # `mk_pool_cpu_remove`, which calls `mk_do_cpu_add`, and that sets the
        # CPU present again before it onlines it.
        host.succeed("kerf init --cpus=none --memory=none --devices=none")
        host.wait_until_succeeds('test "$(nproc)" = 4')
        # The write that failed while the pool held the CPU now works, so the
        # CPU is an ordinary hotpluggable CPU of this kernel again.
        host.succeed(f"echo 0 > {online}")
        host.succeed(f"echo 1 > {online}")
        host.succeed('test "$(nproc)" = 4')
        host.succeed("systemctl is-system-running --wait")
  '';
}
