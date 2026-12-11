# The capabilities and the sandbox profile that trailbase needs. This is a value
# for the `security` option of a service.
{
  # Without SMTP settings, TrailBase runs `sendmail` from `PATH` to send email.
  # `security.capabilities` sets `NoNewPrivileges`, thus a setuid or setgid
  # `sendmail` wrapper (for example of Postfix) does not work. Use SMTP or a
  # `sendmail` that does not need privileges, for example of msmtp.
  capabilities = { };
  profile.addressFamilies = {
    AF_INET = true;
    AF_INET6 = true;
  };
  # wasmtime compiles WASM components to machine code at run time.
  profile.writableExecutableMemory = true;
}
