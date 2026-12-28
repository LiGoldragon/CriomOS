{
  config,
  horizon,
  inputs,
  lib,
  ...
}:
# A machine that prefers its cable keeps the house Wi-Fi whole beside it: the
# order of the two is their metric, and neither is ever made less to favour
# the other. The network and its password are the ones the router declares.
# Every other Wi-Fi the machine has joined stays its owner's.
let
  prefersCable = lib.any (entry: entry.kind or null == "preferredWiredInternet") (
    horizon.node.capabilities or [ ]
  );
  router = lib.findFirst (node: (node.network.routerInterfaces or null) != null) null (
    lib.attrValues (horizon.exNodes or { })
  );
  inherit (router.network) routerInterfaces;
  inherit
    (import ../../../nix-helpers/router-wifi.nix {
      inherit (horizon) cluster;
      inherit routerInterfaces;
    })
    networkName
    ;
  password = routerInterfaces.wpa3SaePasswordReference;
in
lib.mkIf (prefersCable && router != null) {
  sops.secrets.${password} = {
    format = "binary";
    sopsFile = inputs.secrets.sopsFiles.${password};
    mode = "0400";
  };
  sops.templates.house-wifi.content = ''
    HOUSE_WIFI_PASSWORD=${config.sops.placeholder.${password}}
  '';

  networking.networkmanager.ensureProfiles = {
    environmentFiles = [ config.sops.templates.house-wifi.path ];
    profiles.house-wifi = {
      connection = {
        id = networkName;
        uuid = "8f6748a0-4f1b-4552-9da5-4f28d9bb4dc6";
        type = "wifi";
        autoconnect = true;
        autoconnect-priority = 100;
      };
      wifi = {
        ssid = networkName;
        mode = "infrastructure";
      };
      wifi-security = {
        key-mgmt = "sae";
        psk = "$HOUSE_WIFI_PASSWORD";
      };
      ipv4.method = "auto";
      ipv6.method = "auto";
    };
  };
}
