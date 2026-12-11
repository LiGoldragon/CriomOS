{
  lib,
  horizon,
  modulesPath,
  ...
}:
let
  inherit (lib) mkOverride;
  inherit (horizon) node;
  inherit (horizon.node) behavesAs;

  # The image is named by its node, as the vision's datom names it
  # (live-install-minimal, live-install-graphical); the volume label is at
  # most 32 bytes (ISO 9660), so a node name is at most 32 characters.
  imageName = node.name;
in
{
  imports = [ (modulesPath + "/installer/cd-dvd/iso-image.nix") ];

  boot = {
    supportedFilesystems = mkOverride 10 [
      "ext2"
      "ext3"
      "ext4"
      "btrfs"
      "vfat"
      "xfs"
      "ntfs"
      "ntfs3g"
    ];
  };

  hardware.enableAllFirmware = behavesAs.bareMetal;

  image.baseName = lib.mkForce imageName;

  isoImage = {
    volumeID = imageName;

    makeUsbBootable = true;
    makeEfiBootable = true;
  };
}
