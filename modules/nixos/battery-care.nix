# vision:criomos:0, Battery care: a capability of a laptop node, declared in the
# cluster data with its values (`horizon.node.batteryCare`: Resume, Limit,
# FullEvery), enabled by `horizon.node.behavesAs.batteryCare`.
#
# One program, `battery-care`, answers one event per unit:
#   boot                      battery-care.service            start, and stop at shutdown
#   resume from any sleep     battery-care-resume.service     step
#   charger or battery change battery-care-step.service       step, started by battery-care-step.path
#                                                              when a udev rule touches its marker
#
# No step runs while care is stopped: the path unit is wanted by and part of
# battery-care.service, and both step units require it active and follow it,
# so a stored Returning cannot discharge again after `stop`.
{
  config,
  lib,
  pkgs,
  horizon,
  ...
}:
let
  inherit (lib) mkIf mkOption types;

  cfg = config.criomos.batteryCare;

  enabled = horizon.node.behavesAs.batteryCare or false;
  care = horizon.node.batteryCare or null;

  battery-care = pkgs.callPackage ../../packages/battery-care {
    inherit pkgs;
    runtimeEnv = environment;
  };
  # The udev worker only marks that input changed. A second event during a
  # step leaves the marker for another read, rather than losing it to an
  # already-running oneshot service.
  pending = cfg.powerChangeMarker;
  careUnit = "battery-care.service";

  stateName = lib.removePrefix "/var/lib/" cfg.stateDirectory;
  stepUnit = "battery-care-step.service";

  environment = {
    BATTERY_CARE_RESUME = toString care.resume;
    BATTERY_CARE_LIMIT = toString care.limit;
    BATTERY_CARE_FULL_EVERY_DAYS = toString care.fullEvery;
    BATTERY_CARE_POWER_SUPPLY = cfg.powerSupplyDirectory;
    BATTERY_CARE_STATE = cfg.stateDirectory;
  };

  sleepTargets = [
    "suspend.target"
    "hibernate.target"
    "hybrid-sleep.target"
    "suspend-then-hibernate.target"
  ];

  step = {
    requisite = [ careUnit ];
    after = [ careUnit ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = stateName;
      ExecStart = "${battery-care}/bin/battery-care step";
    };
  };
in
{
  options.criomos.batteryCare = {
    powerSupplyDirectory = mkOption {
      type = types.str;
      default = "/sys/class/power_supply";
      description = "The power_supply directory battery-care reads and writes.";
    };
    powerChangeMarker = mkOption {
      type = types.strMatching "/run/.+";
      default = "/run/battery-care-power-changed";
      description = "The file a power_supply udev event touches; its existence starts a step.";
    };
    stateDirectory = mkOption {
      type = types.strMatching "/var/lib/.+";
      default = "/var/lib/battery-care";
      description = "The state directory, under /var/lib: the phase and the last full charge.";
    };
  };

  config = mkIf enabled {
    assertions = [
      {
        assertion = care != null;
        message = "behavesAs.batteryCare is set but horizon.node.batteryCare carries no values.";
      }
    ];

    environment.systemPackages = [ battery-care ];

    systemd.services = {
      battery-care = {
        description = "Battery care: the levels written, and the battery returned to firmware charging at stop";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          StateDirectory = stateName;
          ExecStart = "${battery-care}/bin/battery-care start";
          ExecStop = "${battery-care}/bin/battery-care stop";
        };
      };

      battery-care-resume = step // {
        description = "Battery care after every sleep";
        after = sleepTargets ++ [ careUnit ];
        wantedBy = sleepTargets;
      };

      battery-care-step = step // {
        description = "Battery care at a charger or battery change";
        serviceConfig = step.serviceConfig // {
          ExecStartPre = "${pkgs.coreutils}/bin/rm -f ${pending}";
        };
      };
    };

    systemd.paths.battery-care-step = {
      # No After= on care: a path unit is ordered before paths.target, which
      # care follows through basic.target, so that edge is a cycle. The steps'
      # Requisite and After hold the work until care is active.
      wantedBy = [ careUnit ];
      partOf = [ careUnit ];
      pathConfig = { PathExists = pending; Unit = stepUnit; };
    };

    services.udev.extraRules = ''
      # Every connection of the charger and every change of the battery.
      SUBSYSTEM=="power_supply", ACTION=="add|change", RUN+="${pkgs.coreutils}/bin/touch ${pending}"
    '';
  };
}
