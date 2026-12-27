{
  config,
  constants,
  horizon,
  lib,
  pkgs,
  ...
}:
# A new system that takes the network away goes back by itself.
#
# The boot loader gives a new system two starts. One that serves the LAN and
# the Wi-Fi is kept; one that does not restarts the machine, and once its two
# starts are spent the boot loader takes the system before it. Only a start
# still being counted is judged: a kept system is never restarted, even when a
# live switch starts this again. The internet has no part in the judgement.
let
  inherit (lib) mkIf;
  inherit (horizon.node.network.routerInterfaces) wan wlan;
  bridge = "br-lan";

  serves = pkgs.writeShellApplication {
    name = "router-serves";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.iproute2
      config.services.hostapd.package
    ];
    text = ''
      known=$STATE_DIRECTORY/usb-ports

      # The USB adapters that are ports of the LAN, as vendor:product.
      usbPorts() {
        for port in /sys/class/net/${bridge}/brif/*; do
          usb=$(readlink -e "/sys/class/net/''${port##*/}/device/..") || continue
          if [ -e "$usb/idVendor" ]; then
            echo "$(< "$usb/idVendor"):$(< "$usb/idProduct")"
          fi
        done | sort -u
      }

      # An adapter that was a port under the last kept system, and is plugged
      # in now, is a port now.
      usbPortsKept() {
        [ -e "$known" ] || return 0
        for usb in /sys/bus/usb/devices/*/idVendor; do
          adapter="$(< "$usb"):$(< "''${usb%idVendor}idProduct")"
          if grep -qx "$adapter" "$known" && ! usbPorts | grep -qx "$adapter"; then
            return 1
          fi
        done
      }

      missing() {
        ip -4 -o address show dev ${bridge} | grep -q ' ${constants.network.lan.gateway}/' || { echo "the LAN has no address"; return; }
        ss -lunH 'sport = :67' | grep -q . || { echo "the LAN gives no addresses"; return; }
        [ -e /sys/class/net/${wan} ] || { echo "the uplink port ${wan} is not there"; return; }
        usbPortsKept || { echo "a LAN adapter is plugged in and is no port"; return; }
        hostapd_cli -i ${wlan} status | grep -qx 'state=ENABLED' || { echo "the Wi-Fi is not on the air"; return; }
      }

      for _ in {1..90}; do
        lacking=$(missing 2> /dev/null)
        if [ -z "$lacking" ]; then
          usbPorts > "$known"
          echo "the LAN and the Wi-Fi are served: this system is kept"
          exit 0
        fi
        sleep 2
      done
      echo "$lacking: this system is not kept" >&2
      exit 1
    '';
  };

  # "dirty" is the last of the starts, "good" a system already kept.
  stillCounted = pkgs.writeShellScript "start-still-counted" ''
    case "$(${config.systemd.package}/lib/systemd/systemd-bless-boot status)" in
      indeterminate | dirty) ;;
      *) exit 1 ;;
    esac
  '';
in
mkIf (horizon.node.behavesAs.router && config.boot.loader.systemd-boot.enable) {
  boot.loader.systemd-boot.bootCounting = {
    enable = true;
    tries = 2;
  };

  systemd.services.router-serves = {
    description = "Keep this system only if it serves the LAN and the Wi-Fi";
    requiredBy = [ "boot-complete.target" ];
    before = [ "boot-complete.target" ];
    unitConfig.FailureAction = "reboot";
    serviceConfig = {
      Type = "oneshot";
      ExecCondition = stillCounted;
      ExecStart = lib.getExe serves;
      StateDirectory = "router-serves";
    };
  };
}
