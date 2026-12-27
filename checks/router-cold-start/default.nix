# The router starts cold and serves its LAN and its Wi-Fi, whatever else is
# missing: the internet, or its own radio.
#
#   isp  --vlan 1--  router eth1 (WAN)
#                    router USB adapter --vlan 2--  client eth1
#                    router wlan0 (access point)  ~  wlan1, in the `phone` netns
#
# The machines are started one by one, so that `isp` is absent, then late,
# then there. Nothing on the router is touched between a start and what is
# asked of it.
{ inputs, pkgs, ... }:
let
  inherit (inputs.nixpkgs) lib;
  constants = inputs.criomos-lib.lib.constants;
  lan = constants.network.lan;

  horizon = {
    cluster = "goldragon";
    exNodes = { };
    domainConfiguration.publicClusterDomains = [ ];
    node = {
      name = "router";
      criomeDomainName = "router.goldragon.criome";
      nixCacheDomain = null;
      network.nodeIp = "10.99.0.1";
      keys.yggdrasil = null;
      capabilities = [ ];
      behavesAs.router = true;
      network.routerInterfaces = {
        wan = "eth1";
        wlan = "wlan0";
        wlanBand = "2g";
        wlanChannel = 6;
        wlanStandard = "Wifi4";
        ssid = "cold-start";
        country = "MX";
        wpa3SaePasswordReference = "fixtureWifiPassword";
      };
    };
  };
  wifiPassword = "fixture-password";

  # The router module shapes its config on horizon, so horizon must reach it
  # as an argument rather than through _module.args.
  withHorizon =
    path:
    let
      module = import path;
    in
    {
      _file = toString path;
      imports = [
        (lib.setFunctionArgs (args: module (args // { inherit horizon; })) (
          removeAttrs (builtins.functionArgs module) [ "horizon" ]
        ))
      ];
    };

  # Every machine's only links are the ones declared here.
  integratedNic = vlan: {
    virtualisation.qemu.networkingOptions = lib.mkForce [ ];
    virtualisation.interfaces.eth1 = {
      inherit vlan;
      assignIP = false;
    };
    networking.useDHCP = false;
  };

  # The machines have no key to open a secret with: the Wi-Fi password lies in
  # the open.
  secretsStandIn = {
    options.sops.secrets = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          freeformType = lib.types.anything;
          options.path = lib.mkOption { default = "/etc/fixture-wifi-password"; };
        }
      );
    };
    config.environment.etc."fixture-wifi-password".text = wifiPassword;
  };

  router = {
    imports = [
      (integratedNic 1)
      secretsStandIn
      ../../modules/nixos/network/usb-ethernet-role-rule.nix
      ../../modules/nixos/network/hardware-awake.nix
      (withHorizon ../../modules/nixos/router/default.nix)
      ../../modules/nixos/network/dnsmasq.nix
    ];
    _module.args.horizon = horizon;
    # A globally administered address: a locally administered one is a phone's.
    virtualisation.qemu.options = [
      "-device qemu-xhci,id=lan-xhci"
      ''-netdev vde,id=lan,sock="$QEMU_VDE_SOCKET_2"''
      "-device usb-net,id=lan-nic,bus=lan-xhci.0,netdev=lan,mac=00:54:00:18:00:03"
    ];
    powerManagement.powertop.enable = true;
  };
