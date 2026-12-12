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
      shared = home.criomosHome.codex01773;
      homeDirectory = home.home.homeDirectory;
      name = shared.unit + ".service";
      target = "${home.xdg.configHome}/systemd/user/${name}";
      source = home.home.file.${target}.source;
      config = (permissionPlan home.home.activation.mergeCodex01773PermissionDefaults) // {
        # Pinned Hexis resolves snapshot/lock under $HOME/.local/state/hexis.
        # Only that invocation gets this home; the endpoint and manager do not.
        applyHome = "${shared.homeDirectory}/hexis-home";
      };
      clients = {
        flow = shared.clientExecutable;
        remote = shared.remoteClientExecutable;
      };
      plan = pkgs.writeText "codex-shared-side-lane.json" (builtins.toJSON {
        inherit homeDirectory config clients;
        unit = { inherit name source target; };
        requiresAbsent = [ config.path config.applyHome target ];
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
  lib.filterAttrs (_: home: builtins.hasAttr home.criomosHome.codex01773.unit home.systemd.user.services) users
)
