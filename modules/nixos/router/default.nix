{
  config,
  inputs,
  lib,
  pkgs,
  utils,
  horizon,
  constants,
  ...
}:
let
  inherit (lib)
    concatMapStringsSep
    concatStringsSep
    mkIf
    optional
    optionalAttrs
    ;
  inherit (horizon.node) behavesAs;
  usbEthernet = import ../network/usb-ethernet-role.nix { inherit lib; };
  uplinkGroup = toString config.criomos.usbEthernet.uplink.linkGroup;
  # WiFi PKI paths — uncomment when EAP-TLS is deployed
  # inherit (constants.fileSystem.wifiPki) caCertFile serverCertFile serverKeyFile;

  routerInterfaces =
    horizon.node.network.routerInterfaces
      or (throw "router: horizon.node.network.routerInterfaces is required for router nodes");
  routerWifiPasswordSecret =
    routerInterfaces.wpa3SaePasswordReference
      or (throw "router: horizon.node.network.routerInterfaces.wpa3SaePasswordReference is required for WPA3-SAE");
  routerWifiPasswordSecretName = routerWifiPasswordSecret;
  routerWifiSopsFiles = inputs.secrets.sopsFiles or { };
  routerWifiSopsFileExists = builtins.hasAttr routerWifiPasswordSecretName routerWifiSopsFiles;
  routerWifiSopsFile =
    if routerWifiSopsFileExists then
      routerWifiSopsFiles.${routerWifiPasswordSecretName}
    else
      throw "router: inputs.secrets.sopsFiles.${routerWifiPasswordSecretName} is required by horizon.node.network.routerInterfaces.wpa3SaePasswordReference";
  # The regulatory country is a declared fact of the router record; a radio
  # without one is not a valid declaration, so there is no fallback.
  wirelessCountryCode =
    routerInterfaces.country
      or (throw "router: horizon.node.network.routerInterfaces.country is required (the radio's regulatory domain)");
  # hostapd logger level (0 verbose debug .. 4 warning). Debug level makes the
  # authentication and SAE exchange of a failing client visible in the journal.
  hostapdLogLevel = 1;
  wirelessNetworkName =
    routerInterfaces.ssid or routerInterfaces.wirelessNetworkName or "${horizon.cluster}.criome";
  wanLeaseRecovery = pkgs.writeShellScript "router-wan-lease-recovery" (
    builtins.readFile ./wan-lease-recovery.sh
  );

  backupWireless = routerInterfaces.backupWireless or null;
  hasBackupWireless = backupWireless != null;
  backupWirelessPasswordSecret = if hasBackupWireless then backupWireless.passwordReference else null;
  backupWirelessPasswordSecretName = if hasBackupWireless then backupWirelessPasswordSecret else null;
  backupWirelessSopsFileExists =
    hasBackupWireless && builtins.hasAttr backupWirelessPasswordSecretName routerWifiSopsFiles;
  backupWirelessSopsFile =
    if !hasBackupWireless then
      null
    else if backupWirelessSopsFileExists then
      routerWifiSopsFiles.${backupWirelessPasswordSecretName}
    else
      throw "router: inputs.secrets.sopsFiles.${backupWirelessPasswordSecretName} is required by horizon.node.network.routerInterfaces.backupWireless.passwordReference";
  backupWirelessRuntimeDirectory = "hostapd-backup-wireless";
  backupWirelessConfig = "/run/${backupWirelessRuntimeDirectory}/${backupWireless.interface}.hostapd.conf";
  backupWirelessDeviceUnit = "sys-subsystem-net-devices-${utils.escapeSystemdPath backupWireless.interface}.device";
  backupWirelessMode =
    {
      "2g" = "g";
      "5g" = "a";
      "6g" = "a";
      "60g" = "ad";
    }
    .${backupWireless.band};

  lanBridgeInterface = "br-lan";
  lanBridgeDeviceUnit = "sys-subsystem-net-devices-${utils.escapeSystemdPath lanBridgeInterface}.device";
  lanSubnetPrefix = constants.network.lan.subnetPrefix;
  lanAddress = constants.network.lan.gateway;
  lanFullAddress = "${lanAddress}/24";
  # An mt76 radio dozes while it serves an access point, which throws clients
  # off and at length hides the network. The driver has no other switch.
  keepRadioAwake = pkgs.writeShellScript "router-radio-awake" ''
    radio=$(< "/sys/class/net/$1/phy80211/name")
    driver=$(${pkgs.coreutils}/bin/readlink "/sys/class/net/$1/device/driver")
    case "''${driver##*/}" in
      mt79*)
        switches=/sys/kernel/debug/ieee80211/$radio/mt76
        # The driver makes them just after it makes the link.
        for _ in {1..20}; do
          [ -e "$switches/deep-sleep" ] && break
          ${pkgs.coreutils}/bin/sleep 0.25
        done
        echo 0 > "$switches/runtime-pm"
        echo 0 > "$switches/deep-sleep"
        ;;
    esac
  '';
  localInputInterfaces = [
    lanBridgeInterface
    routerInterfaces.wlan
    "yggTun"
  ]
  ++ optional hasBackupWireless backupWireless.interface;
  localInputInterfaceSet = concatStringsSep ", " localInputInterfaces;
  declaredTcpPortRules = concatMapStringsSep "\n" (
    port:
    ''tcp dport ${toString port} accept comment "Allow declared TCP service port ${toString port}"''
  ) config.networking.firewall.allowedTCPPorts;

  useNftables = true;

