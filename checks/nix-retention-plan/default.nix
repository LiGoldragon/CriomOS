{ pkgs, ... }:
let
  policy =
    node:
    import ../../modules/nixos/nix/retention-policy.nix {
      inherit (pkgs) lib;
      inherit node;
    };
  node = {
    name = "fixture";
    isRemoteNixBuilder = true;
    headroom = {
      low = 2;
      high = 4;
    };
  };
  builder = policy (node // { behavesAs.center = true; });
  other = policy (node // { behavesAs.center = false; });
in
assert builder.keepDerivations;
assert !other.keepDerivations && !builder.keepOutputs && !other.keepOutputs;
assert (policy { name = "fixture"; }).headroom == null;
pkgs.runCommand "nix-retention-plan-check" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python3 -B ${./test.py} ${../../packages/nix-retention-plan/plan.py} \
    ${pkgs.writeText "builder-retention.json" (builtins.toJSON builder)} \
    ${pkgs.writeText "other-retention.json" (builtins.toJSON other)}
  touch "$out"
''
