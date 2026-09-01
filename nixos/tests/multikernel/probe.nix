# Instance payload for the multikernel spike: a static AF_VSOCK probe and a
# small initramfs that boots straight into it.
#
# The initramfs is the whole root filesystem of the instance. There is no
# switch_root and no disk, so everything the probe needs is in the archive.
{ pkgs }:

let
  # Static, because the instance has no Nix store and no dynamic loader.
  vsock = pkgs.pkgsStatic.stdenv.mkDerivation {
    pname = "mk-vsock";
    version = "0";

    dontUnpack = true;

    buildPhase = ''
      runHook preBuild
      $CC -O2 -Wall -static -o mk-vsock ${./mk-vsock.c}
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm555 mk-vsock $out/bin/mk-vsock
      runHook postInstall
    '';

    meta.mainProgram = "mk-vsock";
  };

  busybox = pkgs.pkgsStatic.busybox;

  # The console of the instance is `mktty0`, so everything this prints reaches
  # the host through a descriptor on `/dev/mktty` bound to the id of the
  # instance. The test reads the markers out of that.
  init = pkgs.writeScript "multikernel-probe-init" ''
    #!/bin/sh
    export PATH=/bin

    mount -t proc proc /proc
    mount -t sysfs sysfs /sys
    mount -t devtmpfs devtmpfs /dev
    mkdir -p /dev/pts
    mount -t devpts devpts /dev/pts

    echo "SPIKE-INIT-OK"
    echo "SPIKE-RELEASE $(uname -r)"

    # Loopback is stock upstream code and carries a full private TCP/IP stack.
    # Nothing configures it for us, so the address goes on by hand.
    ip link set lo up 2>/dev/null || ifconfig lo up
    ip addr add 127.0.0.1/8 dev lo 2>/dev/null || \
      ifconfig lo 127.0.0.1 netmask 255.0.0.0
    ip -o addr show lo 2>/dev/null || ifconfig lo

    nc -l -p 8000 > /tmp/loopback-in &
    sleep 2
    echo SPIKE-LOOPBACK-PAYLOAD | nc 127.0.0.1 8000
    sleep 2
    if grep -q SPIKE-LOOPBACK-PAYLOAD /tmp/loopback-in; then
      echo "SPIKE-LOOPBACK-OK"
    else
      echo "SPIKE-LOOPBACK-FAIL"
    fi

    # The only channel to the host that is not the console. The host connects
    # to the context id of the instance.
    # `mk-vsock listen` reports nothing when it binds, and an AF_VSOCK socket
    # on `VMADDR_CID_ANY` gets no transport until a peer connects, so there is
    # nothing here that a marker could truthfully report. The test proves the
    # listener works by completing the round trip against it.
    mk-vsock listen 1234 SPIKE-VSOCK-PAYLOAD &

    echo "SPIKE-READY"

    # Keep the console usable, so the test can also drive it by hand.
    exec sh
  '';

  initrd =
    pkgs.runCommand "multikernel-probe-initrd"
      {
        nativeBuildInputs = [
          pkgs.cpio
          pkgs.gzip
        ];
      }
      ''
        mkdir -p tree/bin tree/proc tree/sys tree/dev tree/tmp

        cp ${busybox}/bin/busybox tree/bin/busybox
        cp ${vsock}/bin/mk-vsock tree/bin/mk-vsock

        # `busybox --install` wants a writable target on PATH, so link by hand.
        for applet in $(tree/bin/busybox --list); do
          if [ "$applet" != busybox ]; then
            ln -s busybox "tree/bin/$applet"
          fi
        done

        cp ${init} tree/init
        chmod 555 tree/init

        (cd tree && find . -print0 |
          cpio --null --create --format=newc --owner=0:0 --quiet) |
          gzip -9n > $out
      '';
in
{
  inherit vsock initrd;
}
