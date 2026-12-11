# Fix gates read the facts from actual Horizon projections. The raw model is not an input to Nix.
{ inputs, pkgs, ... }:

let
  inherit (inputs.nixpkgs) lib;

  hardware = (import ../../fixtures/horizon-node.nix { inherit lib; }).hardware;

  configurationFor =
    node: overrides:
    (lib.nixosSystem {
      inherit pkgs;
      specialArgs = {
        inherit inputs;
        deployment = {
          includeHome = true;
          includeAllFirmware = true;
        };
        horizon.node = lib.recursiveUpdate node overrides;
      };
      modules = [
        inputs.nixpkgs.nixosModules.readOnlyPkgs
        ../../modules/nixos/metal/default.nix
        ../../modules/nixos/model-audio-output.nix
        ../../modules/nixos/battery-care.nix
        { system.stateVersion = "26.05"; }
      ];
    }).config;

  thinkpad = configurationFor hardware.thinkpadGen5 {
    behavesAs.edge = true;
    behavesAs.batteryCare = false;
  };
  generic = configurationFor hardware.generic {
    behavesAs.edge = true;
    behavesAs.batteryCare = false;
  };

  # Battery care follows the node's capability, not its model.
  careOnGeneric = configurationFor hardware.generic {
    behavesAs = {
      edge = true;
      batteryCare = true;
    };
    batteryCare = {
      resume = 75;
      limit = 80;
      fullEvery = 30;
    };
  };

  center = configurationFor hardware.evoX2 {
    behavesAs = {
      center = true;
      edge = false;
    };
  };
  lowPowerEdge = configurationFor hardware.pi3b {
    behavesAs = {
      center = false;
      edge = true;
      lowPower = true;
    };
  };

  # A fix supplied on its own must take effect even when Nix cannot inspect
  # the model or generation. The unrelated fan and microcode stay unchanged.
  singleFix = configurationFor hardware.generic {
    machine.hardware.model = throw "Nix inspected the hardware model";
    machine.hardware.chipGeneration = throw "Nix inspected the chip generation";
    needsIntelThrottlingFix = true;
  };
in
assert lib.assertMsg thinkpad.services.thinkfan.enable
  "a ThinkPad projection must keep user-space fan control enabled";
assert lib.assertMsg (
  !(thinkpad.systemd.services ? battery-charge-default) && !(thinkpad.systemd.services ? battery-care)
) "a ThinkPad projection without the BatteryCare capability must run no battery service";
assert lib.assertMsg (
  careOnGeneric.systemd.services ? battery-care
) "a node that behaves as batteryCare must run the battery care service, whatever its model";
assert lib.assertMsg thinkpad.hardware.cpu.intel.updateMicrocode
  "an Intel ThinkPad projection must keep Intel microcode updates";
assert lib.assertMsg (
  !(builtins.any (package: lib.getName package == "battery-ctl") thinkpad.environment.systemPackages)
) "no projection ships battery-ctl, the hard-coded ThinkPad window battery care replaced";
assert lib.assertMsg (
  !(thinkpad.users.groups ? power)
) "the power group existed only for battery-ctl";

assert lib.assertMsg (
  !generic.services.thinkfan.enable
) "a generic x86-64 projection must not enable ThinkPad fan control";
assert lib.assertMsg (
  !(generic.systemd.services ? battery-charge-default) && !(generic.systemd.services ? battery-care)
) "a generic x86-64 projection must not define battery thresholds";
assert lib.assertMsg (
  !generic.hardware.cpu.intel.updateMicrocode
) "a generic x86-64 projection must not claim an Intel chip";

assert lib.assertMsg (
  center.services.logind.settings.Login.HandleLidSwitch == "ignore"
) "a center node must ignore its lid on battery";
assert lib.assertMsg (
  center.services.logind.settings.Login.HandleLidSwitchExternalPower == "ignore"
) "a center node must ignore its lid on external power";
assert lib.assertMsg (
  center.services.logind.settings.Login.HandleLidSwitchDocked == "ignore"
) "a non-edge node must ignore its lid when docked";

assert lib.assertMsg (
  lowPowerEdge.services.logind.settings.Login.HandleLidSwitch == "suspend"
) "a non-center node must suspend on lid close on battery";
assert lib.assertMsg (
  lowPowerEdge.services.logind.settings.Login.HandleLidSwitchExternalPower == "suspend"
) "a low-power node must suspend on lid close even on external power";
assert lib.assertMsg (
  lowPowerEdge.services.logind.settings.Login.HandleLidSwitchDocked == "lock"
) "an edge node must lock rather than suspend when docked";
assert lib.assertMsg (builtins.elem "cma=32M" lowPowerEdge.boot.kernelParams)
  "an rpi3B projection must keep its Raspberry Pi kernel parameters";
assert lib.assertMsg (
  !(builtins.elem "cma=32M" generic.boot.kernelParams)
) "a non-rpi3B projection must not carry Raspberry Pi kernel parameters";

assert lib.assertMsg center.criomos.modelAudioOutput
  "the GMKtec EVO-X2 carries sound on its HDMI output until its MediaCenter capability does";
assert lib.assertMsg (
  !generic.criomos.modelAudioOutput && !thinkpad.criomos.modelAudioOutput
) "no other model's row turns the sound server on";

assert lib.assertMsg (
  singleFix.services.throttled.enable
  && !singleFix.services.thinkfan.enable
  && !singleFix.hardware.cpu.intel.updateMicrocode
  && singleFix.hardware.graphics.extraPackages == [ ]
) "Nix must apply just the declared Intel throttling fix, without inspecting the model";
pkgs.runCommand "metal-model-classification" { } ''
  touch "$out"
''
