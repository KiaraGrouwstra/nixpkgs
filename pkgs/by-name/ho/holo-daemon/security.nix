# The capabilities and the sandbox profile that holo-daemon needs. The function
# returns a value for the `security` option of a service.
{ lib }:
{ settings }:
{
  # holod starts as root, and then changes to `settings.user` with the
  # network capabilities only.
  capabilities = {
    CAP_NET_ADMIN = true;
    CAP_NET_BIND_SERVICE = true;
    CAP_NET_RAW = true;
    # To change to `settings.user` and keep the capabilities.
    CAP_SETGID = true;
    CAP_SETPCAP = true;
    CAP_SETUID = true;
  };
  profile = {
    writablePaths = [
      (dirOf settings.database_path)
    ]
    ++ lib.optional settings.logging.file.enabled settings.logging.file.dir;
    addressFamilies = {
      AF_INET = true;
      AF_INET6 = true;
      # Interfaces and routes.
      AF_NETLINK = true;
      # IS-IS and VRRP.
      AF_PACKET = true;
      AF_UNIX = true;
    };
    # Settings of interfaces, for example forwarding.
    kernelTunables = true;
  };
}
