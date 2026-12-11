# vision:criomos:0, Battery care, in two parts.
#
# Module evaluation: a node whose projection says it behaves as batteryCare
# gets the units, carrying its values; a node without gets none.
#
# Scenarios: the program, run against a fake power_supply tree. In the fake
# tree a written charge_behaviour reads back as the bare word, where the real
# file marks the current choice in brackets; the program reads both.
{ inputs, pkgs, ... }:
let
  inherit (inputs.nixpkgs) lib;

  batteryCare = pkgs.callPackage ../../packages/battery-care { inherit pkgs; };

  configurationFor =
    node:
    (lib.nixosSystem {
      inherit pkgs;
      specialArgs.horizon = { inherit node; };
      modules = [
        inputs.nixpkgs.nixosModules.readOnlyPkgs
        ../../modules/nixos/battery-care.nix
        { system.stateVersion = "26.05"; }
      ];
    }).config;

  care = {
    resume = 70;
    limit = 85;
    fullEvery = 45;
  };

  cared = configurationFor {
    behavesAs.batteryCare = true;
    batteryCare = care;
  };

  installed = builtins.head (builtins.filter (pkg: lib.getName pkg == "battery-care") cared.environment.systemPackages);
  sourcePath = cared.systemd.paths.battery-care-step;
  sourceChange = sourcePath.pathConfig;

  uncared = configurationFor { behavesAs.batteryCare = false; };
  undeclared = configurationFor { };

  boot = cared.systemd.services.battery-care;
  resume = cared.systemd.services.battery-care-resume;
  step = cared.systemd.services.battery-care-step;

  sleepTargets = [
    "suspend.target"
    "hibernate.target"
    "hybrid-sleep.target"
    "suspend-then-hibernate.target"
  ];
in
assert lib.assertMsg (
  boot.serviceConfig.Type == "oneshot"
  && boot.serviceConfig.RemainAfterExit
  && boot.serviceConfig.ExecStart == "${installed}/bin/battery-care start"
  && boot.serviceConfig.ExecStop == "${installed}/bin/battery-care stop"
  && boot.serviceConfig.StateDirectory == "battery-care"
  && boot.wantedBy == [ "multi-user.target" ]
) "boot starts the service, which returns the battery to firmware charging when it stops";
assert lib.assertMsg (
  resume.wantedBy == sleepTargets
  && resume.after == sleepTargets ++ [ "battery-care.service" ]
  && resume.serviceConfig.ExecStart == "${installed}/bin/battery-care step"
) "every resume from any sleep runs a step, after the sleep target";
assert lib.assertMsg (
  step.serviceConfig.Type == "oneshot"
  && step.serviceConfig.ExecStart == "${installed}/bin/battery-care step"
  && step.environment == boot.environment
) "the charger event is a oneshot step carrying the same values";
assert lib.assertMsg (
  sourceChange.Unit == "battery-care-step.service"
  && builtins.elem ''SUBSYSTEM=="power_supply", ACTION=="add|change", RUN+="${pkgs.coreutils}/bin/touch ${sourceChange.PathExists}"'' (lib.splitString "\n" cared.services.udev.extraRules)
  && step.serviceConfig.ExecStartPre == "${pkgs.coreutils}/bin/rm -f ${sourceChange.PathExists}"
) "a power event, even on an already-active device, is consumed by the step unit";
assert lib.assertMsg (
  sourcePath.wantedBy == [ "battery-care.service" ]
  && sourcePath.partOf == [ "battery-care.service" ]
  && !(sourcePath ? after && builtins.elem "battery-care.service" sourcePath.after)
  && resume.requisite == [ "battery-care.service" ]
  && step.requisite == [ "battery-care.service" ]
  && step.after == [ "battery-care.service" ]
) "no step runs while care is stopped: the path unit lives and dies with care, without an ordering cycle, and both steps require it active";
assert lib.assertMsg (
  !(uncared.systemd.services ? battery-care)
  && !(uncared.systemd.services ? battery-care-resume)
  && !(uncared.systemd.services ? battery-care-step)
  && !(lib.hasInfix "battery-care" uncared.services.udev.extraRules)
) "a node that does not behave as batteryCare gets no unit and no rule";
assert lib.assertMsg (
  !(undeclared.systemd.services ? battery-care) && !(undeclared.systemd.services ? battery-care-step)
) "a node whose projection has no batteryCare field gets no unit";