in
{
  imports = [
    ./usb-parent-power.nix
    ./wifi-pki.nix
    ./yggdrasil.nix
  ];

  config = optionalAttrs behavesAs.router {
    assertions = [
      {
        assertion = routerWifiSopsFileExists;
        message = "router Wi-Fi secret ${routerWifiPasswordSecretName} is missing from inputs.secrets.sopsFiles";
      }
    ]
    ++ optional hasBackupWireless {
      assertion = backupWirelessSopsFileExists;
      message = "router backup Wi-Fi secret ${backupWirelessPasswordSecretName} is missing from inputs.secrets.sopsFiles";
    };

    sops.secrets = {
      ${routerWifiPasswordSecretName} = {
        format = "binary";
        sopsFile = routerWifiSopsFile;
        mode = "0400";
        restartUnits = [ "hostapd.service" ];
      };
    }
    // optionalAttrs hasBackupWireless {
      ${backupWirelessPasswordSecretName} = {
        format = "binary";
        sopsFile = backupWirelessSopsFile;
        mode = "0400";
        restartUnits = [ "hostapd-backup-wireless.service" ];
      };
    };

    # The kernel's global regulatory domain comes from the same declared
    # country, so it does not wait for hostapd's country_code to set it.
    boot.kernelParams = [ "cfg80211.ieee80211_regdom=${wirelessCountryCode}" ];

    boot.kernel.sysctl = {
      "net.ipv4.conf.all.forwarding" = true;
      "net.ipv6.conf.all.forwarding" = true;
      # Reboot after a kernel panic or oops instead of freezing forever.
      "kernel.panic" = 10;
      "kernel.panic_on_oops" = 1;
    };

    # Arm the hardware watchdog so a hang that never panics also reboots.
    systemd.settings.Manager.RuntimeWatchdogSec = "30s";

    networking = {
      useNetworkd = true;
      useDHCP = false;
      nat.enable = false;
      firewall.enable = !useNftables;

      nftables = {
        enable = useNftables;
        # The router owns its own tables and no others. A reload deletes and
        # re-creates exactly these two, so tables another owner keeps, such as
        # tailscaled's iptables-nft ones (ip filter, ip nat, ip mangle), stay
        # in place. The names differ from those, so neither owner's reload
        # deletes the other's table.
        flushRuleset = false;
        tables.router-filter = {
          family = "inet";
          content = ''
            chain input {
              type filter hook input priority 0; policy drop;

              ip6 saddr fe80::/64 ip6 daddr fe80::/64 udp dport 9001 accept
              ip6 saddr fe80::/64 ip6 daddr fe80::/64 tcp dport 10001 accept

              # Yggdrasil's link-local port rules are unreachable until the
              # WAN neighbours can resolve each other.  Admit only IPv6
              # neighbour solicitation/advertisement on the declared WAN;
              # the default-drop policy still applies to every other
              # unsolicited packet from that interface.
              iifname "${routerInterfaces.wan}" ip6 saddr fe80::/64 ip6 daddr { fe80::/64, ff02::/16 } icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept comment "Allow link-local NDP for Yggdrasil discovery"

              tcp dport ssh accept

              # Router mode owns nftables directly and disables the NixOS
              # firewall. Compose the ordinary service-port declarations into
              # this input chain so a service such as nix-serve does not become
              # unreachable merely because the host is also a router.
              ${declaredTcpPortRules}

              # test-VM guest taps (vmt*, emitted by test-vm-host.nix only when
              # this host runs TestVm guests): admit the guests' ICMPv6 so the
              # host answers their NDP for the fe80::1 gateway and they can ping
              # the host. Scoped to vmt* — inert on a host with no guests.
              iifname "vmt*" meta l4proto ipv6-icmp accept comment "Allow NDP/ICMPv6 from test-VM guests"
              # Return traffic for connections the HOST initiates TO a guest
              # (ssh into the guest, lojix deploy-into): the guest's replies
              # arrive on its vmt* tap destined to the host, and without this the
              # default-drop input policy silently drops the SYN-ACK (host->guest
              # TCP times out). Scoped to vmt* + established/related — inert
              # without guests, and never admits unsolicited guest-to-host flows.
              iifname "vmt*" ct state { established, related } accept comment "Allow return traffic for host-initiated guest connections"
              # Return traffic for connections the HOST opens to a tailnet peer:
              # the replies arrive on the Tailscale interface, which is neither
              # the WAN nor a local interface, so without this the default-drop
              # policy drops the SYN-ACK and every host-to-peer TCP times out.
              # Established/related alone: no unsolicited tailnet flow is admitted.
              iifname "${config.services.tailscale.interfaceName}" ct state { established, related } accept comment "Allow return traffic for host-initiated tailnet connections"

              iifname { ${localInputInterfaceSet} } accept comment "Allow local network to access the router"
              iifname "${routerInterfaces.wan}" ct state { established, related } accept comment "Allow established traffic"
              iifname "${routerInterfaces.wan}" icmp type { echo-request, destination-unreachable, time-exceeded } counter accept comment "Allow select ICMP"
              iifname "${routerInterfaces.wan}" counter drop comment "Drop all other unsolicited traffic from ${routerInterfaces.wan}"
              iifgroup ${uplinkGroup} ct state { established, related } accept comment "Allow established traffic on a USB uplink"
              iifgroup ${uplinkGroup} icmp type { echo-request, destination-unreachable, time-exceeded } counter accept comment "Allow select ICMP on a USB uplink"
              iifgroup ${uplinkGroup} counter drop comment "Drop all other unsolicited traffic from a USB uplink"
              iifname "lo" accept comment "Accept everything from loopback interface"
            }

            chain forward {
              type filter hook forward priority filter; policy drop;

              iifname { ${lanBridgeInterface} } oifname { "${routerInterfaces.wan}" } accept comment "Allow trusted LAN to WAN"
              iifname { "${routerInterfaces.wan}" } oifname { ${lanBridgeInterface} } ct state { established, related } accept comment "Allow established back to LANs"
              iifname { ${lanBridgeInterface} } oifgroup ${uplinkGroup} accept comment "Allow trusted LAN to a USB uplink, the backup WAN"
              iifgroup ${uplinkGroup} oifname { ${lanBridgeInterface} } ct state { established, related } accept comment "Allow established back from a USB uplink"

              # Route between this host's own test-VM guest taps (vmt*, emitted
              # by test-vm-host.nix): guest A -> host -> guest B. The guests sit
              # on point-to-point taps, so peer traffic is FORWARDED (L3) through
              # the host. Scoped to vmt*<->vmt* — inert on a host with no guests.
              iifname "vmt*" oifname "vmt*" accept comment "Allow test-VM guest<->guest forwarding"
            }
          '';
        };
        tables.router-nat = {
          family = "ip";
          content = ''
            chain postrouting {
              type nat hook postrouting priority 100; policy accept;
              oifname "${routerInterfaces.wan}" masquerade
              oifgroup ${uplinkGroup} masquerade
            }
          '';
        };
      };
    };

    services = {
      hostapd = {
        enable = true;
        radios = {
          "${routerInterfaces.wlan}" = {
            band = routerInterfaces.wlanBand;
            channel = routerInterfaces.wlanChannel;
            countryCode = wirelessCountryCode;
            # Horizon projects WlanStandard by its schema name: Wifi4, Wifi6, Wifi7.
            wifi4.enable = routerInterfaces.wlanStandard == "Wifi4";
            wifi6.enable = routerInterfaces.wlanStandard == "Wifi6" || routerInterfaces.wlanStandard == "Wifi7";
            wifi7.enable = routerInterfaces.wlanStandard == "Wifi7";
            networks = {
              # WPA3-SAE — primary SSID (EAP-TLS will replace this once PKI is deployed)
              "${routerInterfaces.wlan}" = {
                ssid = wirelessNetworkName;
                logLevel = hostapdLogLevel;
                authentication = {
                  mode = "wpa3-sae";
                  saePasswordsFile = config.sops.secrets.${routerWifiPasswordSecretName}.path;
                };
                settings = {
                  bridge = lanBridgeInterface;
                };
              };
            };
          };
        };
      };

      kea = {
        dhcp4 = {
          enable = true;
          settings = {
            valid-lifetime = 4000;
            renew-timer = 1000;
            rebind-timer = 2000;
            interfaces-config = {
              interfaces = [ lanBridgeInterface ];
              dhcp-socket-type = "raw";
            };
            lease-database = {
              type = "memfile";
              persist = true;
              name = "/var/lib/kea/dhcp4.leases";
            };
            subnet4 = [
              {
                id = 1;
                subnet = lanFullAddress;
                pools = [ { pool = "${lanSubnetPrefix}.100 - ${lanSubnetPrefix}.240"; } ];
                option-data = [
                  {
                    name = "routers";
                    data = lanAddress;
                  }
                  {
                    name = "domain-name-servers";
                    data = lanAddress;
                  }
                ];
              }
            ];
          };
        };
      };
    }
    // optionalAttrs hasBackupWireless {
      udev.extraRules = ''
        ACTION=="add", SUBSYSTEM=="net", KERNEL=="${backupWireless.interface}", TAG+="systemd", ENV{SYSTEMD_WANTS}+="hostapd-backup-wireless.service"
      '';
    };

    systemd.services = {
      # tailscaled writes its iptables-nft tables only when it starts. When
      # the router changes whether its nftables reload flushes the whole
      # ruleset, that reload has just removed them, so tailscaled restarts
      # with it and writes them again.
      tailscaled.restartTriggers = mkIf config.services.tailscale.enable [
        "nftables-flush-ruleset=${lib.boolToString config.networking.nftables.flushRuleset}"
      ];

      # Router access is the recovery path during upgrades. Do not
      # automatically bounce the live network services just because their
      # unit text changed; a reboot or an explicit operator restart applies
      # changed network policy after the new generation is known-good.
      systemd-networkd.restartIfChanged = false;
      systemd-networkd.stopIfChanged = false;
      hostapd.restartIfChanged = false;
      hostapd.stopIfChanged = false;
      hostapd.serviceConfig.ExecStartPre = lib.mkBefore [ "+-${keepRadioAwake} ${routerInterfaces.wlan}" ];
      dnsmasq.restartIfChanged = false;
      dnsmasq.stopIfChanged = false;

      # sops-install-secrets runs as part of system activation (before any
      # service starts), so /run/secrets/routerWifiSaePasswords is already
      # in place by the time hostapd's ExecStartPre reads it. Rotation is
      # handled by `sops.secrets.<name>.restartUnits = [ "hostapd.service" ]`
      # declared above. There is no `sops-nix.service` systemd unit in
      # current sops-nix — depending on it would prevent hostapd from
      # starting and break wifi.
      kea-dhcp4-server = {
        # Kea raw sockets retain the bridge's kernel interface identity.
        # A recreated bridge must start a fresh socket; an AP restart also
        # restarts DHCP after hostapd has finished recreating its LAN links.
        after = [ "systemd-networkd.service" "hostapd.service" lanBridgeDeviceUnit ];
        bindsTo = [ lanBridgeDeviceUnit ];
        partOf = [ "hostapd.service" ];
        wantedBy = [ lanBridgeDeviceUnit "hostapd.service" ];
        restartIfChanged = false;
        stopIfChanged = false;
      };

      # The LAN stays available while an upstream DHCP server comes up late.
      # Retry only the WAN link when it has carrier but no IPv4 default route;
      # never restart the AP, LAN DHCP, DNS, or networkd.
      router-wan-lease-recovery = {
        description = "Recover a late router WAN DHCP lease";
        after = [ "systemd-networkd.service" ];
        requires = [ "systemd-networkd.service" ];
        path = [
          pkgs.iproute2
          pkgs.gnugrep
          pkgs.systemd
        ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${wanLeaseRecovery} ${lib.escapeShellArg routerInterfaces.wan}";
        };
      };
    }
    // optionalAttrs hasBackupWireless {
      hostapd-backup-wireless = {
        description = "Backup Wi-Fi access point for router emergency access";
        after = [
          backupWirelessDeviceUnit
          "systemd-networkd.service"
        ];
        bindsTo = [ backupWirelessDeviceUnit ];
        wantedBy = [ backupWirelessDeviceUnit ];
        path = [
          pkgs.coreutils
          pkgs.hostapd
          pkgs.iproute2
        ];
        restartIfChanged = false;
        stopIfChanged = false;
        preStart = ''
          set -euo pipefail
          config_file=${backupWirelessConfig}
          password_file=${config.sops.secrets.${backupWirelessPasswordSecretName}.path}
          install -m 0700 -d "$(dirname "$config_file")"
          password="$(tr -d '\n' < "$password_file")"
          cat > "$config_file" <<EOF
          driver=nl80211
          interface=${backupWireless.interface}
          bridge=${lanBridgeInterface}
          ssid=${backupWireless.networkName}
          utf8_ssid=1
          logger_syslog=-1
          logger_syslog_level=${toString hostapdLogLevel}
          logger_stdout=-1
          logger_stdout_level=${toString hostapdLogLevel}
          country_code=${wirelessCountryCode}
          ieee80211d=1
          ieee80211h=1
          hw_mode=${backupWirelessMode}
          channel=${toString backupWireless.channel}
          ieee80211n=1
          ht_capab=[SHORT-GI-20]
          wmm_enabled=1
          auth_algs=1
          wpa=2
          wpa_key_mgmt=WPA-PSK-SHA256
          wpa_pairwise=CCMP
          rsn_pairwise=CCMP
          ieee80211w=1
          wpa_passphrase=$password
          EOF
          unset password
        '';
        serviceConfig = {
          ExecStart = "${pkgs.hostapd}/bin/hostapd ${backupWirelessConfig}";
          Restart = "always";
          RuntimeDirectory = backupWirelessRuntimeDirectory;
          RuntimeDirectoryMode = "0700";
          DeviceAllow = "/dev/rfkill rw";
          DevicePolicy = "closed";
          NoNewPrivileges = true;
          PrivateTmp = false;
          PrivateUsers = false;
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHome = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectSystem = "strict";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_NETLINK"
            "AF_UNIX"
            "AF_PACKET"
          ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          UMask = "0077";
        };
      };
    };

    # A tether is the backup WAN: its routes sit behind the WAN's DHCP
    # default route (networkd's 1024), so it carries traffic only when the
    # WAN has none.
    criomos.usbEthernet.uplink.routeMetric = lib.mkDefault 2048;

    systemd.network = {
      enable = true;
      wait-online.anyInterface = true;

      netdevs = {
        "20-br-lan" = {
          netdevConfig = {
            Kind = "bridge";
            Name = lanBridgeInterface;
          };
        };
      };

      networks = {
        "10-wan" = {
          matchConfig.Name = routerInterfaces.wan;
          networkConfig = {
            DHCP = "ipv4";
            KeepConfiguration = "dynamic-on-stop";
          };
          dhcpV4Config = {
            SendRelease = false;
          };
          linkConfig.RequiredForOnline = "routable";
        };

        # USB ethernet dongles are optional hotplug LAN ports: if absent,
        # boot and router networking continue; if plugged later, networkd
        # applies this match and joins the dongle to the bridge. The match is
        # the shared USB bus role (network/usb-ethernet-role.nix), the same one
        # the UsbDownlink feature uses; on a Router node this rule is that
        # feature's downlink. This sorts before Ethernet catch-alls.
        "05-usb-eth" = {
          matchConfig = usbEthernet.networkdMatch { exclude = [ routerInterfaces.wan ]; };
          networkConfig = {
            Bridge = lanBridgeInterface;
            ConfigureWithoutCarrier = true;
          };
          linkConfig.RequiredForOnline = "no";
        };

        "40-br-lan" = {
          matchConfig.Name = lanBridgeInterface;
          bridgeConfig = { };
          address = [ lanFullAddress ];
          networkConfig = {
            ConfigureWithoutCarrier = true;
          };
        };
      };
    };

  };
}
