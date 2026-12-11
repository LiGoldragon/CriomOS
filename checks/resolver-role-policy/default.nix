{ inputs, pkgs, ... }:

let
  inherit (inputs.nixpkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  constants = inputs.criomos-lib.lib.constants;
  testInputs = inputs // {
    secrets = (inputs.secrets or { }) // {
      sopsFiles = {
        routerWifiSaePasswords = pkgs.writeText "router-wifi-sae-passwords" "password";
        tailnetPreauthKeyRouterTest = pkgs.writeText "tailnet-preauth-key" "fixture";
        headscaleTlsCertificate = pkgs.writeText "headscale-tls-certificate" "fixture";
        headscaleTlsKey = pkgs.writeText "headscale-tls-key" "fixture";
      };
    };
  };

  baseBehaviors = {
    bareMetal = false;
    center = false;
    edge = false;
    iso = false;
    largeAi = false;
    router = false;
    nordvpn = false;
    wifiCertificate = false;
    tailnetClient = false;
    tailnetController = false;
    usbDownlink = false;
    preferredWiredInternet = false;
    routerUsbParentPowerOn = false;
  };

  baseNode = {
    name = "edge-test";
    criomeDomainName = "edge-test.goldragon.criome";
    enableNetworkManager = true;
    isNixCache = false;
    nixCacheDomain = null;
    network = {
      linkLocalIps = [ "fe80::50/64" ];
      nodeIp = "10.18.0.50/32";
      wireguardPublicKey = null;
      wireguardProxies = [ ];
      routerInterfaces = null;
    };
    keys.yggdrasil = {
      address = "200:db8::50";
      publicKey = "fixture";
      subnet = "300:db8::";
    };
    capabilities = [ ];
    behavesAs = baseBehaviors // {
      edge = true;
    };
  };

  # Nested fields (network.*, keys.yggdrasil.*) must merge into baseNode's,
  # not replace them: `//` is shallow and would drop network.wireguardPublicKey.
  routerNode = lib.recursiveUpdate baseNode {
    name = "router-test";
    criomeDomainName = "router-test.goldragon.criome";
    enableNetworkManager = false;
    network.nodeIp = constants.network.lan.gateway;
    network.routerInterfaces = {
      wan = "wan-test0";
      wlan = "wlan-test0";
      wlanBand = "2g";
      wlanChannel = 6;
      wlanStandard = "Wifi6";
      country = "MX";
      wpa3SaePasswordReference = "routerWifiSaePasswords";
      backupWireless = null;
    };
    keys.yggdrasil.address = "200:db8::1";
    behavesAs = baseBehaviors // {
      router = true;
    };
  };

  tailnetControllerRouterNode = routerNode // {
    behavesAs = routerNode.behavesAs // {
      tailnetClient = true;
      tailnetController = true;
    };
    capabilities = [
      {
        kind = "tailnetClient";
        preauthKeyReference = "tailnetPreauthKeyRouterTest";
      }
      {
        kind = "tailnetController";
        certificateAuthority = "MIIBfixture";
        tlsCertificateReference = "headscaleTlsCertificate";
        tlsKeyReference = "headscaleTlsKey";
      }
    ];
  };

  peerNode = lib.recursiveUpdate baseNode {
    name = "peer-test";
    criomeDomainName = "peer-test.goldragon.criome";
    network.linkLocalIps = [ "fe80::51/64" ];
    network.nodeIp = "10.18.0.51";
    keys.yggdrasil.address = "200:db8::51";
  };

  configurationFor =
    node:
    lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit constants;
        inputs = testInputs;
        horizon = {
          cluster = "goldragon";
          tailnetBaseDomain = "tailnet.goldragon.criome";
          domainConfiguration = {
            internalSuffix = "criome";
            publicClusterDomains = [ "goldragon.criome.net" ];
          };
          inherit node;
          exNodes = {
            peer-test = peerNode;
          };
        };
      };
      modules = [
        inputs.sops-nix.nixosModules.sops
        ../../modules/nixos/network/default.nix
        ../../modules/nixos/router/default.nix
      ];
    };

  desktopConfiguration = configurationFor baseNode;
  routerConfiguration = configurationFor routerNode;
  tailnetControllerRouterConfiguration = configurationFor tailnetControllerRouterNode;

  desktopUnboundEnabled =
    if desktopConfiguration.config.services.unbound.enable then "true" else "false";
  desktopResolvedEnabled =
    if desktopConfiguration.config.services.resolved.enable then "true" else "false";
  desktopNetworkManagerDns = desktopConfiguration.config.networking.networkmanager.dns;
  desktopNameservers = builtins.toJSON desktopConfiguration.config.networking.nameservers;
  desktopHosts = builtins.toJSON desktopConfiguration.config.networking.hosts;
  desktopResolvconfEnabled =
    if desktopConfiguration.config.networking.resolvconf.enable then "true" else "false";

  routerUnboundEnabled =
    if routerConfiguration.config.services.unbound.enable then "true" else "false";
  routerDnsmasqEnabled =
    if routerConfiguration.config.services.dnsmasq.enable then "true" else "false";
  routerResolvedEnabled =
    if routerConfiguration.config.services.resolved.enable then "true" else "false";
  routerDnsmasqInterfaces = builtins.toJSON routerConfiguration.config.services.dnsmasq.settings.interface;
  routerDnsmasqListenAddresses =
    builtins.toJSON
      routerConfiguration.config.services.dnsmasq.settings."listen-address";
  routerDnsmasqAddressRecords = builtins.toJSON routerConfiguration.config.services.dnsmasq.settings.address;
  routerDnsmasqServers = builtins.toJSON routerConfiguration.config.services.dnsmasq.settings.server;
  tailnetControllerRouterDnsmasqServers = builtins.toJSON tailnetControllerRouterConfiguration.config.services.dnsmasq.settings.server;
