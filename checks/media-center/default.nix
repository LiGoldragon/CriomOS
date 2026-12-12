# What `modules/nixos/media-center.nix` makes of a node's MediaCenter
# capability (svdg): a media center started by hand has the user target and
# nothing starts it at boot; one started at boot has the target wanted by the
# user's default target; a node that is no media center has no target.
{ inputs, pkgs, ... }:

let
  inherit (inputs.nixpkgs) lib;

  configurationFor =
    mediaCenter: capabilities:
    (lib.nixosSystem {
      inherit pkgs;
      specialArgs = {
        horizon.node = {
          behavesAs = { inherit mediaCenter; };
          inherit capabilities;
        };
      };
      modules = [
        inputs.nixpkgs.nixosModules.readOnlyPkgs
        ../../modules/nixos/media-center.nix
        { system.stateVersion = "26.05"; }
      ];
    }).config;

  mediaCenterOf =
    startup:
    configurationFor true [
      {
        kind = "mediaCenter";
        inherit startup;
      }
    ];

  auxiliary = mediaCenterOf "Auxiliary";
  resident = mediaCenterOf "Resident";
  none = configurationFor false [ ];

  soundServer = [
    "pipewire.service"
    "pipewire-pulse.service"
    "wireplumber.service"
  ];
in
assert lib.assertMsg (
  auxiliary.systemd.user.targets ? media-center
) "a media center started by hand must have its media-center user target";
assert lib.assertMsg (
  auxiliary.systemd.user.targets.media-center.wantedBy == [ ]
) "a media center started by hand must not start at boot";
assert lib.assertMsg (lib.all (
  unit: builtins.elem unit auxiliary.systemd.user.targets.media-center.wants
) soundServer) "the media-center target must start the sound server";
assert lib.assertMsg
  (builtins.elem "default.target" resident.systemd.user.targets.media-center.wantedBy)
  "a media center started at boot must be wanted by the user's default target";
assert lib.assertMsg (
  !(none.systemd.user.targets ? media-center)
) "a node that is no media center must have no media-center target";

pkgs.runCommand "media-center-check" { } ''
  touch "$out"
''
