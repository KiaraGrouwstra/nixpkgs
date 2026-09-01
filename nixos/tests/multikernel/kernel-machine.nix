# Boots a multikernel instance as a `KernelMachine` of the test driver and
# drives it over the console of the instance.
#
# The instance is not a NixOS system. It boots a kernel and an initramfs that
# holds a backdoor shell and nothing else, because an instance of
# [{option}`multikernelInstances`](#test-opt-multikernelInstances) gets a
# kernel, an initrd and a command line and nothing else. An instance with a
# full NixOS system also needs a store image, which the declarative
# {option}`virtualisation.multikernel.instances` surface supplies.
{ lib, pkgs, ... }:
let
  instanceId = 1;

  # The instance sees its side of the console as `mktty0`, which devtmpfs gives
  # it as this node. The host has no node of its own per instance: it reads the
  # other side through a descriptor on `/dev/mktty` bound to the instance id.
  console = "/dev/mktty0";

  # Guest side of the backdoor of `KernelMachine`. It has the same shape as the
  # QEMU backdoor in `nixos/modules/testing/test-instrumentation.nix`: a
  # non-interactive `bash` reads the console as a script and writes the answer
  # back to the same console.
  # Every store path the backdoor names. `makeInitrdNG` follows the
  # dependencies of an ELF file only, so a path that a script names in its text
  # reaches the instance only when it is in the archive by name.
  guestPackages = [
    pkgs.bashNonInteractive
    pkgs.coreutils
    pkgs.gnugrep
    pkgs.util-linux
  ];

  guestInit = pkgs.writeScript "multikernel-guest-init" ''
    #!${pkgs.bashNonInteractive}/bin/bash
    export PATH=${lib.makeBinPath guestPackages}
    export USER=root
    export HOME=/root
    # Commands such as `systemctl` behave differently when they see a terminal,
    # so keep a pager out of the answers of the backdoor.
    export PAGER=

    # The initramfs holds the closure of this script and nothing else, so the
    # mount points are not in it.
    mkdir -p /proc /sys /dev /tmp /root
    mount -t proc proc /proc
    mount -t sysfs sysfs /sys
    # `devtmpfs` carries `${console}`, which `mktty` registers for the
    # instance. The backdoor reads and writes that node, so this mount is what
    # gives the instance a console it can open by name.
    mount -t devtmpfs devtmpfs /dev

    # The console carries the answers of the backdoor as well as the messages
    # of the kernel. A message between the markers of an answer breaks the
    # frame, so keep the kernel off the console when the boot is complete.
    dmesg -n 1

    # Prevent the newline to carriage return and newline conversion, and
    # prevent the echo of what the driver writes.
    stty -F ${console} raw -echo

    exec < ${console} > ${console} 2>&1

    # The driver waits for this line before it writes a command. A console
    # keeps nothing for a reader that is not there, so a command sent earlier
    # is lost. The text is the one `BACKDOOR_MARKER` of
    # `nixos/lib/test-driver/src/test_driver/multikernel.py` holds.
    echo "Spawning backdoor root shell..."

    # Passing the terminal device makes bash run non-interactively, so it sets
    # up no job control on a console that carries a protocol.
    PS1="" exec ${pkgs.bashNonInteractive}/bin/bash --norc ${console}
  '';

  # The initramfs is the whole root filesystem of the instance: there is no
  # store image and no disk, so a store path that is not in the archive is not
  # in the instance. `makeInitrdNG` reads the ELF headers of what it copies, so
  # it finds the shared libraries of a program on its own, but it does not read
  # the text of a script. `guestInit` names its interpreter and its `PATH` in
  # text, so those packages go in by name.
  guestInitrd = pkgs.makeInitrdNG {
    name = "multikernel-instance-initrd";
    contents = [
      {
        source = guestInit;
        target = "/init";
      }
    ]
    ++ map (package: { source = package; }) guestPackages;
  };

  greeting = pkgs.writeText "greeting" "hello from the host";
