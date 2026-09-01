"""Helpers to drive `multikernel` instances from a NixOS test.

A `multikernel` instance is an independent Linux kernel that runs on offlined
CPUs of a machine that already runs Linux. The `kerf` command line tool creates
the instance, loads a kernel image into it, and boots it.

All of that needs privileges and access to `/sys` that the test driver process
does not have: the driver runs in the Nix build sandbox with an empty effective
capability set and without a `/sys` of its own. Every function in this module
therefore takes a `host` argument -- a machine object of the test that runs the
`multikernel` kernel -- and does its work with shell commands on that machine.

The host object only has to implement `MultikernelHost`, which is a subset of
the `Machine` API. This module does not import the machine implementations, so
plain NixOS tests can use it without pulling in a machine backend.
"""

import datetime as dt
import shlex
from collections.abc import Iterable
from pathlib import Path
from typing import Protocol

from test_driver.duration import Duration

# Directory that the `multikernel` kernel exposes for instance management.
SYSFS_ROOT = "/sys/fs/multikernel"

# Status values reported in `<SYSFS_ROOT>/instances/<name>/status`.
INSTANCE_STATUSES = ("empty", "ready", "loading", "active", "failed")


class MultikernelHost(Protocol):
    """The part of the `Machine` API that this module needs from a host."""

    def log(self, msg: str) -> None: ...

    def succeed(self, *commands: str, timeout: Duration | None = None) -> str: ...

    def execute(
        self,
        command: str,
        check_return: bool = True,
        check_output: bool = True,
        timeout: Duration | None = dt.timedelta(minutes=15),
    ) -> tuple[int, str]: ...

    def wait_until_succeeds(
        self, command: str, timeout: Duration = dt.timedelta(minutes=15)
    ) -> str: ...


#: The one console device the host gets. `mktty` registers a single misc
#: device (`mktty_host_miscdev` in `drivers/tty/mktty.c`), not a device per
#: instance. A file descriptor on it carries no instance until it is bound.
CONSOLE_DEVICE = "/dev/mktty"


def console_input_fifo(instance_id: int) -> str:
    """Path of the FIFO that carries driver input to the console of an instance.

    `instance_console` creates it and `send_console` writes to it.
    """
    return f"/run/multikernel-console-{instance_id}.in"


def status_path(name: str) -> str:
    """Path of the file that holds the status of an instance."""
    return f"{SYSFS_ROOT}/instances/{name}/status"


def instance_status(host: MultikernelHost, name: str) -> str:
    """Read the status of an instance, one of `INSTANCE_STATUSES`."""
    return host.succeed(f"cat {shlex.quote(status_path(name))}").strip()


def wait_for_instance(
    host: MultikernelHost,
    name: str,
    status: str = "active",
    timeout: Duration = dt.timedelta(minutes=5),
) -> None:
    """Wait until an instance reports the given status."""
    path = shlex.quote(status_path(name))
    host.wait_until_succeeds(
        f'test "$(cat {path})" = {shlex.quote(status)}', timeout=timeout
    )


def init_pool(
    host: MultikernelHost,
    *,
    cpus: str,
    memory: str,
    extra_args: Iterable[str] = (),
) -> None:
    """Give the host a pool of parked CPUs and memory to build instances from.

    `cpus` is a specification of physical APIC IDs, for example `"3"` or
    `"128-134"`, not logical CPU numbers. Read those IDs from `/proc/cpuinfo`
    before this call, because it only lists online CPUs.

    The kernel offlines the pool CPUs itself. Nothing has to write to
    `/sys/devices/system/cpu/*/online`.
    """
    args = ["kerf", "init", f"--cpus={cpus}", f"--memory={memory}", *extra_args]
    host.succeed(shlex.join(args))


