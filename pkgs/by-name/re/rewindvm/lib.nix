# Derivations that build in Rewind VM, with the machine in the derivation.
#
# The two functions take the machine first and a derivation second. They
# return the derivation with its builder in the VM. The machine is the
# `rewindFlags` attribute: the options of `rewind run`. Thus the hash of
# the derivation covers the clock, the seed and the schedule.
#
#   rewindvm.lib.inRewind { epoch = 1790985600; } hello
#
# A `layers` list in the first argument gives store layers (`storeLayer`)
# that the VM mounts below the image of the build. The layers are not part
# of the machine: they go into `rewindLayers`, not `rewindFlags`.
#
# A `nodes` list in the first argument makes the build one machine of a
# network. Node 0 is the build: it gives only `vlans`, the VLANs of its
# NICs. Each other node is a peer that boots `boot` as PID 1, with `mem`
# MiB of memory (default 1024) and a NIC on each of its `vlans`. Each node
# can give the `number` in the last byte of its MACs, as a NixOS test
# numbers its nodes; node `i` has the number `i + 1` otherwise. The nodes
# go into `rewindNodes`, and the hash of the derivation covers each
# `boot`. Rewind VM records the turns of each node: node 0 in the run,
# and each peer in `peers/<i>` of the run.
#
# With `nodes`, a `latencyNs` number in the first argument gives the
# latency of the network in nanoseconds. It goes into `rewindLatencyNs`.
# Without it, `rewind build` uses its default latency.
{
  lib,
  runtimeShell,
  runCommand,
  writeText,
  closureInfo,
  jq,
  rewindvm,
  src,
}:
let
  # The CPU vendors of a run. The fixed CPU model of the guest keeps the
  # vendor of the host, so two vendors give two different runs.
  vendors = [
    "amd"
    "intel"
  ];

  # The system feature with which a derivation asks nix-daemon for the
  # uid-range sandbox, as a NixOS test with containers does.
  uidRange = "uid-range";

  # Whether `drv` asks for the uid-range sandbox. The VM gives the builder
  # of `drv` this sandbox, so the request moves from the features of the
  # host to the `rewindSandbox` attribute.
  uidRangeAsked = drv: lib.elem uidRange (drv.drvAttrs.requiredSystemFeatures or [ ]);

  # The features that `drv` asks of the host, without uid-range.
  hostFeatures = drv: lib.remove uidRange (drv.drvAttrs.requiredSystemFeatures or [ ]);

  machineOf =
    {
      # The wall clock of the VM at boot, in seconds since the Unix epoch.
      # Required: the default of `rewind` is the start of today.
      epoch,
      # The seed of the randomness of the VM.
      seed ? 0,
      # The thread schedule. 0 is the schedule without perturbation.
      schedule ? 0,
      # What moves the clock of the VM in addition to exits: the branch
      # counter of the builder ("branches"), or nothing ("exits").
      # "branches" builds only on a builder with the system feature
      # `rewind-branches`, which has the performance counters in its sandbox.
      clock ? "branches",
      # Whether the VM can be interrupted while it computes without exits,
      # at the branch count of its timer. Needs `clock = "branches"`.
      # Experimental: the VM steps one instruction at a time near the
      # timer, which a guest can see in its trap flag.
      preempt ? false,
      # The CPU of the VM: x86-64-v3 ("v3"), or v3 without ERMS and
      # PREFETCHW ("v3-compat"), which each v3 machine can show.
      cpu ? "v3-compat",
      # The CPU vendor of the machines that build the derivation.
      vendor ? "amd",
      # The number of CPUs that the VM reports, and `NIX_BUILD_CORES`. The
      # VM has one vCPU.
      cores ? 1,
      # The memory of the VM in MiB. The build directory and the outputs
      # are in memory too.
      mem ? 1024,
    }:
    assert lib.assertMsg (builtins.isInt epoch) "rewind: epoch is seconds since the Unix epoch";
    assert lib.assertOneOf "clock" clock [
      "branches"
      "exits"
    ];
    assert lib.assertMsg (preempt -> clock == "branches") "rewind: preempt needs clock = \"branches\"";
    assert lib.assertOneOf "cpu" cpu [
      "v3"
      "v3-compat"
    ];
    assert lib.assertOneOf "vendor" vendor vendors;
    {
      inherit
        epoch
        seed
        schedule
        clock
        preempt
        cpu
        vendor
        cores
        mem
        ;
    };

  # The builder of `inRewind`, as a store path of its own. A path into
  # `src` would make all of `src` an input of each derivation that the
  # function changes.
  script = runCommand "in-rewind.sh" { } ''
    cp ${src}/nix/in-rewind.sh $out
  '';

  split = args: {
    machine = machineOf (
      removeAttrs args [
        "latencyNs"
        "layers"
        "nodes"
      ]
    );
    latencyNs = args.latencyNs or null;
    layers = args.layers or [ ];
    nodes = args.nodes or [ ];
  };

  # Node `index` of a `nodes` list as `rewind build` reads it. Node 0 is
  # the build, which boots its own builder with the memory of the machine.
  nodeOf =
    index: node:
    let
      name = "rewind: node ${toString index}";
      allowed =
        if index == 0 then
          [
            "number"
            "vlans"
          ]
        else
          [
            "boot"
            "mem"
            "number"
            "vlans"
          ];
      unknown = lib.subtractLists allowed (lib.attrNames node);
    in
    assert lib.assertMsg (unknown == [ ]) (
      "${name} gives ${lib.concatStringsSep ", " unknown}, but takes only ${lib.concatStringsSep ", " allowed}"
      + lib.optionalString (index == 0) "; node 0 is the build itself"
    );
    assert lib.assertMsg (index == 0 || node ? boot) "${name} gives no boot";
    assert lib.assertMsg (lib.all builtins.isInt (node.vlans or [ ])) "${name}: vlans are numbers";
    assert lib.assertMsg (builtins.isInt (node.number or 1)) "${name}: number is a number";
    node
    # The interpolation keeps the context of `boot`, thus its derivation
    # is an input of the build.
    // lib.optionalAttrs (node ? boot) { boot = "${node.boot}"; };

  # No attribute when there are no nodes, so that a derivation of one
  # machine keeps the same hash.
  nodesAttr =
    nodes:
    assert lib.assertMsg (builtins.isList nodes) "rewind: nodes is a list";
    lib.optionalAttrs (nodes != [ ]) {
      rewindNodes = builtins.toJSON (lib.imap0 nodeOf nodes);
    };

  # No attribute without a latency, so that the derivation keeps the
  # hash that it has with the default latency.
  latencyAttr =
    nodes: latencyNs:
    lib.optionalAttrs (latencyNs != null) (
      assert lib.assertMsg (
        builtins.isInt latencyNs && latencyNs > 0
      ) "rewind: latencyNs is a number of nanoseconds above 0";
      assert lib.assertMsg (nodes != [ ]) "rewind: latencyNs needs nodes";
      {
        rewindLatencyNs = toString latencyNs;
      }
    );

  # No attribute when there are no layers, so that such a derivation keeps
  # the same hash as upstream gives it.
  layersAttr =
    layers:
    lib.optionalAttrs (layers != [ ]) {
      rewindLayers = lib.concatMapStringsSep " " toString layers;
    };

  # A machine as options of `rewind run`. Each option is written, so that
  # a change of a default in `rewind` changes no build.
  flagsOf =
    machine:
    lib.concatStringsSep " " (
      [
        "--epoch ${toString machine.epoch}"
        "--seed ${toString machine.seed}"
        "--schedule ${toString machine.schedule}"
        "--cpu ${machine.cpu}"
        "--clock ${machine.clock}"
      ]
      ++ lib.optional machine.preempt "--experimental-preempt"
      ++ [
        "--cores ${toString machine.cores}"
        "--mem ${toString machine.mem}"
      ]
    );
