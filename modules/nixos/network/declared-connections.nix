{ config, lib, ... }:
# A declared connection that was changed by hand is put right.
#
# NetworkManager saves such a change as a file under /etc, which it prefers to
# the declared one under /run, for good. So a saved connection with the name
# of a declared one gives way as the declared ones are written, at every start
# and with every new system. It is not taken away: under a name of its own it
# stays the lower choice, for a start on which the declared one is not there
# or does not work.
let
  inherit (config.networking.networkmanager.ensureProfiles) profiles;
  names = lib.mapAttrsToList (_: profile: profile.connection.id) profiles;
in
lib.mkIf (profiles != { }) {
  systemd.services.NetworkManager-ensure-profiles.preStart = ''
    cd /etc/NetworkManager/system-connections
    for saved in *; do
      if grep -qxF ${
        lib.concatMapStringsSep " " (name: "-e ${lib.escapeShellArg "id=${name}"}") names
      } "$saved" 2> /dev/null; then
        name=$(sed -n '/^\[connection\]/,/^$/ s/^id=//p' "$saved")
        lower="$name, by hand.nmconnection"
        sed "/^\[connection\]/,/^$/ {
          s/^id=.*/&, by hand/
          s/^uuid=.*/uuid=$(< /proc/sys/kernel/random/uuid)/
          /^autoconnect-priority=/d
          /^\[connection\]/a autoconnect-priority=-10
        }" "$saved" > .lower
        rm -- "$saved"
        mv -- .lower "$lower"
        echo "a connection saved by hand gives way to the declared one: $lower"
      fi
    done
  '';
}
