{ pkgs, ... }:
# ASIX AX88179 USB adapters send whole TCP segments.
#
# Handed a large segment to cut up itself, the adapter puts a wrong checksum
# on some of the packets that follow, small ones of other connections among
# them, and the receiver throws them away: on the router's LAN half a minute
# of small bursts held every connection of the overlay up until it broke, with
# a clean cable. So the kernel cuts them. The adapter's own checksums are right
# when it does not cut, and stay.
{
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="net", DRIVERS=="ax88179_178a|ax88179", RUN+="${pkgs.ethtool}/bin/ethtool -K $name tso off"
  '';
}
