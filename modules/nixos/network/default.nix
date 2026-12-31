{
  lib,
  horizon,
  ...
}:
let
  inherit (lib) mkOverride optionals;
  inherit (horizon) node;
  exNodes = horizon.exNodes or { };
  inherit (builtins)
    head
    match
    split
    ;

  sanitizeIp =
    ip:
    if ip == null || ip == "" then
      null
    else
      let
        cleaned = head (split "/" ip);
      in
      if cleaned == "" || match ".*%.*" cleaned != null then null else cleaned;

  mkCriomeHostEntries =
    nodeName: entryNode:
    let
      inherit (entryNode) criomeDomainName;
      inherit (entryNode) isNixCache nixCacheDomain;
      nodeIp = sanitizeIp (entryNode.network.nodeIp or null);
      yggAddress = sanitizeIp (
        if entryNode.keys.yggdrasil == null then null else entryNode.keys.yggdrasil.address
      );
      linkLocalIps = builtins.filter (ip: ip != null) (
        builtins.map sanitizeIp entryNode.network.linkLocalIps
      );
      nixCacheAliases = optionals (isNixCache && nixCacheDomain != null && nixCacheDomain != "") [
        nixCacheDomain
      ];
      gitServerDomain = entryNode.gitServerDomain or null;
      gitServerAliases = optionals ((entryNode.isGitServer or false) && gitServerDomain != null) [
        gitServerDomain
      ];
      primaryAliases = [ criomeDomainName ] ++ nixCacheAliases ++ gitServerAliases;

      mkPreNodeHost = linkLocalIP: [ ("wg." + criomeDomainName) ];

      nodeAliases = if yggAddress == null then primaryAliases else [ ("wg." + criomeDomainName) ];

      nodeHost = lib.optionalAttrs (nodeIp != null && nodeAliases != [ ]) {
        "${nodeIp}" = nodeAliases;
      };

      preNodeHosts = lib.genAttrs linkLocalIps mkPreNodeHost;

      nodeHosts = nodeHost // preNodeHosts;

      yggdrasilHost = lib.optionalAttrs (yggAddress != null) {
        "${yggAddress}" = primaryAliases;
      };

    in
    yggdrasilHost // nodeHosts;

  allNodes = {
    "${node.name}" = node;
  }
  // exNodes;
in
{
  imports = [
    ./dnsmasq.nix
    ./yggdrasil.nix
    ./tailnet-trust.nix
    ./tailscale.nix
    ./headscale.nix
    ./nordvpn.nix
    ./wifi-eap.nix
    ./networkd.nix
    ./adapter-segmentation.nix
    ./hardware-awake.nix
    ./wireguard.nix
    ./resolver.nix
    ./preferred-wired-internet.nix
    ./house-wifi.nix
    ./declared-connections.nix
    ./activation-continuity.nix
    ./usb-ethernet-role-rule.nix
    ./usb-downlink.nix
    ./usb-downlink-observer.nix
  ];

  networking = {
    hostName = node.name;
    dhcpcd.extraConfig = "noipv4ll";
    nameservers = [
      "::1"
      "127.0.0.1"
      "1.1.1.1"
      "9.9.9.9"
    ];
    hosts = lib.concatMapAttrs mkCriomeHostEntries allNodes;
  };

  services = {
    nscd.enable = false;
  };

  system.nssModules = mkOverride 0 [ ];
}
