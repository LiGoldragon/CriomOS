{ inputs, pkgs, ... }:

# The Lojix flake's own fresh-Nexus startup test, gated at the pinned revision.
inputs.lojix.checks.${pkgs.stdenv.hostPlatform.system}.fresh-daemon-startup
