import base64
import datetime as dt
import io
import os
import platform
import queue
import re
import select
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import warnings
from abc import ABC, abstractmethod
from collections.abc import Callable, Generator
from contextlib import _GeneratorContextManager, contextmanager, nullcontext
from functools import cached_property
from pathlib import Path
from queue import Queue
from typing import Any

from test_driver.duration import (
    Duration,
    _warn_if_numeric_duration,
    as_seconds,
    as_timedelta,
)
from test_driver.efi import EfiVariable, EfiVars
from test_driver.errors import MachineError, RequestedAssertionFailed
from test_driver.logger import AbstractLogger
from test_driver.machine.ocr import (
    perform_ocr_on_screenshot,
    perform_ocr_variants_on_screenshot,
)
from test_driver.machine.qmp import QMPSession
from test_driver.multikernel import (
    console_input_fifo,
    create_instance,
    exec_instance,
    instance_console,
    load_kernel,
    status_path,
    stop_instance,
    wait_for_backdoor,
    wait_for_console_boot,
    wait_for_instance,
)

CHAR_TO_KEY = {
    "A": "shift-a",
    "N": "shift-n",
    "-": "0x0C",
    "_": "shift-0x0C",
    "B": "shift-b",
    "O": "shift-o",
    "=": "0x0D",
    "+": "shift-0x0D",
    "C": "shift-c",
    "P": "shift-p",
    "[": "0x1A",
    "{": "shift-0x1A",
    "D": "shift-d",
    "Q": "shift-q",
    "]": "0x1B",
    "}": "shift-0x1B",
    "E": "shift-e",
    "R": "shift-r",
    ";": "0x27",
    ":": "shift-0x27",
    "F": "shift-f",
    "S": "shift-s",
    "'": "0x28",
    '"': "shift-0x28",
    "G": "shift-g",
    "T": "shift-t",
    "`": "0x29",
    "~": "shift-0x29",
    "H": "shift-h",
    "U": "shift-u",
    "\\": "0x2B",
    "|": "shift-0x2B",
    "I": "shift-i",
    "V": "shift-v",
    ",": "0x33",
    "<": "shift-0x33",
    "J": "shift-j",
    "W": "shift-w",
    ".": "0x34",
    ">": "shift-0x34",
    "K": "shift-k",
    "X": "shift-x",
    "/": "0x35",
    "?": "shift-0x35",
    "L": "shift-l",
    "Y": "shift-y",
    " ": "spc",
    "M": "shift-m",
    "Z": "shift-z",
    "\n": "ret",
    "!": "shift-0x02",
    "@": "shift-0x03",
    "#": "shift-0x04",
    "$": "shift-0x05",
    "%": "shift-0x06",
    "^": "shift-0x07",
    "&": "shift-0x08",
    "*": "shift-0x09",
    "(": "shift-0x0A",
    ")": "shift-0x0B",
}


# How often `KernelMachine` looks for the answer of a command in the console
# capture of its multikernel instance.
MKTTY_POLL_INTERVAL = dt.timedelta(milliseconds=200)

# How long `KernelMachine` waits for that answer beyond the timeout that the
# command itself carries.
MKTTY_TRANSPORT_SLACK = dt.timedelta(seconds=30)

# How often `KernelMachine` asks whether its instance still runs while it waits
# for an answer. `succeed` and `fail` carry no timeout, so the wait for an
# answer is bounded by the life of the instance and by nothing else.
MKTTY_LIVENESS_INTERVAL = dt.timedelta(seconds=5)


def make_command(args: list) -> str:
    return " ".join(map(shlex.quote, (map(str, args))))


def backdoor_command(
    command: str, timeout: dt.timedelta | None = dt.timedelta(minutes=15)
) -> str:
    """Wrap a command for execution by a backdoor root shell.

    The wrapped command runs with the shell options that `execute` documents,
    and prints its output as a single base64 line. A transport therefore only
    has to find the next newline to get the whole output back.

    The exit status of the command is the first element of `PIPESTATUS`
    immediately after the wrapped command.

    While `sh` is `bash` on NixOS, this is not the case for every distro.
    `bash` is called explicitly here to allow for the driver to boot other
    distros as well.
    """
    command = f"set -euo pipefail; {command}"

    timeout_str = ""
    if timeout is not None:
        timeout_str = f"timeout {timeout.total_seconds()}"

    return f"{timeout_str} bash -c {shlex.quote(command)} | (base64 -w 0; echo)"


# One `threading.RLock` per machine that hosts multikernel instances, by name.
# Guarded by `_HOST_LOCKS_GUARD`.
_HOST_LOCKS: dict[str, threading.RLock] = {}
_HOST_LOCKS_GUARD = threading.Lock()


def host_lock(name: str) -> threading.RLock:
    """Get the lock that serializes the use of a host of multikernel instances.

    A machine has a single command channel. `start_all` starts every machine in
    a thread of its own, so the commands of two instances of the same host would
    otherwise interleave on that channel.
    """
    with _HOST_LOCKS_GUARD:
        return _HOST_LOCKS.setdefault(name, threading.RLock())


def retry(
    fn: Callable,
    timeout_seconds: int | dt.timedelta | None = None,
    timeout: dt.timedelta | None = None,
) -> None:
    """Call the given function repeatedly, with a one second interval between
    retries, until it returns True or a timeout is reached.

    Note that the timeout shown will include the time of the last attempted run.

    Has a default timeout of 15 minutes which can be modified.
    The ``timeout_seconds`` argument is deprecated. Use ``timeout`` instead.
    """
    if timeout_seconds is not None:
        if timeout is not None:
            raise TypeError(
                "retry() got both 'timeout' and 'timeout_seconds' arguments. Pass only 'timeout'"
            )
        if not isinstance(timeout_seconds, dt.timedelta):
            warnings.warn(
                "retry(): The 'timeout_seconds' argument is deprecated. Use 'timeout' instead.",
            )
        timeout = as_timedelta(timeout_seconds)

    if timeout is None:
        timeout = dt.timedelta(minutes=15)
    start_time = time.monotonic()

    def elapsed() -> dt.timedelta:
        return dt.timedelta(seconds=time.monotonic() - start_time)

    while elapsed() < timeout:
        if fn(False):
            return
        time.sleep(1)

    if not fn(True):
        raise RequestedAssertionFailed(
            f"action timed out after {elapsed().total_seconds():.2f} seconds "
            f"(timeout={timeout.total_seconds()})"
        )


class QemuStartCommand:
    """This class knows how to append the necessary
    runtime qemu options as determined by a particular test driver
    run.
    """

    _cmd: str

    def __init__(self, script: str):
        self._cmd = script

    @property
    def machine_name(self) -> str:
        """A start script from nixos/modules/virtualiation/qemu-vm.nix.
        These Nix commands have the particular characteristic that the
        machine name can be extracted out of them via a regex match.
        (Admittedly a _very_ implicit contract, TODO fix this eventually.)
        """
        match = re.search("run-(.+)-vm$", self._cmd)
        name = "machine"
        if match:
            name = match.group(1)
        return name

    def cmd(
        self,
        monitor_socket_path: Path,
        qmp_socket_path: Path,
        shell_socket_path: Path,
        allow_reboot: bool = False,
        vsock_guest: Path | None = None,
    ) -> str:
        display_opts = ""

        display_available = any(x in os.environ for x in ["DISPLAY", "WAYLAND_DISPLAY"])
        if platform.system() == "Darwin":
            # We have no DISPLAY variables on macOS and seemingly no better way
            # to find out
            display_available = "TERM_PROGRAM" in os.environ

        if not display_available:
            display_opts += " -nographic"

        # qemu options
        qemu_opts = (
            " -device virtio-serial"
            # Note: virtconsole will map to /dev/hvc0 in Linux guests
            " -device virtconsole,chardev=shell"
            " -device virtio-rng-pci"
            " -serial stdio"
        )
        if not allow_reboot:
            qemu_opts += " -no-reboot"

        if vsock_guest is not None:
            qemu_opts += (
                f" -chardev socket,id=vsock_ssh,path={vsock_guest} "
                f"-device vhost-user-vsock-pci,chardev=vsock_ssh "
            )

        return (
            f"{self._cmd}"
            f" -qmp unix:{qmp_socket_path},server=on,wait=off"
            f" -monitor unix:{monitor_socket_path}"
            f" -chardev socket,id=shell,path={shell_socket_path}"
            f"{qemu_opts}"
            f"{display_opts}"
        )

    @staticmethod
    def build_environment(
        state_dir: Path,
        shared_dir: Path,
        efi_vars_path: Path | None = None,
    ) -> dict:
        # We make a copy to not update the current environment
        env = dict(os.environ)
        env.update(
            {
                "TMPDIR": str(state_dir),
                "SHARED_DIR": str(shared_dir),
                "USE_TMPDIR": "1",
            }
        )
        if efi_vars_path is not None:
            env.update(
                {
                    "NIX_EFI_VARS": str(efi_vars_path),
                }
            )

        return env

    def run(
        self,
        state_dir: Path,
        shared_dir: Path,
        monitor_socket_path: Path,
        qmp_socket_path: Path,
        shell_socket_path: Path,
        allow_reboot: bool,
        efi_vars_path: Path | None = None,
        vsock_guest: Path | None = None,
    ) -> subprocess.Popen:
        return subprocess.Popen(
            self.cmd(
                monitor_socket_path,
                qmp_socket_path,
                shell_socket_path,
                allow_reboot,
                vsock_guest,
            ),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            shell=True,
            cwd=state_dir,
            env=self.build_environment(
                state_dir, shared_dir, efi_vars_path=efi_vars_path
            ),
        )


