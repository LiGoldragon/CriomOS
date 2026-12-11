# battery-care: the one program of the battery care service. It answers one
# event, named by its argument, from environment variables the module sets;
# see ../../modules/nixos/battery-care.nix.
{ pkgs, runtimeEnv ? { }, ... }:
pkgs.writeShellApplication {
  name = "battery-care";
  inherit runtimeEnv;
  runtimeInputs = [
    pkgs.coreutils
    pkgs.util-linux
  ];
  text = builtins.readFile ./battery-care.sh;
}
