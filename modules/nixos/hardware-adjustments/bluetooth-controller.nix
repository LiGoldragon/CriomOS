{ horizon, lib, ... }:

let
  facts = import ./bluetooth-le-audio-facts.nix;
  chip =
    if horizon ? cluster && horizon.node ? name then
      lib.attrByPath [ horizon.cluster horizon.node.name ] null facts.hosts
    else
      null;
in
if chip == null then null else facts.chips.${chip}
