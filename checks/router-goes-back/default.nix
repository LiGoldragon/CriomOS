# Real systemd-boot/OVMF boot assessment. After entering the bad default, the
# driver observes, but does not decide what to boot. The WAN has no peer.
{ inputs, pkgs, ... }:
let
  inherit (inputs.nixpkgs) lib;
  constants = inputs.criomos-lib.lib.constants;
  inherit (constants.network) lan;
  ssid = "router-goes-back";
  wifiPassword = "fixture-password";

  horizon = {
    cluster = "goes-back-test";
    exNodes = { };
    domainConfiguration.publicClusterDomains = [ ];
    node = {
      name = "router";
      criomeDomainName = "router.goes-back-test.invalid";
      nixCacheDomain = null;
      network.nodeIp = lan.gateway;
      keys.yggdrasil = null;
      capabilities = [ ];
      behavesAs.router = true;
      network.routerInterfaces = {
        wan = "eth1";
        wlan = "wlan0";
        wlanBand = "2g";
        wlanChannel = 6;
        wlanStandard = "Wifi4";
        inherit ssid;
        country = "US";
        wpa3SaePasswordReference = "fixtureWifiPassword";
      };
    };
  };

  # As in usb-downlink-chain, config construction needs Horizon early.
  routerModule =
    let
      path = ../../modules/nixos/router/default.nix;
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

  # Same fixture boundary as router-cold-start: the router receives its sops
  # options and secret path without decryption or live credentials.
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

  integratedNic = vlan: {
    virtualisation.qemu.networkingOptions = lib.mkForce [ ];
    virtualisation.interfaces.eth1 = {
      inherit vlan;
      assignIP = false;
    };
    networking.useDHCP = false;
  };

  routerSystem = {
    imports = [
      (integratedNic 1)
      secretsStandIn
      ../../modules/nixos/network/usb-ethernet-role-rule.nix
      routerModule
      ../../modules/nixos/network/dnsmasq.nix
    ];
    _module.args.horizon = horizon;

    # Pinned nixpkgs nixos/tests/systemd-boot.nix: boot from an ESP and
    # writable EFI variables, not QEMU direct boot. Keep the same disk and
    # machine ID, including the journal, across the rejected boots.
    virtualisation = {
      useBootLoader = true;
      useEFIBoot = true;
      directBoot.enable = false;
      qemu.options = [
        "-device qemu-xhci,id=lan-xhci"
        ''-netdev vde,id=lan,sock="$QEMU_VDE_SOCKET_2"''
        # Global MAC so udev classifies it as a LAN port, not a tether.
        "-device usb-net,id=lan-nic,bus=lan-xhci.0,netdev=lan,mac=00:54:00:18:00:03"
      ];
    };
    boot.loader = {
      systemd-boot.enable = true;
      efi.canTouchEfiVariables = true;
    };
    system.switch.enable = true;
    nix.enable = true;
    environment.etc."machine-id".text = "aa177e5028e334248780aea7731d1f40\n";
    services.journald.settings.Journal.Storage = "persistent";

    boot.kernelModules = [ "mac80211_hwsim" ];
    boot.extraModprobeConfig = "options mac80211_hwsim radios=2";
    environment.systemPackages = [
      pkgs.busybox
      pkgs.iw
      pkgs.wpa_supplicant
    ];
    systemd.tmpfiles.rules = [ "d /run/wpa_supplicant/client 0700 root root -" ];
    environment.etc."fixture-phone.conf".text = ''
      ctrl_interface=/run/fixture-phone
      network={
        ssid="${ssid}"
        key_mgmt=SAE
        sae_password="${wifiPassword}"
        ieee80211w=2
      }
    '';
  };

  wiredClient = {
    imports = [ (integratedNic 2) ];
    networking.useNetworkd = true;
    systemd.network.networks."10-eth1" = {
      matchConfig.Name = "eth1";
      networkConfig.DHCP = "ipv4";
    };
    environment.systemPackages = [ pkgs.dig ];
  };
