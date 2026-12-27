{ config, lib, ... }:
# A declared connection that was changed by hand is put right.
#
# NetworkManager saves such a change as a file under /etc, which it prefers to
# the declared one under /run, for good. So a saved connection with the name
# of a declared one is taken away as the declared ones are written: at every
# start, and with every new system. What it was stays in the journal by name.
let
  inherit (config.networking.networkmanager.ensureProfiles) profiles;
  names = lib.mapAttrsToList (_: profile: profile.connection.id) profiles;
in
lib.mkIf (profiles != { }) {
  systemd.services.NetworkManager-ensure-profiles.preStart = ''
    for saved in /etc/NetworkManager/system-connections/*; do
      if grep -qxF ${lib.concatMapStringsSep " " (name: "-e ${lib.escapeShellArg "id=${name}"}") names} "$saved" 2> /dev/null; then
        echo "a connection saved by hand gives way to the declared one: $saved"
        rm -- "$saved"
      fi
    done
  '';
}
