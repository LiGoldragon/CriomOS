{ lib, node }:
let
  data = lib.importJSON ./retention-plan.json;
  role =
    if (node.isRemoteNixBuilder or false) && (node.behavesAs.center or false) then
      "builder"
    else
      "other";
in
removeAttrs data [ "roles" ]
// data.roles.${role}
// {
  inherit role;
  host = node.name;
  headroom = node.headroom or null;
}
