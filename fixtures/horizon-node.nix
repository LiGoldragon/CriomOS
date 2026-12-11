# The full atlas projection and the per-case hardware nodes are output of
# horizon-cli 0.27.1. Do not replace
# hardware selection in the producer with a Nix table in the tests.
# The whole atlas projection is reproduced with:
#   horizon-cli --node atlas < horizon-definition.datom
{ lib }:
let
  producerNode = (builtins.fromJSON (builtins.readFile ./horizon-projection.json)).node;

in
{
  inherit producerNode;
  # Complete node projections from the hardware option test cases.
  hardware = builtins.fromJSON (builtins.readFile ./hardware-nodes.json);

  node = overrides: lib.recursiveUpdate producerNode overrides;
}