class BaseMachine(ABC):
    name: str
    callbacks: list[Callable]
    tmp_dir: Path
    keep_machine_state: bool

    def __repr__(self) -> str:
        return f"<{self.__class__.__name__} '{self.name}'>"

    def __init__(
        self,
        out_dir: Path,
        name: str,
        logger: AbstractLogger,
        tmp_dir: Path,
        callbacks: list[Callable] | None,
        keep_machine_state: bool,
    ) -> None:
        self.out_dir = out_dir
        self.name = name
        self.logger = logger
        self.callbacks = callbacks if callbacks is not None else []
        self.tmp_dir = tmp_dir

        self.keep_machine_state = keep_machine_state

        self.state_dir = self.tmp_dir / f"vm-state-{self.name}"
        if (not self.keep_machine_state) and self.state_dir.exists():
            self.cleanup_statedir()
        self.state_dir.mkdir(mode=0o700, exist_ok=True)

        self.shared_dir = self.tmp_dir / "shared-xchg"
        self.shared_dir.mkdir(mode=0o700, exist_ok=True)

    def log(self, msg: str) -> None:
        """
        Log a message to console.
        """
        self.logger.log(msg, {"machine": self.name})

    def log_serial(self, msg: str) -> None:
        self.logger.log_serial(msg, self.name)

    def nested(self, msg: str, attrs: dict[str, str] = {}) -> _GeneratorContextManager:
        """
        Get nested logger, optionally with extra attributes.
        """
        my_attrs = {"machine": self.name}
        my_attrs.update(attrs)
        return self.logger.nested(msg, my_attrs)

    @abstractmethod
    def is_up(self) -> bool: ...

    @abstractmethod
    def start(self) -> None:
        """
        Start the machine. This method is asynchronous --- it does
        not wait for the machine to finish booting.
        """
        ...

    @abstractmethod
    def wait_for_shutdown(self) -> None:
        """Wait for the machine to power off. This does *not* initiate a shutdown;
        that's usually done via `shutdown()`.
        """
        ...

    @abstractmethod
    def shutdown(self) -> None:
        """Shutdown the machine gracefully, waiting for it to exit."""
        ...

    def systemctl(self, q: str, user: str | None = None) -> tuple[int, str]:
        """
        Runs `systemctl` commands with optional support for
        `systemctl --user`

        ```py
        # run `systemctl list-jobs --no-pager`
        machine.systemctl("list-jobs --no-pager")

        # spawn a shell for `any-user` and run
        # `systemctl --user list-jobs --no-pager`
        machine.systemctl("list-jobs --no-pager", "any-user")
        ```
        """
        if user is not None:
            q = q.replace("'", "\\'")
            return self.execute(
                f"su -l {user} --shell /bin/sh -c "
                "$'XDG_RUNTIME_DIR=/run/user/`id -u` "
                f"systemctl --user {q}'"
            )
        return self.execute(f"systemctl {q}")

    def wait_for_unit(
        self,
        unit: str,
        user: str | None = None,
        timeout: Duration = dt.timedelta(minutes=15),
    ) -> None:
        """
        Wait for a systemd unit to get into "active" state.
        Throws exceptions on "failed" and "inactive" states as well as after
        timing out.
        """
        _warn_if_numeric_duration(timeout, "wait_for_unit")

        def check_active(_last_try: bool) -> bool:
            state = self.get_unit_property(unit, "ActiveState", user)
            if state == "failed":
                raise RequestedAssertionFailed(f'unit "{unit}" reached state "{state}"')

            if state == "inactive":
                status, jobs = self.systemctl("list-jobs --full 2>&1", user)
                if "No jobs" in jobs:
                    info = self.get_unit_info(unit, user)
                    if info["ActiveState"] == state:
                        raise RequestedAssertionFailed(
                            f'unit "{unit}" is inactive and there are no pending jobs'
                        )

            return state == "active"

        with self.nested(
            f"waiting for unit {unit}"
            + (f" with user {user}" if user is not None else "")
        ):
            retry(check_active, as_timedelta(timeout))

    def get_unit_info(self, unit: str, user: str | None = None) -> dict[str, str]:
        """
        Get a dictionary of systemd unit properties, as obtained via `systemctl show`.
        """
        status, lines = self.systemctl(f'--no-pager show "{unit}"', user)
        if status != 0:
            raise RequestedAssertionFailed(
                f'retrieving systemctl info for unit "{unit}"'
                + ("" if user is None else f' under user "{user}"')
                + f" failed with exit code {status}"
            )

        line_pattern = re.compile(r"^([^=]+)=(.*)$")

        def tuple_from_line(line: str) -> tuple[str, str]:
            match = line_pattern.match(line)
            assert match is not None
            return match[1], match[2]

        return dict(
            tuple_from_line(line)
            for line in lines.split("\n")
            if line_pattern.match(line)
        )

    def get_unit_property(
        self,
        unit: str,
        property: str,
        user: str | None = None,
    ) -> str:
        """
        Get the string value of a single systemd unit property
        """
        status, lines = self.systemctl(
            f'--no-pager show "{unit}" --property="{property}"',
            user,
        )
        if status != 0:
            raise RequestedAssertionFailed(
                f'retrieving systemctl property "{property}" for unit "{unit}"'
                + ("" if user is None else f' under user "{user}"')
                + f" failed with exit code {status}"
            )

        invalid_output_message = (
            f'systemctl show --property "{property}" "{unit}"'
            f"produced invalid output: {lines}"
        )

        line_pattern = re.compile(r"^([^=]+)=(.*)$")
        match = line_pattern.match(lines)
        assert match is not None, invalid_output_message

        assert match[1] == property, invalid_output_message
        return match[2]

    def require_unit_state(self, unit: str, require_state: str = "active") -> None:
        """
        Assert that the current state of a unit has a specific value. The default state is "active".
        """
        with self.nested(
            f"checking if unit '{unit}' has reached state '{require_state}'"
        ):
            info = self.get_unit_info(unit)
            state = info["ActiveState"]
            if state != require_state:
                raise RequestedAssertionFailed(
                    f"Expected unit '{unit}' to to be in state "
                    f"'{require_state}' but it is in state '{state}'"
                )

    def succeed(self, *commands: str, timeout: Duration | None = None) -> str:
        """
        Execute a shell command, raising an exception if the exit status is
        not zero, otherwise returning the standard output. Similar to `execute`,
        except that the timeout is `None` by default. See `execute` for details on
        command execution.
        """
        _warn_if_numeric_duration(timeout, "succeed")
        output = ""
        for command in commands:
            with self.nested(f"must succeed: {command}"):
                (status, out) = self.execute(command, timeout=timeout)
                if status != 0:
                    self.log(f"output: {out}")
                    raise RequestedAssertionFailed(
                        f"command `{command}` failed (exit code {status})"
                    )
                output += out
        return output

    def fail(self, *commands: str, timeout: Duration | None = None) -> str:
        """
        Like `succeed`, but raising an exception if the command returns a zero
        status.
        """
        _warn_if_numeric_duration(timeout, "fail")
        output = ""
        for command in commands:
            with self.nested(f"must fail: {command}"):
                (status, out) = self.execute(command, timeout=timeout)
                if status == 0:
                    raise RequestedAssertionFailed(
                        f"command `{command}` unexpectedly succeeded"
                    )
                output += out
        return output

    def wait_until_succeeds(
        self, command: str, timeout: Duration = dt.timedelta(minutes=15)
    ) -> str:
        """
        Repeat a shell command on 1-second intervals until it succeeds.
        Has a default timeout of 15 minutes which can be modified.
        Example:
            ```py
            import datetime as dt

            wait_until_succeeds(cmd, timeout=dt.timedelta(seconds=10))
            ```
        A bare number is still accepted and interpreted as a number of seconds.
        See `execute` for details on command execution.
        Throws an exception on timeout.
        """
        _warn_if_numeric_duration(timeout, "wait_until_succeeds")
        output = ""

        def check_success(_last_try: bool) -> bool:
            nonlocal output
            status, output = self.execute(command, timeout=timeout)
            return status == 0

        with self.nested(f"waiting for success: {command}"):
            retry(check_success, as_timedelta(timeout))
            return output

    def wait_until_fails(
        self, command: str, timeout: Duration = dt.timedelta(minutes=15)
    ) -> str:
        """
        Like `wait_until_succeeds`, but repeating the command until it fails.
        """
        _warn_if_numeric_duration(timeout, "wait_until_fails")
        output = ""

        def check_failure(_last_try: bool) -> bool:
            nonlocal output
            status, output = self.execute(command, timeout=timeout)
            return status != 0

        with self.nested(f"waiting for failure: {command}"):
            retry(check_failure, as_timedelta(timeout))
            return output

    def sleep(
        self,
        secs: dt.timedelta | int | None = None,
        duration: dt.timedelta | None = None,
    ) -> None:
        if secs is not None:
            if duration is not None:
                raise TypeError(
                    "sleep() got both 'duration' and 'secs'. Pass only 'duration'"
                )
            if not isinstance(secs, dt.timedelta):
                warnings.warn(
                    "sleep(): The 'secs' argument is deprecated. Use 'duration' instead.",
                )
            duration = as_timedelta(secs)

        if duration is None:
            raise TypeError("sleep() missing required argument 'duration'")

        # We want to sleep in *guest* time, not *host* time.
        self.succeed(f"sleep {as_seconds(duration)}")

    def wait_for_file(
        self, filename: str, timeout: Duration = dt.timedelta(minutes=15)
    ) -> None:
        """
        Waits until the file exists in the machine's file system.
        """
        _warn_if_numeric_duration(timeout, "wait_for_file")

        def check_file(_last_try: bool) -> bool:
            status, _ = self.execute(f"test -e {filename}")
            return status == 0

        with self.nested(f"waiting for file '{filename}'"):
            retry(check_file, as_timedelta(timeout))

    def wait_for_open_port(
        self,
        port: int,
        addr: str = "localhost",
        timeout: Duration = dt.timedelta(minutes=15),
    ) -> None:
        """
        Wait until a process is listening on the given TCP port and IP address
        (default `localhost`).
        """
        _warn_if_numeric_duration(timeout, "wait_for_open_port")

        def port_is_open(_last_try: bool) -> bool:
            status, _ = self.execute(f"nc -z {addr} {port}")
            return status == 0

        with self.nested(f"waiting for TCP port {port} on {addr}"):
            retry(port_is_open, as_timedelta(timeout))

    def wait_for_open_unix_socket(
        self,
        addr: str,
        is_datagram: bool = False,
        timeout: Duration = dt.timedelta(minutes=15),
    ) -> None:
        """
        Wait until a process is listening on the given UNIX-domain socket
        (default to a UNIX-domain stream socket).
        """
        _warn_if_numeric_duration(timeout, "wait_for_open_unix_socket")

        nc_flags = [
            "-z",
            "-uU" if is_datagram else "-U",
        ]

        def socket_is_open(_last_try: bool) -> bool:
            status, _ = self.execute(f"nc {' '.join(nc_flags)} {addr}")
            return status == 0

        with self.nested(
            f"waiting for UNIX-domain {'datagram' if is_datagram else 'stream'} on '{addr}'"
        ):
            retry(socket_is_open, as_timedelta(timeout))

    def wait_for_closed_port(
        self,
        port: int,
        addr: str = "localhost",
        timeout: Duration = dt.timedelta(minutes=15),
    ) -> None:
        """
        Wait until nobody is listening on the given TCP port and IP address
        (default `localhost`).
        """
        _warn_if_numeric_duration(timeout, "wait_for_closed_port")

        def port_is_closed(_last_try: bool) -> bool:
            status, _ = self.execute(f"nc -z {addr} {port}")
            return status != 0

        with self.nested(f"waiting for TCP port {port} on {addr} to be closed"):
            retry(port_is_closed, as_timedelta(timeout))

    def start_job(self, jobname: str, user: str | None = None) -> tuple[int, str]:
        """
        Start systemd service.
        """
        return self.systemctl(f"start {jobname}", user)

    def stop_job(self, jobname: str, user: str | None = None) -> tuple[int, str]:
        """
        Stop systemd service.
        """
        return self.systemctl(f"stop {jobname}", user)

    def execute(
        self,
        command: str,
        check_return: bool = True,
        check_output: bool = True,
        timeout: Duration | None = dt.timedelta(minutes=15),
    ) -> tuple[int, str]:
        """
        Execute a shell command, returning a list `(status, stdout)`.

        Commands are run with `set -euo pipefail` set:

        -   If several commands are separated by `;` and one fails, the
            command as a whole will fail.

        -   For pipelines, the last non-zero exit status will be returned
            (if there is one; otherwise zero will be returned).

        -   Dereferencing unset variables fails the command.

        -   It will wait for stdout to be closed.

        If the command detaches, it must close stdout, as `execute` will wait
        for this to consume all output reliably. This can be achieved by
        redirecting stdout to stderr `>&2`, to `/dev/console`, `/dev/null` or
        a file. Examples of detaching commands are `sleep 365d &`, where the
        shell forks a new process that can write to stdout and `xclip -i`, where
        the `xclip` command itself forks without closing stdout.

        Takes an optional parameter `check_return` that defaults to `True`.
        Setting this parameter to `False` will not check for the return code
        and return -1 instead. This can be used for commands that shut down
        the machine and would therefore break the pipe that would be used for
        retrieving the return code.

        Has a default timeout of 15 minutes which can be modified.
        Example:
            ```py
            import datetime as dt

            execute(cmd, timeout=dt.timedelta(seconds=10))
            execute(cmd, timeout=None)
            ```
        A bare number is still accepted and interpreted as a number of seconds.
        """
        _warn_if_numeric_duration(timeout, "execute")
        self.run_callbacks()
        return self._execute(
            command=command,
            check_return=check_return,
            check_output=check_output,
            timeout=as_timedelta(timeout) if timeout is not None else None,
        )

    @abstractmethod
    def _execute(
        self,
        command: str,
        check_return: bool = True,
        check_output: bool = True,
        timeout: dt.timedelta | None = dt.timedelta(minutes=15),
    ) -> tuple[int, str]: ...

    def run_callbacks(self) -> None:
        for callback in self.callbacks:
            callback()

    def cleanup_statedir(self) -> None:
        shutil.rmtree(self.state_dir)
        self.log(f"deleting machine state directory {self.state_dir}")
        self.log("if you want to keep the machine state, pass --keep-machine-state")

    def copy_from_machine(self, source: str, target_dir: str = "") -> None:
        """Copy a file from the machine (specified by an in-machine source path) to a path
        relative to `$out`. The file is copied via the `shared_dir` shared among
        all the machines.
        """
        # Compute the source, target, and intermediate shared file names
        vm_src = Path(source)
        vm_intermediate = Path("/tmp/shared") / target_dir / vm_src.name
        intermediate = self.shared_dir / target_dir / vm_src.name
        # Copy the file to the shared directory inside machines
        self.succeed(make_command(["mkdir", "-p", vm_intermediate.parent]))
        self.succeed(make_command(["cp", "-r", vm_src, vm_intermediate]))
        abs_target = self.out_dir / target_dir / vm_src.name
        abs_target.parent.mkdir(exist_ok=True, parents=True)
        # Copy the file from the shared directory outside machines
        if intermediate.is_dir():
            shutil.copytree(intermediate, abs_target)
        else:
            shutil.copy(intermediate, abs_target)

    @warnings.deprecated("Use copy_from_machine() instead")
    def copy_from_vm(self, source: str, target_dir: str = "") -> None:
        self.copy_from_machine(source, target_dir)

    def copy_from_host_via_shell(self, source: str, target: str) -> None:
        """Copy a file from the host into the guest by piping it over the
        shell into the destination file. Works without host-guest shared folder.
        Prefer copy_from_host for whenever possible.
        """
        with open(source, "rb") as fh:
            content_b64 = base64.b64encode(fh.read()).decode()
            self.succeed(
                f"mkdir -p $(dirname {target})",
                f"echo -n {content_b64} | base64 -d > {target}",
            )

    def copy_from_host(self, source: str, target: str) -> None:
        """
        Copies a file from host to machine, e.g.,
        `copy_from_host("myfile", "/etc/my/important/file")`.

        The first argument is the file on the host. Note that the "host" refers
        to the environment in which the test driver runs, which is typically the
        Nix build sandbox.

        The second argument is the location of the file on the machine that will
        be written to.

        The file is copied via the `shared_dir` directory which is shared among
        all the machines (using a temporary directory).
        The access rights bits will mimic the ones from the host file and
        user:group will be root:root.
        """
        host_src = Path(source)
        vm_target = Path(target)
        with tempfile.TemporaryDirectory(dir=self.shared_dir) as shared_td:
            shared_temp = Path(shared_td)
            host_intermediate = shared_temp / host_src.name
            vm_shared_temp = Path("/tmp/shared") / shared_temp.name
            vm_intermediate = vm_shared_temp / host_src.name

            self.succeed(make_command(["mkdir", "-p", vm_shared_temp]))
            if host_src.is_dir():
                shutil.copytree(host_src, host_intermediate)
            else:
                shutil.copy(host_src, host_intermediate)
            self.succeed(make_command(["mkdir", "-p", vm_target.parent]))
            self.succeed(make_command(["cp", "-r", vm_intermediate, vm_target]))


