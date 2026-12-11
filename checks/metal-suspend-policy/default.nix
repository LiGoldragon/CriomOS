{ inputs, pkgs, ... }:
let
  inherit (inputs.nixpkgs) lib;
  hardware = (import ../../fixtures/horizon-node.nix { inherit lib; }).hardware;
  configFor =
    node:
    (lib.nixosSystem {
      inherit pkgs;
      specialArgs = {
        inherit inputs;
        horizon = { inherit node; };
      };
      modules = [
        inputs.nixpkgs.nixosModules.readOnlyPkgs
        ../../modules/nixos/metal/default.nix
        ../../modules/nixos/model-audio-output.nix
        ../../modules/nixos/sleep-options.nix
        {
          system.stateVersion = "26.05";
          criomos.sleep.hibernateDelay = "3h";
        }
      ];
    }).config;
  gen5 = configFor hardware.thinkpadGen5;
  generic = configFor hardware.generic;
  # The offset is supplied by the installation, independently of the model.
  resumeOn =
    offset:
    configFor (
      lib.recursiveUpdate hardware.thinkpadGen5 {
        installation.resume = {
          device = "/dev/test-root";
          swapFileOffset = offset;
        };
      }
    );
  withOffset = resumeOn 117;
  withoutOffset = resumeOn null;
  fakeEthtool = pkgs.writeShellScriptBin "ethtool" ''
    printf '%s\n' "$*" >> "$TEST_LOG"
    test "''${REFUSE_WOL:-0}" = 0
  '';
  wakeScript = import ../../modules/nixos/metal/suspend-wake-policy.nix {
    inherit lib;
    pkgs = pkgs // {
      ethtool = fakeEthtool;
    };
    inherit (hardware.thinkpadGen5) wakeSuppression;
  };
in
assert gen5.systemd.sleep.settings.Sleep.HibernateDelaySec == "3h";
assert !(generic.systemd.sleep.settings ? Sleep.HibernateDelaySec);
assert withOffset.boot.resumeDevice == "/dev/test-root";
assert builtins.elem "resume_offset=117" withOffset.boot.kernelParams;
assert withoutOffset.boot.resumeDevice == "/dev/test-root";
assert !(lib.any (lib.hasPrefix "resume_offset=") withoutOffset.boot.kernelParams);
assert gen5.systemd.services.disable-spurious-wakeups.before == [ "sleep.target" ];
assert gen5.systemd.services.disable-spurious-wakeups.requiredBy == [ "sleep.target" ];
assert !(generic.systemd.services ? disable-spurious-wakeups);
assert
  hardware.thinkpadGen2.wakeSuppression.acpi == [
    "GLAN"
    "TXHC"
    "TDM0"
    "TDM1"
    "TRP0"
    "TRP2"
  ];
assert
  hardware.thinkpadGen5.wakeSuppression.acpi == [
    "GLAN"
    "XHCI"
  ];
assert !lib.hasInfix "gpe6D" (builtins.readFile wakeScript);
pkgs.runCommand "metal-suspend-policy" { } ''
  export TEST_LOG="$PWD/ethtool.log"
  root="$PWD/fixture"
  mkdir -p "$root/proc/acpi"
  for device in 0000:00:1f.6 0000:00:14.0; do
    mkdir -p "$root/sys/bus/pci/devices/$device/power"
    echo enabled > "$root/sys/bus/pci/devices/$device/power/wakeup"
  done
  mkdir -p "$root/sys/bus/pci/devices/0000:00:1f.6/net/renamed-ethernet"
  printf 'GLAN S4 *disabled pci:0000:00:1f.6\nXHCI S3 *disabled pci:0000:00:14.0\n' > "$root/proc/acpi/wakeup"
  cp "$root/proc/acpi/wakeup" expected-disabled
  ${wakeScript} "$root"
  cmp "$root/proc/acpi/wakeup" expected-disabled
  grep -qx -- '-s renamed-ethernet wol d' "$TEST_LOG"
  for device in 0000:00:1f.6 0000:00:14.0; do
    grep -qx disabled "$root/sys/bus/pci/devices/$device/power/wakeup"
  done
  ${wakeScript} "$root"
  cmp "$root/proc/acpi/wakeup" expected-disabled
  for source in GLAN XHCI; do
    printf '%s S4 *enabled pci:fixture\n' "$source" > "$root/proc/acpi/wakeup"
    ${wakeScript} "$root"
    test "$(cat "$root/proc/acpi/wakeup")" = "$source"
  done
  echo 'GLAN S4 *disabled pci:fixture' > "$root/proc/acpi/wakeup"
  echo enabled > "$root/sys/bus/pci/devices/0000:00:1f.6/power/wakeup"
  if REFUSE_WOL=1 ${wakeScript} "$root"; then
    echo 'Wake-on-LAN refusal was ignored' >&2; exit 1
  fi
  grep -qx enabled "$root/sys/bus/pci/devices/0000:00:1f.6/power/wakeup"
  rm "$root/sys/bus/pci/devices/0000:00:1f.6/power/wakeup"
  if ${wakeScript} "$root"; then
    echo 'Missing model wake control was ignored' >&2; exit 1
  fi
  touch "$out"
''
