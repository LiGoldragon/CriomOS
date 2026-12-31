{
  lib,
  pkgs,
  horizon,
  ...
}:
{
  # Only an explicitly built report input. No package installation, unit,
  # root registration, or change to the running Nix retention settings.
  system.build.nixRetentionPolicy = pkgs.writeText "nix-retention-policy.json" (
    builtins.toJSON (
      import ./retention-policy.nix {
        inherit lib;
        inherit (horizon) node;
      }
    )
  );
}
