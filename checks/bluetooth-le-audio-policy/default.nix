{ inputs, pkgs, ... }:

let
  inherit (inputs.nixpkgs) lib;

  configFor = horizon: extraModules:
    (lib.nixosSystem {
      inherit pkgs;
      specialArgs = { inherit horizon; };
      modules = [
        inputs.nixpkgs.nixosModules.readOnlyPkgs
        ../../modules/nixos/edge/default.nix
      ] ++ extraModules;
    }).config.hardware.bluetooth;

  horizonFor = cluster: name: edge: {
    inherit cluster;
    node = {
      inherit name;
      size = "Max";
      behavesAs = { inherit edge; };
    };
  };
  baseline = horizon: configFor horizon [ ];
  candidate = horizon: configFor horizon [ ../../modules/nixos/hardware-adjustments/bluetooth-le-audio.nix ];
  policy = bluetooth: { inherit (bluetooth) enable powerOnBoot settings; };
  ouranos = horizonFor "goldragon" "ouranos" true;
  original = baseline ouranos;
  enabled = candidate ouranos;
  unchanged = horizon: policy (candidate horizon) == policy (baseline horizon);
in
assert lib.assertMsg (enabled.enable && enabled.powerOnBoot == original.powerOnBoot)
  "AX211 must enable LE Audio without changing Bluetooth power policy";
assert lib.assertMsg (
  enabled.settings == lib.recursiveUpdate original.settings {
    General = {
      ControllerMode = "dual";
      Experimental = true;
      KernelExperimental = "6fbaf188-05e0-496a-9885-d6ddfdb4e03e";
    };
  }
) "AX211 must enable BlueZ experimental support and the ISO socket only, in dual mode";
assert lib.assertMsg (unchanged (horizonFor "goldragon" "zeus" true))
  "the measured AX201 must keep its existing Classic Bluetooth configuration";
assert lib.assertMsg (unchanged (horizonFor "goldragon" "unlisted-edge" true))
  "an Edge node without a measured controller must keep its BlueZ settings";
assert lib.assertMsg (unchanged (horizonFor "goldragon" "unlisted-non-edge" false))
  "a non-Edge node without a measured controller must keep its BlueZ settings";
assert lib.assertMsg (unchanged (horizonFor "other-cluster" "ouranos" true))
  "a like-named node elsewhere must not get the measured controller's settings";

pkgs.runCommand "bluetooth-le-audio-policy" { } ''
  touch "$out"
''
