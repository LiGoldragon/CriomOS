{ config, lib, pkgs, ... }:
let
  policy = builtins.fromJSON (builtins.readFile ./boot-scratch.json);
  # Preserve the existing tmpfiles behavior when /tmp is a separate mount
  # or the root is not a normal booting NixOS host.
  rotate =
    !config.boot.isContainer
    && !config.boot.tmp.useTmpfs
    && !(builtins.hasAttr policy.path config.fileSystems);
  job = pkgs.writeShellApplication {
    name = policy.program;
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.util-linux ];
    text = builtins.readFile ./boot-scratch.bash;
  };
  run = operation:
    lib.escapeShellArgs [
      "${job}/bin/${policy.program}"
      operation
      policy.path
      policy.quarantine
      policy.liveMode
      policy.quarantineMode
      policy.slotTemplate
      policy.slotGlob
      policy.replacement
      policy.retired
    ];
in
{
  config = lib.mkMerge [
    { boot.tmp.cleanOnBoot = !rotate; }
    (lib.mkIf rotate {
    boot.postBootCommands = run "rotate";
    systemd.paths.${policy.cleanupUnit} = {
      description = policy.cleanupDescription;
      wantedBy = [ "paths.target" ];
      pathConfig.DirectoryNotEmpty = policy.quarantine;
    };
    systemd.services.${policy.cleanupUnit} = {
      description = policy.cleanupDescription;
      # A path job triggers this independently; multi-user does not wait.
      after = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = run "reap";
        Nice = policy.cleanupNice;
        IOSchedulingClass = policy.cleanupIOClass;
      };
    };
    })
  ];
}