class QemuMachine(BaseMachine):
    """A handle to the machine with this name, that also knows how to manage
    the machine lifecycle with the help of a start script / command."""

    name: str
    out_dir: Path
    shared_dir: Path
    state_dir: Path
    monitor_path: Path
    qmp_path: Path
    shell_path: Path

    start_command: QemuStartCommand

    process: subprocess.Popen | None
    pid: int | None
    monitor: socket.socket | None
    qmp_client: QMPSession | None
    shell: socket.socket | None
    serial_thread: threading.Thread | None

    vsock_guest: Path | None
    vsock_host: Path | None

    booted: bool
    connected: bool
    # Store last serial console lines for use
    # of wait_for_console_text
    last_lines: Queue = Queue()
    # Store all console output for full log retrieval
    full_console_log: list[str]

    efi_vars_path: Path
    efi_vars: EfiVars

    def __init__(
        self,
        out_dir: Path,
        tmp_dir: Path,
        start_command: str,
        logger: AbstractLogger,
        name: str | None = None,
        keep_machine_state: bool = False,
        callbacks: list[Callable] | None = None,
        vsock_guest: Path | None = None,
        vsock_host: Path | None = None,
    ) -> None:
        self.start_command = QemuStartCommand(start_command)
        super().__init__(
            out_dir=out_dir,
            name=name or self.start_command.machine_name,
            logger=logger,
            callbacks=callbacks,
            tmp_dir=tmp_dir,
            keep_machine_state=keep_machine_state,
        )

        self.full_console_log = []
        self.vsock_guest = vsock_guest
        self.vsock_host = vsock_host

        # set up directories
        self.monitor_path = self.state_dir / "monitor"
        self.qmp_path = self.state_dir / "qmp"
        self.shell_path = self.state_dir / "shell"

        self.process = None
        self.pid = None
        self.monitor = None
        self.qmp_client = None
        self.shell = None
        self.serial_thread = None

        self.booted = False
        self.connected = False

        self.efi_vars_path = self.state_dir / f"{self.name}-efi-vars.fd"
        self.efi_vars = EfiVars(self.efi_vars_path, self)

    def ssh_backdoor_command(self) -> str:
        assert self.vsock_host is not None
        return f"ssh -o User=root vsock-mux/{self.vsock_host}"

    def is_up(self) -> bool:
        return self.booted and self.connected

    def wait_for_monitor_prompt(self) -> str:
        assert self.monitor is not None
        answer = ""
        while True:
            undecoded_answer = self.monitor.recv(1024)
            if not undecoded_answer:
                break
            answer += undecoded_answer.decode()
            if answer.endswith("(qemu) "):
                break
        return answer

    def send_monitor_command(self, command: str) -> str:
        """
        Send a command to the QEMU monitor. This allows attaching
        virtual USB disks to a running machine, among other things.
        """
        self.run_callbacks()
        message = f"{command}\n".encode()
        assert self.monitor is not None
        self.monitor.send(message)
        return self.wait_for_monitor_prompt()

    def _next_newline_closed_block_from_shell(self) -> str:
        assert self.shell
        output_buffer = []
        while True:
            # This receives up to 4096 bytes from the socket
            chunk = self.shell.recv(4096)
            if not chunk:
                # Probably a broken pipe, return the output we have
                break

            decoded = chunk.decode()
            output_buffer += [decoded]
            if decoded[-1] == "\n":
                break
        return "".join(output_buffer)

    def get_tty_text(self, tty: str) -> str:
        """
        Get the output printed to a given TTY.
        """
        status, output = self.execute(
            f"fold -w$(stty -F /dev/tty{tty} size | awk '{{print $2}}') /dev/vcs{tty}"
        )
        return output

    def wait_until_tty_matches(
        self, tty: str, regexp: str, timeout: Duration = dt.timedelta(minutes=15)
    ) -> None:
        """Wait until the visible output on the chosen TTY matches regular
        expression. Throws an exception on timeout.
        """
        _warn_if_numeric_duration(timeout, "wait_until_tty_matches")
        matcher = re.compile(regexp)

        def tty_matches(last_try: bool) -> bool:
            text = self.get_tty_text(tty)
            if last_try:
                self.log(
                    f"Last chance to match /{regexp}/ on TTY{tty}, "
                    f"which currently contains: {text}"
                )
            return len(matcher.findall(text)) > 0

        with self.nested(f"waiting for {regexp} to appear on tty {tty}"):
            retry(tty_matches, as_timedelta(timeout))

    def dump_tty_contents(self, tty: str) -> None:
        """Debugging: Dump the contents of the TTY<n>"""
        self.execute(f"fold -w 80 /dev/vcs{tty} | systemd-cat")

    def _execute(
        self,
        command: str,
        check_return: bool = True,
        check_output: bool = True,
        timeout: dt.timedelta | None = dt.timedelta(minutes=15),
    ) -> tuple[int, str]:
        self.connect()

        out_command = backdoor_command(command, timeout) + "\n"

        assert self.shell
        self.shell.send(out_command.encode())

        if not check_output:
            return (-2, "")

        # Get the output
        output = base64.b64decode(self._next_newline_closed_block_from_shell())

        if not check_return:
            return (-1, output.decode())

        # Get the return code
        self.shell.send(b"echo ${PIPESTATUS[0]}\n")
        rc = int(self._next_newline_closed_block_from_shell().strip())

        return (rc, output.decode(errors="replace"))

    @warnings.deprecated("Use the SSH backdoor instead")
    def shell_interact(self, address: str | None = None) -> None:
        """
        Allows you to directly interact with the guest shell. This should
        only be used during test development, not in production tests.
        Killing the interactive session with `Ctrl-d` or `Ctrl-c` also ends
        the guest session.
        """
        self.connect()

        if address is None:
            address = "READLINE,prompt=$ "
            self.log("Terminal is ready (there is no initial prompt):")

        assert self.shell
        try:
            subprocess.run(
                ["socat", address, f"FD:{self.shell.fileno()}"],
                pass_fds=[self.shell.fileno()],
            )
            # allow users to cancel this command without breaking the test
        except KeyboardInterrupt:
            pass

    def console_interact(self) -> None:
        """
        Allows you to directly interact with QEMU's stdin, by forwarding
        terminal input to the QEMU process.
        This is for use with the interactive test driver, not for production
        tests, which run unattended.
        Output from QEMU is only read line-wise. `Ctrl-c` kills QEMU and
        `Ctrl-d` closes console and returns to the test runner.
        """
        self.log("Terminal is ready (there is no prompt):")

        assert self.process
        assert self.process.stdin

        while True:
            try:
                char = sys.stdin.buffer.read(1)
            except KeyboardInterrupt:
                break
            if char == b"":  # ctrl+d
                self.log("Closing connection to the console")
                break
            self.send_console(char.decode())

    def wait_for_shutdown(self) -> None:
        """
        Wait for the VM to power off. This does *not* initiate a shutdown;
        that's usually done via `shutdown()`.
        """
        if not self.booted:
            return

        with self.nested("waiting for the VM to power off"):
            sys.stdout.flush()
            assert self.process
            self.process.wait()

            self.pid = None
            self.booted = False
            self.connected = False

    def wait_for_qmp_event(
        self,
        event_filter: Callable[[dict[str, Any]], bool],
        timeout: Duration = dt.timedelta(minutes=10),
    ) -> dict[str, Any]:
        """
        Wait for a QMP event which you can filter with the `event_filter` function.
        The function takes as an input a dictionary of the event and if it returns True, we return that event,
        if it does not, we wait for the next event and retry.

        It will skip all events received in the meantime, if you want to keep them,
        you have to do the bookkeeping yourself and store them somewhere.

        By default, it will wait up to 10 minutes.
        """
        _warn_if_numeric_duration(timeout, "wait_for_qmp_event")
        if self.qmp_client is None:
            raise RuntimeError("QMP API is not ready yet, is the VM ready?")

        timeout = as_timedelta(timeout)
        start = time.monotonic()
        while True:
            evt = self.qmp_client.wait_for_event(timeout=timeout)
            if event_filter(evt):
                return evt

            elapsed = dt.timedelta(seconds=time.monotonic() - start)
            if elapsed >= timeout:
                raise TimeoutError

    def send_chars(
        self, chars: str, delay: Duration | None = dt.timedelta(milliseconds=10)
    ) -> None:
        r"""
        Simulate typing a sequence of characters on the virtual keyboard,
        e.g., `send_chars("foobar\n")` will type the string `foobar`
        followed by the Enter key.
        """
        _warn_if_numeric_duration(delay, "send_chars")
        with self.nested(f"sending keys {repr(chars)}"):
            for char in chars:
                self.send_key(char, delay, log=False)

    def wait_for_file(
        self, filename: str, timeout: Duration = dt.timedelta(minutes=15)
    ) -> None:
        """
        Waits until the file exists in the machine's file system.
        """
        _warn_if_numeric_duration(timeout, "wait_for_file")

        def check_file(_last_try: bool) -> bool:
            status, _ = self.execute(f"test -e {filename}")
            return status == 0

        with self.nested(f"waiting for file '{filename}'"):
            retry(check_file, as_timedelta(timeout))

    def connect(self) -> None:
        """
        Wait for a connection to the guest root shell
        """

        def shell_ready(timeout: dt.timedelta) -> bool:
            """We sent some data from the backdoor service running on the guest
            to indicate that the backdoor shell is ready.
            As soon as we read some data from the socket here, we assume that
            our root shell is operational.
            """
            assert self.shell
            (ready, _, _) = select.select([self.shell], [], [], timeout.total_seconds())
            return bool(ready)

        if self.connected:
            return

        with self.nested("waiting for the VM to finish booting"):
            self.start()

            assert self.shell

            tic = time.time()

            for _ in range(10):
                if shell_ready(timeout=dt.timedelta(seconds=30)):
                    break
                self.log("Guest root shell did not produce any data yet...")
                self.log(
                    "  To debug, enter the VM and run 'systemctl status backdoor.service'."
                )
            else:
                raise RuntimeError("Shell did not start in time")

            while True:
                chunk = self.shell.recv(1024)
                if len(chunk) == 0:
                    raise RuntimeError("Shell disconnected")
                self.log(f"Guest shell says: {chunk!r}")
                # NOTE: for this to work, nothing must be printed after this line!
                if b"Spawning backdoor root shell..." in chunk:
                    break

            toc = time.time()

            self.log("connected to guest root shell")
            self.log(f"(connecting took {toc - tic:.2f} seconds)")
            self.connected = True

    @contextmanager
    def _managed_screenshot(self) -> Generator[Path]:
        """
        Take a screenshot and yield the screenshot filepath.
        The file will be deleted when leaving the generator.
        """
        with tempfile.TemporaryDirectory() as tmpdir:
            screenshot_path: Path = Path(tmpdir) / "ppm"
            self.send_monitor_command(f"screendump {screenshot_path}")
            yield screenshot_path

    def screenshot(self, filename: str) -> None:
        """
        Take a picture of the display of the virtual machine, in PNG format.
        The screenshot will be available in the derivation output.
        """
        if "." not in filename:
            filename += ".png"
        if "/" not in filename:
            filename = os.path.join(self.out_dir, filename)

        with self.nested(
            f"making screenshot {filename}",
            {"image": os.path.basename(filename)},
        ):
            with self._managed_screenshot() as screenshot_path:
                ret = subprocess.run(
                    f"pnmtopng '{screenshot_path}' > '{filename}'", shell=True
                )
                if ret.returncode != 0:
                    raise MachineError(
                        f"Cannot convert screenshot (pnmtopng returned code {ret.returncode})"
                    )

    def get_screen_text_variants(self) -> list[str]:
        """
        Return a list of different interpretations of what is currently
        visible on the machine's screen using optical character
        recognition. The number and order of the interpretations is not
        specified and is subject to change, but if no exception is raised at
        least one will be returned.

        ::: {.note}
        This requires [`enableOCR`](#test-opt-enableOCR) to be set to `true`.
        :::
        """
        with self._managed_screenshot() as screenshot_path:
            return perform_ocr_variants_on_screenshot(screenshot_path)

    def get_screen_text(self) -> str:
        """
        Return a textual representation of what is currently visible on the
        machine's screen using optical character recognition.

        ::: {.note}
        This requires [`enableOCR`](#test-opt-enableOCR) to be set to `true`.
        :::
        """
        with self._managed_screenshot() as screenshot_path:
            return perform_ocr_on_screenshot(screenshot_path)

    def wait_for_text(
        self, regex: str, timeout: Duration = dt.timedelta(minutes=15)
    ) -> None:
        """
        Wait until the supplied regular expressions matches the textual
        contents of the screen by using optical character recognition (see
        `get_screen_text` and `get_screen_text_variants`).

        ::: {.note}
        This requires [`enableOCR`](#test-opt-enableOCR) to be set to `true`.
        :::
        """
        _warn_if_numeric_duration(timeout, "wait_for_text")

        def screen_matches(last_try: bool) -> bool:
            variants = self.get_screen_text_variants()
            for text in variants:
                if re.search(regex, text) is not None:
                    return True

            if last_try:
                self.log(f"Last OCR attempt failed. Text was: {variants}")

            return False

        with self.nested(f"waiting for {regex} to appear on screen"):
            retry(screen_matches, as_timedelta(timeout))

    def wait_for_console_text(
        self, regex: str, timeout: Duration | None = None
    ) -> None:
        """
        Wait until the supplied regular expressions match a line of the
        serial console output.
        This method is useful when OCR is not possible or inaccurate.

        When this method returns, the console output that includes the match has already become part of get_console_log().
        """
        _warn_if_numeric_duration(timeout, "wait_for_console_text")
        # Buffer the console output, this is needed
        # to match multiline regexes.
        console = io.StringIO()

        def console_matches(_last_try: bool, block: bool = False) -> bool:
            nonlocal console
            try:
                while True:
                    # This will return as soon as possible and
                    # sleep 1 second.
                    console.write(self.last_lines.get(block=block))
                    console.seek(0)
                    matches = re.search(regex, console.read())
                    if matches is not None:
                        return True
            except queue.Empty:
                return False

        with self.nested(f"waiting for {regex} to appear on console"):
            if timeout is not None:
                retry(console_matches, as_timedelta(timeout))
            else:
                console_matches(False, block=True)

    def get_console_log(self) -> str:
        """
        Get the full console output from the machine since boot.
        Returns all serial console output as a single string.
        """
        return "\n".join(self.full_console_log)

    def send_key(
        self,
        key: str,
        delay: Duration | None = dt.timedelta(milliseconds=10),
        log: bool | None = True,
    ) -> None:
        """
        Simulate pressing keys on the virtual keyboard, e.g.,
        `send_key("ctrl-alt-delete")`.

        Please also refer to the QEMU documentation for more information on the
        input syntax: https://en.wikibooks.org/wiki/QEMU/Monitor#sendkey_keys
        """
        _warn_if_numeric_duration(delay, "send_key")
        key = CHAR_TO_KEY.get(key, key)
        context = self.nested(f"sending key {repr(key)}") if log else nullcontext()
        with context:
            self.send_monitor_command(f"sendkey {key}")
            if delay is not None:
                time.sleep(as_seconds(delay))

    def send_console(self, chars: str) -> None:
        r"""
        Send keys to the kernel console. This allows interaction with the systemd
        emergency mode, for example. Takes a string that is sent, e.g.,
        `send_console("\n\nsystemctl default\n")`.
        """
        assert self.process
        assert self.process.stdin
        self.process.stdin.write(chars.encode())
        self.process.stdin.flush()

    def start(self, allow_reboot: bool = False) -> None:
        """
        Start the virtual machine. This method is asynchronous --- it does
        not wait for the machine to finish booting.
        """
        if self.booted:
            return

        self.log("starting vm")

        def clear(path: Path) -> Path:
            if path.exists():
                path.unlink()
            return path

        def create_socket(path: Path) -> socket.socket:
            s = socket.socket(family=socket.AF_UNIX, type=socket.SOCK_STREAM)
            s.bind(str(path))
            s.listen(1)
            return s

        monitor_socket = create_socket(clear(self.monitor_path))
        shell_socket = create_socket(clear(self.shell_path))
        self.process = self.start_command.run(
            self.state_dir,
            self.shared_dir,
            self.monitor_path,
            self.qmp_path,
            self.shell_path,
            allow_reboot,
            self.efi_vars_path,
            self.vsock_guest,
        )

        def accept_or_fail(sock: socket.socket, name: str) -> socket.socket:
            """Accept a connection on a socket, polling the status to check
            if the QEMU process is still alive. Without this, socket.accept()
            would block forever if QEMU exits before connecting.
            """
            assert self.process
            while True:
                readable, _, _ = select.select([sock], [], [], 1.0)
                if readable:
                    conn, _ = sock.accept()
                    return conn
                rc = self.process.poll()
                if rc is not None:
                    output = ""
                    if self.process.stdout:
                        output = self.process.stdout.read().decode(errors="ignore")
                    raise MachineError(
                        f"QEMU process exited with code {rc} before connecting to {name} socket.\n{output}"
                    )

        self.monitor = accept_or_fail(monitor_socket, "monitor")
        self.shell = accept_or_fail(shell_socket, "shell")
        self.qmp_client = QMPSession.from_path(self.qmp_path)

        # Store last serial console lines for use
        # of wait_for_console_text
        self.last_lines: Queue = Queue()
        # Re-initialize (if this is not the first start)
        self.full_console_log: list[str] = []

        def process_serial_output() -> None:
            assert self.process
            assert self.process.stdout
            for _line in self.process.stdout:
                # Ignore undecodable bytes that may occur in boot menus
                line = _line.decode(errors="ignore").replace("\r", "").rstrip()
                self.full_console_log.append(line)
                # Put on queue after adding to full_console_log to guarantee ordering
                self.last_lines.put(line)
                self.log_serial(line)

        self.serial_thread = threading.Thread(target=process_serial_output)
        self.serial_thread.start()

        self.wait_for_monitor_prompt()

        self.pid = self.process.pid
        self.booted = True

        self.log(f"QEMU running (pid {self.pid})")

    def shutdown(self) -> None:
        """
        Shut down the machine, waiting for the VM to exit.
        """
        if not self.booted:
            return

        assert self.shell
        self.shell.send(b"poweroff\n")
        self.wait_for_shutdown()

    def crash(self) -> None:
        """
        Simulate a sudden power failure, by telling the VM to exit immediately.
        """
        if not self.booted:
            return

        self.log("forced crash")
        self.send_monitor_command("quit")
        self.wait_for_shutdown()

    def reboot(self) -> None:
        """Press Ctrl+Alt+Delete in the guest.

        Prepares the machine to be reconnected which is useful if the
        machine was started with `allow_reboot = True`
        """
        self.send_key("ctrl-alt-delete")
        self.connected = False

    def wait_for_x(self, timeout: Duration = dt.timedelta(minutes=15)) -> None:
        """
        Wait until it is possible to connect to the X server.
        """
        _warn_if_numeric_duration(timeout, "wait_for_x")

        def check_x(_last_try: bool) -> bool:
            cmd = (
                "journalctl -b SYSLOG_IDENTIFIER=systemd | "
                + 'grep "Reached target Current graphical"'
            )
            status, _ = self.execute(cmd)
            if status != 0:
                return False
            status, _ = self.execute("[ -e /tmp/.X11-unix/X0 ]")
            return status == 0

        with self.nested("waiting for the X11 server"):
            retry(check_x, as_timedelta(timeout))

    def get_window_names(self) -> list[str]:
        return self.succeed(
            r"xwininfo -root -tree | sed 's/.*0x[0-9a-f]* \"\([^\"]*\)\".*/\1/; t; d'"
        ).splitlines()

    def wait_for_window(
        self, regexp: str, timeout: Duration = dt.timedelta(minutes=15)
    ) -> None:
        """
        Wait until an X11 window has appeared whose name matches the given
        regular expression, e.g., `wait_for_window("Terminal")`.
        """
        _warn_if_numeric_duration(timeout, "wait_for_window")
        pattern = re.compile(regexp)

        def window_is_visible(last_try: bool) -> bool:
            names = self.get_window_names()
            if last_try:
                self.log(
                    f"Last chance to match {regexp} on the window list,"
                    + " which currently contains: "
                    + ", ".join(names)
                )
            return any(pattern.search(name) for name in names)

        with self.nested("waiting for a window to appear"):
            retry(window_is_visible, as_timedelta(timeout))

    def forward_port(self, host_port: int = 8080, guest_port: int = 80) -> None:
        """
        Forward a TCP port on the host to a TCP port on the guest.
        Useful during interactive testing.
        """
        self.send_monitor_command(f"hostfwd_add tcp::{host_port}-:{guest_port}")

    def block(self) -> None:
        """
        Simulate unplugging the Ethernet cable that connects the machine to
        the other machines.
        This happens by shutting down eth1 (the multicast interface used to talk
        to the other VMs). eth0 is kept online to still enable the test driver
        to communicate with the machine.
        """
        self.send_monitor_command("set_link virtio-net-pci.1 off")

    def unblock(self) -> None:
        """
        Undo the effect of `block`.
        """
        self.send_monitor_command("set_link virtio-net-pci.1 on")

    def release(self) -> None:
        if self.pid is None:
            return
        self.logger.info(f"kill QemuMachine (pid {self.pid})")
        assert self.process
        assert self.shell
        assert self.monitor
        assert self.serial_thread

        self.process.terminate()
        self.shell.close()
        self.monitor.close()
        self.serial_thread.join()

        if self.qmp_client:
            self.qmp_client.close()

    def switch_root(self) -> None:
        """
        Transition from stage 1 to stage 2. This requires the
        machine to be configured with `testing.initrdBackdoor = true`
        and `boot.initrd.systemd.enable = true`.
        """
        self.wait_for_unit("initrd.target")
        self.execute(
            "systemctl isolate --no-block initrd-switch-root.target 2>/dev/null >/dev/null",
            check_return=False,
            check_output=False,
        )
        self.connected = False
        self.connect()

    def dump_efi_vars(self) -> None:
        for var in self.read_efi_vars():
            var.print()

    def read_efi_vars(self) -> list[EfiVariable]:
        config = self.efi_vars.read_content()
        if not config:
            return []

        out = []
        for vendor, variables in config.items():
            for name, v in variables.items():
                out.append(v)

        return out

    def create_efi_vars(self) -> None:
        self.efi_vars.create_empty()

    def write_efi_vars(self, add: list[EfiVariable]) -> None:
        self.efi_vars.write(add)


