# Translates the output of `shh merge-profile-data` into `security.profile`.
# `testers.shhProfile` uses this; the tests call it on fixtures.
{
  lib,
  runCommand,
  python3,
  linuxHeaders,
}:
{
  name,
  mode,
  # A directory with the output of shh at `<node>/<unit>`.
  profileData,
  # `<node>.<unit>` is the `serviceConfig` of the unit.
  originals,
  passthru ? { },
}:
runCommand name
  {
    nativeBuildInputs = [ python3 ];
    originals = builtins.toJSON originals;
    passAsFile = [ "originals" ];
    inherit passthru;
  }
  ''
    python3 -I ${./translate.py} ${lib.escapeShellArgs [ mode ]} \
      ${linuxHeaders}/include/linux/capability.h \
      "$originalsPath" ${profileData} "$out"
  ''
