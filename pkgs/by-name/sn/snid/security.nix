# The capabilities and the sandbox profile that snid needs. The function
# returns a value for the `security` option of a service.
{ lib }:
{ listen }:
{
  capabilities.CAP_NET_BIND_SERVICE = true;
  profile = {
    addressFamilies = {
      AF_INET = true;
      AF_INET6 = true;
      # The backends in `unixDirectory`
      AF_UNIX = true;
    };
    # A socket that `listen` makes needs a writable directory.
    writablePaths = map (v: dirOf (lib.removePrefix "unix:" v)) (
      lib.filter (lib.hasPrefix "unix:") listen
    );
    # Clients connect to a socket that `listen` makes.
    sharedFiles = lib.any (lib.hasPrefix "unix:") listen;
    # Go raises the limit of open files when it starts.
    resourceControl = true;
  };
}
