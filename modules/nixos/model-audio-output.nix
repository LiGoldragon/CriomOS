{ lib, ... }:
{
  # Metal passes through horizon.node.hasModelAudioOutput; normalize enables
  # the sound server for it as for an edge node. The separate MediaCenter
  # change replaces this temporary option with that declared capability.
  options.criomos.modelAudioOutput = lib.mkOption {
    type = lib.types.bool;
    default = false;
    internal = true;
    description = "Whether the machine model's audio output turns the sound server on.";
  };
}
