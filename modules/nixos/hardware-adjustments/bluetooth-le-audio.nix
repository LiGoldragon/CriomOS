{ horizon, lib, ... }:

let
  facts = import ./bluetooth-le-audio-facts.nix;
  controller = import ./bluetooth-controller.nix { inherit horizon lib; };
in
lib.mkIf (controller != null && (controller.cisCentral || controller.cisPeripheral)) {
  hardware.bluetooth = {
    enable = true;
    settings.General = facts.bluezSettings;
  };
}
