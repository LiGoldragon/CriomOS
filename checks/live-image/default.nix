# A Live node is a live installation image: the full CriomOS module set,
# evaluated for the Live fixture projection, yields an ISO image named after
# its node, carries no installation disks and no login password; an
# Installation node still gets its disks and no image.
#
# This evaluates the whole `nixosModules.criomos` aggregate the way the flake's
# `nixosConfigurations.target` does (readOnlyPkgs, the horizon as a
# specialArg), and forces `system.build.isoImage.drvPath` without building it.
{ inputs, pkgs, ... }:
let
  inherit (inputs.nixpkgs) lib;
  fixture = import ../../fixtures/horizon-node.nix { inherit lib; };
  projection = builtins.fromJSON (builtins.readFile ../../fixtures/horizon-projection.json);

  configurationFor =
    node:
    lib.nixosSystem {
      inherit pkgs;
      specialArgs = {
        horizon = projection // {
          inherit node;
        };
        inherit (pkgs.stdenv.hostPlatform) system;
        deployment = {
          includeHome = false;
          includeAllFirmware = true;
        };
        inherit inputs;
        criomos-lib = inputs.criomos-lib.lib;
        constants = inputs.criomos-lib.lib.constants;
      };
      modules = [
        inputs.nixpkgs.nixosModules.readOnlyPkgs
        inputs.self.nixosModules.criomos
        { system.stateVersion = "26.05"; }
      ];
    };

  live = (configurationFor fixture.producerNode).config;

  installationNode = fixture.node {
    variant = "Installation";
    isLive = false;
    isInstallation = true;
    behavesAs.iso = false;
    installation = {
      bootloader = "Uefi";
      disks = [
        {
          device = "/dev/disk/by-label/root";
          mount = "/";
          fs_type = "Ext4";
          options = [ ];
        }
        {
          device = "/dev/disk/by-label/boot";
          mount = "/boot";
          fs_type = "Vfat";
          options = [ "umask=0077" ];
        }
      ];
      swapDevices = [ ];
    };
  };
  installed = (configurationFor installationNode).config;

  expectedName = fixture.producerNode.name;
in
assert lib.assertMsg (
  fixture.producerNode.isLive && fixture.producerNode.behavesAs.iso
) "the fixture must be a Live node that behaves as an iso";
assert lib.assertMsg (
  fixture.producerNode.installation == null
) "the fixture Live node carries no installation";

# The image evaluates, without being built.
assert lib.assertMsg (builtins.isString live.system.build.isoImage.drvPath)
  "the Live node has an isoImage";

# No fileSystems come from an installation: only the image's own mounts.
assert lib.assertMsg (
  !(live.fileSystems ? "/boot") && (live.fileSystems."/".fsType or null) != "ext4"
) "a Live node must not mount installation disks";
assert lib.assertMsg (live.swapDevices == [ ]) "a Live node has no installation swap";

# No password of any kind on root (only the admin SSH keys reach it).
assert lib.assertMsg (
  live.users.users.root.password == null
  && live.users.users.root.initialPassword == null
  && live.users.users.root.hashedPassword == null
  && live.users.users.root.initialHashedPassword == null
  && live.users.users.root.hashedPasswordFile == null
  && live.users.users.root.passwordFile == null
) "root carries no password";

# The image is named after its node.
assert lib.assertMsg (
  live.image.baseName == expectedName
) "image.baseName is ${expectedName}, got ${live.image.baseName}";
assert lib.assertMsg (
  live.isoImage.volumeID == expectedName
) "isoImage.volumeID is ${expectedName}, got ${live.isoImage.volumeID}";
assert lib.assertMsg (lib.stringLength live.isoImage.volumeID <= 32) "volumeID is at most 32 bytes";

# An Installation node still gets its disks and is no image.
assert lib.assertMsg (
  installed.fileSystems."/".device == "/dev/disk/by-label/root"
  && installed.fileSystems."/".fsType == "ext4"
  && installed.fileSystems."/boot".fsType == "vfat"
  && installed.fileSystems."/boot".options == [ "umask=0077" ]
) "an Installation node gets its disks";
assert lib.assertMsg (installed.boot.loader.systemd-boot.enable
) "an Installation node gets its bootloader";
assert lib.assertMsg (!(installed.system.build ? isoImage)) "an Installation node is no image";

pkgs.runCommand "live-image-check" { } ''
  touch "$out"
''