pkgs.runCommand "battery-care-scenarios"
  {
    nativeBuildInputs = [
      batteryCare
      pkgs.coreutils
    ];
  }
  ''
    # Invoke the package installed on the host without the service environment.
    env -i ${installed}/bin/battery-care status > configured-status
    grep -Fx 'resume: 70' configured-status
    grep -Fx 'limit: 85' configured-status
    grep -Fx 'full-every-days: 45' configured-status
    root=$PWD/fake
    supplies=$root/power_supply
    state=$root/state
    bat=$supplies/BAT0
    ac=$supplies/AC

    export BATTERY_CARE_RESUME=75
    export BATTERY_CARE_LIMIT=80
    export BATTERY_CARE_FULL_EVERY_DAYS=30
    export BATTERY_CARE_POWER_SUPPLY=$supplies
    export BATTERY_CARE_STATE=$state

    failures=0
    expect() {
      local what=$1 got=$2 wanted=$3
      if [ "$got" = "$wanted" ]; then
        echo "ok   $what: $got"
      else
        echo "FAIL $what: got '$got', wanted '$wanted'"
        failures=$((failures + 1))
      fi
    }
    value() { cat "$1" 2>/dev/null || echo absent; }

    # fake STATUS CAPACITY ONLINE BEHAVIOUR: BAT0 and AC as the kernel shows them.
    fake() {
      mkdir -p "$bat" "$ac"
      echo Battery > "$bat/type"
      echo "$1" > "$bat/status"
      echo "$2" > "$bat/capacity"
      echo Mains > "$ac/type"
      echo "$3" > "$ac/online"
      echo "$4" > "$bat/charge_behaviour"
    }
    reset() {
      rm -rf "$root"
      mkdir -p "$supplies"
      fake Discharging 50 0 "[auto] inhibit-charge force-discharge"
      echo 40 > "$bat/charge_control_start_threshold"
      echo 100 > "$bat/charge_control_end_threshold"
    }
    thresholds() { echo "$(value "$bat/charge_control_start_threshold")-$(value "$bat/charge_control_end_threshold")"; }
    now=$(date +%s)

    echo "== start writes the levels and auto"
    reset
    battery-care start
    expect thresholds "$(thresholds)" 75-80
    expect behaviour "$(value "$bat/charge_behaviour")" auto
    expect phase "$(value "$state/phase")" Holding

    echo "== a charge begins with no last full charge: Calibrating, end 100"
    reset
    fake Charging 50 1 "[auto] inhibit-charge force-discharge"
    battery-care step
    expect phase "$(value "$state/phase")" Calibrating
    expect thresholds "$(thresholds)" 75-100

    echo "== 100 percent while still Charging is not a Full report"
    fake Charging 100 1 "[auto] inhibit-charge force-discharge"
    battery-care step
    expect phase "$(value "$state/phase")" Calibrating
    expect behaviour "$(value "$bat/charge_behaviour")" "[auto] inhibit-charge force-discharge"
    expect last-full "$(value "$state/last-full")" absent

    echo "== Full with force-discharge offered: Returning, force-discharge, last full recorded"
    fake Full 100 1 "[auto] inhibit-charge force-discharge"
    battery-care step
    expect phase "$(value "$state/phase")" Returning
    expect behaviour "$(value "$bat/charge_behaviour")" force-discharge
    expect thresholds "$(thresholds)" 75-80
    recorded=$(value "$state/last-full")
    if [ "$recorded" -ge "$now" ] 2>/dev/null; then echo "ok   last-full recorded: $recorded"; else echo "FAIL last-full: $recorded"; failures=$((failures + 1)); fi

    echo "== a step while Returning above Limit goes on discharging"
    fake Discharging 90 1 force-discharge
    battery-care step
    expect phase "$(value "$state/phase")" Returning
    expect behaviour "$(value "$bat/charge_behaviour")" force-discharge

    echo "== capacity at Limit: Holding and auto"
    fake Discharging 80 1 force-discharge
    battery-care step
    expect phase "$(value "$state/phase")" Holding
    expect behaviour "$(value "$bat/charge_behaviour")" auto
    expect thresholds "$(thresholds)" 75-80

    echo "== a refused return to firmware is not Holding; retry on the next event"
    echo Returning > "$state/phase"
    fake Discharging 80 1 "auto [force-discharge]"
    chmod a-w "$bat/charge_behaviour"
    battery-care step
    expect phase "$(value "$state/phase")" Returning
    expect behaviour "$(value "$bat/charge_behaviour")" "auto [force-discharge]"
    if battery-care stop || battery-care start; then
      echo "FAIL service reported firmware charging while force-discharge remained selected"
      failures=$((failures + 1))
    fi
    chmod u+w "$bat/charge_behaviour"
    battery-care step
    expect phase "$(value "$state/phase")" Holding
    expect behaviour "$(value "$bat/charge_behaviour")" auto

    echo "== Full without force-discharge: Holding"
    reset
    mkdir -p "$state"
    echo Calibrating > "$state/phase"
    fake Full 100 1 "[auto] inhibit-charge"
    battery-care step
    expect phase "$(value "$state/phase")" Holding
    expect behaviour "$(value "$bat/charge_behaviour")" "[auto] inhibit-charge"
    expect thresholds "$(thresholds)" 75-80

    echo "== a driver that advertises but refuses force-discharge: Holding"
    reset
    mkdir -p "$state"
    echo Calibrating > "$state/phase"
    fake Full 100 1 "[auto] inhibit-charge force-discharge"
    chmod a-w "$bat/charge_behaviour"
    battery-care step
    chmod u+w "$bat/charge_behaviour"
    expect phase "$(value "$state/phase")" Holding
    expect behaviour "$(value "$bat/charge_behaviour")" "[auto] inhibit-charge force-discharge"
    expect thresholds "$(thresholds)" 75-80

    echo "== a charge begins with a recent last full charge: Holding"
    reset
    mkdir -p "$state"
    echo $((now - 86400)) > "$state/last-full"
    fake Charging 50 1 "[auto] inhibit-charge force-discharge"
    battery-care step
    expect phase "$(value "$state/phase")" Holding
    expect thresholds "$(thresholds)" 75-80

    echo "== a charge begins with an old last full charge: Calibrating"
    echo $((now - 31 * 86400)) > "$state/last-full"
    battery-care step
    expect phase "$(value "$state/phase")" Calibrating
    expect thresholds "$(thresholds)" 75-100

    echo "== the charger goes away in Calibrating: Holding"
    fake Discharging 60 0 "[auto] inhibit-charge force-discharge"
    battery-care step
    expect phase "$(value "$state/phase")" Holding
    expect thresholds "$(thresholds)" 75-80

    echo "== stop writes auto and nothing else"
    fake Discharging 60 0 force-discharge
    echo Returning > "$state/phase"
    battery-care stop
    expect behaviour "$(value "$bat/charge_behaviour")" auto
    expect phase "$(value "$state/phase")" Returning

    echo "== start after a stored Returning: Holding and auto"
    fake Discharging 60 0 force-discharge
    battery-care start
    expect phase "$(value "$state/phase")" Holding
    expect behaviour "$(value "$bat/charge_behaviour")" auto
    expect thresholds "$(thresholds)" 75-80

    echo "== a battery without threshold files is left alone"
    mkdir -p "$supplies/BAT1"
    echo Battery > "$supplies/BAT1/type"
    echo Charging > "$supplies/BAT1/status"
    echo 10 > "$supplies/BAT1/capacity"
    battery-care step
    expect untouched "$(ls "$supplies/BAT1" | tr '\n' ' ')" "capacity status type "

    echo "== status"
    battery-care status | tee status.out
    grep -q '^phase: Holding$' status.out || { echo "FAIL status phase"; failures=$((failures + 1)); }
    grep -q 'BAT0: start 75 end 80' status.out || { echo "FAIL status levels"; failures=$((failures + 1)); }
    grep -q '^last-full: ' status.out || { echo "FAIL status last-full"; failures=$((failures + 1)); }

    if [ "$failures" != 0 ]; then
      echo "$failures scenario assertion(s) failed"
      exit 1
    fi
    touch "$out"
  ''
