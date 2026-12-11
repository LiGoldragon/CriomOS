{ pkgs, inputs, ... }:
inputs.criomos-home.packages.${pkgs.stdenv.hostPlatform.system}.communication-071-side-lane
