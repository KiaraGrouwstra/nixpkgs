# Bare-metal companion to `spike.nix`, for a machine that runs multikernel
# directly. It proves the same eight things as the nested test, without QEMU
# in the path.
#
# Everything it touches lives in memory: the online state of two CPUs, the
# multikernel control filesystem, and the console device of the instance. A
# reboot undoes all of it. Run it as root:
#
#   doas nix-build -E 'with import ./. { }; callPackage ./nixos/tests/multikernel/bare-metal.nix { }'
#   doas ./result/bin/multikernel-spike-bare-metal
{
  lib,
  pkgs,
  writeShellApplication,
  kerf-multikernel,
  coreutils,
  gnugrep,
  util-linux,
  # Both SMT siblings of one core. Taking a single thread away leaves the other
  # one on a core the host no longer fully owns.
  poolCpus ? [
    10
    11
  ],
  instanceId ? 1,
  instanceName ? "probe",
}:

let
  probe = import ./probe.nix { inherit pkgs; };
in
writeShellApplication {
  name = "multikernel-spike-bare-metal";

  runtimeInputs = [
    kerf-multikernel
    coreutils
    gnugrep
    util-linux
    probe.vsock
  ];

  text = ''
    POOL_CPUS=(${lib.concatMapStringsSep " " toString poolCpus})
    INSTANCE=${lib.escapeShellArg instanceName}
    INSTANCE_ID=${toString instanceId}
    INITRD=${probe.initrd}
    CONSOLE=/dev/mktty
    LOG=$(mktemp -d)/console.log

    fail() {
      echo "refusing to run: $1" >&2
      exit 1
    }

    [ "$(id -u)" -eq 0 ] || fail "this needs root, for CPU hotplug and kexec"

    [ "$(nproc)" -ge 4 ] ||
      fail "the host keeps too few CPUs after it gives ''${#POOL_CPUS[@]} away"

    [ -d /sys/fs/multikernel ] ||
      fail "/sys/fs/multikernel is absent, so this kernel has no multikernel support"

    for cpu in "''${POOL_CPUS[@]}"; do
      [ -e "/sys/devices/system/cpu/cpu$cpu/online" ] ||
        fail "CPU $cpu does not exist or cannot go offline"

      # An interrupt that can only land on a CPU the instance takes leaves its
      # device unserviced.
      for irq in /proc/irq/[0-9]*; do
        affinity=$(cat "$irq/smp_affinity_list" 2>/dev/null || echo "")
        if [ "$affinity" = "$cpu" ]; then
          fail "IRQ ''${irq##*/} is pinned to CPU $cpu alone"
        fi
      done
    done

    siblings=$(cat "/sys/devices/system/cpu/cpu''${POOL_CPUS[0]}/topology/thread_siblings_list")
    echo "pool CPUs ''${POOL_CPUS[*]}, SMT siblings of the first: $siblings"

    cleanup() {
      echo "--- teardown ---"
      # The three verbs tolerate a failure, because this also runs after an
      # instance that never got as far as booting.
      kerf kill "$INSTANCE" || true
      kerf unload "$INSTANCE" || true
      kerf delete "$INSTANCE" || true

      # Deleting the instance returns its CPUs to the pool, not to the host. A
      # CPU in the pool is not present, and `cpu_up` refuses a CPU that is not
      # present, so a write to its `online` file fails with EINVAL. `kerf init`
      # reconciles the pool against a request, so a request for nothing hands
      # every pooled CPU and the memory back. It refuses while an instance
      # still holds a CPU, which is why the three verbs run first.
      if kerf init --cpus=none --memory=none --devices=none; then
        echo "host is back to $(nproc) CPUs"
      else
        echo "the pool did not empty, so the host keeps only $(nproc) CPUs" >&2
      fi
    }
    trap cleanup EXIT

    # The pool is addressed by physical APIC ID, not by logical CPU number, and
    # /proc/cpuinfo only lists online CPUs.
    apics=()
    for cpu in "''${POOL_CPUS[@]}"; do
      apics+=("$(awk -F': ' -v want="$cpu" '
        /^processor/ { p = $2 }
        /^apicid/ { if (p == want) { print $2; exit } }' /proc/cpuinfo)")
    done
    apic_list=$(IFS=,; echo "''${apics[*]}")
    echo "pool APIC IDs: $apic_list"

    echo "--- building the pool ---"
    # The kernel parks the pool CPUs itself, so nothing writes to sysfs here.
    kerf init --cpus="$apic_list" --memory=2GB
    for cpu in "''${POOL_CPUS[@]}"; do
      [ "$(cat "/sys/devices/system/cpu/cpu$cpu/online")" = 0 ] ||
        fail "CPU $cpu is still online after it joined the pool"
    done

    echo "--- creating the instance ---"
    kerf create "$INSTANCE" --id="$INSTANCE_ID" --cpus="$apic_list" --memory=1GB
    grep -qx ready "/sys/fs/multikernel/instances/$INSTANCE/status" ||
      fail "the instance did not reach ready"

    echo "--- capturing the console ---"
    # `mktty` registers one device for the whole host rather than one node per
    # instance. A descriptor on it opens unbound, and its first write is the
    # decimal id that binds it; every later read on that same descriptor
    # carries the console of that instance. The binding belongs to the
    # descriptor, so the reader has to inherit this one. A second open gets a
    # fresh unbound descriptor and reads nothing.
    #
    # The device is not a tty and has no line discipline, so there is no raw
    # mode to set. The bind is a foreground write, which lets an unknown
    # instance report itself here instead of as an empty log later.
    exec 9<>"$CONSOLE"
    printf '%s' "$INSTANCE_ID" >&9 ||
      fail "the console device refused instance $INSTANCE_ID"
    cat <&9 > "$LOG" &
    console_reader=$!

    echo "--- booting the instance ---"
    kerf load "$INSTANCE" \
      --kernel /run/current-system/kernel \
      --initrd "$INITRD" \
      --console mktty0
    kerf exec "$INSTANCE"

    await() {
      for _ in $(seq 60); do
        if grep -q "$1" "$LOG"; then
          echo "saw $1"
          return 0
        fi
        sleep 1
      done
      kill "$console_reader" 2>/dev/null || true
      echo "--- console so far ---" >&2
      cat "$LOG" >&2
      fail "the instance never printed $1"
    }

    await "Linux version"
    await SPIKE-INIT-OK
    await SPIKE-READY
    grep -q SPIKE-LOOPBACK-OK "$LOG" || fail "loopback did not work in the instance"
    echo "loopback works"

    echo "--- vsock ---"
    # Keep the answer rather than piping it into `grep`, whose status would
    # replace the status of `mk-vsock` and hide a crash as a mismatch.
    if ! payload=$(mk-vsock connect "$INSTANCE_ID" 1234); then
      fail "mk-vsock reached neither instance $INSTANCE_ID nor port 1234"
    fi
    case $payload in
      *SPIKE-VSOCK-PAYLOAD*) echo "vsock works" ;;
      *) fail "vsock answered with $payload" ;;
    esac

    kill "$console_reader" 2>/dev/null || true
    echo "--- all checks passed ---"
  '';

  meta = {
    description = "Bare-metal probe for multikernel instance creation and teardown";
    mainProgram = "multikernel-spike-bare-metal";
  };
}
