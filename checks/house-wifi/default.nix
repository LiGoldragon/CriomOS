# A laptop that prefers its cable keeps the house Wi-Fi beside it, whole, and
# a declared connection changed by hand is put right at the next start. What
# was saved by hand stays the lower choice, and is the way out when the
# declared one is not there.
#
#   laptop eth1  --vlan 1--  house eth1            10.18.0.1, and 1.1.1.1
#   laptop wlan0  ~  wlan1, in the laptop's `house` netns: the same, by air
#
# The password reaches the laptop sealed, and is opened there with its key.
{ inputs, pkgs, ... }:
let
  inherit (inputs.nixpkgs) lib;
  password = "fixture-password";

  sealed = pkgs.runCommand "sealed-fixture" { nativeBuildInputs = [ pkgs.age pkgs.sops ]; } ''
    mkdir $out
    age-keygen -o $out/key 2> /dev/null
    echo ${password} > plain
    sops encrypt --age "$(age-keygen -y $out/key)" --input-type binary --output-type binary plain > $out/password.sops
  '';

  # What gives out addresses and stands for the internet, by cable and by air.
  dhcp = interface: from: [
    "${pkgs.dnsmasq}/bin/dnsmasq"
    "--keep-in-foreground"
    "--conf-file=/dev/null"
    "--port=0"
    "--interface=${interface}"
    "--dhcp-range=${from},1h"
    "--dhcp-leasefile=/tmp/leases-${interface}"
  ];
  airHouse = pkgs.writeShellScript "air-house" ''
    set -e
    export PATH=${lib.makeBinPath [ pkgs.iproute2 pkgs.iw pkgs.coreutils ]}
    ip netns add house
    iw phy "$(< /sys/class/net/wlan1/phy80211/name)" set netns name house
    ip -n house address add 1.1.1.1/32 dev lo
    ip -n house address add 10.18.0.1/24 dev wlan1
    ip -n house link set lo up
    ip netns exec house ${lib.escapeShellArgs (dhcp "wlan1" "10.18.0.150,10.18.0.160")} &
    exec ip netns exec house ${pkgs.hostapd}/bin/hostapd ${pkgs.writeText "house.conf" ''
      interface=wlan1
      driver=nl80211
      ssid=fixture.criome
      hw_mode=g
      channel=6
      wpa=2
      wpa_key_mgmt=SAE
      rsn_pairwise=CCMP
      ieee80211w=2
      sae_password=${password}
    ''}
  '';
