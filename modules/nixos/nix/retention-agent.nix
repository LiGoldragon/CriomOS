{
  config,
  lib,
  ...
}:
let
  inherit (lib) boolToString;
in
{
  imports = [ ./role.nix ];

  nix = {
    # Nix performs this work as store paths are written.  It is event work,
    # distinct from the scheduled optimiser below.
    settings.auto-optimise-store = true;

    # Lowest priorities.
    daemonCPUSchedPolicy = "idle";
    daemonIOSchedPriority = 7;

    # A build input is kept by its use, not by a rule (store-collection.nix).
    # The builder keeps derivations, because its collector credits each
    # build's inputs from its derivation.
    extraOptions = ''
      keep-derivations = ${boolToString config.criomos.nix.receivesBuilds}
      keep-outputs = false
    '';
  };
}
