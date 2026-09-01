# Declarative multikernel instances.
#
# multikernel boots additional, fully independent kernel instances on CPUs that
# the host has taken offline. There is no hypervisor: an instance is a real
# kernel started through `kexec_file_load(2)` on bare hardware, with its own
# memory, its own root filesystem and its own process tree.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.virtualisation.multikernel;

  inherit (lib)
    concatStringsSep
    escapeShellArg
    escapeShellArgs
    literalExpression
    mkDefault
    mkIf
    mkOption
    optional
    optionals
    types
    ;

  kerf = lib.getExe cfg.package;
  kerfInit = "${cfg.package.init}/libexec/kerf/kerf-init";

  # `kexec_file_load(2)` holds one lock for the whole machine and gives up
  # immediately instead of waiting (`kexec_trylock` in kernel/kexec_file.c), so
  # a second caller gets EBUSY. Instances that start together would race, and
  # `kerf` reports that EBUSY as an already loaded kernel. Every call that
  # reaches the syscall runs under this lock.
  kexecLock = "/run/multikernel-kexec.lock";
  serialize = argv: "${lib.getExe' pkgs.util-linux "flock"} ${kexecLock} ${argv}";

  # An instance needs a kernel from the fork. `config` is the instance inside
  # `instanceOpts`, so the choice of the host is captured here.
  hostKernelPackages = config.boot.kernelPackages;

  # `kerf` accepts instance ids 1 to 511. Zero belongs to the host.
  maxInstanceId = 511;

  # Instance names that ask for a share of the host store, in a stable order.
  # Each one gets its own physical memory region, and the position in this list
  # selects which.
  storeNames = lib.filter (n: cfg.instances.${n}.store.enable) (lib.attrNames cfg.instances);
  storeIndexOf = name: lib.lists.findFirstIndex (n: n == name) 0 storeNames;

  # `memmap=<size>M!<offset>M` marks a region as persistent memory, which both
  # the host and the instance then see as a `/dev/pmemN`. The host reserves one
  # region per store-sharing instance; an instance is told about its own only,
  # so inside an instance the region is always `/dev/pmem0`.
  pmemParamOf =
    name:
    "memmap=${toString cfg.store.pmem.size}M!${
      toString (cfg.store.pmem.offset + cfg.store.pmem.size * storeIndexOf name)
    }M";

  # The host-side block device carrying instance `name`'s store image.
  hostPmemDeviceOf = name: "/dev/pmem${toString (storeIndexOf name)}";

  # --- producer lowering -----------------------------------------------------
  #
  # `nixos`, `entrypoint` and `oci` all lower to `raw`: a kernel image, an
  # optional initrd, and a kernel command line.

  # A cpio initramfs holding `root` plus everything `root` refers to, with
  # `kerf-init` as `/init`. `kerf-init` mounts `/proc`, `/sys`, devtmpfs and
  # devpts and then execs the value of `kerf.entrypoint=` from the command line,
  # so the initramfs is the instance's real root: there is no switch-root step
  # and no second filesystem to build.
  mkInitrd =
    name: root:
    pkgs.runCommand "multikernel-${name}-initrd"
      {
        nativeBuildInputs = [
          pkgs.cpio
          pkgs.gzip
        ];
        closure = pkgs.closureInfo { rootPaths = [ root ]; };
      }
      ''
        mkdir -p tree/nix/store
        cp -a ${root}/. tree/
        chmod -R u+w tree

        # The rootfs can refer to the Nix store; carry its closure along so
        # those references resolve inside the instance.
        while read -r path; do
          [ -e "tree$path" ] || cp -a "$path" tree/nix/store/
        done < "$closure/store-paths"

        install -Dm555 ${kerfInit} tree/init

        ( cd tree && find . -print0 |
          cpio --null --create --format=newc --owner=0:0 --quiet ) \
          | gzip -9n > "$out"
      '';

  # A flattened OCI rootfs plus a generated entrypoint script. The image config
  # is read when the system is built, so nothing parses JSON inside the instance
  # and an image without a shell still works.
  mkOciRootfs =
    name: i:
    let
      archive =
        if i.oci.imageFile != null then
          i.oci.imageFile
        else if i.oci.imageStream != null then
          pkgs.runCommand "multikernel-${name}-image.tar" { } ''
            ${i.oci.imageStream} > "$out"
          ''
        else
          pkgs.dockerTools.pullImage {
            imageName = i.oci.image;
            imageDigest = i.oci.imageDigest;
            hash = i.oci.imageHash;
            finalImageTag = i.oci.imageTag;
          };
    in
    pkgs.runCommand "multikernel-${name}-rootfs"
      {
        nativeBuildInputs = [
          pkgs.jq
          pkgs.gnutar
        ];
      }
      ''
        mkdir -p image rootfs
        tar -xf ${archive} -C image

        config=image/"$(jq -r '.[0].Config' image/manifest.json)"

        # Apply the layers in manifest order, honouring OCI whiteouts: a
        # `.wh.<name>` entry deletes <name> from the layers below it, and
        # `.wh..wh..opq` empties the directory it sits in.
        for layer in $(jq -r '.[0].Layers[]' image/manifest.json); do
          tar -xf image/"$layer" -C rootfs
          find rootfs -name '.wh.*' -print0 | while IFS= read -r -d ''' marker; do
            dir=$(dirname "$marker")
            base=$(basename "$marker")
            if [ "$base" = ".wh..wh..opq" ]; then
              find "$dir" -mindepth 1 -maxdepth 1 ! -name '.wh.*' -exec rm -rf {} +
            else
              rm -rf "$dir/''${base#.wh.}"
            fi
            rm -f "$marker"
          done
        done

        # Resolve Entrypoint, Cmd and Env once, here, and write the result to a
        # script. `entrypoint` and `cmd` from the module override the image, the
        # way `docker run` overrides them.
        argv=$(jq -rn \
          --slurpfile cfg "$config" \
          --argjson oe ${escapeShellArg (builtins.toJSON i.oci.entrypoint)} \
          --argjson oc ${escapeShellArg (builtins.toJSON i.oci.cmd)} \
          '($cfg[0].config // {}) as $c
           | (if $oe == null then ($c.Entrypoint // []) else [$oe] end)
             + (if ($oc | length) > 0 then $oc else ($c.Cmd // []) end)
           | @sh')

        env=$(jq -rn \
          --slurpfile cfg "$config" \
          --argjson ov ${escapeShellArg (builtins.toJSON i.oci.environment)} \
          '($cfg[0].config // {}) as $c
           | (($c.Env // []) | map(split("=") | {key: .[0], value: (.[1:] | join("="))}) | from_entries)
             + $ov
           | to_entries
           | map("export " + (.key | @sh) + "=" + (.value | @sh))
           | join("\n")')

        if [ -z "$argv" ]; then
          echo "multikernel: the image for instance ${name} declares no Entrypoint and no Cmd." >&2
          echo "Set virtualisation.multikernel.instances.${name}.oci.entrypoint or .oci.cmd." >&2
          exit 1
        fi

        mkdir -p rootfs/.multikernel
        {
          echo '#!/bin/sh'
          echo "$env"
          echo "exec $argv"
        } > rootfs/.multikernel/entrypoint
        chmod 555 rootfs/.multikernel/entrypoint

        # The generated script needs a shell. An image without one, a distroless
        # base for example, would otherwise not boot.
        if [ ! -e rootfs/bin/sh ]; then
          mkdir -p rootfs/bin
          cp ${pkgs.pkgsStatic.busybox}/bin/busybox rootfs/bin/sh
        fi

        mv rootfs "$out"
      '';

  # A command line is assembled from parts that can be empty, and a stray space
  # in the environment file makes it harder to read.
  trim = s: concatStringsSep " " (lib.filter (w: w != "") (lib.splitString " " s));

  # `kerf-init` splits the value of `kerf.entrypoint=` into an argv, and accepts
  # a double-quoted value so that an argv with more than one word survives the
  # kernel command line.
  entrypointParam =
    argv:
    if lib.length argv == 1 then
      "kerf.entrypoint=${lib.head argv}"
    else
      ''kerf.entrypoint="${concatStringsSep " " argv}"'';

  # Command line parameters every producer shares. The console and the address
  # configuration are not here: `kerf load` appends `console=` and `ip=` itself
  # from its own options.
  commonParams = name: i: optional i.store.enable (pmemParamOf name);

  # Reduce an instance to `{ kernel; initrd; cmdline; }`.
  lower =
    name: i:
    let
      extra = concatStringsSep " " (lib.filter (p: p != "") (commonParams name i ++ [ i.extraCmdline ]));
    in
    {
      raw = {
        inherit (i.raw) kernel initrd;
        cmdline = trim "${i.raw.cmdline} ${extra}";
      };

      entrypoint = {
        inherit (i) kernel;
        initrd = mkInitrd name i.entrypoint.rootfs;
        cmdline = trim (
          concatStringsSep " " (
            [ (entrypointParam i.entrypoint.argv) ]
            ++ lib.mapAttrsToList (k: v: "${k}=${v}") i.entrypoint.environment
            ++ [ extra ]
          )
        );
      };

      oci = {
        inherit (i) kernel;
        initrd = mkInitrd name (mkOciRootfs name i);
        cmdline = trim "kerf.entrypoint=/.multikernel/entrypoint ${extra}";
      };

      nixos = {
        kernel = "${i.nixos.path}/kernel";
        initrd = "${i.nixos.path}/initrd";
        cmdline = trim (
          concatStringsSep " " [
            "init=${i.nixos.path}/init"
            "regInfo=${nixosRegInfo i}/registration"
            extra
          ]
        );
      };
    }
    .${i.producer};

  nixosRegInfo = i: pkgs.closureInfo { rootPaths = [ i.nixos.path ]; };

  # The read-only erofs store image handed to an instance through its pmem
  # region. It carries the same closure a QEMU guest's store image carries, so
  # the guest mounts it and overlays it exactly as `vm-base.nix` does.
  storeImageOf =
    name: i:
    let
      closure = pkgs.closureInfo {
        rootPaths = [ i.nixos.path ] ++ [ (nixosRegInfo i) ];
      };
    in
    pkgs.runCommand "multikernel-${name}-store.erofs" { } (
      import ../../lib/erofs-store-image.nix {
        hostPkgs = pkgs;
        storePaths = "${closure}/store-paths";
        label = "nix-store";
        destination = "$out";
        # DAX maps the image out of the pmem region directly, which needs the
        # filesystem block size to be the page size.
        blockSize = 4096;
      }
    );

  # --- unit construction -----------------------------------------------------

  # The platform device that turns a `memmap=` region into `/dev/pmemN`. An
  # instance blocks every platform device that its device tree does not name,
  # and `kerf create` always writes a device tree, so the default is to block
  # all of them. Without this name the store region arrives as memory but gets
  # no driver, and the instance waits for a block device that never appears.
  # `kerf` does not unbind a platform device from the host the way it unbinds an
  # assigned PCI device, so naming it leaves it with the host and lets more than
  # one instance name it.
  pmemDevice = "e820_pmem";

  storeIsShared = lib.any (i: i.store.enable) (lib.attrValues cfg.instances);

  # `kerf init` offers the device to the pool and `kerf create` grants it to one
  # instance, so the name has to appear in both places.
  poolDevices = cfg.pool.devices ++ optional storeIsShared pmemDevice;

  instanceDevices = i: i.devices ++ optional i.store.enable pmemDevice;

  createArgs =
    name: i:
    [
      "create"
      name
      "--id"
      (toString i.id)
    ]
    ++ optional (i.cpus != null) "--cpus=${concatStringsSep "," (map toString i.cpus)}"
    ++ optional (i.cpuCount != null) "--cpu-count=${toString i.cpuCount}"
    ++ [ "--memory=${i.memory}" ]
    ++ optional (i.memoryNode != null) "--numa-nodes=${toString i.memoryNode}"
    ++ optional (instanceDevices i != [ ]) "--devices=${concatStringsSep "," (instanceDevices i)}"
    ++ i.extraKerfArgs.create;

  # The kernel, initrd and command line come from the environment file rather
  # than from the unit, so an operator can read what an instance will boot in
  # one place and drive `kerf` by hand with the same values. `''${VAR}` keeps a
  # value with spaces as a single argument, which `$VAR` would split.
  loadArgs =
    name: i:
    [
      "load"
      name
      "--kernel"
      "\${KERNEL}"
    ]
    ++ optionals ((lower name i).initrd != null) [
      "--initrd"
      "\${INITRD}"
    ]
    ++ [
      "--cmdline"
      "\${CMDLINE}"
    ]
    ++ optionals i.console [
      "--console"
      "mktty0"
    ]
    ++ optionals (i.network != null) [
      "--nic"
      i.network.device
      "--ip"
      i.network.address
      "--gateway"
      i.network.gateway
      "--netmask"
      i.network.netmask
    ]
    ++ i.extraKerfArgs.load;

  instanceConf =
    name: i:
    let
      l = lower name i;
    in
    # Every value is quoted, because systemd applies shell-like unquoting to an
    # environment file and the command line carries quotes of its own.
    lib.concatStringsSep "\n" (
      lib.mapAttrsToList (k: v: "${k}=${escapeShellArg v}") {
        MK_NAME = name;
        MK_ID = toString i.id;
        KERNEL = toString l.kernel;
        INITRD = if l.initrd == null then "" else toString l.initrd;
        CMDLINE = l.cmdline;
        CPUS = if i.cpus == null then "" else concatStringsSep "," (map toString i.cpus);
        MEMORY = i.memory;
        STORE_IMAGE = if i.store.enable then toString (storeImageOf name i) else "";
        STORE_DEVICE = if i.store.enable then hostPmemDeviceOf name else "";
      }
    )
    + "\n";

  # `kerf init` reconciles: it compares the request against the pool the kernel
  # reports and applies only the difference. Every resource is named, because an
  # absent `--cpus` is a usage error rather than a request to leave that
  # resource alone. A request for nothing returns the whole pool to the host.
  poolRequest =
    {
      cpus,
      memory,
      devices,
    }:
    escapeShellArgs [
      kerf
      "init"
      "--cpus=${if cpus == null then "none" else concatStringsSep "," (map toString cpus)}"
      "--memory=${if memory == null then "none" else memory}"
      "--devices=${if devices == [ ] then "none" else concatStringsSep "," devices}"
    ];

  instanceService =
    name: i:
    lib.nameValuePair "multikernel-${name}" {
      description = "multikernel instance ${name}";
      wantedBy = optional i.autoStart "multi-user.target";
      after = [
        "multikernel-pool.service"
        "sys-fs-multikernel.mount"
      ]
      ++ optional i.store.enable "multikernel-store-image-${name}.service";
      requires = [
        "multikernel-pool.service"
      ]
      ++ optional i.store.enable "multikernel-store-image-${name}.service";

      # An instance cannot be updated in place. Changing its kernel, initrd or
      # command line means killing it and starting a new one, so the trigger is
      # the environment file that holds all three.
      restartTriggers =
        optional i.restartOnChange
          config.environment.etc."multikernel/${name}.conf".source;
      restartIfChanged = i.restartOnChange;

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        EnvironmentFile = "/etc/multikernel/${name}.conf";
        ExecStartPre = [
          "${kerf} ${escapeShellArgs (createArgs name i)}"
          (serialize "${kerf} ${concatStringsSep " " (loadArgs name i)}")
        ];
        ExecStart = "${kerf} exec ${escapeShellArg name}";
        ExecStop = "-${kerf} kill ${escapeShellArg name}";
        ExecStopPost = [
          "-${serialize "${kerf} unload ${escapeShellArg name}"}"
          "-${kerf} delete ${escapeShellArg name}"
        ];
      };
    };

  storeImageService =
    name: i:
    lib.nameValuePair "multikernel-store-image-${name}" {
      description = "Nix store image for multikernel instance ${name}";
      before = [ "multikernel-${name}.service" ];
      # The pool needs one contiguous physical region, and this unit makes the
      # host dirty a page for every block of the image. Let the pool take its
      # region from an unfragmented host first, or the allocation fails with
      # `-ENOMEM` when the image is large compared to the memory of the host.
      after = [ "multikernel-pool.service" ];
      wantedBy = optional i.autoStart "multikernel-${name}.service";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        EnvironmentFile = "/etc/multikernel/${name}.conf";
      };
      script = ''
        if [ ! -e "$STORE_DEVICE" ]; then
          echo "$STORE_DEVICE does not exist. The host needs a '${pmemParamOf name}'" >&2
          echo "kernel parameter, which virtualisation.multikernel adds but which only" >&2
          echo "takes effect after a reboot." >&2
          exit 1
        fi
        ${lib.getExe' pkgs.coreutils "dd"} \
          if="$STORE_IMAGE" of="$STORE_DEVICE" bs=4M conv=fsync status=none
      '';
    };

  # --- option declarations ---------------------------------------------------

  networkOpts = {
    options = {
      device = mkOption {
        type = types.str;
        example = "enp9s0";
        description = ''
          PCI network device to hand to the instance.

          Assignment is exclusive: the host detaches its own driver and loses
          the device until the instance is torn down. It is also unprotected,
          because multikernel has no IOMMU in the path, so the instance can
          program the device to read or write any host physical address.

          The device must also appear in
          {option}`virtualisation.multikernel.pool.devices`.
        '';
      };
      address = mkOption {
        type = types.str;
        example = "192.168.1.50";
        description = "Address to configure on the assigned device.";
      };
      gateway = mkOption {
        type = types.str;
        example = "192.168.1.1";
        description = "Default gateway for the assigned device.";
      };
      netmask = mkOption {
        type = types.str;
        default = "255.255.255.0";
        description = "Netmask for the assigned device.";
      };
    };
  };

  instanceOpts =
    {
      name,
      config,
      options,
      ...
    }:
    {
      options = {
        id = mkOption {
          type = types.ints.between 1 maxInstanceId;
          description = ''
            Numeric identity of the instance. The host selects the console of
            the instance by writing this id to {file}`/dev/mktty`, and it is the
            vsock CID the instance answers on. It must be unique across
            instances.
          '';
        };

        cpus = mkOption {
          type = types.nullOr (types.listOf types.ints.unsigned);
          default = null;
          example = [
            132
            133
          ];
          description = ''
            CPUs to give the instance, as physical APIC ids rather than logical
            CPU numbers. {command}`kerf show` lists the pool by APIC id.

            A CPU given to an instance is taken offline on the host for as long
            as the instance runs, and cannot be shared: multikernel hands out
            whole CPUs and does not oversubscribe them.

            List every SMT sibling of a core together. Leaving one sibling with
            the host makes both perform badly.

            Set exactly one of {option}`cpus` and {option}`cpuCount`.
          '';
        };

        cpuCount = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
          description = ''
            Number of CPUs to give the instance, letting {command}`kerf` pick
            which from the pool.

            Set exactly one of {option}`cpus` and {option}`cpuCount`.
          '';
        };

        memory = mkOption {
          # `kerf` rejects the bare `1G` form, and only when the instance
          # starts. Reject it while the configuration is evaluated instead.
          type = types.strMatching "[0-9]+(\\.[0-9]+)?([KkMmGgTt][Bb])?";
          example = "2GB";
          description = ''
            Memory to give the instance, as a size {command}`kerf` accepts:
            `2GB`, `2048MB`, or a number of bytes.

            This is a contiguous physical region, reserved in full when the
            instance starts. An instance does not fault its memory in lazily the
            way a virtual machine does, so memory it never uses is still memory
            the host has given up.
          '';
        };

        memoryNode = mkOption {
          type = types.nullOr types.ints.unsigned;
          default = null;
          description = ''
            NUMA node to take the instance's CPUs and memory from.
          '';
        };

        devices = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "enp9s0" ];
          description = ''
            Pool devices to assign to the instance, by the alias, PCI address or
            node name {command}`kerf show` lists.

            Assignment is exclusive and is not mediated by an IOMMU. See
            {option}`virtualisation.multikernel.instances.<name>.network.device`.
          '';
        };

        autoStart = mkOption {
          type = types.bool;
          default = true;
          description = "Whether to start the instance at boot.";
        };

        restartOnChange = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether {command}`nixos-rebuild switch` may restart the instance when
            its kernel, initrd or command line changes.

            A restart is a hard kill followed by a fresh `kexec`, not a live
            update: multikernel cannot update a running instance in place. Set
            this to false to leave a long-lived instance alone and restart it by
            hand.
          '';
        };

        console = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether to give the instance a console on `mktty0`. The host reads
            it through a descriptor on {file}`/dev/mktty` that carries the id of
            the instance.
          '';
        };

        vsock.enable = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether the instance can speak `AF_VSOCK` to the host and to its
            siblings, answering on `CID = <id>`.

            This is the only path off an instance that needs no physically
            assigned device. It is not transparent: both ends must set
            `SO_VM_SOCKETS_TRANSPORT` to `VSOCK_TRANSPORT_MULTIKERNEL`, because
            multikernel's transport is not selected automatically.
          '';
        };

        network = mkOption {
          type = types.nullOr (types.submodule networkOpts);
          default = null;
          description = ''
            Give the instance a physically assigned network device.

            Without this, an instance has loopback and nothing else. `lo` is a
            complete private TCP/IP stack, so a service that binds `127.0.0.1`
            works normally and other processes in the same instance reach it.
            There is no ethernet interface at all: no route to the host, none to
            sibling instances, and none off the machine.
          '';
        };

        extraKerfArgs = {
          create = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Extra arguments for {command}`kerf create`.";
          };
          load = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Extra arguments for {command}`kerf load`.";
          };
        };

        extraCmdline = mkOption {
          type = types.separatedString " ";
          default = "";
          description = "Extra kernel command line parameters for the instance.";
        };

        kernel = mkOption {
          type = types.path;
          default = cfg.defaultKernel;
          defaultText = literalExpression "config.virtualisation.multikernel.defaultKernel";
          description = ''
            Kernel image to boot, for the {option}`entrypoint` and {option}`oci`
            producers. The {option}`raw` and {option}`nixos` producers name their
            own.
          '';
        };

        store = {
          enable = mkOption {
            type = types.bool;
            default = config.producer == "nixos";
            defaultText = literalExpression ''config.producer == "nixos"'';
            description = ''
              Whether to share the host's Nix store with the instance.

              The store closure is packed into a read-only erofs image, the
              image is put in a persistent memory region both kernels can see,
              and the instance maps it with DAX. A {option}`nixos` instance
              needs this, because its own system closure is in that store.

              Only one instance at a time can share the store. The instance
              reads its region through the `e820_pmem` platform device, the
              device pool holds one entry for that device, and `kerf create`
              moves the entry from the pool into the instance. A second
              instance that asks for the store then fails to start. The pool
              gets the entry back when the first instance is deleted, so
              instances can share the store one after the other.
            '';
          };

          writable = mkOption {
            type = types.bool;
            default = true;
            description = ''
              Whether the shared store is writable inside the instance, by
              layering an overlay over the read-only image. Only the
              {option}`nixos` producer acts on this, because it is the producer
              that mounts the image.
            '';
          };

          useTmpfs = mkOption {
            type = types.bool;
            default = true;
            description = ''
              Whether the writable layer lives in a tmpfs, which does not
              survive an instance restart.
            '';
          };
        };

        producer = mkOption {
          type = types.enum [
            "raw"
            "entrypoint"
            "oci"
            "nixos"
          ];
          readOnly = true;
          visible = false;
          description = ''
            Which of the four producers this instance uses, derived from which
            of {option}`raw`, {option}`entrypoint`, {option}`oci` and
            {option}`nixos` is set.
          '';
        };

        producerIsSet = mkOption {
          type = types.bool;
          internal = true;
          readOnly = true;
          description = "Whether any producer input is set, which an assertion reports on.";
        };

        raw = {
          kernel = mkOption {
            type = types.nullOr types.path;
            default = null;
            description = "Kernel image to hand to {command}`kerf load`.";
          };
          initrd = mkOption {
            type = types.nullOr types.path;
            default = null;
            description = "Initramfs to hand to {command}`kerf load`.";
          };
          cmdline = mkOption {
            type = types.separatedString " ";
            default = "";
            example = "init=/bin/sh";
            description = "Kernel command line for the instance.";
          };
        };

        entrypoint = {
          rootfs = mkOption {
            type = types.nullOr types.path;
            default = null;
            description = ''
              Root filesystem tree for the instance. It is packed into an
              initramfs together with its Nix closure, so store references
              inside it resolve.
            '';
          };
          argv = mkOption {
            type = types.listOf types.str;
            default = [ ];
            example = [
              "/bin/my-server"
              "--port=8080"
            ];
            description = ''
              Command that {command}`kerf-init` execs as PID 1. It travels on
              the kernel command line as `kerf.entrypoint=`.
            '';
          };
          environment = mkOption {
            type = types.attrsOf types.str;
            default = { };
            description = ''
              Environment for the entrypoint. It travels on the kernel command
              line, so it is readable in {file}`/proc/cmdline` inside the
              instance and must not carry secrets.
            '';
          };
        };

        oci = {
          image = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "library/hello-world";
            description = ''
              OCI image to run. The image is pulled and flattened when the
              system is built, never by a container daemon at runtime.

              An image supplies a root filesystem and an `Entrypoint`, a `Cmd`
              and an `Env`, and nothing else is used. There are no namespaces,
              no cgroups, no seccomp, no port publishing, no volumes, no restart
              policy, no healthchecks and no {command}`exec` into a running
              instance.

              The instance runs the entrypoint as PID 1. Thus an image that
              holds one server, and that reads its configuration from the
              environment or from a file in the image, runs without a change.
              An image that needs an init system to start more than one
              process does not.
            '';
          };
          imageDigest = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
            description = "Digest of {option}`image`, needed to pull it.";
          };
          imageHash = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Fixed-output hash of the pulled image archive.";
          };
          imageTag = mkOption {
            type = types.str;
            default = "latest";
            description = "Tag to record for the pulled image.";
          };
          imageFile = mkOption {
            type = types.nullOr types.pathInStore;
            default = null;
            example = literalExpression "pkgs.dockerTools.buildImage { }";
            description = "An image archive to use instead of pulling {option}`image`.";
          };
          imageStream = mkOption {
            type = types.nullOr types.package;
            default = null;
            example = literalExpression "pkgs.dockerTools.streamLayeredImage { }";
            description = ''
              A script that writes the image archive to standard output, as
              `pkgs.dockerTools.streamLayeredImage` produces.
            '';
          };
          cmd = mkOption {
            type = types.listOf types.str;
            default = [ ];
            example = [ "--port=9000" ];
            description = "Arguments for the image's entrypoint, replacing its `Cmd`.";
          };
          entrypoint = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "/bin/my-app";
            description = "Override the image's `Entrypoint`.";
          };
          environment = mkOption {
            type = types.attrsOf types.str;
            default = { };
            description = ''
              Environment variables for the instance, merged over the image's
              `Env`.
            '';
          };
          volumes = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = ''
              Accepted for symmetry with
              {option}`virtualisation.oci-containers`, but not supported. There
              is no way to bind a host directory into an instance: an instance
              gets a kernel and one physical memory region, and shares no mount
              namespace with the host. Setting this is an error.
            '';
          };
          ports = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = ''
              Accepted for symmetry with
              {option}`virtualisation.oci-containers`, but not supported.
              Publishing a port needs an IP path between the host and the
              instance, and there is none. An instance that must be reachable
              over the network needs a physically assigned device, which is
              {option}`virtualisation.multikernel.instances.<name>.network`; that
              puts the instance on the real network under its own address rather
              than behind the host's. Setting this is an error.
            '';
          };
        };

        nixos = {
          config = mkOption {
            description = ''
              A NixOS configuration to run in the instance.

              The child gets {file}`multikernel-guest.nix`, which puts its root
              on a tmpfs and its Nix store on the shared image. It has loopback
              networking and, unless
              {option}`virtualisation.multikernel.instances.<name>.network` is
              set, no other interface.
            '';
            type = lib.mkOptionType {
              name = "Toplevel NixOS config";
              merge =
                loc: defs:
                (import ../../lib/eval-config.nix {
                  modules = [
                    (
                      { options, ... }:
                      {
                        imports = [ ./multikernel-guest.nix ];
                        config = {
                          nixpkgs =
                            if options.nixpkgs ? hostPlatform then
                              { inherit (pkgs.stdenv) hostPlatform; }
                            else
                              { localSystem = pkgs.stdenv.hostPlatform; };
                          networking.hostName = mkDefault name;
                          # The host loads this kernel with
                          # `kexec_file_load(2)` and `KEXEC_MULTIKERNEL`, which
                          # looks for the `multikernel_startup_64` entry point
                          # in a PT_NOTE. A stock kernel has no such note and
                          # the load fails with ENOEXEC, so the instance takes
                          # the kernel of the host unless it names another.
                          boot.kernelPackages = mkDefault hostKernelPackages;
                          virtualisation.writableStore = mkDefault config.store.writable;
                          virtualisation.writableStoreUseTmpfs = mkDefault config.store.useTmpfs;
                        };
                      }
                    )
                  ]
                  ++ map (x: x.value) defs;
                  prefix = [
                    "virtualisation"
                    "multikernel"
                    "instances"
                    name
                  ];
                  # The platform is inherited from the host above. A null system
                  # removes the legacy entry point's non-hermetic default.
                  system = null;
                }).config;
            };
          };

          path = mkOption {
            type = types.path;
            example = "/nix/var/nix/profiles/system";
            description = ''
              An already-built NixOS system to run, as an alternative to
              {option}`config`.
            '';
          };
        };
      };

      config = {
        producer =
          if config.raw.kernel != null then
            "raw"
          else if config.entrypoint.rootfs != null || config.entrypoint.argv != [ ] then
            "entrypoint"
          else if
            config.oci.image != null || config.oci.imageFile != null || config.oci.imageStream != null
          then
            "oci"
          else
            "nixos";

        producerIsSet = config.producer != "nixos" || options.nixos.path.isDefined;

        nixos.path = mkIf options.nixos.config.isDefined config.nixos.config.system.build.toplevel;
      };
    };

in
{
  meta.maintainers = with lib.maintainers; [ kiara ];

  options.virtualisation.multikernel = {
    enable = lib.mkEnableOption "multikernel instance management";

    package = lib.mkPackageOption pkgs "kerf-multikernel" { };

    defaultKernel = mkOption {
      type = types.path;
      default = "${config.boot.kernelPackages.kernel}/bzImage";
      defaultText = literalExpression ''"''${config.boot.kernelPackages.kernel}/bzImage"'';
      description = ''
        Kernel image an instance boots when it does not name its own. An
        instance kernel needs the same multikernel support the host kernel has.
      '';
    };

    pool = {
      cpus = mkOption {
        type = types.nullOr (types.listOf types.ints.unsigned);
        default = null;
        example = [
          132
          133
          134
          135
        ];
        description = ''
          CPUs that instances may be given, as physical APIC ids rather than
          logical CPU numbers.

          `multikernel-pool.service` takes these CPUs away from the host as soon
          as it starts, not when an instance claims one. Each is offlined and
          then cleared out of `cpu_present_mask`, so the host loses the compute
          and `nproc` drops. A managed interrupt whose affinity is only that CPU
          is shut down with it.

          A pooled CPU does not come back through sysfs while the pool holds
          it. `cpu_up` refuses a CPU that is not present, so a write to
          `/sys/devices/system/cpu/cpuN/online` fails with `EINVAL`. It comes
          back when {command}`kerf init` runs again with a smaller request,
          which returns each surplus free CPU to the host and makes it present
          again. A CPU an instance holds is not free, so the instance has to
          stop first.

          The service asks for an empty pool when it stops, and the instance
          units stop before it because they require it, so a stopped pool
          leaves the host whole. A {command}`nixos-rebuild switch` that changes
          this list reloads the service rather than restarting it, so the pool
          grows or shrinks in place and running instances keep their CPUs.

          {option}`memory` is required alongside this.
        '';
      };

      memory = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "8GB";
        description = ''
          Total memory instances may be given: a size on the node of the pooled
          CPUs, such as `8GB`, or a per-node list such as `8GB@0,8GB@1`.

          The region is contiguous and is reserved when the pool starts, whether
          or not an instance uses it. Like {option}`cpus`, a smaller
          {command}`kerf init` request gives it back, a whole pool chunk at a
          time, and the service gives all of it back when it stops.

          The kernel makes one allocation for the whole size and does not fall
          back to a smaller one, so the pool fails with `Cannot allocate memory`
          unless a free unbroken region of this size exists. Set it well below
          the memory of the host: anything that divides memory lowers the
          largest size that can succeed, and {option}`store.pmem` does exactly
          that, because its reservation sits in the middle of the physical
          address space and leaves an island on each side.
        '';
      };

      devices = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "enp9s0" ];
        description = ''
          Devices that instances may be assigned, by host device name or PCI
          address, each with an optional `=alias` that instances name the device
          by. A pooled device is still driven by the host until an instance
          claims it.
        '';
      };
    };

    lazyCma.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to load `lazy_cma`, which registers resizable contiguous memory
        pools at runtime so that instance memory does not have to be reserved
        with a `cma=` kernel parameter.
      '';
    };

    store.pmem = {
      offset = mkOption {
        type = types.ints.positive;
        default = 4096;
        description = ''
          Offset in MiB of the first persistent memory region used for a shared
          store image.

          The region must be inside the physical memory that the machine has,
          and clear of the ranges that the firmware keeps. Nothing in the
          kernel checks this.

          The host removes the regions from its own usable memory with
          `memmap=`, so a change here only takes effect after a reboot. Until
          that reboot, an instance maps memory that the host still uses, and
          this corrupts the memory with no report.
        '';
      };

      size = mkOption {
        type = types.ints.positive;
        default = 2048;
        description = ''
          Size in MiB of each store region. One region is reserved for each
          instance that shares the store, so the total is this times the number
          of such instances. A region must be large enough for that instance's
          store closure.
        '';
      };
    };

    instances = mkOption {
      type = types.attrsOf (types.submodule instanceOpts);
      default = { };
      description = ''
        Multikernel instances to manage. Each one is an independent kernel on
        its own CPUs.
      '';
      example = literalExpression ''
        {
          web = {
            id = 1;
            cpuCount = 2;
            memory = "2GB";
            nixos.config = {
              services.nginx.enable = true;
              system.stateVersion = "26.05";
            };
          };
        }
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = config.boot.kernelPackages.kernel.features.multikernel or false;
        message = ''
          virtualisation.multikernel needs a kernel with multikernel support. Set
          `boot.kernelPackages = pkgs.linuxPackages_multikernel;`.
        '';
      }
      {
        assertion = cfg.pool.cpus == null -> cfg.pool.memory == null;
        message = ''
          virtualisation.multikernel.pool.memory needs
          virtualisation.multikernel.pool.cpus, because `kerf init` sizes the
          memory pool against the node the pooled CPUs are on.
        '';
      }
      {
        assertion = cfg.pool.cpus != null -> cfg.pool.memory != null;
        message = ''
          virtualisation.multikernel.pool.cpus needs
          virtualisation.multikernel.pool.memory. An instance cannot run on CPUs
          with no memory to go with them.
        '';
      }
      {
        assertion =
          lib.length (lib.unique (map (i: i.id) (lib.attrValues cfg.instances)))
          == lib.length (lib.attrNames cfg.instances);
        message = "virtualisation.multikernel.instances: every instance needs a distinct `id`.";
      }
    ]
    ++ lib.concatLists (
      lib.mapAttrsToList (name: i: [
        {
          assertion = i.producerIsSet;
          message = ''
            virtualisation.multikernel.instances.${name} says nothing about what to run.
            Set one of `raw.kernel`, `entrypoint.argv`, `oci.image` or `nixos.config`.
          '';
        }
        {
          assertion = (i.cpus == null) != (i.cpuCount == null);
          message = ''
            virtualisation.multikernel.instances.${name}: set exactly one of `cpus` and
            `cpuCount`.
          '';
        }
        {
          assertion = i.producer == "nixos" -> i.store.enable;
          message = ''
            virtualisation.multikernel.instances.${name} runs a NixOS system, so it needs
            `store.enable`: its own system closure is in the shared Nix store, and it has
            no other filesystem to read it from.
          '';
        }
        {
          assertion = i.oci.volumes == [ ];
          message = ''
            virtualisation.multikernel.instances.${name}.oci.volumes is not supported.
            There is no mechanism to bind a host directory into an instance. Put the data
            in the image, or share it through the Nix store with `store.enable`.
          '';
        }
        {
          assertion = i.oci.ports == [ ];
          message = ''
            virtualisation.multikernel.instances.${name}.oci.ports is not supported. There
            is no IP path between the host and an instance, so a port cannot be published.
            To put the instance on the network, assign it a device with
            `virtualisation.multikernel.instances.${name}.network`.
          '';
        }
        {
          assertion =
            i.network == null
            || lib.any (d: d == i.network.device || lib.hasSuffix "=${i.network.device}" d) cfg.pool.devices;
          message = ''
            virtualisation.multikernel.instances.${name}.network.device is not in
            virtualisation.multikernel.pool.devices, so `kerf init` does not offer it to
            instances.
          '';
        }
      ]) cfg.instances
    );

    warnings =
      let
        autoStartStores = lib.filter (n: cfg.instances.${n}.autoStart) storeNames;
      in
      optional (lib.length autoStartStores > 1) ''
        virtualisation.multikernel: ${lib.concatStringsSep ", " autoStartStores} all start at boot and all share the Nix store, but only one instance at a
        time can hold the `e820_pmem` device the shared store needs. Only the first
        of them starts. Set `autoStart = false` on the others and start them one
        after the other.
      '';

    environment.systemPackages = [ cfg.package ];

    boot.extraModulePackages = optional cfg.lazyCma.enable config.boot.kernelPackages.lazy-cma;
    boot.kernelModules = optional cfg.lazyCma.enable "lazy_cma";

    # One persistent memory region for each store-sharing instance. This only
    # takes effect after a reboot, which is why the store image unit checks that
    # its device exists before it writes.
    boot.kernelParams = map pmemParamOf storeNames;

    systemd.mounts = [
      {
        description = "multikernel instance control filesystem";
        what = "multikernel";
        where = "/sys/fs/multikernel";
        type = "multikernel";
        wantedBy = [ "sysinit.target" ];
        before = [ "sysinit.target" ];
      }
    ];

    environment.etc = lib.mapAttrs' (
      name: i: lib.nameValuePair "multikernel/${name}.conf" { text = instanceConf name i; }
    ) cfg.instances;

    systemd.services = {
      multikernel-pool = {
        description = "multikernel resource pool";
        wantedBy = [ "multi-user.target" ];
        after = [ "sys-fs-multikernel.mount" ];
        requires = [ "sys-fs-multikernel.mount" ];

        # A restart would empty the pool and build it again, which fails while
        # an instance holds a CPU and needlessly drops and re-adds the CPUs
        # when it does not. Reload runs the reconciler against the new request
        # instead, so the pool grows or shrinks in place.
        restartIfChanged = false;
        reloadIfChanged = true;

        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = poolRequest {
            inherit (cfg.pool) cpus memory;
            devices = poolDevices;
          };
          ExecReload = poolRequest {
            inherit (cfg.pool) cpus memory;
            devices = poolDevices;
          };
          # Asking for nothing hands every pool CPU, chunk and device back.
          # `kerf init` refuses this while an instance holds a resource, naming
          # the instances to delete first, so the instance units have to stop
          # before this runs. They order themselves after this unit and require
          # it, which gives systemd that order.
          ExecStop = poolRequest {
            cpus = null;
            memory = null;
            devices = [ ];
          };
        };
      };
    }
    // lib.mapAttrs' instanceService cfg.instances
    // lib.mapAttrs' storeImageService (lib.filterAttrs (_: i: i.store.enable) cfg.instances);
  };
}