def create_instance(
    host: MultikernelHost,
    name: str,
    *,
    cpus: str | None = None,
    cpu_count: int | None = None,
    memory: str,
    extra_args: Iterable[str] = (),
) -> None:
    """Reserve the CPUs and the memory of an instance in the device tree.

    `cpus` names physical APIC ids, as one id, a range or a list. `cpu_count`
    asks `kerf` to take that many CPUs from the pool of the host instead.
    `kerf` accepts one of the two, so give this function one of them.
    """
    if (cpus is None) == (cpu_count is None):
        raise ValueError("give create_instance exactly one of cpus and cpu_count")
    args = [
        "kerf",
        "create",
        name,
        f"--cpus={cpus}" if cpus is not None else f"--cpu-count={cpu_count}",
        f"--memory={memory}",
        *extra_args,
    ]
    host.succeed(shlex.join(args))


def load_kernel(
    host: MultikernelHost,
    *,
    instance_id: int,
    kernel: str,
    initrd: str | None = None,
    cmdline: str = "",
    extra_args: Iterable[str] = (),
) -> None:
    """Load a kernel image, and optionally an initrd, into an instance."""
    args = ["kerf", "load", "--id", str(instance_id), "--kernel", kernel]
    if initrd is not None:
        args += ["--initrd", initrd]
    if cmdline:
        args += ["--cmdline", cmdline]
    args += extra_args
    host.succeed(shlex.join(args))


def exec_instance(host: MultikernelHost, name: str) -> None:
    """Boot the kernel that is loaded into an instance."""
    host.succeed(shlex.join(["kerf", "exec", name]))


def spawn_instance(
    host: MultikernelHost,
    name: str,
    *,
    instance_id: int,
    cpus: str | None = None,
    cpu_count: int | None = None,
    memory: str,
    kernel: str,
    initrd: str | None = None,
    cmdline: str = "",
    extra_create_args: Iterable[str] = (),
    extra_load_args: Iterable[str] = (),
) -> None:
    """Create, load and boot an instance in one step.

    Use the three steps on their own to do work in between, for example to
    capture the console before the instance boots.
    """
    create_instance(
        host,
        name,
        cpus=cpus,
        cpu_count=cpu_count,
        memory=memory,
        extra_args=extra_create_args,
    )
    load_kernel(
        host,
        instance_id=instance_id,
        kernel=kernel,
        initrd=initrd,
        cmdline=cmdline,
        extra_args=extra_load_args,
    )
    exec_instance(host, name)


#: Line the console pump writes to its log file once the descriptor carries an
#: instance. The pump reports the binding itself, because the kernel accepts or
#: refuses it and the shell that writes the id cannot see the result once it is
#: detached.
BIND_MARKER = "MKTTY-BIND"


def console_error_log(instance_id: int) -> str:
    """Path the console pump writes its own errors to.

    The pump repeats the write that selects the instance, because the kernel
    refuses it with `ENODEV` until the instance exists. A loop cannot tell that
    refusal apart from a permanent one, such as a wrong id or a missing
    console device, so it keeps every error message instead of discarding it.
    `console_errors` reads them back.
    """
    return f"/run/multikernel-console-{instance_id}.err"


def console_errors(host: MultikernelHost, instance_id: int) -> str:
    """Read what the console pump of an instance reported, if anything."""
    _, output = host.execute(
        f"cat {shlex.quote(console_error_log(instance_id))}", check_return=False
    )
    return output