in
pkgs.testers.runNixOSTest {
  name = "router-goes-back";

  # The pinned vmTools disk-image builder copies kmod into an initrd without
  # libz.so.1. Copy that SONAME alongside its existing libraries, just for
  # the image builder. No package in either running guest is replaced.
  node.pkgs = lib.mkForce (pkgs.extend (
    _: prev: {
      vmTools = prev.vmTools.override {
        runCommand =
          name: args: script:
          prev.runCommand name args (
            script
            + lib.optionalString (name == "initrd-utils") ''
              install -m 0644 ${prev.zlib.out}/lib/libz.so.1 "$out/lib/libz.so.1"
              nuke-refs "$out/lib/libz.so.1"
              patchelf --set-rpath "$out/lib" "$out/lib/libz.so.1"
            ''
          );
      };
    }
  ));

  node.specialArgs = {
    inherit constants;
    inputs = inputs // {
      secrets.sopsFiles.fixtureWifiPassword = builtins.toFile "fixture-sae-placeholder" "";
    };
  };

  nodes = {
    router =
      { nodes, ... }:
      {
        imports = [ routerSystem ];
        # Like the pinned boot-counting test, build B as a test node but put
        # its closure in A's disk image; never start B as a separate VM.
        system.extraDependencies = [ nodes.without_bridge.system.build.toplevel ];
      };
    without_bridge = {
      imports = [ routerSystem ];
      systemd.network.netdevs = lib.mkForce { };
      # Ensure that the bridge is never created, even if hostapd's weak
      # device wait times out. Only B has this condition; the judge is real.
      systemd.services.hostapd.unitConfig.ConditionPathExists = "/sys/class/net/br-lan";
    };
    client = wiredClient;
    fresh_client = wiredClient;
  };

  testScript =
    { nodes, ... }:
    ''
      from datetime import timedelta
      import shlex

      original = "${nodes.router.system.build.toplevel}"
      bad = "${nodes.without_bridge.system.build.toplevel}"
      gateway = "${lan.gateway}"
      address_prefix = "${lan.subnetPrefix}"
      loader_guid = "4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"

      def boot_id():
          return router.succeed("cat /proc/sys/kernel/random/boot_id").strip()

      def read_efi_var(name):
          router.succeed(f"test -e /sys/firmware/efi/efivars/{name}-{loader_guid}")

      def check_booted(system_path):
          for link in ("/run/booted-system", "/run/current-system"):
              router.succeed(f'test "$(readlink -f {link})" = {shlex.quote(system_path)}')

      def entry(system_path, suffix):
          path = shlex.quote(f"init={system_path}/init")
          files = router.succeed(f"grep -lF -- {path} /boot/loader/entries/nixos-*.conf").splitlines()
          assert len(files) == 1, f"expected one loader entry: {files}"
          file = files[0]
          if suffix:
              assert file.endswith(f"{suffix}.conf"), file
          else:
              assert "+" not in file.rsplit("/", 1)[1], file
          return file

      def assert_wired(machine):
          machine.wait_until_succeeds(
              f"ip -4 -o addr show dev eth1 dynamic | grep -F ' {address_prefix}.' && "
              f"ip -4 route show default dev eth1 | grep -F 'via {gateway}'",
              timeout=timedelta(seconds=90),
          )
          machine.succeed(f"ping -c 1 -W 2 {gateway}")
          machine.wait_until_succeeds(
              f"dig +short +time=2 +tries=2 @{gateway} ${horizon.node.criomeDomainName} | grep -Fx {gateway}",
              timeout=timedelta(seconds=30),
          )

      def assert_wifi():
          router.wait_until_succeeds("test -e /sys/class/net/br-lan/brif/wlan0", timeout=timedelta(seconds=90))
          router.succeed(
              "ip netns add fixture-phone",
              "iw phy phy1 set netns name fixture-phone",
              "ip netns exec fixture-phone wpa_supplicant -B -i wlan1 -c /etc/fixture-phone.conf",
          )
          status = "ip netns exec fixture-phone wpa_cli -p /run/fixture-phone -i wlan1 status"
          router.wait_until_succeeds(
              f"{status} | grep -Fx wpa_state=COMPLETED",
              timeout=timedelta(seconds=60),
          )
          router.succeed(
              f"{status} | grep -Fx ssid=${ssid}",
              f"{status} | grep -Fx key_mgmt=SAE",
              "ip netns exec fixture-phone busybox udhcpc -i wlan1 -n -q -f"
              " -s ${lib.getExe' pkgs.coreutils "true"} 2>&1"
              f" | grep -F 'lease of {address_prefix}.'",
              "ip netns exec fixture-phone wpa_cli -p /run/fixture-phone -i wlan1 terminate | grep -Fx OK",
          )
          router.wait_until_succeeds(
              "test ! -S /run/fixture-phone/wlan1", timeout=timedelta(seconds=15)
          )
          router.succeed("ip netns exec fixture-phone iw phy phy1 set netns 1", "ip netns del fixture-phone")

      def is_reset(event):
          return event["event"] == "RESET"

      def wait_for_guest_reset(seconds):
          event = router.wait_for_qmp_event(is_reset, timeout=timedelta(seconds=seconds))
          print(f"observed guest reset: {event}")
          assert event.get("data", {}).get("guest", False), event

      with subtest("A serves wired and SAE clients and is blessed by the real EFI boot"):
          client.start()
          router.start(allow_reboot=True)
          read_efi_var("LoaderEntrySelected")
          read_efi_var("LoaderBootCountPath")
          check_booted(original)
          initial_boot = boot_id()
          vm_pid = router.pid
          router.wait_for_unit("systemd-bless-boot.service", timeout=timedelta(seconds=240))
          original_entry = entry(original, "")
          router.succeed("journalctl -b -u router-serves.service --no-pager | grep -F 'this system is kept'")
          router.fail("ip -4 route show default dev eth1 | grep -q .")
          assert_wired(client)
          assert_wifi()

      with subtest("a live switch on the start that was kept judges nothing, even without Wi-Fi"):
          router.succeed("systemctl is-active boot-complete.target", "systemctl stop hostapd.service")
          router.succeed(f"{original}/bin/switch-to-configuration test")
          router.succeed("test \"$(systemctl show router-serves.service -p Result --value)\" = exec-condition")
          router.succeed("systemctl is-active boot-complete.target")
          assert boot_id() == initial_boot
          router.succeed("systemctl start hostapd.service")

      with subtest("B becomes the next default without switching the running system"):
          router.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {shlex.quote(bad)}")
          router.succeed(f"{shlex.quote(bad)}/bin/switch-to-configuration boot")
          planned = entry(bad, "+2")
          preferred = planned.rsplit("/", 1)[1].removesuffix("+2.conf") + ".conf"
          router.succeed(f"grep -Fx {shlex.quote('preferred ' + preferred)} /boot/loader/loader.conf")
          assert entry(original, "") == original_entry
          check_booted(original)

      with subtest("B is judged twice and two guest resets take it back to A"):
          # Exactly one initiated reboot, to enter B. The driver only reads
          # the guest after this, with no reset, selection, or manual bless.
          router.reboot()
          wait_for_guest_reset(120)
          rejected_boots = []
          for suffix in ("+1-1", "+0-2"):
              router.connected = False
              check_booted(bad)
              rejected_boots.append(boot_id())
              read_efi_var("LoaderBootCountPath")
              entry(bad, suffix)
              router.wait_until_succeeds(
                  "test \"$(systemctl show router-serves.service -p SubState --value)\" = start",
                  timeout=timedelta(seconds=60),
              )
              router.succeed("test ! -e /sys/class/net/br-lan")
              wait_for_guest_reset(240)

          router.connected = False
          check_booted(original)
          recovered_boot = boot_id()
          assert len({initial_boot, *rejected_boots, recovered_boot}) == 4
          assert router.pid == vm_pid, "the driver must keep the same QEMU process"
          assert entry(original, "") == original_entry
          entry(bad, "+0-2")
          for failed in rejected_boots:
              journal_id = failed.replace("-", "")
              failures = router.succeed(
                  f"journalctl --boot={journal_id} -u router-serves.service --no-pager"
              )
              print(failures)
              assert "the LAN has no address: this system is not kept" in failures
              assert "Failed with result 'exit-code'" in failures

          # A previously unbooted client cannot reuse an old lease.
          fresh_client.start()
          assert_wired(fresh_client)
          assert_wifi()

      with subtest("stopping the AP on the kept system does not reboot it"):
          router.succeed("systemctl stop hostapd.service")
          router.fail("systemctl is-active --quiet hostapd.service")
          # Outlive the production judge's full 90 x 2-second budget.
          try:
              reset = router.wait_for_qmp_event(is_reset, timeout=timedelta(seconds=190))
          except TimeoutError:
              pass
          else:
              raise AssertionError(f"unexpected reboot on the kept system: {reset}")
          assert boot_id() == recovered_boot
          router.fail("systemctl is-active --quiet hostapd.service")
          assert_wired(fresh_client)
    '';
}
