{
  lib,
  stdenv,
  fetchFromGitHub,
  kernel,
  kmod,
  kernelModuleMakeFlags,
}:

stdenv.mkDerivation {
  pname = "lazy-cma";
  # There are no releases; version.h carries the number the module reports.
  version = "1.0.0-unstable-2026-05-23";

  src = fetchFromGitHub {
    owner = "multikernel";
    repo = "lazy_cma";
    rev = "46dc48719f08ccd628c082ac436b7011c48cc9b9";
    hash = "sha256-X/WPkT3DaHZzw1e0pwraZsmBxQMGeVKuY9oHJSqH5Vg=";
  };

  nativeBuildInputs = [ kmod ] ++ kernel.moduleBuildDependencies;

  makeFlags = kernelModuleMakeFlags ++ [
    "KDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    "CC=${stdenv.cc.targetPrefix}cc"
  ];

  installPhase = ''
    runHook preInstall

    install -Dm444 -t "$out/lib/modules/${kernel.modDirVersion}/extra" \
      lazy_cma.ko lazy_kdump.ko
    install -Dm555 -t "$out/bin" lazy_cma_tool

    runHook postInstall
  '';

  meta = {
    description = "Runtime-resizable contiguous memory pools for multikernel instances";
    longDescription = ''
      Out-of-tree module providing `/dev/lazy_cma`, which registers contiguous
      physical memory pools in `/proc/iomem` at runtime. A multikernel instance
      needs a contiguous physical region for its memory; `lazy_cma` supplies one
      without a `cma=` boot parameter and without reserving the memory until an
      instance asks for it.
    '';
    homepage = "https://github.com/multikernel/lazy_cma";
    # The repository has no LICENSE file. Every source file carries an
    # SPDX-License-Identifier of GPL-2.0 and lazy_cma.c declares
    # MODULE_LICENSE("GPL"), so it is taken as GPL-2.0-only.
    license = lib.licenses.gpl2Only;
    mainProgram = "lazy_cma_tool";
    maintainers = with lib.maintainers; [ kiara ];
    platforms = [ "x86_64-linux" ];
    broken = kernel.kernelOlder "6.6";
  };
}
