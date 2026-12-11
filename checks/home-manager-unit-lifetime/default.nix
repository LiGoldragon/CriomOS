{ inputs, pkgs, ... }:
let
  lib = pkgs.lib;
  # What a user with no capability on this node has enabled, as Horizon
  # projects it.
  noCapabilities = {
    agentStack = false;
    codexCandidate = false;
    stableCodex = false;
    nexusDevelopment = false;
  };
  evaluation = import (inputs.nixpkgs + "/nixos/lib/eval-config.nix") {
    system = pkgs.stdenv.hostPlatform.system;
    specialArgs = {
      constants = { };
      horizon.node = {
        isRemoteNixBuilder = false;
        isDedicatedNixBuilder = false;
        behavesAs.center = false;
      };
      horizon.users = {
        first = {
          hasPublicKey = true;
          hasEnabled = noCapabilities;
        };
        second = {
          hasPublicKey = true;
          hasEnabled = noCapabilities;
        };
        absent = {
          hasPublicKey = false;
          hasEnabled = noCapabilities;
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
    true;
in
assert builtins.all valid names;
assert !(cfg.systemd.services ? home-manager-absent);
pkgs.runCommand "home-manager-unit-lifetime-check" { } ''
  touch "$out"
''
