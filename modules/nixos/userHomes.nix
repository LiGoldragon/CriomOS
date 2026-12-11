{
  config,
  horizon,
  inputs,
  constants,
  lib,
  pkgs,
  ...
}:
let
  inherit (builtins) mapAttrs;

  # What the system closure tells its activator about the Homes it embeds.
  activations = lib.importJSON ./home-activations.json;

  usersByName = inputs.criomos-home.horizonUsersByName horizon.users;

  mkUserConfig = name: user: { lib, osConfig, ... }: {
    _module.args = {
      inherit user;
    };
    home.stateVersion = "26.05";
    # The deployed Home activation package runs directly, outside the NixOS
    # home-manager service environment. Carry the consumer's backup policy
    # into that activation DAG so collision handling remains managed.
    home.activation = lib.optionalAttrs (osConfig.home-manager.backupFileExtension != null) {
      exportBackupFileExtension = lib.hm.dag.entryBefore [ "checkLinkTargets" ] ''
        export HOME_MANAGER_BACKUP_EXT=${lib.escapeShellArg osConfig.home-manager.backupFileExtension}
      '';
    };
    # What a user runs on this node is the capability vector of its key here.
    criomosHome.curriculum.enable = builtins.elem "AgentStack" user.capabilities;
    criomosHome.codexNextCandidate.enable = builtins.elem "CodexCandidate" user.capabilities;
    # A Home on the builder uses the system toolchain.
    criomosHome.rustIteration.enable = osConfig.criomos.rustIteration.enable;
  };

  # Deploy a user's home ONLY on nodes where that user has a presence — i.e. a
  # per-node public-key entry for THIS viewpoint node (`hasPublicKey`). `horizon.users`
  # is the FULL cluster user set (every node's projection lists all users, for
  # identity/keys/trust — e.g. both prometheus and ouranos list `bird` even
  # though `bird`'s home-nodes are only tiger/zeus). A user's HOME belongs only
  # on the nodes their per-node `pub_keys` map names. Without this filter every
  # node built every user's home (prometheus built `bird`'s home though `bird`
  # has no key there), dragging in unrelated home closures — and any orphaned
  # dep in one of those homes (e.g. a force-pushed git rev) fails the whole
  # node's eval even where that home does not belong.
  homeUsers = lib.filterAttrs (_name: user: user.hasPublicKey) usersByName;

  # The unit Home Manager's NixOS module declares for a user's Home.
  unitName = name: "home-manager-${name}";

  # One entry per embedded Home, in name order: the user, the unit that
  # activates it, and the activation package that unit runs. Lojix reads it
  # from the realized closure and starts each unit itself; nothing derives
  # the roster from unit names.
  homeActivationsDatom = pkgs.writeText activations.fileName (
    let
      entries = lib.mapAttrsToList (
        name: home: "{ ${name} ${unitName name}.service ${home.home.activationPackage} }"
      ) config.home-manager.users;
    in
    if entries == [ ] then "[]\n" else "[ ${lib.concatStringsSep "\n  " entries} ]\n"
  );

in
{
  # A Home profile installation on a slow disk runs past the upstream
  # five-minute activation deadline; the allowance is bounded.  Its own /tmp
  # holds the profile tree `nix profile` builds and leaves behind there, about
  # a million entries for a full Home, and goes when the service ends.
  #
  # Nothing wants the unit: neither a boot nor a switch starts it, so a Home
  # stays what was last activated until its activator starts the unit.
  systemd.services = lib.mapAttrs' (
    name: _:
    lib.nameValuePair (unitName name) {
      wantedBy = lib.mkForce [ ];
      serviceConfig = {
        TimeoutStartSec = lib.mkForce "20min";
        PrivateTmp = true;
        RemainAfterExit = lib.mkForce false;
      };
    }
  ) homeUsers;

  system.systemBuilderCommands = ''
    cp ${homeActivationsDatom} $out/${activations.fileName}
  '';
  system.build.homeActivations = homeActivationsDatom;

  home-manager = {
    backupFileExtension = "backup";
    # `inputs` deliberately NOT in extraSpecialArgs — CriomOS-home's
    # homeModules.default wrapper sets _module.args.inputs to
    # CriomOS-home's own flake inputs (which is what its modules need;
    # see CriomOS-home/flake.nix). Passing CriomOS's `inputs` here
    # would shadow that via specialArgs precedence.
    extraSpecialArgs = {
      # `pkgs` is the exact package set that CriomOS-home used to construct its
      # standalone output.  Passing it directly preserves the embedded Home
      # activation package identity.
      inherit horizon constants pkgs;
      homeSystem = pkgs.stdenv.hostPlatform.system;
    };
    sharedModules = [ inputs.criomos-home.homeModules.default ];
    useGlobalPkgs = true;
    users = mapAttrs mkUserConfig homeUsers;
  };
}
