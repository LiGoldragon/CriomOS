{ inputs, pkgs, ... }:

let
  inherit (inputs.nixpkgs) lib;
  system = pkgs.stdenv.hostPlatform.system;
  horizon = {
    cluster = "fixture-cluster";
    node = {
      name = "router-declared-tcp-ports-fixture";
      behavesAs.router = true;
      behavesAs.routerUsbParentPowerOn = false;
      network.routerInterfaces = {
        wan = "eno1";
        wlan = "wlan0";
        wlanBand = "2g";
        wlanChannel = 6;
        wlanStandard = "Wifi4";
        country = "US";
        ssid = "router-declared-tcp-ports-fixture";
        wpa3SaePasswordReference = "routerWifiSaePasswords";
      };
    };
  };
  router = lib.nixosSystem {
    inherit system;
    specialArgs = {
      inherit horizon;
      inputs = inputs // {
        secrets.sopsFiles.routerWifiSaePasswords = builtins.toFile "router-wifi-password" "fixture";
      };
      constants = inputs.criomos-lib.lib.constants;
    };
    modules = [
      inputs.sops-nix.nixosModules.sops
      ../../modules/nixos/network/usb-ethernet-role-rule.nix
      ../../modules/nixos/router/default.nix
      {
        nixpkgs.config.allowUnfree = true;
        networking.firewall.allowedTCPPorts = [
          80
          7440
        ];
      }
    ];
  };
  rules = lib.concatMapStrings (table: table.content) (
    lib.attrValues router.config.networking.nftables.tables
  );
  rulesFile = pkgs.writeText "router-declared-tcp-ports-ruleset" rules;
in
assert lib.assertMsg
  (lib.hasInfix ''tcp dport 80 accept comment "Allow declared TCP service port 80"'' rules)
  "router nftables must compose the declared Nix cache TCP port";
assert lib.assertMsg
  (lib.hasInfix ''tcp dport 7440 accept comment "Allow declared TCP service port 7440"'' rules)
  "router nftables must compose every declared TCP service port";
assert lib.assertMsg (lib.hasInfix ''iifname "eno1" counter drop'' rules)
  "declared service ports must be admitted before the router WAN default drop";
assert lib.assertMsg (lib.hasInfix
  ''iifname "tailscale0" ct state { established, related } accept comment "Allow return traffic for host-initiated tailnet connections"''
  rules
) "router nftables must admit return traffic for connections the host opens to tailnet peers";
assert lib.assertMsg (!router.config.networking.nftables.flushRuleset)
  "router nftables must reload its own tables, never flush the whole ruleset";
assert lib.assertMsg (lib.all (
  table:
  !(lib.elem table.family [ "ip" "ip6" ] && lib.elem table.name [ "filter" "nat" "mangle" "raw" "security" ])
) (lib.attrValues router.config.networking.nftables.tables))
  "router nftables tables must not share a name with the iptables-nft tables tailscaled owns";
pkgs.runCommand "router-declared-tcp-ports-check" { } ''
  declared_line=$(${pkgs.gnugrep}/bin/grep -nF 'tcp dport 80 accept comment "Allow declared TCP service port 80"' ${rulesFile} | ${pkgs.coreutils}/bin/cut -d: -f1)
  drop_line=$(${pkgs.gnugrep}/bin/grep -nF 'iifname "eno1" counter drop' ${rulesFile} | ${pkgs.coreutils}/bin/cut -d: -f1)
  test "$declared_line" -lt "$drop_line"
  tailnet_line=$(${pkgs.gnugrep}/bin/grep -nF 'iifname "tailscale0" ct state { established, related } accept' ${rulesFile} | ${pkgs.coreutils}/bin/cut -d: -f1)
  test "$tailnet_line" -lt "$drop_line"
  touch "$out"
''
