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
  activations = lib.importJSON ../../modules/nixos/home-activations.json;
  # The roster the closure carries: exactly the embedded Homes, in name order.
  roster = map (
    name:
    "{ ${name} home-manager-${name}.service ${cfg.home-manager.users.${name}.home.activationPackage} }"
  ) names;
  datom = cfg.system.build.homeActivations;
  valid =
    name:
    let
      service = cfg.systemd.services."home-manager-${name}";
      unit = cfg.systemd.units."home-manager-${name}.service".text;
    in
    assert service.serviceConfig.PrivateTmp;
    assert !service.serviceConfig.RemainAfterExit;
    assert service.serviceConfig.TimeoutStartSec == "20min";
    assert lib.hasInfix "RemainAfterExit=false" unit;
    assert lib.hasInfix "PrivateTmp=true" unit;
    assert lib.hasInfix "TimeoutStartSec=20min" unit;
    assert service.serviceConfig.Type == "oneshot";
    # Neither a boot nor a switch starts it: no wants link, no [Install].
    assert service.wantedBy == [ ];
    assert cfg.systemd.units."home-manager-${name}.service".wantedBy == [ ];
    assert !lib.hasInfix "[Install]" unit;
    true;
in
assert builtins.all valid names;
assert builtins.attrNames cfg.home-manager.users == names;
assert datom.text == "[ ${lib.concatStringsSep "\n  " roster} ]\n";
assert lib.hasInfix (builtins.unsafeDiscardStringContext "cp ${datom} $out/${activations.fileName}") cfg.system.systemBuilderCommands;
assert !(cfg.systemd.services ? home-manager-absent);
pkgs.runCommand "home-manager-unit-lifetime-check" { } ''
  touch "$out"
''
