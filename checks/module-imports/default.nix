{ inputs, pkgs }:
let
  inherit (pkgs) lib;
  # Listing export names does not force Blueprint to import their values.
  imported = lib.concatLists (
    lib.mapAttrsToList (
      class: modules: lib.mapAttrsToList (name: module: builtins.seq module "${class}.${name}") modules
    ) inputs.self.modules
  );
in
pkgs.writeText "module-imports" (lib.concatLines imported)
