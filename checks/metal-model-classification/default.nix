# What `modules/nixos/metal/default.nix` decides from the Horizon projection
# alone, now that horizon-rs no longer decides it for us.
#
# Three behaviours are at stake, and each was silently lost or silently wrong
# before: a ThinkPad's thermal handling (which an `or false` default
# would have switched off estate-wide), the lid-switch policy horizon-rs
# retired along with the hardware flags, and the refusal to guess when the
# projection names a machine this system does not classify.
{ inputs, pkgs, ... }:

let
  inherit (inputs.nixpkgs) lib;

  horizonNode = import ../../fixtures/horizon-node.nix { inherit lib; };

  configurationFor =
    overrides:
    (lib.nixosSystem {
      inherit pkgs;
      specialArgs = {
        inherit inputs;
        deployment = {
          includeHome = true;
          includeAllFirmware = true;
        };
        horizon.node = horizonNode.node overrides;
      };
      modules = [
        inputs.nixpkgs.nixosModules.readOnlyPkgs
        ../../modules/nixos/metal/default.nix
        ../../modules/nixos/model-audio-output.nix
        ../../modules/nixos/battery-care.nix
        { system.stateVersion = "26.05"; }
      ];
    }).config;

  thinkpad = configurationFor {
    behavesAs.edge = true;
    machine.hardware = {
      model = "ThinkPadT14Gen5Intel";
      chipGeneration = 12;
    };
  };

  generic = configurationFor {
    behavesAs.edge = true;
    machine.hardware.model = "all-x86-64";
  };

  # Battery care follows the node's capability, not its model.
  careOnGeneric = configurationFor {
    behavesAs = {
      edge = true;
      batteryCare = true;
    };
    batteryCare = {
      resume = 75;
      limit = 80;
      fullEvery = 30;
    };
    machine.hardware.model = "all-x86-64";
  };

  careOnThinkpad = configurationFor {
    behavesAs = {
      edge = true;
      batteryCare = false;
    };
    machine.hardware = {
      model = "ThinkPadT14Gen5Intel";
      chipGeneration = 12;
    };
  };

  center = configurationFor {
    behavesAs.center = true;
    machine.hardware.model = "GMKtec EVO-X2";
  };

  lowPowerEdge = configurationFor {
    behavesAs = {
      center = false;
      edge = true;
      lowPower = true;
    };
    machine.hardware.model = "rpi3B";
  };

  # `builtins.tryEval` forces the value and reports whether forcing threw. A
  # `throw` from the model table is what must reach it — not a `false`.
  unclassified = builtins.tryEval (
    lib.deepSeq (configurationFor { machine.hardware.model = "AcmeLaptop9000"; }).services.thinkfan
      "forced"
  );

  modelless = builtins.tryEval (
    lib.deepSeq (configurationFor { machine.hardware.model = null; }).services.thinkfan "forced"
  );
in
assert lib.assertMsg thinkpad.services.thinkfan.enable
  "a ThinkPad projection must keep user-space fan control enabled";
assert lib.assertMsg (
  !(thinkpad.systemd.services ? battery-charge-default) && !(thinkpad.systemd.services ? battery-care)
) "a ThinkPad projection without the BatteryCare capability must run no battery service";
assert lib.assertMsg (
  careOnGeneric.systemd.services ? battery-care
) "a node that behaves as batteryCare must run the battery care service, whatever its model";
assert lib.assertMsg (
  !(careOnThinkpad.systemd.services ? battery-care)
) "a ThinkPad without the BatteryCare capability must not run battery care";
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
  !unclassified.success
) "a machine model this system does not classify must refuse to evaluate, not default to false";
assert lib.assertMsg (
  !modelless.success
) "a bare-metal projection with no model must refuse to evaluate, not default to false";

pkgs.runCommand "metal-model-classification" { } ''
  touch "$out"
''
