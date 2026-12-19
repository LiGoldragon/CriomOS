# A media center: the node's MediaCenter capability (Horizon 0.23.0, svdg).
# normalize.nix turns the sound server on for it, as for an edge node. Here
# media-center.target is the user target that starts the sound server for
# whoever plays on the node's outputs. Its startup decides whether it starts
# with the user's manager at boot (Resident) or by hand, with
# `systemctl --user start media-center.target` (Auxiliary); a player that
# connects starts the sound server through its sockets either way.
{
  horizon,
  lib,
  ...
}:
let
  nodeServices = import ../../nix-helpers/node-services.nix { inherit lib; };
  inherit (horizon.node) behavesAs;
  mediaCenter = nodeServices.payload horizon.node.capabilities "mediaCenter";
  soundServer = [
    "pipewire.service"
    "pipewire-pulse.service"
    "wireplumber.service"
  ];
in
lib.mkIf behavesAs.mediaCenter {
  systemd.user.targets.media-center = {
    description = "Media center: the sound server for what plays on this node's outputs";
    wants = soundServer;
    after = soundServer;
    wantedBy = lib.optional (mediaCenter.startup == "Resident") "default.target";
  };
}
