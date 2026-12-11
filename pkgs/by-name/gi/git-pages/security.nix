# The capabilities and the sandbox profile that git-pages needs. This is a value
# for the `security` option of a service.
{
  capabilities = { };
  profile = {
    addressFamilies = {
      AF_INET = true;
      AF_INET6 = true;
      AF_UNIX = true;
    };
    # Go raises the limit of open files when it starts.
    resourceControl = true;
  };
}
