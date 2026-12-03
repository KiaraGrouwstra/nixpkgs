# The user space of the guest: `rewind-init`, static against musl, and the
# initramfs. The initramfs has the layout of the Nix build sandbox:
# `/bin/sh` is the sandbox shell, `/etc/passwd` and `/etc/group` name
# `nixbld` and `nobody`, and `/build` is the home of the builder. The hash
# of the initramfs is part of the id of each run, so the archive is
# reproducible: each file has owner root and the same timestamp, in
# sorted order.
{
  pkgsStatic,
  busybox-sandbox-shell,
  runCommand,
  writeText,
  cpio,
  src,
}:
let
  init = pkgsStatic.rustPlatform.buildRustPackage {
    pname = "rewind-init";
    version = "0.1.0";
    inherit src;
    sourceRoot = "${src.name}/crates/rewind-init";
    cargoLock.lockFile = "${src}/crates/rewind-init/Cargo.lock";
    meta.mainProgram = "rewind-init";
  };

  # For `rewind shell`: busybox with line editing, and its applets.
  tools = pkgsStatic.busybox;

  passwd = writeText "passwd" ''
    root:x:0:0:Nix build user:/build:/noshell
    nixbld:x:1000:100:Nix build user:/build:/noshell
    nobody:x:65534:65534:Nobody:/:/noshell
  '';
  group = writeText "group" ''
    root:x:0:
    nixbld:!:100:
    nogroup:x:65534:
  '';
  hosts = writeText "hosts" ''
    127.0.0.1 localhost
    ::1 localhost
  '';
in
{
  inherit init;

  initrd = runCommand "rewindvm-initrd" { nativeBuildInputs = [ cpio ]; } ''
    mkdir -p root/{dev,proc,sys,tmp,build,etc,bin,nix,rewind}
    cp ${init}/bin/rewind-init root/init
    mkdir -p root/rewind/tools/bin
    cp ${tools}/bin/busybox root/rewind/tools/busybox
    for applet in $(${tools}/bin/busybox --list); do
      ln -s ../busybox root/rewind/tools/bin/$applet
    done
    cp ${busybox-sandbox-shell}/bin/busybox root/bin/sh
    cp ${passwd} root/etc/passwd
    cp ${group} root/etc/group
    cp ${hosts} root/etc/hosts
    chmod 1777 root/tmp
    chmod -R u+w root
    find root -exec touch -h -d @1 {} +

    mkdir -p $out
    (cd root && find . | LC_ALL=C sort | cpio -o -H newc --reproducible -R 0:0 --quiet) > $out/initrd
  '';
}
