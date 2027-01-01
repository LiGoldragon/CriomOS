{ config, lib, ... }:
let
  inherit (lib.importJSON ../../data/config/warm-screen.json) machinePlace;
  cfg = config.criomos.warmScreen.machinePlace;
in
{
  options.criomos.warmScreen.machinePlace = {
    enable = lib.mkEnableOption "the system's machine place for warm screens";
    path = lib.mkOption {
      type = lib.types.str;
      default = machinePlace.path;
      readOnly = true;
    };
    readerGroup = lib.mkOption {
      type = lib.types.str;
      default = machinePlace.readerGroup;
      readOnly = true;
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${cfg.readerGroup} = { };
    # The file belongs to system state; Nix only declares access to its parent.
    systemd.tmpfiles.rules = [ "d ${builtins.dirOf cfg.path} 0750 root ${cfg.readerGroup} -" ];
  };
}
