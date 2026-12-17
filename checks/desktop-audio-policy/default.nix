{
  inputs,
  pkgs,
  ...
}:

let
  inherit (inputs.nixpkgs) lib;

  desktopSystem = lib.nixosSystem {
    inherit pkgs;
    specialArgs = {
      horizon = {
        exNodes = { };
        node = {
          size = "Min";
          keyboard = "Qwerty";
          behavesAs = {
            edge = true;
            iso = false;
          };
          enableNetworkManager = false;
        };
      };
    };
    modules = [
      inputs.nixpkgs.nixosModules.readOnlyPkgs
      ../../modules/nixos/normalize.nix
    ];
  };

  policy = desktopSystem.config.services.pipewire.wireplumber.extraConfig."10-criomos-desktop-audio";
  bluetoothPolicy = policy."monitor.bluez.properties";
  loopbackRules = policy."monitor.alsa.rules";
  loopbackNodeDisabled =
    nodeName:
    lib.any (
      rule:
      builtins.elem { "node.name" = nodeName; } (rule.matches or [ ])
      && (rule.actions.update-props."node.disabled" or false)
    ) loopbackRules;
in
assert lib.assertMsg (lib.all (role: builtins.elem role bluetoothPolicy."bluez5.roles") [
  "hsp_ag"
  "hfp_ag"
]) "desktop Bluetooth policy must register audio-gateway HSP/HFP roles for microphone peripherals";
assert lib.assertMsg (
  !(builtins.elem "hsp_hs" bluetoothPolicy."bluez5.roles")
) "desktop Bluetooth policy must not advertise the host as an HSP headset";
assert lib.assertMsg (
  !(builtins.elem "hfp_hf" bluetoothPolicy."bluez5.roles")
) "desktop Bluetooth policy must not advertise the host as an HFP hands-free device";
assert lib.assertMsg (
  bluetoothPolicy."bluez5.hfphsp-backend" == "native"
) "desktop Bluetooth policy must use PipeWire's native HFP/HSP backend";
assert lib.assertMsg (loopbackNodeDisabled "~alsa_output.platform-snd_aloop.*")
  "desktop audio policy must exclude ALSA Loopback sinks";
assert lib.assertMsg (loopbackNodeDisabled "~alsa_input.platform-snd_aloop.*")
  "desktop audio policy must exclude ALSA Loopback sources";
assert lib.assertMsg (
  !(builtins.elem pkgs.pulseaudioFull desktopSystem.config.environment.systemPackages)
) "desktop audio must not expose PulseAudio's XDG autostart beside PipeWire";
assert lib.assertMsg desktopSystem.config.services.pipewire.enable
  "desktop audio must remain owned by PipeWire";
assert lib.assertMsg desktopSystem.config.services.pipewire.pulse.enable
  "desktop audio must retain PipeWire's PulseAudio compatibility server";

pkgs.runCommand "desktop-audio-policy-check" { } ''
  touch "$out"
''
