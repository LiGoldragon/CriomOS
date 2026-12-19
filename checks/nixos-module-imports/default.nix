{ inputs, pkgs }:
let
  inherit (pkgs) lib;
  # Listing export names does not force Blueprint to import their values.
  imported = lib.mapAttrsToList (name: module: builtins.seq module name) inputs.self.nixosModules;
in
pkgs.writeText "nixos-module-imports" (lib.concatLines imported)
