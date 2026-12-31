{ pkgs, ... }:

pkgs.writeShellApplication {
  name = "nix-retention-plan";
  text = ''
    exec ${pkgs.python3}/bin/python3 -I ${./plan.py} "$@"
  '';
}
