# Whether this node is the builder: a remote Nix builder that behaves as a
# center. The builder, client, retention and store-collection modules each
# import this module and read the answer from it.
{ lib, horizon, ... }:
{
  options.criomos.nix.receivesBuilds = lib.mkOption {
    type = lib.types.bool;
    readOnly = true;
    internal = true;
    default = (horizon.node.isRemoteNixBuilder or false) && (horizon.node.behavesAs.center or false);
    description = "Whether this node is the center builder that receives the cluster's Nix builds.";
  };
}
