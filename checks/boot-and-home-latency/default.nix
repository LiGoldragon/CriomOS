{ inputs, pkgs, ... }:
let
  inherit (pkgs) lib;
  system = pkgs.stdenv.hostPlatform.system;
  cfg = (inputs.nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      ../../modules/nixos/boot-scratch.nix
      { system.stateVersion = "26.05"; }
    ];
  }).config;
  policy = builtins.fromJSON (builtins.readFile ../../modules/nixos/boot-scratch.json);
  rotation = cfg.systemd.services.${policy.rotationUnit};
  args = lib.escapeShellArgs [
    policy.liveMode
    policy.quarantineMode
    policy.slotTemplate
    policy.slotGlob
    policy.replacement
    policy.retired
  ];
in
assert !cfg.boot.tmp.cleanOnBoot;
assert rotation.wantedBy == [ "systemd-tmpfiles-setup.service" ];
assert rotation.before == [ "systemd-tmpfiles-setup.service" ];
assert builtins.elem "local-fs.target" rotation.after;
assert rotation.unitConfig.RefuseManualStart && !rotation.unitConfig.DefaultDependencies;
assert !rotation.restartIfChanged;
assert rotation.serviceConfig ? ExecCondition;
assert cfg.systemd.paths.${policy.cleanupUnit}.pathConfig.DirectoryNotEmpty == policy.quarantine;
assert builtins.elem "multi-user.target" cfg.systemd.services.${policy.cleanupUnit}.after;
pkgs.runCommand "boot-and-home-latency" {
  nativeBuildInputs = [ pkgs.coreutils pkgs.findutils pkgs.jq pkgs.util-linux ];
} ''
  set -eu
  scratch="$PWD/scratch"
  quarantine="$PWD/quarantine"
  mkdir "$scratch"
  touch "$scratch/witness"
  bash -euo pipefail ${../../modules/nixos/boot-scratch.bash} rotate "$scratch" "$quarantine" ${args}
  test "$(stat -c %a "$scratch")" = ${lib.escapeShellArg policy.liveMode}
  test -z "$(ls -A "$scratch")"
  test -f "$quarantine"/${policy.slotGlob}/${policy.retired}/witness
  touch "$scratch/stays"
  bash -euo pipefail ${../../modules/nixos/boot-scratch.bash} reap "$scratch" "$quarantine" ${args}
  test -z "$(ls -A "$quarantine")"
  test -f "$scratch/stays"
  ln -s "$scratch" "$PWD/alias"
  if bash -euo pipefail ${../../modules/nixos/boot-scratch.bash} rotate "$PWD/alias" "$quarantine" ${args}; then exit 1; fi
  test -L "$PWD/alias"
  bash -euo pipefail ${../../modules/nixos/boot-scratch.bash} rotate "$PWD/no-old-scratch" "$quarantine" ${args}
  test -d "$PWD/no-old-scratch"
  test -z "$(ls -A "$PWD/no-old-scratch")"

  wanted=/nix/store/00000000000000000000000000000000-home-manager-path
  stale=/nix/store/11111111111111111111111111111111-home-manager-path
  check() {
    jq -e --arg name home-manager-path --arg wanted "$wanted" -f ${../../modules/nixos/home-profile-current.jq} >/dev/null
  }
  jq -n --arg p "$wanted" '{elements:{home:{active:true,storePaths:[$p]},other:{active:true,storePaths:["/nix/store/11111111111111111111111111111111-other"]}}}' | check
  if jq -n --arg p "$stale" '{elements:{home:{active:true,storePaths:[$p]}}}' | check; then exit 1; fi
  if jq -n --arg p "$wanted" '{elements:{home:{active:false,storePaths:[$p]}}}' | check; then exit 1; fi
  if jq -n --arg p "$wanted" --arg s "$stale" '{elements:{home:{active:true,storePaths:[$p]},other:{active:true,storePaths:[$s]}}}' | check; then exit 1; fi
  touch "$out"
''