class NspawnMachine(BaseMachine):
    """
    A handle to a systemd-nspawn container machine with this name, that also
    knows how to manage the machine lifecycle with the help of a start script / command.
    """

    start_command: str
    tmp_dir: Path
    process: subprocess.Popen | None
    pid: int | None

    machine_sock_path: Path
    machine_sock: socket.socket | None
    notify_thread: threading.Thread | None

    @staticmethod
    def machine_name_from_start_command(start_command: str) -> str:
        match = re.search("run-(.+)-nspawn", os.path.basename(start_command))
        assert match is not None, f"Could not extract node name from {start_command}"
        return match.group(1)

    def __init__(
        self,
        out_dir: Path,
        name: str | None,
        start_command: str,
        tmp_dir: Path,
        logger: AbstractLogger,
        callbacks: list[Callable] | None = None,
        keep_machine_state: bool = False,
    ):
        # TODO: don't compute `name` from `start_command` path, instead thread it down explicitly.
        # See analogous TODO in `QemuStartCommand::machine_name`.
        super().__init__(
            out_dir=out_dir,
            name=name or self.machine_name_from_start_command(start_command),
            logger=logger,
            callbacks=callbacks,
            tmp_dir=tmp_dir,
            keep_machine_state=keep_machine_state,
        )

        self.start_command = start_command
        self.process = None
        self.notify_thread = None
        # State maintained by the notify-socket drainer thread (see
        # `_drain_notify_socket`). Guarded by `_notify_lock`.
        self._notify_lock = threading.Lock()
        self._notify_ready = False
        self._notify_leader_pid: int | None = None

        self.machine_sock_path = self.tmp_dir / f"{self.name}-nspawn.sock"

    def ssh_backdoor_command(self) -> str:
        # documented in systemd-ssh-generator(8) and https://systemd.io/CONTAINER_INTERFACE/
        socket_path = f"/run/systemd/nspawn/unix-export/{self.name}/ssh"
        proxy_cmd = f"socat - UNIX-CLIENT:{socket_path}"
        return f'ssh -o User=root -o ProxyCommand="{proxy_cmd}" bash'

    def release(self) -> None:
        if self.process is None:
            return

        if self.machine_sock:
            self.machine_sock.close()

        self.logger.info(f"kill NspawnMachine (pid {self.process.pid})")
        self.process.terminate()
        # Wait for the wrapper to finish its context-manager cleanups
        # (veth/bridge/netns teardown) before returning, so the driver's
        # subsequent vlan teardown does not race against it.
        try:
            self.process.wait(timeout=30)
        except subprocess.TimeoutExpired:
            self.logger.error(
                f"NspawnMachine {self.name} (pid {self.process.pid}) did not exit after SIGTERM; sending SIGKILL"
            )
            self.process.kill()
            self.process.wait()
        self.process = None

    def is_up(self) -> bool:
        return self.process is not None

    def _drain_notify_socket(self) -> None:
        """Continuously drain the container's `sd_notify` socket (NOTIFY_SOCKET)
        for the whole lifetime of the container, recording readiness and the
        leader PID as they arrive.

        Draining must not stop after boot: the container's PID 1 re-sends
        `READY=1` on every `systemctl daemon-reexec` (the same Manager.Reexecute
        that switch-to-configuration issues on a systemd change). If nothing
        reads the socket, its receive buffer fills and PID 1 blocks in
        `sendmsg()` to NOTIFY_SOCKET while re-executing -- it never finishes
        re-initializing, and every later `systemctl` call inside the container
        hangs or fails with `Transport endpoint is not connected`.
        """
        assert self.machine_sock is not None
        sock = self.machine_sock
        proc = self.process
        assert proc is not None
        # Bound the thread to the container's lifetime: on
        # `wait_for_shutdown()` only non-None `proc.poll()` ends the loop.
        # On exit of PID 1, any datagrams still queued are stale, so drop them.
        while proc.poll() is None:
            try:
                # Block (with a timeout so we notice the container exiting)
                # rather than busy-poll; we just need to keep the buffer empty.
                sock.settimeout(0.5)
                data, _ = sock.recvfrom(4096)
            except (TimeoutError, BlockingIOError):
                continue
            except OSError:
                break
            ready = False
            leader_pid = None
            for line in data.decode(errors="replace").splitlines():
                if line == "READY=1":
                    ready = True
                if line.startswith("X_NSPAWN_LEADER_PID="):
                    leader_pid = int(line.split("=")[1])
            if ready or leader_pid is not None:
                with self._notify_lock:
                    if ready:
                        self._notify_ready = True
                    if leader_pid is not None:
                        self._notify_leader_pid = leader_pid

    @cached_property
    def get_systemd_process(self) -> int:
        """Block until startup is complete and return the PID of the container's systemd process.

        Readiness and the leader PID are reported over NOTIFY_SOCKET, which is
        drained by `_drain_notify_socket` (started in `start()`); we just wait
        for that thread to record both.
        """
        assert self.process is not None

        start_time = time.monotonic()
        last_warning = start_time
        delay = 0.01
        max_delay = 0.5

        # Poll the socket until we have the container leader PID
        while True:
            if self.process.poll() is not None:
                raise MachineError("systemd-nspawn process exited unexpectedly")

            with self._notify_lock:
                is_ready = self._notify_ready
                container_pid = self._notify_leader_pid
            if is_ready and container_pid is not None:
                return container_pid

            # Print periodic warnings every 10s so the user knows we aren't deadlocked
            now = time.monotonic()
            if now - last_warning > 10.0:
                self.log(
                    f"still waiting for container '{self.name}' to reach ready state..."
                )
                last_warning = now

            time.sleep(delay)
            delay = min(delay * 2, max_delay)

    def _execute(
        self,
        command: str,
        check_return: bool = True,
        check_output: bool = True,
        timeout: dt.timedelta | None = dt.timedelta(minutes=15),
    ) -> tuple[int, str]:
        self.start()

        container_pid = self.get_systemd_process
        nsenter = shutil.which("nsenter")
        assert nsenter is not None

        # Sourcing /etc/profile on every call of `_execute` ensures a correct shell
        # environment (correct PATH, etc.). This is slower than the QEMU version.
        #
        # NOTE If the test calls switch-to-configuration (with a differently configured specialization)
        # this will use the /etc/profile of the new specialisation while `QemuMachine` nodes
        # will continue to use the original /etc/profile.
        command = f"set -eo pipefail; USER=root HOME=/root source /etc/profile; set -u; {command}"

        cp = subprocess.run(
            [
                nsenter,
                "--target",
                str(container_pid),
                "--mount",
                "--uts",
                "--ipc",
                "--net",
                "--pid",
                "--cgroup",
                "/bin/sh",
                "-c",
                command,
            ],
            env={},
            timeout=timeout.total_seconds() if timeout is not None else None,
            stdout=subprocess.PIPE,
            text=True,
        )
        return (cp.returncode, cp.stdout)

    def _stream_journal(self) -> None:
        assert self.process is not None, "Container not started"
        journal_path = self.state_dir / "var/log/journal"

        # Grab a reference to the process here so we can continue polling
        # the container process to see if it has exited.
        proc = self.process

        # 1. Wait for the directory to actually be created by the container
        self.log(f"Waiting for journal at {journal_path}...")
        warn_after = 10
        attempts = 0
        while not journal_path.exists():
            if proc.poll() is not None:
                self.log(f"Error: Journal directory {journal_path} never appeared.")
                return
            time.sleep(1)
            attempts += 1
            if attempts == warn_after:
                self.log(f"Still waiting for journal at {journal_path}...")

        # 2. Start the journalctl process
        # Using a loop here handles cases where journalctl might exit unexpectedly
        while proc.poll() is None:  # While the container is still running
            with subprocess.Popen(
                [
                    "journalctl",
                    "--follow",
                    f"--directory={journal_path}",
                    "--lines=all",
                    "--output=short-monotonic",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,  # Line buffered.
            ) as log_proc:
                assert log_proc.stdout is not None, (
                    "Failed to capture journalctl output"
                )
                try:
                    for line in iter(log_proc.stdout.readline, ""):
                        if line:
                            self.log_serial(line.rstrip())
                        if proc.poll() is not None:
                            break
                except Exception as e:
                    self.log(f"Error while reading journalctl output: {e}")
                finally:
                    log_proc.terminate()
                    log_proc.wait()

            # If we reach here, journalctl stopped while the container is still running.
            # Wait a moment before retrying to avoid CPU pegging if something is wrong.
            if proc.poll() is None:
                time.sleep(1)

    def start(self) -> None:
        """
        Start the systemd-nspawn container. This method is asynchronous --- it does
        not wait for the container to finish booting.
        """
        if self.process is not None:
            return

        if self.machine_sock_path is not None and self.machine_sock_path.exists():
            self.machine_sock_path.unlink()

        self.machine_sock = socket.socket(family=socket.AF_UNIX, type=socket.SOCK_DGRAM)
        self.machine_sock.bind(str(self.machine_sock_path))

        self.process = subprocess.Popen(
            [self.start_command],
            cwd=self.state_dir,
            env={
                "RUN_NSPAWN_ROOT_DIR": str(self.state_dir),
                "RUN_NSPAWN_SHARED_DIR": str(self.shared_dir),
                "NOTIFY_SOCKET": self.machine_sock_path.as_posix(),
            },
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )

        self.log(f"systemd-nspawn running (pid {self.process.pid})")

        # Keep the notify socket drained for the container's whole lifetime, so
        # PID 1 never blocks re-sending `READY=1` on `daemon-reexec`.
        self.notify_thread = threading.Thread(
            target=self._drain_notify_socket, daemon=True
        )
        self.notify_thread.start()

        journal_thread = threading.Thread(target=self._stream_journal, daemon=True)
        journal_thread.start()

    def shutdown(self) -> None:
        """
        Shut down the container, waiting for it to exit.
        """
        if self.process is None:
            return
        self.systemctl("poweroff")
        self.wait_for_shutdown()

    def wait_for_shutdown(self) -> None:
        """
        Wait for the container to power off. This does *not* initiate a shutdown;
        that's usually done via `shutdown()`.
        """
        if self.process is None:
            return

        with self.nested("waiting for the container to power off"):
            self.process.wait()
            self.process = None


class KernelMachine(BaseMachine):
    """A handle to a multikernel instance, an independent kernel that runs on
    offlined CPUs of a host machine.

    The driver process can never manage such an instance itself: it runs in the
    Nix build sandbox, without privileges and without a `/sys` of its own. Every
    lifecycle step is therefore a shell command on `host`, the machine that runs
    the multikernel kernel. `host` is another machine of the same test, or the
    local machine under `driverInteractive`.

    An instance only has a loopback network. There is no route from the driver
    to the instance, none to its host and none to a sibling instance, so
    anything that needs an IP path to the instance is unavailable.
    """

    host: BaseMachine
    instance_id: int
    kernel: str
    initrd: str | None
    cmdline: str
    cpus: str | None
    cpu_count: int | None
    memory: str

    # Paths on the host, not in the driver.
    host_dir: str
    console_path: str

    created: bool
    booted: bool

    def __init__(
        self,
        out_dir: Path,
        name: str,
        host: BaseMachine,
        instance_id: int,
        kernel: str,
        tmp_dir: Path,
        logger: AbstractLogger,
        initrd: str | None = None,
        cmdline: str = "",
        cpus: str | None = None,
        cpu_count: int | None = 1,
        memory: str = "1G",
        callbacks: list[Callable] | None = None,
        keep_machine_state: bool = False,
    ) -> None:
        super().__init__(
            out_dir=out_dir,
            name=name,
            logger=logger,
            callbacks=callbacks,
            tmp_dir=tmp_dir,
            keep_machine_state=keep_machine_state,
        )

        self.host = host
        self.instance_id = instance_id
        self.kernel = kernel
        self.initrd = initrd
        self.cmdline = cmdline
        self.cpus = cpus
        self.cpu_count = cpu_count
        self.memory = memory

        self.host_lock = host_lock(host.name)
        self.host_dir = f"/tmp/multikernel-{self.name}"
        self.console_path = f"{self.host_dir}/console.log"
        self.connected = False

        self.created = False
        self.booted = False
        # Makes the marker of every command of this instance unique.
        self.command_counter = 0

    def ssh_backdoor_command(self) -> str:
        raise MachineError(
            f"multikernel instance {self.name} has no SSH backdoor: the driver "
            "sends ssh to a unix socket that it holds, and an instance gives it "
            "no socket. The console and the vsock transport of the instance both "
            "end on its multikernel host, the console already carries the "
            "backdoor shell, and the vsock transport needs a socket option that "
            "ssh does not set"
        )

    def is_up(self) -> bool:
        return self.booted

    def status(self) -> str:
        """Status the host kernel reports for the instance.

        This is one of the values of `INSTANCE_STATUSES`, or `gone` while the
        instance does not exist: the status file of an instance is removed with
        the instance itself, so a missing file is a state of the instance and
        not an error of this call.
        """
        path = shlex.quote(status_path(self.name))
        _, output = self.host.execute(
            f"cat {path} 2>/dev/null || echo gone", check_return=False
        )
        return output.strip()

    def connect(self) -> None:
        """Wait until the backdoor of the instance reads its console.

        A console keeps nothing for a reader that is not there yet, so a
        command written before this returns is lost. This is the counterpart
        of the handshake that a QEMU machine does on its backdoor socket.
        """
        if self.connected:
            return
        wait_for_backdoor(self.host, self.instance_id, self.console_path)
        self.connected = True

    def start(self) -> None:
        """
        Create the instance, load its kernel and boot it. This waits for the
        instance to report the `active` status, which the kernel sets before the
        userspace of the instance is up.
        """
        if self.created:
            return

        with self.host_lock, self.nested(f"starting multikernel instance {self.name}"):
            create_instance(
                self.host,
                self.name,
                cpus=self.cpus,
                cpu_count=self.cpu_count,
                memory=self.memory,
            )
            self.created = True
            load_kernel(
                self.host,
                instance_id=self.instance_id,
                kernel=self.kernel,
                initrd=self.initrd,
                cmdline=self.cmdline,
            )
            # Capture the console before the instance boots, so that no boot
            # output is lost and so that `_execute` has a reader on the TTY.
            instance_console(self.host, self.instance_id, self.console_path)
            exec_instance(self.host, self.name)
            wait_for_instance(self.host, self.name)
            # `active` says that the host gave the CPUs of the instance to its
            # kernel, not that the kernel came up. Wait for the console to
            # carry the boot, so that an instance that dies before its init
            # reports the boot rather than a timeout of the backdoor.
            wait_for_console_boot(self.host, self.instance_id, self.console_path)
            self.booted = True

    def get_console_log(self) -> str:
        """Get everything the instance printed on its console so far."""
        with self.host_lock:
            return self.host.succeed(f"cat {shlex.quote(self.console_path)}")

    def _execute(
        self,
        command: str,
        check_return: bool = True,
        check_output: bool = True,
        timeout: dt.timedelta | None = dt.timedelta(minutes=15),
    ) -> tuple[int, str]:
        """
        Run a command through the console of the instance.

        The driver cannot talk to the TTY itself, so both directions go through
        the host: the command goes into the console FIFO of the instance
        there, and the answer is read from the console capture that `start`
        set up. Both ends belong to the one descriptor the capture holds,
        because an `mktty` binding is a property of a descriptor.

        The instance answers between two markers that are unique per command.
        A marker only counts when a newline follows it, so the copy of the
        markers that a console with echo enabled sends back, which is a single
        line, is never mistaken for an answer.
        """
        with self.host_lock:
            return self._execute_mktty(command, check_return, check_output, timeout)

    def _execute_mktty(
        self,
        command: str,
        check_return: bool,
        check_output: bool,
        timeout: dt.timedelta | None,
    ) -> tuple[int, str]:
        """Body of `_execute`, run while the lock of the host is held."""
        self.start()
        self.connect()

        self.command_counter += 1
        marker = f"--mktty-{self.name}-{self.command_counter}"
        begin = f"{marker}-begin--"
        end = f"{marker}-end--"

        fifo = shlex.quote(console_input_fifo(self.instance_id))
        log = shlex.quote(self.console_path)

        # Read the capture from where it stands now, so that neither the boot
        # output nor the answer of an earlier command is searched again.
        offset = int(self.host.succeed(f"stat -c %s {log}").strip())

        line = (
            f"printf '%s\\n' {shlex.quote(begin)}; "
            f"{backdoor_command(command, timeout)}; "
            f"printf '%s%s\\n' {shlex.quote(end)} \"${{PIPESTATUS[0]}}\""
        )
        self.host.succeed(f"printf '%s\\n' {shlex.quote(line)} > {fifo}")

        if not check_output:
            return (-2, "")

        # The console of an instance carries everything the instance writes:
        # the error output of the command as well as the messages of its
        # kernel. Anchor the answer on the end marker alone and read the line
        # right before it, so that such a line cannot break the frame. `base64`
        # writes nothing before the command has closed its output, so the
        # answer is always the last line before the marker.
        pattern = re.compile(
            r"(?:^|\n)([A-Za-z0-9+/=]*)\r?\n" + re.escape(end) + r"(\d+)\r?\n"
        )

        # The wrapped command carries the timeout of the caller, so what is
        # bounded here is only the transport around it.
        deadline = (
            None
            if timeout is None
            else time.monotonic()
            + timeout.total_seconds()
            + MKTTY_TRANSPORT_SLACK.total_seconds()
        )

        # An instance that is gone answers nothing, so read its status while
        # the wait runs. Without this a command that carries no timeout -- what
        # `succeed` and `fail` send -- waits for an answer that can no longer
        # come, and the test reports the timeout of the whole run rather than
        # the instance.
        next_liveness_check = time.monotonic() + MKTTY_LIVENESS_INTERVAL.total_seconds()

        while True:
            _, capture = self.host.execute(f"tail -c +{offset + 1} {log}")
            match = pattern.search(capture)
            if match is not None:
                break
            if deadline is not None and time.monotonic() > deadline:
                raise MachineError(
                    f"multikernel instance {self.name} did not answer on "
                    f"{console_input_fifo(self.instance_id)} for command: "
                    f"{command}\nits console holds:\n{capture}"
                )
            if time.monotonic() > next_liveness_check:
                status = self.status()
                if status != "active":
                    raise MachineError(
                        f"multikernel instance {self.name} is {status}, so it "
                        f"cannot answer the command: {command}\n"
                        f"its console holds:\n{capture}"
                    )
                next_liveness_check = (
                    time.monotonic() + MKTTY_LIVENESS_INTERVAL.total_seconds()
                )
            time.sleep(MKTTY_POLL_INTERVAL.total_seconds())

        output = base64.b64decode(match.group(1))

        if not check_return:
            return (-1, output.decode())

        return (int(match.group(2)), output.decode(errors="replace"))

    def _execute_vsock(
        self,
        command: str,
        check_return: bool = True,
        check_output: bool = True,
        timeout: dt.timedelta | None = dt.timedelta(minutes=15),
    ) -> tuple[int, str]:
        """
        Run a command over `AF_VSOCK`, on the context ID of the instance.

        This transport does not exist yet. The multikernel VSOCK transport is
        not selected automatically: before they connect, both ends must set the
        socket option `SO_VM_SOCKETS_TRANSPORT` of level `SOL_VSOCK` to
        `VSOCK_TRANSPORT_MULTIKERNEL`. That makes the transport unusable until
        the backdoor of the instance sets the option as well, so the console
        transport of `_execute` stays the one that works for every instance.
        """
        raise NotImplementedError(
            "the multikernel VSOCK transport needs both ends to set "
            "SO_VM_SOCKETS_TRANSPORT"
        )

    def copy_from_host(self, source: str, target: str) -> None:
        """
        Copy a file from the driver into the instance.

        Unlike `QemuMachine`, this pipes the file over the shell. The
        `/tmp/shared` directory of the other backends is a mount of a driver
        directory into a virtual machine, and an instance shares the machine of
        its host without such a mount.
        """
        self.copy_from_host_via_shell(source, target)

    def copy_from_machine(self, source: str, target_dir: str = "") -> None:
        """
        Copy a single file from the instance to a path relative to `$out`.

        Like `copy_from_host`, this goes over the shell instead of
        `/tmp/shared`. Directories are not supported.
        """
        src = Path(source)
        target = self.out_dir / target_dir / src.name
        target.parent.mkdir(exist_ok=True, parents=True)
        content = self.succeed(make_command(["base64", "-w", "0", src]))
        target.write_bytes(base64.b64decode(content))

    def shutdown(self) -> None:
        """
        Shut the instance down, waiting for it to stop.
        """
        if not self.booted:
            return
        with self.host_lock:
            self.host.succeed(make_command(["kerf", "kill", self.name]))
            self.wait_for_shutdown()

    def wait_for_shutdown(self) -> None:
        """
        Wait for the instance to stop. This does *not* initiate a shutdown;
        that's usually done via `shutdown()`.
        """
        if not self.booted:
            return

        with (
            self.host_lock,
            self.nested("waiting for the multikernel instance to power off"),
        ):
            path = shlex.quote(status_path(self.name))
            self.host.wait_until_succeeds(
                f'test "$(cat {path} 2>/dev/null || true)" != active'
            )
            self.booted = False

    def release(self) -> None:
        """
        Stop the instance and give its CPUs and its memory back to the host.
        """
        if not self.created:
            return
        with self.host_lock:
            stop_instance(self.host, self.name)
            self.created = False
            self.booted = False


class MachineDeprecationWrapper:
    def __init__(self, msg: str, machine: QemuMachine | NspawnMachine | KernelMachine):
        self.msg = msg
        self.machine = machine

    def __getattribute__(self, name: str):
        if name in ("msg", "machine"):
            return object.__getattribute__(self, name)
        typename = self.machine.__class__.__name__
        warnings.warn(
            f"invoking '{typename}.{name}' is deprecated: {self.msg}",
        )
        return self.machine.__getattribute__(name)
