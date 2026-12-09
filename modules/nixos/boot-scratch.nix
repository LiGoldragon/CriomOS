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
  beforeBootBoundary = pkgs.writeShellScript "${policy.rotationUnit}-check" ''
    state=$(${pkgs.systemd}/bin/systemctl show --property=ActiveState --value ${lib.escapeShellArg policy.bootBoundary}) || exit 1
    case "$state" in
      ${lib.concatStringsSep "|" (map lib.escapeShellArg policy.bootStates)}) exit 0 ;;
      *) exit 1 ;;
    esac
  '';
in
{
  config = lib.mkMerge [
    { boot.tmp.cleanOnBoot = !rotate; }
    (lib.mkIf rotate {
      # Both scripted init and nixos-init start systemd. The live
      # activation does not rotate an in-use /tmp after basic.target.
      systemd.services.${policy.rotationUnit} = {
        description = policy.rotationDescription;
        wantedBy = [ policy.tmpfilesSetup ];
        before = [ policy.tmpfilesSetup ];
        after = policy.rotationAfter;
        unitConfig = {
          DefaultDependencies = false;
          RefuseManualStart = true;
        };
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          ExecCondition = beforeBootBoundary;
          ExecStart = run "rotate";
        };
      };
      systemd.paths.${policy.cleanupUnit} = {
        description = policy.cleanupDescription;
        wantedBy = [ "paths.target" ];
        pathConfig.DirectoryNotEmpty = policy.quarantine;
      };
      systemd.services.${policy.cleanupUnit} = {
        description = policy.cleanupDescription;
        # A path job triggers this independently; multi-user does not wait.
        after = [ policy.cleanupAfter ];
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
