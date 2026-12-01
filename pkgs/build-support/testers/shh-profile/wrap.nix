# Run the commands of a systemd service through `shh run`.
{
  lib,
  writeShellScript,
  shh,
}:
{
  mode,
  dataDir,
}:
let
  # The script, not the command line, refers to the variables, so that
  # systemd does not expand them, with or without the `:` prefix.
  # `$BASHPID` makes the file unique when a command runs more than one
  # time in one invocation, such as `ExecReload`.
  script = writeShellScript "shh-run" ''
    data=$1
    shift
    exec ${lib.getExe shh} run -m ${mode} -p "${dataDir}/$data-$INVOCATION_ID-$BASHPID" -- "$@"
  '';

  # The settings of `serviceConfig` that contain commands.
  commandKeys = [
    "ExecCondition"
    "ExecStartPre"
    "ExecStart"
    "ExecStartPost"
    "ExecReload"
    "ExecStop"
    "ExecStopPost"
  ];

  wrapCommand =
    unit: key: index: command:
    let
      prefix = builtins.head (builtins.match "([-@:+!|]*).*" command);
      # `builtins.match` drops the string context, `builtins.substring` keeps
      # it. Without the context, the store paths in the command are not in
      # the closure of the unit.
      rest = builtins.substring (builtins.stringLength prefix) (-1) command;
      has = lib.hasInfix;
    in
    # An empty command resets the list.
    if command == "" then
      command
    # systemd runs these commands without the sandbox, thus they do not show
    # what the sandbox must allow.
    else if has "+" prefix then
      command
    else if has "@" prefix || has "|" prefix then
      throw "testers.shhProfile: the command `${command}` in `${key}` of `${unit}` has the prefix `@` or `|`, which `shh run` does not support"
    else
      "${prefix}${script} ${unit}/${key}-${toString index} ${rest}";
in
{
  inherit script commandKeys;

  # The command settings of `serviceConfig`, with each command run through
  # `shh run`. Settings that the service does not set stay unset.
  wrapCommands =
    unit: serviceConfig:
    lib.genAttrs (lib.filter (key: serviceConfig.${key} or null != null) commandKeys) (
      key: lib.imap0 (wrapCommand unit key) (lib.toList serviceConfig.${key})
    );
}
