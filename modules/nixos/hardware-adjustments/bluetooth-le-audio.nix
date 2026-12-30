{ horizon, lib, ... }:

let
  facts = import ./bluetooth-le-audio-facts.nix;
  chip =
    if horizon ? cluster && horizon.node ? name then
      lib.attrByPath [ horizon.cluster horizon.node.name ] null facts.hosts
    else
      null;
  controller = if chip == null then null else facts.chips.${chip};
in
lib.mkIf (controller != null && (controller.cisCentral || controller.cisPeripheral)) {
  hardware.bluetooth = {
    enable = true;
    settings.General = facts.bluezSettings;
  };
}
