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
  # The root file system of `b` is in the memory of its VM, with the size
  # of the disk.
  rewindvms.b.virtualisation.diskSize = 3072;

  testScript = ''
    start_all()
    a.wait_for_unit("multi-user.target")
    b.wait_for_unit("multi-user.target")
    b.succeed("ip -4 addr show eth1 | grep -q 192.168.1.2/24")
    assert b.succeed("hostname").strip() == "b"
    a.succeed("ping -c1 -W5 b")
    b.succeed("ping -c1 -W5 a")
    b.fail("false")

    # A peer has no shared directory: the files go over the root shell.
    # The file is larger than one argument of a command can be.
    import os, tempfile
    data = bytes(range(256)) * 800
    with tempfile.TemporaryDirectory() as d:
        os.mkdir(f"{d}/dir")
        with open(f"{d}/dir/big", "wb") as f:
            f.write(data)
        os.chmod(f"{d}/dir/big", 0o750)
        b.copy_from_host(f"{d}/dir", "/root/copied")
    b.succeed("test $(stat -c %a:%U /root/copied/big) = 750:root")
    b.succeed("test $(wc -c < /root/copied/big) = 204800")
    b.copy_from_machine("/root/copied/big", "from-b")
    with open(b.out_dir / "from-b/big", "rb") as f:
        assert f.read() == data

    # The root of a peer is the initramfs. A pod with a user namespace needs
    # idmapped mounts of it.
    b.succeed("mkdir /root/idmapped")
    b.succeed("mount --bind -o X-mount.idmap=b:0:100000:65536 /root/copied /root/idmapped")
    b.succeed("test $(stat -c %u:%g /root/idmapped/big) = 100000:100000")

    # The kubelet reads the clock speed. The line must come from the kernel:
    # with a mount over a file in `/proc`, a pod with a user namespace cannot
    # mount its own `/proc`.
    b.succeed("grep -E '^cpu MHz\\s*: [0-9]+\\.[0-9]+$' /proc/cpuinfo")
    b.succeed("unshare --user --map-root-user --pid --fork --mount --mount-proc true")

    # The VM of `b` has the memory of the machine plus the disk.
    b.succeed("test $(df -m --output=size / | tail -1) -eq 3072")
    b.succeed("test $(awk '/MemTotal/ { print int($2 / 1024) }' /proc/meminfo) -gt 3584")
  '';
}
