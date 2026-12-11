# The capabilities and the sandbox profile that easytier needs. This is a value
# for the `security` option of a service.
{
  capabilities = {
    CAP_NET_ADMIN = true;
    CAP_NET_RAW = true;
  };
  profile = {
    devices."/dev/net/tun" = "rw";
    addressFamilies = {
      AF_INET = true;
      AF_INET6 = true;
      # `ip` and the routes of the virtual network device
      AF_NETLINK = true;
      # The `faketcp` transport
      AF_PACKET = true;
      AF_UNIX = true;
    };
    # It reads `/proc/net/dev`, `/proc/modules` and `/proc/sys/net`.
    systemInformation = true;
  };
}
