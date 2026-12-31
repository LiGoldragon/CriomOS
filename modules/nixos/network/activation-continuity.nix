{
  config,
  lib,
  ...
}:

let
  inherit (config.networking) networkmanager wireless;
  inherit (config.services) headscale resolved tailscale;
  profileWriter = "NetworkManager-ensure-profiles";
  systemctl = lib.getExe' config.systemd.package "systemctl";
in
lib.mkIf (networkmanager.enable && networkmanager.ensureProfiles.profiles != { }) {
  systemd.services = {
    # NixOS also starts newly wanted services when switching live. Leave
    # the writer ordered after NetworkManager and before network-online,
    # but pull it in at NetworkManager start instead.
    ${profileWriter}.wantedBy = lib.mkForce [ ];
    NetworkManager = {
      restartIfChanged = false;
      # The writer waits until this service is active; only enqueue it.
      postStart = "${systemctl} --no-block start ${profileWriter}.service";
    };

    wpa_supplicant = lib.mkIf wireless.enable { restartIfChanged = false; };
    systemd-networkd = lib.mkIf config.systemd.network.enable {
      restartIfChanged = false;
      # A .network or .netdev change can schedule a reload independently
      # of the restart policy. Read the declarations at the next start.
      reloadTriggers = lib.mkForce [ ];
    };
    systemd-resolved = lib.mkIf resolved.enable {
      restartIfChanged = false;
      reloadTriggers = lib.mkForce [ ];
    };
    headscale = lib.mkIf headscale.enable { restartIfChanged = false; };
    tailscaled = lib.mkIf tailscale.enable { restartIfChanged = false; };
    # CriomOS declares its own Yggdrasil unit, not the upstream module.
    yggdrasil.restartIfChanged = false;
  };
}
