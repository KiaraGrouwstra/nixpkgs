"""Translate the output of `shh merge-profile-data` into `security.profile`.

Usage: translate.py MODE CAPABILITY_HEADER ORIGINALS_JSON DATA_DIR OUT_DIR

ORIGINALS_JSON maps `<node>` to `<unit>` to the `serviceConfig` of the unit.
DATA_DIR holds the output of shh at `<node>/<unit>`.
For each unit, the script writes to `OUT_DIR/<node>/<unit>/`:

- `shh.conf`: the directives that shh suggests.
- `profile.nix`: `security.capabilities` and `security.profile` from these
  directives.
- `unused.txt`: the access that the current configuration gives, but that the
  process did not use in the run.
"""

import json
import re
import sys
from pathlib import Path

START = re.compile(r"^-+ Start of suggested service options.*-+$")
END = re.compile(r"^-+ End of suggested service options.*-+$")

# The classes that `@system-service` does not contain.
OTHER_SYSCALL_CLASSES = {
    "clock",
    "cpu-emulation",
    "debug",
    "module",
    "mount",
    "obsolete",
    "raw-io",
    "reboot",
    "swap",
}

BOOL_FIELDS = [
    "writableExecutableMemory",
    "otherSystemCalls",
    "otherArchitectures",
    "otherProcesses",
    "systemInformation",
    "kernelTunables",
    "controlGroups",
    "resourceControl",
    "realtimeScheduling",
    "sharedTmp",
]

NOT_MEASURED_ALWAYS = [
    "writablePaths",
    "privilegedPrograms",
    "setuidFiles",
    "namespaces",
    "sharedIPC",
    "sharedFiles",
]

HOME_ORDER = ["none", "read", "write"]


def parse_shh(text):
    """Return the directives of shh as a map from name to list of values."""
    directives = {}
    inside = False
    for line in text.splitlines():
        line = line.strip()
        if START.match(line):
            inside = True
        elif END.match(line):
            inside = False
        elif inside and "=" in line:
            key, value = line.split("=", 1)
            directives.setdefault(key, []).append(value)
    return directives


def normalize(service_config):
    """Return a `serviceConfig` as a map from name to list of strings."""

    def strings(value):
        if value is None:
            return []
        if isinstance(value, bool):
            return ["true" if value else "false"]
        if isinstance(value, list):
            return [s for v in value for s in strings(v)]
        return [str(value)]

    return {key: strings(value) for key, value in service_config.items()}


def last(directives, key):
    values = directives.get(key, [])
    return values[-1] if values else None


def is_true(value):
    return value is not None and value.lower() in ("1", "yes", "true", "on")


def words(directives, key):
    """Return the items of a list setting; an empty value clears the list."""
    items = []
    for value in directives.get(key, []):
        if value == "":
            items = []
        else:
            items.extend(value.split())
    return items


def capability_set(directives, universe):
    allowed = None
    for value in directives.get("CapabilityBoundingSet", []):
        if value == "":
            allowed = set()
        elif value.startswith("~"):
            denied = set(value[1:].split())
            allowed = (universe if allowed is None else allowed) - denied
        else:
            allowed = (allowed or set()) | set(value.split())
    return universe if allowed is None else allowed


def translate(directives, universe, mode=None):
    """Return the `security.profile` fields that `directives` give.

    `mode` is the mode of shh for its directives, or `None` for the directives
    of a unit. A field is `None` when the mode of shh does not measure it.
    """
    from_shh = mode is not None
    dynamic_user = is_true(last(directives, "DynamicUser"))
    fields = {}

    protect_home = last(directives, "ProtectHome")
    if protect_home is not None and (is_true(protect_home) or protect_home == "tmpfs"):
        fields["home"] = "none"
    elif protect_home == "read-only" or dynamic_user:
        fields["home"] = "read"
    else:
        fields["home"] = "write"

    private_tmp = last(directives, "PrivateTmp")
    fields["sharedTmp"] = not (
        is_true(private_tmp) or private_tmp == "disconnected" or dynamic_user
    )

    families = words(directives, "RestrictAddressFamilies")
    if not directives.get("RestrictAddressFamilies") or any(
        f.startswith("~") for f in families
    ):
        fields["addressFamilies"] = "any"
    else:
        fields["addressFamilies"] = sorted(set(families) - {"none"})

    if is_true(last(directives, "PrivateDevices")):
        fields["devices"] = []
    elif from_shh:
        fields["devices"] = "some"
    elif last(directives, "DevicePolicy") in ("closed", "strict"):
        fields["devices"] = sorted(
            {entry.split()[0] for entry in directives.get("DeviceAllow", []) if entry}
        )
    else:
        fields["devices"] = "any"

    fields["writableExecutableMemory"] = not is_true(
        last(directives, "MemoryDenyWriteExecute")
    )

    native = last(directives, "SystemCallArchitectures") == "native"
    if from_shh and mode != "aggressive":
        # Only the aggressive mode of shh gives `SystemCallArchitectures`.
        native = True
    fields["otherArchitectures"] = not (
        native and is_true(last(directives, "LockPersonality"))
    )

    protect_proc = last(directives, "ProtectProc")
    proc_subset = last(directives, "ProcSubset")
    if from_shh and protect_proc is None:
        # shh can give no `ProtectProc` for a process that runs with it, for
        # example `snid` with `ProtectProc=invisible`.
        fields["otherProcesses"] = None
    else:
        fields["otherProcesses"] = protect_proc not in (
            "invisible",
            "ptraceable",
            "noaccess",
        )
    if from_shh and proc_subset is None:
        # shh gives no `ProcSubset` also when the process reads
        # `/proc/self`, which `ProcSubset` does not hide.
        fields["systemInformation"] = None
    else:
        fields["systemInformation"] = proc_subset != "pid"
    fields["kernelTunables"] = not is_true(last(directives, "ProtectKernelTunables"))
    protect_cgroups = last(directives, "ProtectControlGroups")
    fields["controlGroups"] = not (
        is_true(protect_cgroups) or protect_cgroups in ("private", "strict")
    )
    fields["realtimeScheduling"] = not is_true(last(directives, "RestrictRealtime"))

    filters = words(directives, "SystemCallFilter")
    if from_shh:
        if mode == "generic":
            fields["otherSystemCalls"] = None
            fields["resourceControl"] = None
        else:
            denied = {
                f.lstrip("~@").split(":")[0]
                for value in directives.get("SystemCallFilter", [])
                if value.startswith("~")
                for f in value.split()
            }
            fields["otherSystemCalls"] = not OTHER_SYSCALL_CLASSES <= denied
            fields["resourceControl"] = "resources" not in denied
    else:
        fields["otherSystemCalls"] = "@system-service" not in filters
        fields["resourceControl"] = not any(
            f.lstrip("~").split(":")[0] == "@resources"
            for f in filters
            if f.startswith("~")
        )

    fields["capabilities"] = sorted(capability_set(directives, universe))
    return fields


