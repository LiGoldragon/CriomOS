{
  config,
  lib,
  pkgs,
  ...
}:
# Network hardware never sleeps.
#
# PowerTOP's auto-tune allows every device to suspend at runtime. A network
# port that is suspended while its peer is dark does not wake when the peer
# returns: the laptop's e1000e held a dead link for an hour with the cable in,
# and a USB adapter dropped the router's LAN. So every network link's
# hardware, and each bus device it hangs from, is kept on: when the link
# appears, and again after PowerTOP.
let
  keepAwake = pkgs.writeShellScript "network-hardware-awake" ''
    # Each argument is a link's sysfs directory. udev may rename the link while
    # this runs, so only the hardware's own part of the path is used.
    for link in "$@"; do
      hardware=$(${pkgs.coreutils}/bin/readlink -m "$link")
      hardware=''${hardware%/net/*}
      while [ "''${hardware#/sys/devices/}" != "$hardware" ]; do
        if [ -w "$hardware/power/control" ]; then
          echo on > "$hardware/power/control"
        fi
        hardware=''${hardware%/*}
      done
    done
  '';
in
{
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="net", DEVPATH!="/devices/virtual/*", RUN+="${keepAwake} /sys%p"
  '';

  powerManagement.powertop.postStart = lib.mkIf config.powerManagement.powertop.enable ''
    ${keepAwake} /sys/class/net/*
  '';

  # At a start only: a new system taken in live would put the links to sleep
  # for as long as PowerTOP takes.
  systemd.services.powertop = lib.mkIf config.powerManagement.powertop.enable {
    restartIfChanged = false;
  };
}
