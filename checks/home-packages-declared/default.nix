{ inputs, pkgs, ... }:
let
  lib = pkgs.lib;
  evaluation = import (inputs.nixpkgs + "/nixos/lib/eval-config.nix") {
    system = pkgs.stdenv.hostPlatform.system;
    specialArgs = {
      constants = { };
      horizon.node = {
        isRemoteNixBuilder = false;
        behavesAs.center = false;
      };
      horizon.users = {
        first = {
          hasPublicKey = true;
          capabilities = [ ];
        };
        second = {
          hasPublicKey = true;
          capabilities = [ ];
        };
        absent = {
          hasPublicKey = false;
          capabilities = [ ];
        };
      };
      inputs = inputs // {
        criomos-home = {
          horizonUsersByName = users: users;
          homeModules.default = { lib, ... }: {
            options.criomosHome = {
              curriculum.enable = lib.mkEnableOption "fixture curriculum";
              codexNextCandidate.enable = lib.mkEnableOption "fixture candidate";
              rustIteration.enable = lib.mkEnableOption "fixture iteration Cargo";
            };
          };
        };
      };
    };
    modules = [
      inputs.home-manager.nixosModules.home-manager
      ../../modules/nixos/userHomes.nix
      ../../modules/nixos/rust-iteration.nix
      {
        system.stateVersion = "26.05";
        users.users.first = {
          isNormalUser = true;
          home = "/home/first";
        };
        users.users.second = {
          isNormalUser = true;
          home = "/home/second";
        };
      }
    ];
  };
  cfg = evaluation.config;
  names = [
    "first"
    "second"
  ];
  # A Home's packages reach its account as declared packages, and its
  # activation runs no Nix step: it installs, removes and roots nothing.
  activations = map (name: cfg.home-manager.users.${name}.home.activationPackage) names;
  valid =
    name:
    let
      home = cfg.home-manager.users.${name}.home;
      unit = cfg.systemd.units."home-manager-${name}.service".text;
    in
    assert builtins.elem home.path cfg.users.users.${name}.packages;
    assert home.profileDirectory == "/etc/profiles/per-user/${name}";
    assert home.activation.installPackages.data == "";
    assert !home.activationGenerateGcRoot;
    assert !(lib.hasInfix "PrivateTmp" unit);
    assert lib.hasInfix "RemainAfterExit=yes" unit;
    true;
in
assert cfg.home-manager.useUserPackages;
assert !cfg.home-manager.enableLegacyProfileManagement;
assert builtins.all valid names;
assert !(cfg.systemd.services ? home-manager-absent);
pkgs.runCommand "home-packages-declared-check" { inherit activations; } ''
  for activation in $activations; do
    script="$activation/activate"
    for step in 'nixReplaceProfile' 'nixProfileRemove home-manager-path' \
      'nix profile install' 'nix-env -i' '--add-root "$newGenGcPath"' \
      '--add-root "$currentGenGcPath"'; do
      if grep -n -F -- "$step" "$script"; then
        echo "activation runs a Nix step: $step" >&2
        exit 1
      fi
    done
  done
  touch "$out"
''