def nix_string(value):
    return json.dumps(value)


def render_profile(fields, not_measured):
    lines = ["{"]
    lines.append(
        "  security.capabilities = { "
        + "".join(f"{c} = true; " for c in fields["capabilities"])
        + "};"
    )
    lines.append("  security.profile = {")
    if fields["home"] != "none":
        lines.append(f"    home = {nix_string(fields['home'])};")
    families = fields["addressFamilies"]
    if families == "any":
        lines.append("    # The process made sockets of families that shh does not restrict.")
    elif families:
        lines.append(
            "    addressFamilies = { "
            + "".join(f"{f} = true; " for f in families)
            + "};"
        )
    if fields["devices"] == "some":
        lines.append("    # The process used devices. Set `devices` to them.")
    for field in BOOL_FIELDS:
        if fields[field]:
            lines.append(f"    {field} = true;")
    lines.append("  };")
    if not_measured:
        lines.append("  # Not measured: " + ", ".join(not_measured) + ".")
    lines.append("}")
    return "\n".join(lines) + "\n"


def describe(value):
    if isinstance(value, list):
        return "[ " + "".join(v + " " for v in value) + "]"
    return json.dumps(value)


def unused(original, used):
    """Return the lines for the fields where `original` gives more access."""
    lines = []

    def report(field, allowed, needed):
        lines.append(f"{field}: allowed {describe(allowed)}, used {describe(needed)}")

    if HOME_ORDER.index(original["home"]) > HOME_ORDER.index(used["home"]):
        report("home", original["home"], used["home"])

    for field in ["addressFamilies", "devices"]:
        allowed, needed = original[field], used[field]
        if allowed == needed or needed in ("any", "some"):
            continue
        if allowed in ("any", "some") or set(allowed) - set(needed):
            report(field, allowed, needed)

    for field in BOOL_FIELDS:
        if original[field] and used[field] is False:
            report(field, True, False)

    extra = sorted(set(original["capabilities"]) - set(used["capabilities"]))
    if extra:
        lines.append("capabilities: allowed but not used " + describe(extra))
    return lines


def main():
    mode, header, originals_json, data_dir, out_dir = sys.argv[1:]
    universe = set(
        re.findall(r"^#define (CAP_[A-Z_]+)\s+[0-9]+", Path(header).read_text(), re.M)
    )
    universe -= {"CAP_LAST_CAP"}
    originals = json.loads(Path(originals_json).read_text())
    for node, units in originals.items():
        for unit, service_config in units.items():
            text = (Path(data_dir) / node / unit).read_text()
            directives = parse_shh(text)
            used = translate(directives, universe, mode)
            original = translate(normalize(service_config), universe)
            # shh denies only the capabilities that it can see the use of.
            # Thus the suggestion keeps only the capabilities that the unit
            # had in the run.
            used["capabilities"] = sorted(
                set(used["capabilities"]) & set(original["capabilities"])
            )
            not_measured = NOT_MEASURED_ALWAYS + [
                field for field, value in used.items() if value is None
            ]
            target = Path(out_dir) / node / unit
            target.mkdir(parents=True)
            (target / "shh.conf").write_text(
                "".join(
                    f"{key}={value}\n"
                    for key, values in directives.items()
                    for value in values
                )
            )
            (target / "profile.nix").write_text(render_profile(used, not_measured))
            (target / "unused.txt").write_text(
                "".join(line + "\n" for line in unused(original, used))
            )


if __name__ == "__main__":
    main()
