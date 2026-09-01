# The host Nix store, shared into multikernel instances.
#
# Modelled on `nixos/tests/qemu-vm-store.nix`. The outer QEMU node is the
# multikernel host; the two instances are the subjects. The driver has no way
# into an instance yet, so each instance reports its own verdict over its
# console and the host reads it out of the capture.
#
# The instances run one after the other. A store needs the `e820_pmem`
# platform device, the pool holds one entry for it, and `kerf create` moves
# that entry into the instance. The pool gets the entry back when the
# instance is deleted, so the next instance can then take it.
#
# The test is not in `all-tests.nix`. It needs the spike to be green first.
# Run it by hand:
#   nix-build -E 'with import ./. { }; testers.runNixOSTest ./nixos/tests/multikernel/store.nix'
{ pkgs, lib, ... }:

let
  # Copied from `nixos/tests/qemu-vm-store.nix`, so that both tests ask the
  # store the same question.
  buildDerivation = ''
    nix-build --option substitute false -E 'derivation {
      name = "t";
      builder = "/bin/sh";
      args = ["-c" "echo something > $out"];
      system = builtins.currentSystem;
      preferLocalBuild = true;
    }'
  '';

  # Where that build lands. The same attribute set gives the same input
  # addressed path, so the probe can ask whether the path is already there
  # before it builds: a `nix-build` that finds its output does no write and
  # reports success on a store it could not have written to. The context is
  # discarded, so naming the path here does not put it in the store image.
  buildOutPath =
    builtins.unsafeDiscardStringContext
      (derivation {
        name = "t";
        builder = "/bin/sh";
        args = [
          "-c"
          "echo something > $out"
        ];
        system = pkgs.stdenv.hostPlatform.system;
        preferLocalBuild = true;
      }).outPath;

  # A path that is in the closure of the instance but not in its system
  # closure, so finding it proves the whole store arrived rather than the
  # system alone.
  marker = pkgs.hello;

  storeProbe =
    { pkgs, ... }:
    {
      # An instance that gets no `/dev/pmem0` dies in stage 1, waiting for a
      # device node that never appears, and the probe below never runs. Two
      # different causes give that same symptom: the kernel does not register
      # the `e820_pmem` platform device, or it registers it and the
      # multikernel allowlist refuses it. Read both out before the wait, so a
      # run names its cause instead of only its symptom.
      #
      # `register_e820_pmem` is a `device_initcall` and the allowlist check is
      # in `platform_device_add`, so both are settled long before udev. This
      # unit therefore does not wait for the device.
      boot.initrd.systemd.services.multikernel-store-diag = {
        wantedBy = [ "initrd.target" ];
        before = [ "initrd-root-device.target" ];
        unitConfig.DefaultDependencies = false;
        path = [
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.util-linux
        ];
        serviceConfig = {
          Type = "oneshot";
          StandardOutput = "journal+console";
          StandardError = "journal+console";
        };
        script = ''
          report() {
            echo "STORE-DIAG $1 $2"
          }

          report platform "$(ls /sys/devices/platform | tr '\n' ' ')"
          report iomem "$(grep -iE 'persistent|pmem' /proc/iomem | tr '\n' ' ')"
          report blocked "$(dmesg | grep -c 'blocked by multikernel allowlist')"
        '';
      };

      systemd.services.multikernel-store-probe = {
        wantedBy = [ "multi-user.target" ];
        after = [
          "register-nix-paths.service"
          "nix-daemon.socket"
        ];
        path = [
          pkgs.nix
          pkgs.util-linux
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # The console of an instance is `mktty0`, which the host reads
          # through a descriptor on `/dev/mktty` bound to the id of the
          # instance.
          StandardOutput = "journal+console";
          StandardError = "journal+console";
        };
        script = ''
          report() {
            echo "STORE-PROBE $1 $2"
          }

          if findmnt --kernel --type erofs /nix/.ro-store > /dev/null; then
            report erofs ok
          else
            report erofs fail
          fi

          # When the backing device has no dax_dev, erofs clears dax=always and
          # mounts anyway. The store is then copied through the page cache
          # rather than mapped, which the mount type cannot show.
          # `erofs_show_options` prints the option only while it is still set,
          # so read the effective options back from the mount.
          #
          # Report the raw values next to the verdict. A verdict alone cannot
          # separate an option that erofs refused from an option that never
          # reached the mount, and those two need different repairs.
          opts=$(findmnt --kernel --noheadings -o OPTIONS /nix/.ro-store || true)
          report options "''${opts:-none}"
          report ndmode "$(cat /sys/bus/nd/devices/namespace0.0/mode 2>/dev/null || echo none)"
          report erofslog "$(dmesg | grep -i erofs | tr '\n\t' '  ' | head -c 200)"

          case "$opts" in
            *dax=always*) report dax ok ;;
            *) report dax fail ;;
          esac

          # `writable` chooses between an overlay on the image and a bind of
          # it, and a build verdict cannot show which one the instance got.
          # `boot.readOnlyNixStore` puts a read-only bind over both, so keep
          # every mount at the point rather than the topmost one, on one line.
          report storemnt \
            "$(findmnt --kernel --noheadings -o SOURCE,FSTYPE,OPTIONS /nix/store \
              | paste -sd';' || true)"

          # A write here says nothing about `writable`: the read-only bind
          # refuses it in both instances, and `nix` gets past it in a mount
          # namespace of its own. Report it as context for a build verdict
          # that is wrong, and do not read a verdict out of it.
          if touch /nix/store/.mk-write-probe 2> /dev/null; then
            rm -f /nix/store/.mk-write-probe
            report storewrite yes
          else
            report storewrite no
          fi

          if test -e ${marker}; then
            report shared ok
          else
            report shared fail
          fi

          # `nix` builds through the daemon when `NIX_REMOTE` names it, and the
          # daemon has a mount namespace of its own, so the store the build
          # writes to is not always the store this unit sees.
          report nixremote "''${NIX_REMOTE:-unset}"

          # A build that finds its output already there writes nothing, so it
          # succeeds on a store that refuses writes. Ask before building.
          if test -e ${buildOutPath}; then
            report prebuilt yes
          else
            report prebuilt no
          fi

          # `build fail` on its own is produced by any failure -- no daemon, a
          # broken PATH, no memory -- so it cannot show that the store is read
          # only. Keep the error text, report it, and classify it. A failure
          # that is not the expected one then names itself instead of passing
          # as the negative control.
          # The build command is a multi-line string, so a redirection written
          # after it becomes a second, empty command. That command always
          # exits 0, and it captures nothing, so the verdict is `ok` and the
          # output is empty whatever the build did. Group the build to read
          # its own status and its own error text.
          if buildOutput=$(
            {
              ${buildDerivation}
            } 2>&1
          ); then
            # Which filesystem took the write, and what `nix` said it did.
            # A verdict of `ok` on the read-only instance has to name one or
            # the other.
            report buildmnt \
              "$(findmnt --kernel --noheadings -o SOURCE,FSTYPE,OPTIONS \
                -T ${buildOutPath} | paste -sd';' || true)"
            report buildout \
              "$(printf '%s' "$buildOutput" | tr '\n\t' '  ' | tail -c 200)"
            report build ok
          else
            # Keep both ends. `nix` names the cause first when it cannot open
            # the store and last when a build step fails, so one end alone can
            # drop the very line this report exists to keep.
            flat=$(printf '%s' "$buildOutput" | tr '\n\t' '  ')
            report builderr \
              "$(printf '%s' "$flat" | head -c 150)..$(printf '%s' "$flat" | tail -c 150)"
            # `nix` refuses a read-only store in more than one way, and which
            # one it reports depends on the layout. It checks that the database
            # directory is writable when it opens the store, and gets `EROFS`
            # from a syscall when only the store directory is read only.
            if printf '%s' "$buildOutput" \
              | grep -qE 'Read-only file system|is not writable|read-only mode'; then
              report build readonly
            else
              report build fail
            fi
          fi

          report done .
        '';
      };
    };

  instance = writable: cpu: {
    # Each instance gets a pool CPU of its own, rather than one CPU the two
    # take in turn. An instance that is given the CPU a stopped instance ran
    # on is created, loaded and reported active, and then prints nothing at
    # all: the second kernel never reaches its console. The CPUs are in the
    # pool at the same time, which the device is not, so this does not weaken
    # what the second instance shows about teardown.
    cpus = [ cpu ];
    memory = "1GB";
    store.writable = writable;
    # The test starts each instance itself, so that the two never hold the
    # pmem device at the same time.
    autoStart = false;
    nixos.config = {
      imports = [ storeProbe ];
      virtualisation.additionalPaths = [ marker ];
      system.stateVersion = lib.trivial.release;
    };
  };
