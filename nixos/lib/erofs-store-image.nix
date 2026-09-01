# Shell-script fragment that packs a Nix store closure into a read-only erofs
# image. `qemu-vm.nix` and `vz-vm.nix` run it on the host when the machine
# starts. `multikernel.nix` runs it in a derivation.
{
  hostPkgs,
  # path to a file listing the store paths to pack, one per line
  storePaths,
  # filesystem label of the image
  label,
  # shell word the image is written to
  destination,
  # block size in bytes, or null for the mkfs.erofs default. DAX needs it to
  # match the page size.
  blockSize ? null,
}:
# The flag carries its own line break, so that the script is unchanged when
# `blockSize` is null.
let
  blockSizeFlag = if blockSize == null then "" else "-b ${toString blockSize} \\\n      ";
in
''
  ${hostPkgs.gnutar}/bin/tar --create \
    --absolute-names \
    --verbatim-files-from \
    --transform 'flags=rSh;s|/nix/store/||' \
    --transform 'flags=rSh;s|~nix~case~hack~[[:digit:]]\+||g' \
    --files-from ${storePaths} \
    | ${hostPkgs.erofs-utils}/bin/mkfs.erofs \
      --quiet \
      --force-uid=0 \
      --force-gid=0 \
      -L ${label} \
      -U eb176051-bd15-49b7-9e6b-462e0b467019 \
      -T 0 \
      --hard-dereference \
      ${blockSizeFlag}--tar=f \
      ${destination}
''