in
pkgs.runCommand "resolver-role-policy" { } ''
  set -eu

  test ${lib.escapeShellArg desktopUnboundEnabled} = false
  test ${lib.escapeShellArg desktopResolvedEnabled} = true
  test ${lib.escapeShellArg desktopNetworkManagerDns} = systemd-resolved
  test ${lib.escapeShellArg desktopNameservers} = '[]'
  echo ${lib.escapeShellArg desktopHosts} | grep -F '"edge-test.goldragon.criome"'
  echo ${lib.escapeShellArg desktopHosts} | grep -F '"wg.peer-test.goldragon.criome"'
  ! echo ${lib.escapeShellArg desktopHosts} | grep -F '/32'
  ! echo ${lib.escapeShellArg desktopHosts} | grep -F '/64'
  test ${lib.escapeShellArg desktopResolvconfEnabled} = false

  test ${lib.escapeShellArg routerUnboundEnabled} = false
  test ${lib.escapeShellArg routerDnsmasqEnabled} = true
  test ${lib.escapeShellArg routerResolvedEnabled} = false
  echo ${lib.escapeShellArg routerDnsmasqInterfaces} | grep -F br-lan
  echo ${lib.escapeShellArg routerDnsmasqListenAddresses} | grep -F ${lib.escapeShellArg constants.network.lan.gateway}
  echo ${lib.escapeShellArg routerDnsmasqAddressRecords} | grep -F '/router-test.goldragon.criome/200:db8::1'
  echo ${lib.escapeShellArg routerDnsmasqAddressRecords} | grep -F '/router-test.goldragon.criome.net/200:db8::1'
  echo ${lib.escapeShellArg routerDnsmasqAddressRecords} | grep -F '/peer-test.goldragon.criome/200:db8::51'
  echo ${lib.escapeShellArg routerDnsmasqAddressRecords} | grep -F '/peer-test.goldragon.criome.net/200:db8::51'
  ! echo ${lib.escapeShellArg routerDnsmasqServers} | grep -F '/tailnet.goldragon.criome/100.100.100.100'
  echo ${lib.escapeShellArg tailnetControllerRouterDnsmasqServers} | grep -F '/tailnet.goldragon.criome/100.100.100.100'

  touch "$out"
''
