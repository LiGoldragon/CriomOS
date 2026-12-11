# vision:nix-builds:0 on a node.
#
# - A node that declares Headroom gets a collector. Any store write starts
#   it. Below the Low watermark it prunes links and deletes dead paths, least
#   used first, until free space reaches High.
# - The builder gets the registry's editor, which Lojix calls as a target
#   tool. Where it also collects, a post-build hook records each build in the
#   journal, and its collector credits the build's paths from there.
#
# Every name, path and number the parts decide by is in
# store-collection.json:
#
# - store, database: the store directory, and the directory of Nix's database
#   that the path unit watches;
# - rootDirectory, indirectRootDirectory, profileDirectory: where Nix keeps
#   its roots and its profiles;
# - registry, registryCommand: the registry profile, and its editor's name;
# - collectorUnit, stateDirectory, ledgerFile: the collector's unit, and
#   where its ledger is kept;
# - useIdentifier: the journal identifier the post-build hook writes under;
# - halfLifeDays: how fast a use's weight halves;
# - keptLinkNames: the links, by name, whose roots stay registered;
# - keptGenerationTargets: links whose target keeps the generation that
#   points at it, such as the booted system;
# - absentHeadroomWarning: what evaluation says where no Headroom is declared.
{
  config,
  lib,
  pkgs,
  horizon,
  ...
}:
let
  data = lib.importJSON ./store-collection.json;
  headroom = horizon.node.headroom or null;
  collects = headroom != null;
  inherit (config.criomos.nix) receivesBuilds;

  nix = config.nix.package;
  python = pkgs.python3;
  scripts = ./store-collection;
  settingsFile = name: value: pkgs.writeText "${name}.json" (builtins.toJSON value);

  collectorSettings = settingsFile data.collectorUnit (
    data
    // {
      inherit (headroom) low high;
      nix = "${nix}/bin/nix";
      nixStore = "${nix}/bin/nix-store";
      nixEnv = "${nix}/bin/nix-env";
      journalctl = "${config.systemd.package}/bin/journalctl";
    }
  );

  registrySettings = settingsFile data.registryCommand {
    inherit (data) registry;
    nix = "${nix}/bin/nix";
    python = "${python}";
    linkFarm = "${scripts}/link-farm.py";
    expression = "${scripts}/registry.nix";
  };

  registryEditor = pkgs.writeShellScriptBin data.registryCommand ''
    exec ${python}/bin/python3 -B ${scripts}/registry.py ${registrySettings} "$@"
  '';

  useHook = pkgs.writeShellScript data.useIdentifier ''
    exec ${pkgs.util-linux}/bin/logger --tag ${lib.escapeShellArg data.useIdentifier} -- "$DRV_PATH"
  '';
in
{
  imports = [ ./role.nix ];

  config = lib.mkMerge [
    { warnings = lib.optional (!collects) data.absentHeadroomWarning; }

    (lib.mkIf receivesBuilds { environment.systemPackages = [ registryEditor ]; })

    (lib.mkIf collects {
      systemd.paths.${data.collectorUnit} = {
        wantedBy = [ "multi-user.target" ];
        pathConfig.PathModified = data.database;
      };

      systemd.services.${data.collectorUnit} = {
        # Every store write starts it, and most starts end at once with enough
        # free space. So it has no start limit, and only its own reports, at
        # notice, reach the journal.
        startLimitIntervalSec = 0;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${python}/bin/python3 -B ${scripts}/collect.py ${collectorSettings}";
          StateDirectory = data.stateDirectory;
          LogLevelMax = "notice";
          CPUSchedulingPolicy = "idle";
          IOSchedulingClass = "idle";
        };
      };
    })

    (lib.mkIf (collects && receivesBuilds) { nix.settings.post-build-hook = useHook; })
  ];
}