in
{
  name = "multikernel-store";

  meta.maintainers = [ ];

  # `-cpu host` needs a real accelerator, and an instance drives APIC INIT/SIPI
  # at ring 0, which software emulation does not answer. Fail loudly instead of
  # falling back to TCG.
  qemu.forceAccel = true;

  nodes.host =
    { pkgs, ... }:
    {
      boot.kernelPackages = pkgs.linuxPackages_multikernel;

      # The node gives 4 GiB to the pool and 4 GiB to the two store regions,
      # which the default `store.pmem` puts at 4-6 GiB and 6-8 GiB.
      #
      # The size of the node is set by the pool, which needs one unbroken 4 GiB
      # region. The store regions sit in the middle of the address space, so
      # they leave the host an island below them and an island above them, and
      # only the island above can hold the pool. 16 GiB puts the top of memory
      # at 18 GiB and makes that island 10 GiB, which the page cache of the host
      # shares with the pool. 12 GiB leaves an island of only 6 GiB, where the
      # allocation succeeds or fails depending on how the cache is laid out.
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

        instances = {
          writable = instance true 2 // {
            id = 1;
          };
          readonly = instance false 3 // {
            id = 2;
          };
        };
      };
    };

  testScript = ''
    from test_driver.multikernel import instance_console, wait_for_console_bind

    LOGS = {"writable": "/var/log/mktty1.log", "readonly": "/var/log/mktty2.log"}
    IDS = {"writable": 1, "readonly": 2}

    # A console line is not the line the unit printed. It carries a printk
    # timestamp and the name and pid of the unit, as in
    #   [    9.299558] multikernel-store-probe[464]: STORE-PROBE done .
    # so a pattern anchored at the start of the line never matches, and every
    # read of a report that did arrive fails. Match the marker where it sits,
    # and cut the line at the marker rather than counting fields from the left.
    MARKER = "STORE-PROBE"

    def verdict(name, check):
        """Read one line of the report an instance printed to its console."""
        line = host.succeed(f"grep -m1 '{MARKER} {check} ' {LOGS[name]}").strip()
        return line.split(f"{MARKER} {check} ", 1)[1].split()[0]

    def raw(name, check):
        """The whole value of one report line, rather than its first word."""
        _, output = host.execute(
            f"grep -m1 '{MARKER} {check} ' {LOGS[name]}", check_return=False
        )
        return output.strip().split(f"{MARKER} {check} ", 1)[-1]

    def build_context(name):
        """What a wrong build verdict needs to name its cause.

        The error text is absent exactly when the build succeeded, which is
        the failure this message has the least to say about, so give the
        mount and the write test next to it.
        """
        return (
            f"store mount: {raw(name, 'storemnt')}"
            f"; writable: {raw(name, 'storewrite')}"
            f"; NIX_REMOTE: {raw(name, 'nixremote')}"
            f"; already built: {raw(name, 'prebuilt')}"
            f"; output mount: {raw(name, 'buildmnt')}"
            f"; output: {raw(name, 'buildout')}"
            f"; error: {raw(name, 'builderr')}"
        )

    def wait_for_report(name):
        """Wait for an instance to finish its report.

        An instance has no channel to the driver other than its console, so
        show everything the host can still read when the report does not
        arrive. Without it the failure is a timeout on an empty file and says
        nothing about how far the instance got. An empty console and a status
        of `active` mean something different from a console that stops in the
        middle of a boot, and the pump keeps its own errors, so read all
        three rather than only the console.
        """
        try:
            host.wait_until_succeeds(f"grep -q '{MARKER} done' {LOGS[name]}")
        except Exception:
            for what, cmd in (
                ("console", f"cat {LOGS[name]}"),
                ("console pump errors", f"cat /run/multikernel-console-{IDS[name]}.err"),
                ("status", f"cat /sys/fs/multikernel/instances/{name}/status"),
                ("host kernel log", "dmesg | tail -40"),
            ):
                _, output = host.execute(cmd, check_return=False)
                host.log(f"{what} of instance {name}:\n{output}")
            raise

    def run_instance(name):
        """Boot one instance, read its report, and give the pool its device back.

        The pump starts before the unit, so it loses none of the boot. It can
        only bind once the unit has created the instance, so the wait for the
        binding comes after the start rather than before it.
        """
        instance_console(host, IDS[name], LOGS[name], wait=False)
        host.succeed(f"systemctl start multikernel-{name}.service")
        wait_for_console_bind(host, IDS[name], LOGS[name])
        wait_for_report(name)
        host.succeed(f"systemctl stop multikernel-{name}.service")

    host.wait_for_unit("multikernel-pool.service")

    # One at a time. The second instance boots only if the first gave the
    # pmem device back, so its report also shows that the teardown works.
    for name in LOGS:
        run_instance(name)

    # The filesystem type shows the image was used; the surviving dax=always
    # shows it was mapped rather than copied. If the image format changes,
    # these checks have to change with it.
    with subtest("the store image is mapped, not copied"):
        assert verdict("writable", "erofs") == "ok"
        assert verdict("readonly", "erofs") == "ok"
        assert verdict("writable", "dax") == "ok"
        assert verdict("readonly", "dax") == "ok"

    with subtest("the whole host closure is present"):
        assert verdict("writable", "shared") == "ok"
        assert verdict("readonly", "shared") == "ok"

    with subtest("the Nix store is writable"):
        assert verdict("writable", "build") == "ok", build_context("writable")

    # `fail` means the build failed for some other reason, so it is not the
    # verdict this subtest wants. Require the read-only error itself.
    with subtest("the Nix store is read only"):
        assert verdict("readonly", "build") == "readonly", build_context("readonly")
  '';
}