def instance_console(
    host: MultikernelHost,
    instance_id: int,
    logfile: str | Path,
    timeout: Duration = dt.timedelta(minutes=5),
    wait: bool = True,
) -> None:
    """Capture the console of an instance into a file on the host.

    The host has one `CONSOLE_DEVICE` for every instance. A descriptor on it
    starts unbound, and its first write selects an instance: the decimal id,
    which `mktty_host_write` reads once and keeps
    (`drivers/tty/mktty.c`). Every later read and write on that same
    descriptor carries that console. The binding belongs to the descriptor
    rather than to the file, so a fresh `open` is unbound again and a
    read-only shell such as `cat CONSOLE_DEVICE` never receives anything.

    The write resolves the id with `mk_instance_find`, which fails with
    `ENODEV` while the instance does not exist yet. A failed write leaves the
    descriptor unbound, so the pump repeats it until it lands. That makes this
    function safe to call before the instance is created, which is the only
    option when a `multikernel-<name>.service` unit creates, loads and boots
    the instance in one step and leaves the caller no window in between.

    Only one descriptor can usefully be bound to an instance at a time.
    `mktty_host_ipi_handler` delivers output to the first descriptor it finds
    for the id, and the list holds the newest first, so a second binding takes
    the output away from this reader. That is why the single descriptor here
    carries input as well, through the FIFO that `send_console` writes to.

    This waits for the binding to happen, because an unbound descriptor reads
    nothing and would otherwise turn every later assertion on `logfile` into a
    timeout with an empty file and no cause. A caller that creates the instance
    itself after this call has to pass `wait = False` and call
    `wait_for_console_bind` once the instance exists, because the binding
    cannot land before then.

    The reader keeps running after this function returns, so read the console
    through `logfile`.
    """
    fifo = shlex.quote(console_input_fifo(instance_id))
    log = shlex.quote(str(logfile))
    errlog = shlex.quote(console_error_log(instance_id))
    pump = shlex.quote(f"/run/multikernel-console-{instance_id}.sh")
    host.succeed(
        f"mkdir -p {shlex.quote(str(Path(logfile).parent))}",
        f"rm -f {fifo} && mkfifo {fifo}",
        # One descriptor does everything, because the binding lives on the
        # descriptor. Descriptor 3 is bound by the first write, then reads the
        # console and forwards the FIFO to it.
        f"cat > {pump} <<'MKTTY_PUMP'\n"
        f"exec 3<>{CONSOLE_DEVICE}\n"
        # The write that selects the instance is refused with `ENODEV` until
        # the instance exists, and a refused write leaves the descriptor
        # unbound, so repeating it is safe. A wrong id or a missing console
        # device is refused for good, and this loop cannot tell the two apart,
        # so `printf` keeps its message on stderr and the loop reports how many
        # attempts it made. That names the cause of a bind that never happens.
        "attempts=0\n"
        "until printf '%s' " + str(instance_id) + " >&3; do\n"
        "  attempts=$((attempts + 1))\n"
        f'  echo "{BIND_MARKER} refused {instance_id} after $attempts attempt(s)" >&2\n'
        "  sleep 0.1\n"
        "done\n"
        f"echo '{BIND_MARKER} {instance_id}'\n"
        # Hold the FIFO open for writing as well as for reading. A reader of a
        # FIFO gets end of file every time the last writer closes it, so a
        # reader that only reads forwards the first command and then stops.
        # This write end belongs to the pump and carries nothing, so the
        # reader never gets end of file and every later command reaches the
        # console.
        f"exec 4<>{fifo}\n"
        "cat <&4 >&3 &\n"
        "exec cat <&3\n"
        "MKTTY_PUMP",
        # Detach the pump. Its stdout is the log file, so the shell that
        # `execute` waits for closes its own stdout right away. Its stderr is
        # kept rather than dropped, because it carries the reason a binding
        # never happens.
        f"setsid sh {pump} > {log} 2>{errlog} < /dev/null &",
    )
    if wait:
        wait_for_console_bind(host, instance_id, logfile, timeout=timeout)


def wait_for_console_bind(
    host: MultikernelHost,
    instance_id: int,
    logfile: str | Path,
    timeout: Duration = dt.timedelta(minutes=5),
) -> None:
    """Wait until the console pump of an instance holds its console.

    The pump binds its descriptor by writing the instance id, which the kernel
    refuses with `ENODEV` while the instance does not exist, so this returns
    only once the instance is there. Report what the pump kept on its stderr
    when it never binds, because the log file alone is empty either way.
    """
    log = shlex.quote(str(logfile))
    try:
        host.wait_until_succeeds(
            f"grep -q {shlex.quote('^' + BIND_MARKER + ' ' + str(instance_id) + '$')} {log}",
            timeout=timeout,
        )
    except Exception:
        host.log(
            f"console of instance {instance_id} never bound; "
            f"the pump reported:\n{console_errors(host, instance_id)}"
        )
        raise


