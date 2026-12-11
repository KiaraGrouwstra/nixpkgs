# The capabilities and the sandbox profile that autopush-rs needs. This is a value
# for the `security` option of a service.
{
  capabilities = { };
  profile.addressFamilies = {
    AF_INET = true;
    AF_INET6 = true;
    AF_UNIX = true;
  };
}
