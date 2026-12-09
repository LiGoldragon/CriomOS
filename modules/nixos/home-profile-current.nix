{ config, lib, pkgs, ... }:
let
  aggregate = config.home.path;
  manifest = "${config.home.profileDirectory}/manifest.json";
  matching = pkgs.writeText "home-profile-current.jq" (builtins.readFile ./home-profile-current.jq);
  q = lib.escapeShellArg;
in
{
  # Keep Home Manager's own install action and its DAG position. A matching
  # aggregate does not need removing and reinstalling on every system boot.
  options.home.activation = lib.mkOption {
    apply = entries:
      if config.submoduleSupport.externalPackageInstall || !(entries ? installPackages) then
        entries
      else
        entries // {
          installPackages = entries.installPackages // {
            data = ''
              if ! ${pkgs.jq}/bin/jq -e --arg name ${q aggregate.name} --arg wanted ${q (toString aggregate)} \
                   -f ${matching} ${q manifest} >/dev/null 2>&1; then
                ${entries.installPackages.data}
              fi
            '';
          };
        };
  };
}
