{
  inputs,
  pkgs,
  ...
}:

let
  inherit (inputs.nixpkgs) lib;

  systemFor =
    edge: modelAudioOutput:
    lib.nixosSystem {
      inherit pkgs;
      specialArgs = {
        horizon = {
          exNodes = { };
          node = {
            sizeAtLeast = {
              min = true;
              medium = false;
              large = false;
              max = false;
            };
            keyboard = "Qwerty";
            behavesAs = {
              inherit edge;
              iso = false;
            };
            enableNetworkManager = false;
          };
        };
      };
      modules = [
        inputs.nixpkgs.nixosModules.readOnlyPkgs
        ../../modules/nixos/normalize.nix
        { criomos.modelAudioOutput = modelAudioOutput; }
      ];
    };

  desktopSystem = systemFor true false;
  # A machine model with an audio output, not an edge node (svdg).
  modelAudioSystem = systemFor false true;
  silentSystem = systemFor false false;

  policy = desktopSystem.config.services.pipewire.wireplumber.extraConfig."10-criomos-desktop-audio";
  bluetoothPolicy = policy."monitor.bluez.properties";
  loopbackRules = policy."monitor.alsa.rules";
  loopbackMatches = builtins.concatMap (rule: rule.matches or [ ]) loopbackRules;
  loopbackMatchNames = map (match: match."node.name" or "") loopbackMatches;
  loopbackActions = builtins.concatMap (rule: [ (rule.actions.update-props or { }) ]) loopbackRules;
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
assert lib.assertMsg (builtins.elem "~alsa_output.platform-snd_aloop.*" loopbackMatchNames)
  "desktop audio policy must match ALSA loopback output nodes";
assert lib.assertMsg (builtins.elem "~alsa_input.platform-snd_aloop.*" loopbackMatchNames)
  "desktop audio policy must match ALSA loopback input nodes";
assert lib.assertMsg (lib.any (
  action: (action."priority.driver" or null) == 1 && (action."priority.session" or null) == 1
) loopbackActions) "desktop audio policy must demote ALSA loopback nodes in PipeWire";
assert lib.assertMsg (lib.all (
  action: !(action."node.disabled" or false)
) loopbackActions) "desktop audio policy must leave ALSA loopback nodes selectable";
assert lib.assertMsg (
  !(builtins.elem pkgs.pulseaudioFull desktopSystem.config.environment.systemPackages)
) "desktop audio must not expose PulseAudio's XDG autostart beside PipeWire";
assert lib.assertMsg desktopSystem.config.services.pipewire.enable
  "desktop audio must remain owned by PipeWire";
assert lib.assertMsg desktopSystem.config.services.pipewire.pulse.enable
  "desktop audio must retain PipeWire's PulseAudio compatibility server";
assert lib.assertMsg (
  modelAudioSystem.config.services.pipewire.enable && modelAudioSystem.config.services.pipewire.pulse.enable
) "a machine model's audio output must turn on PipeWire and its PulseAudio server";
assert lib.assertMsg (
  !silentSystem.config.services.pipewire.enable
) "a node that is neither edge nor a model with an audio output runs no sound server";

pkgs.runCommand "desktop-audio-policy-check" { } ''
  touch "$out"
''
