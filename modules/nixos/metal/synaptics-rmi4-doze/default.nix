# The driver of the Synaptics RMI4 touchpads alone, out of the source of the
# kernel it is loaded into, with two patches by its maintainer that Linux does
# not have yet.
#
# Without them the driver writes the pad's doze holdoff back as zero, at every
# start and after every sleep. The pad may then wake too late for a short tap,
# and show it for a single report or not at all.
# https://lore.kernel.org/linux-input/20261226230621.1562985-1-dmitry.torokhov@gmail.com
#
# Once the kernel has the patches they no longer apply, this build fails, and
# the whole directory goes, with the model fact that turns it on.
{
  lib,
  stdenv,
  kernel,
  kernelModuleMakeFlags,
}:

let
  driver = "drivers/input/rmi4";
in
stdenv.mkDerivation {
  pname = "synaptics-rmi4-doze";
  inherit (kernel) version src;

  patches = [
    ./0001-do-not-write-zero-doze-holdoff.patch
    ./0002-keep-ctrl0-across-suspend.patch
  ];

  unpackPhase = ''
    runHook preUnpack
    mkdir source
    tar -xf $src --strip-components=1 -C source --wildcards '*/${driver}'
    cd source
    runHook postUnpack
  '';

  hardeningDisable = [ "pic" ];
  nativeBuildInputs = kernel.moduleBuildDependencies;
  makeFlags = kernelModuleMakeFlags ++ [
    "-C"
    "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
  ];
  enableParallelBuilding = true;

  # `updates` is searched before the kernel's own modules.
  preBuild = ''
    makeFlagsArray+=(M=$PWD/${driver} INSTALL_MOD_PATH=$out INSTALL_MOD_DIR=updates)
  '';
  buildFlags = [ "modules" ];
  installTargets = [ "modules_install" ];

  meta = {
    description = "Synaptics RMI4 touchpad driver that leaves the doze holdoff to the pad";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
  };
}