in
pkgs.testers.runNixOSTest {
  name = "house-wifi";

  node.specialArgs.inputs = inputs // {
    secrets.sopsFiles.houseWifi = "${sealed}/password.sops";
  };

  nodes = {
    house = {
      virtualisation.vlans = [ 1 ];
      networking.firewall.enable = false;
      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
        {
          address = "10.18.0.1";
          prefixLength = 24;
        }
      ];
      networking.interfaces.lo.ipv4.addresses = [
        {
          address = "1.1.1.1";
          prefixLength = 32;
        }
      ];
      systemd.services.house-dhcp = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        serviceConfig.ExecStart = lib.escapeShellArgs (dhcp "eth1" "10.18.0.100,10.18.0.110");
      };
    };

    laptop = {
      imports = [
        inputs.sops-nix.nixosModules.sops
        ../../modules/nixos/network/preferred-wired-internet.nix
        ../../modules/nixos/network/house-wifi.nix
        ../../modules/nixos/network/declared-connections.nix
      ];
      _module.args.horizon = {
        cluster = "fixture";
        node.capabilities = [
          {
            kind = "preferredWiredInternet";
            interface = "eth1";
          }
        ];
        exNodes = {
          neighbour.network.routerInterfaces = null;
          router.network.routerInterfaces.wpa3SaePasswordReference = "houseWifi";
        };
      };
      sops.age.keyFile = "/run/fixture-key";
      sops.age.sshKeyPaths = [ ];
      sops.gnupg.sshKeyPaths = [ ];
      system.activationScripts.fixtureKey = lib.stringAfter [ "specialfs" ] ''
        # Without its key a laptop cannot open the password.
        [ -e /var/no-key ] || install -m 400 ${sealed}/key /run/fixture-key
      '';
      system.activationScripts.setupSecrets.deps = [ "fixtureKey" ];

      boot.kernelModules = [ "mac80211_hwsim" ];
      boot.extraModprobeConfig = "options mac80211_hwsim radios=2";
      virtualisation.interfaces.eth1 = {
        vlan = 1;
        assignIP = false;
      };
      networking = {
        useDHCP = false;
        firewall.enable = false;
        networkmanager.enable = true;
        # A virtual machine has none by default.
        wireless.enable = lib.mkOverride 0 true;
        networkmanager.unmanaged = [ "eth0" "wlan1" ];
      };
      systemd.services.air-house = {
        wantedBy = [ "multi-user.target" ];
        after = [ "sys-subsystem-net-devices-wlan1.device" ];
        wants = [ "sys-subsystem-net-devices-wlan1.device" ];
        serviceConfig.ExecStart = airHouse;
      };
    };
  };

  testScript = ''
    def way_out(device):
        laptop.wait_until_succeeds(f"ip -4 route get 1.1.1.1 | grep -q 'dev {device} '", timeout=90)
        laptop.wait_until_succeeds("ping -c1 -W2 1.1.1.1", timeout=30)

    def both_stand():
        laptop.wait_until_succeeds("ip -4 route show default dev eth1 | grep -q 'metric 100'", timeout=120)
        laptop.wait_until_succeeds("ip -4 route show default dev wlan0 | grep -q 'metric 600'", timeout=120)
        laptop.succeed("ping -c1 -W2 -I wlan0 1.1.1.1")
        way_out("eth1")

    house.start()
    house.wait_for_unit("house-dhcp.service")

    with subtest("the cable is first, the house Wi-Fi stands beside it whole"):
        laptop.start()
        both_stand()

    with subtest("the cable is pulled: the Wi-Fi carries, and gives way when it is back"):
        laptop.block()
        way_out("wlan0")
        laptop.unblock()
        both_stand()

    with subtest("changed by hand, it is put right at the next start; what is his stays his"):
        laptop.succeed("nmcli connection modify fixture.criome ipv4.never-default yes ipv4.ignore-auto-dns yes")
        laptop.succeed("nmcli connection add type wifi con-name cafe ifname wlan0 ssid cafe wifi-sec.key-mgmt wpa-psk wifi-sec.psk his-own-password")
        laptop.succeed("grep -l never-default=true /etc/NetworkManager/system-connections/fixture.criome*")
        laptop.shutdown()
        laptop.start()
        both_stand()
        laptop.succeed("nmcli -g ipv4.never-default,ipv4.ignore-auto-dns connection show fixture.criome | grep -c no | grep -qx 2")
        laptop.succeed("nmcli -s -g 802-11-wireless-security.psk connection show cafe | grep -qx his-own-password")
        laptop.succeed("journalctl -b -u NetworkManager-ensure-profiles | grep -q 'gives way to the declared one'")

    with subtest("once more started, the declared one is still the one in use"):
        laptop.shutdown()
        laptop.start()
        both_stand()
        laptop.succeed("nmcli -t -f NAME connection show --active | grep -qx fixture.criome")

    with subtest("the password does not open and the cable is out: what was saved by hand carries"):
        laptop.succeed("nmcli connection modify 'fixture.criome, by hand' ipv4.never-default no ipv4.ignore-auto-dns no")
        laptop.succeed("touch /var/no-key")
        laptop.shutdown()
        laptop.start()
        laptop.block()
        way_out("wlan0")
        laptop.fail("test -e /run/secrets/rendered/house-wifi")
        laptop.succeed("nmcli -t -f NAME connection show --active | grep -qx 'fixture.criome, by hand'")
  '';
}
