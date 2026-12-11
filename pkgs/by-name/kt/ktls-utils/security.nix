# The capabilities and the sandbox profile that ktls-utils needs. This is a value
# for the `security` option of a service.
{
  capabilities.CAP_NET_ADMIN = true;
  profile.addressFamilies = {
    AF_INET = true;
    AF_INET6 = true;
    # The handshake requests of the kernel
    AF_NETLINK = true;
    AF_UNIX = true;
  };
}