in
{
  name = "multikernel-kernel-machine";

  nodes.host = {
    boot.kernelPackages = pkgs.linuxPackages_multikernel;

    virtualisation = {
      cores = 4;
      # The pool takes one contiguous physical region of the size below, and
      # it takes it whole. A node with only twice the memory of the pool
      # cannot give it: the allocation fails with `-ENOMEM` even though the
      # node has the memory free, because no single free range is that large.
      memorySize = 8192;

      multikernel = {
        enable = true;
        pool = {
          # Physical APIC ids, which are the same as the logical CPU numbers on
          # the processor that QEMU gives a test machine.
          cpus = [
            2
            3
          ];
          memory = "2GB";
        };
      };
    };
  };

  multikernelInstances.instance = {
    host = "host";
    id = instanceId;
    # `kerf` takes the CPU from the pool of the host, so the test does not have
    # to know the APIC numbering of the machine.
    cpuCount = 1;
    memory = "1GB";
    kernel = "${pkgs.linuxPackages_multikernel.kernel}/bzImage";
    initrd = "${guestInitrd}/initrd";
    cmdline = "console=mktty0";
  };

  testScript = ''
    def instance_status() -> str:
        return host.succeed("cat /sys/fs/multikernel/instances/instance/status").strip()


    # The host makes the instance, so the host has to be up first. `start_all`
    # starts every machine at the same time.
    host.start()
    host.wait_for_unit("multi-user.target")

    with subtest("the host has a pool"):
        # The mount point is there whether or not the pool was built, so it
        # cannot show that the pool exists. Read the unit that builds it:
        # without this the next subtest reports a `kerf create` parse error,
        # which names the device tree rather than the pool that is missing
        # from it.
        host.wait_for_unit("multikernel-pool.service")
        host.succeed("test -d /sys/fs/multikernel")

    with subtest("the instance boots"):
        instance.start()
        assert instance.is_up()
        # `mktty` registers one device for the whole host, not one per
        # instance, so this is the device every console goes through.
        host.succeed("test -c /dev/mktty")
        # An instance that dies says why on its console, so report the console
        # here. Without it a kernel that panics reads only as a status that is
        # no longer `active`.
        assert instance_status() == "active", instance.get_console_log()

    with subtest("the driver runs commands in the instance"):
        instance.succeed("true")
        instance.fail("false")
        assert instance.succeed("echo hello").strip() == "hello"
        status, _ = instance.execute("exit 3", check_return=False)
        assert status == -1
        status, output = instance.execute("echo out; exit 3")
        assert status == 3, f"expected status 3, got {status}"
        assert output.strip() == "out"

    with subtest("the instance runs a kernel of its own"):
        # The instance has the CPUs that it was given, not the CPUs of the host.
        assert int(instance.succeed("grep -c ^processor /proc/cpuinfo")) == 1
        assert int(host.succeed("grep -c ^processor /proc/cpuinfo")) > 1

    with subtest("the instance has a loopback network only"):
        instance.succeed("test -e /sys/class/net/lo")
        instance.fail("test -e /sys/class/net/eth0")

    with subtest("there is no ssh backdoor to the instance"):
        try:
            instance.ssh_backdoor_command()
        except Exception as error:
            assert "no SSH backdoor" in str(error), str(error)
        else:
            raise AssertionError("the instance offered an ssh backdoor")

    with subtest("the console of the instance is captured"):
        assert "Linux version" in instance.get_console_log()

    with subtest("a file of the host reaches the instance"):
        instance.copy_from_host("${greeting}", "/tmp/greeting")
        assert instance.succeed("cat /tmp/greeting").strip() == "hello from the host"

    with subtest("the instance stops"):
        instance.shutdown()
        assert not instance.is_up()
        assert instance_status() != "active"
  '';
}