in
pkgs.testers.runNixOSTest {
  name = "router-cold-start";

  node.specialArgs = {
    inherit constants;
    inputs = inputs // {
      secrets.sopsFiles.fixtureWifiPassword = builtins.toFile "fixture-wifi-password" "";
    };
  };

  nodes = {
    isp = {
      imports = [ (integratedNic 1) ];
      networking.firewall.enable = false;
      networking.useNetworkd = true;
      systemd.network.networks."10-eth1" = {
        matchConfig.Name = "eth1";
        address = [
          "192.168.1.1/24"
          "1.1.1.1/32"
        ];
        networkConfig.DHCPServer = true;
        dhcpServerConfig = {
          PoolOffset = 50;
          PoolSize = 50;
          EmitRouter = true;
          DNS = "1.1.1.1";
        };
      };
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          bind-dynamic = true;
          listen-address = [ "1.1.1.1" ];
          no-resolv = true;
          address = "/example.test/1.1.1.1";
        };
      };
      services.nginx = {
        enable = true;
        virtualHosts.internet = {
          default = true;
          locations."/".return = "200 'the-internet'";
        };
      };
    };

    router = {
      imports = [ router ];
      boot.kernelModules = [ "mac80211_hwsim" ];
      boot.extraModprobeConfig = "options mac80211_hwsim radios=2";
      environment.systemPackages = [
        pkgs.iw
        pkgs.wpa_supplicant
        pkgs.busybox
      ];
      environment.etc."phone.conf".text = ''
        network={
          ssid="cold-start"
          key_mgmt=SAE
          sae_password="${wifiPassword}"
          ieee80211w=2
        }
      '';
    };

    # The same router without a radio.
    radioless = router;

    client = {
      imports = [ (integratedNic 2) ];
      networking.useNetworkd = true;
      systemd.network.networks."10-eth1" = {
        matchConfig.Name = "eth1";
        networkConfig.DHCP = "ipv4";
      };
      services.resolved.enable = true;
      environment.systemPackages = [
        pkgs.dig
        pkgs.curl
      ];
    };
  };

  testScript = ''
    def lan_is_served(router):
        """A wired client gets an address, and the names of the house."""
        client.wait_until_succeeds("ip -4 -o address show dev eth1 | grep -q ' ${lan.subnetPrefix}\\.'", timeout=120)
        client.succeed("ping -c1 -W2 ${lan.gateway}")
        name = client.succeed("dig +short +time=3 +tries=2 @${lan.gateway} router.goldragon.criome").strip()
        assert name == "10.99.0.1", f"the router answered {name!r} for its own name"

    def wifi_is_served(router):
        """A phone joins the Wi-Fi and gets an address."""
        router.wait_until_succeeds("iw dev wlan1 info || ip netns exec phone iw dev wlan1 info", timeout=60)
        router.succeed(
            "ip netns list | grep -q phone || { ip netns add phone; iw phy phy1 set netns name phone; }",
            "pgrep wpa_supplicant || ip netns exec phone wpa_supplicant -B -i wlan1 -c /etc/phone.conf",
        )
        router.wait_until_succeeds("ip netns exec phone iw dev wlan1 station dump | grep -q 'authorized:.*yes'", timeout=90)
        router.succeed("ip netns exec phone busybox udhcpc -i wlan1 -n -q -f 2>&1 | grep -q 'lease of ${lan.subnetPrefix}\\.'")

    def internet_is_reached():
        client.wait_until_succeeds("curl -4 -sf --max-time 5 http://example.test/ | grep -qx the-internet", timeout=180)

    client.start()

    with subtest("the internet is absent: the LAN and the Wi-Fi are served"):
        router.start()
        lan_is_served(router)
        wifi_is_served(router)
        client.fail("curl -4 -sf --max-time 5 http://1.1.1.1/")

    with subtest("no network hardware may sleep, after PowerTOP and after a replug"):
        router.wait_for_unit("powertop.service")
        awake = (
            "for link in /sys/class/net/*/device; do d=$(readlink -e $link); "
            "while [ $d != /sys/devices ]; do [ ! -e $d/power/control ] || [ $(cat $d/power/control) = on ] || { echo $d sleeps; exit 1; }; "
            "d=''${d%/*}; done; done"
        )
        router.succeed(awake)
        router.send_monitor_command("device_del lan-nic")
        router.wait_until_fails("ls -d /sys/class/net/br-lan/brif/* | grep -v wlan0", timeout=60)
        router.send_monitor_command("device_add usb-net,id=lan-nic,bus=lan-xhci.0,netdev=lan,mac=00:54:00:18:00:03")
        router.wait_until_succeeds("ls -d /sys/class/net/br-lan/brif/* | grep -v wlan0", timeout=60)
        router.wait_until_succeeds(awake, timeout=30)
        client.wait_until_succeeds("ping -c1 -W2 ${lan.gateway}", timeout=60)

    with subtest("the access point comes and goes without the LAN"):
        bridge = router.succeed("cat /sys/class/net/br-lan/ifindex")
        router.succeed("systemctl restart hostapd.service")
        router.wait_until_succeeds("test -e /sys/class/net/br-lan/brif/wlan0", timeout=30)
        assert router.succeed("cat /sys/class/net/br-lan/ifindex") == bridge, "the bridge was made anew"
        router.succeed("systemctl stop hostapd.service")
        assert router.succeed("cat /sys/class/net/br-lan/ifindex") == bridge, "the bridge was made anew"
        client.succeed("networkctl reconfigure eth1")
        lan_is_served(router)
        router.succeed("systemctl start hostapd.service")

    with subtest("the internet is late: it comes through by itself"):
        isp.start()
        isp.wait_for_unit("nginx.service")
        internet_is_reached()

    with subtest("the internet is there: all of it comes up at a cold start"):
        router.shutdown()
        router.start()
        client.succeed("networkctl reconfigure eth1")
        lan_is_served(router)
        internet_is_reached()
        wifi_is_served(router)

    with subtest("the radio is missing: the wired LAN is served"):
        router.shutdown()
        radioless.start()
        client.succeed("networkctl reconfigure eth1")
        lan_is_served(radioless)
        internet_is_reached()
        radioless.fail("test -e /sys/class/net/wlan0")
  '';
}