in
{
  inherit vendors;

  /**
    An image of the closure of `rootPaths`, packed as `rewind` packs the
    image of a run. Give it in `layers` to the builds that share the
    closure: each build then packs only the paths that are not in the
    layer.

    # Type

    ```
    storeLayer :: String -> [ Path ] -> Derivation
    ```
  */
  storeLayer =
    name: rootPaths:
    runCommand name
      {
        closure = closureInfo { inherit rootPaths; };
      }
      ''
        ${lib.getExe rewindvm} layer --paths-from "$closure/store-paths" "$out"
      '';

  /**
    `drv` with a builder that starts the VM in the sandbox of Nix and runs
    the builder of `drv` in it. The result is a usual x86_64-linux
    derivation. A nix-daemon builds it on a machine with the system
    features `kvm` and `rewind-<vendor>`.

    # Type

    ```
    inRewind :: AttrSet -> Derivation -> Derivation
    ```

    # Inputs

    1\. The machine: `epoch` (required), `seed`, `schedule`, `clock`, `cpu`, `vendor`, `cores`, `mem`, `layers`, `nodes`, and `latencyNs`.

    2\. The derivation. It must not be a fixed-output derivation.

    # Example

    ```nix
    rewindvm.lib.inRewind { epoch = 1790985600; } hello
    ```
  */
  inRewind =
    args: drv:
    let
      inherit (split args)
        machine
        latencyNs
        layers
        nodes
        ;

      # Each store path that `drv` names, in one file. The closure of the
      # file is the closure that the builder of `drv` can read. The systems
      # that the peers boot are in this closure too.
      inputs = writeText "${drv.name}-inputs" (builtins.toJSON (drv.drvAttrs // nodesAttr nodes));
      closure = closureInfo { rootPaths = [ inputs ]; };
    in
    assert lib.assertMsg (!(drv.drvAttrs ? outputHash)) ''
      inRewind: ${drv.name} is a fixed-output derivation. Nix builds it with the network, and a build in Rewind has no network.
    '';
    lib.overrideDerivation drv (
      _:
      {
        builder = runtimeShell;
        args = [
          script
          (lib.getExe rewindvm)
          (lib.getExe jq)
          "${closure}/store-paths"
          "${inputs}"
          drv.drvAttrs.builder
        ]
        ++ (drv.drvAttrs.args or [ ]);

        requiredSystemFeatures =
          hostFeatures drv
          ++ [
            "kvm"
            "rewind-${machine.vendor}"
          ]
          ++ lib.optional (machine.clock == "branches") "rewind-branches";
        ${if uidRangeAsked drv then "rewindSandbox" else null} = uidRange;

        rewindFlags = "${flagsOf machine} --vendor ${machine.vendor}";
        rewindRuntime = toString rewindvm;
      }
      // layersAttr layers
      // nodesAttr nodes
      // latencyAttr nodes latencyNs
    );
}