#: First line every Linux kernel prints. The console of an instance carries the
#: boot of its kernel before it can carry an answer of the backdoor, so this is
#: what says that the instance runs, rather than only that the host gave it its
#: CPUs.
BOOT_MARKER = "Linux version"


def wait_for_console_boot(
    host: MultikernelHost,
    instance_id: int,
    logfile: str | Path,
    timeout: Duration = dt.timedelta(minutes=2),
) -> None:
    """Wait until the kernel of an instance prints its banner on the console.

    The `active` status only says that the host gave the CPUs of the instance
    to its kernel. An instance whose kernel panics before its init, or that
    never opens its console, holds that status all the same. Without this wait
    such an instance fails later as a timeout of the backdoor, which names the
    console rather than the boot, so report what the console holds.
    """
    log = shlex.quote(str(logfile))
    try:
        host.wait_until_succeeds(
            f"grep -q {shlex.quote(BOOT_MARKER)} {log}", timeout=timeout
        )
    except Exception:
        _, capture = host.execute(f"cat {log}", check_return=False)
        host.log(
            f"instance {instance_id} never printed {BOOT_MARKER!r}; "
            f"its console holds:\n{capture}\n"
            f"the pump reported:\n{console_errors(host, instance_id)}"
        )
        raise


#: Line the backdoor of an instance prints on its console once it reads the
#: console for commands. It has the same text as the backdoor of a QEMU
#: machine, because it does the same thing: it separates a console that carries
#: kernel output from a console that also answers. Until it appears, a command
#: written to the console reaches no reader and is lost.
BACKDOOR_MARKER = "Spawning backdoor root shell..."


def wait_for_backdoor(
    host: MultikernelHost,
    instance_id: int,
    logfile: str | Path,
    timeout: Duration = dt.timedelta(minutes=2),
) -> None:
    """Wait until the backdoor of an instance reads its console.

    An instance that boots is not yet an instance that answers, and the console
    keeps no bytes for a reader that is not there. Report what the console
    holds when the marker never comes, because the instance says why on the
    same console.
    """
    log = shlex.quote(str(logfile))
    try:
        host.wait_until_succeeds(
            f"grep -q {shlex.quote(BACKDOOR_MARKER)} {log}", timeout=timeout
        )
    except Exception:
        _, capture = host.execute(f"cat {log}", check_return=False)
        host.log(
            f"the backdoor of instance {instance_id} never read its console; "
            f"the console holds:\n{capture}"
        )
        raise


def send_console(host: MultikernelHost, instance_id: int, line: str) -> None:
    """Write a line to the console of an instance.

    `instance_console` must have run for this instance, because the line goes
    through the FIFO that its pump reads. Without a reader the write blocks.
    """
    fifo = shlex.quote(console_input_fifo(instance_id))
    host.succeed(f"printf '%s\\n' {shlex.quote(line)} > {fifo}")


def stop_instance(host: MultikernelHost, name: str) -> None:
    """Shut an instance down and release its resources.

    Every step tolerates a failure, so this also cleans up after an instance
    that never booted or that died on its own.
    """
    for verb in ("kill", "unload", "delete"):
        status, output = host.execute(shlex.join(["kerf", verb, name]))
        if status != 0:
            host.log(f"kerf {verb} {name} failed, continuing: {output.strip()}")


def write_device_tree(host: MultikernelHost, dts_source: str) -> None:
    """Compile a device tree source and install it as the baseline tree.

    `dts_source` is the text of a `.dts` file. It is compiled on the host,
    because the driver does not have `dtc`.

    The root `device_tree` file takes the baseline pool only. It refuses a tree
    that declares instances, so use `create_instance` for those.
    """
    host.succeed(
        f"printf '%s' {shlex.quote(dts_source)} > /tmp/multikernel.dts",
        "dtc -I dts -O dtb -o /tmp/multikernel.dtb /tmp/multikernel.dts",
        f"cat /tmp/multikernel.dtb > {SYSFS_ROOT}/device_tree",
    )
