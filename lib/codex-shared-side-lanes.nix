{
  lib,
  pkgs,
  users,
}:
let
  # The locked Hexis wrapper only exports an activation entry, so recover
  # its exact arguments, carrying their Nix store context with them.
  permissionPlan = activation:
    let
      line = activation.data;
      matched = builtins.match
        ''[[:space:]]*\$DRY_RUN_CMD ([^[:space:]]+) apply[[:space:]]*\\[[:space:]]*--file "([^"]+)"[[:space:]]*\\[[:space:]]*--declared ([^[:space:]]+)[[:space:]]*''
        line;
      storeValue = i: builtins.appendContext (builtins.elemAt matched i) (builtins.getContext line);
    in
    {
      hexis = storeValue 0;
      path = builtins.elemAt matched 1;
      declared = storeValue 2;
    };
  bundle = _: home:
    let
      shared = home.criomosHome.codex0177;
      homeDirectory = home.home.homeDirectory;
      name = shared.unit + ".service";
      target = "${home.xdg.configHome}/systemd/user/${name}";
      source = home.home.file.${target}.source;
      config = (permissionPlan home.home.activation.mergeCodex0177PermissionDefaults) // {
        # Hexis also writes a snapshot and lock. The standalone loader sets
        # XDG_STATE_HOME only for that invocation, not the user manager.
        stateDirectory = "${shared.homeDirectory}/hexis-state";
      };
      clients = {
        flow = shared.clientExecutable;
        remote = shared.remoteClientExecutable;
      };
      plan = pkgs.writeText "codex-shared-side-lane.json" (builtins.toJSON {
        inherit homeDirectory config clients;
        unit = { inherit name source target; };
        requiresAbsent = [ config.path config.stateDirectory target ];
        requiresDirectory = builtins.dirOf target;
        add = [ "createConfig" "linkUnit" "reloadUserManager" ];
        remove = [
          "unlinkUnit"
          "removeUnchangedConfig"
          "removeUnchangedHexisState"
          "removePrivateDirectoryIfCreatedAndEmpty"
          "reloadUserManager"
        ];
        # The loader must require the common unit directory to exist and
        # record any private directory it creates to remove only if empty.
        privateDirectory = shared.homeDirectory;
      });
    in
    pkgs.runCommand "codex-shared-side-lane-${shared.version}" { } ''
      mkdir -p "$out/bin" "$out/unit"
      ln -s ${lib.escapeShellArg clients.flow} "$out/bin/${builtins.baseNameOf clients.flow}"
      ln -s ${lib.escapeShellArg clients.remote} "$out/bin/${builtins.baseNameOf clients.remote}"
      ln -s ${lib.escapeShellArg (toString source)} "$out/unit/${name}"
      ln -s ${plan} "$out/plan.json"
    '';
in
lib.mapAttrs bundle (
  lib.filterAttrs (_: home: builtins.hasAttr home.criomosHome.codex0177.unit home.systemd.user.services) users
)
