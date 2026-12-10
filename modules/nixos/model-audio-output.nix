{ lib, ... }:
{
  # A machine whose model has an audio output that Horizon does not yet name:
  # its row in modelFactsIndex (metal/default.nix) sets this, and normalize.nix
  # turns the sound server on for it as for an edge node. It stands in for the
  # node's MediaCenter capability (Horizon 0.23.0, svdg): the commit that
  # reads MediaCenter removes this option and the model fact together, so the
  # two never decide sound at once.
  options.criomos.modelAudioOutput = lib.mkOption {
    type = lib.types.bool;
    default = false;
    internal = true;
    description = "Whether the machine model's audio output turns the sound server on.";
  };
}
