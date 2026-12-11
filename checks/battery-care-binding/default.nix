# vision:criomos:0, Battery care, at boot and across stop and start: a marker
# present at boot drains, events drive the phases, stop restores firmware
# charging and stops the path, no step runs while stopped, and start consumes
# the pending marker. Written by Code LojixAstra.
{ pkgs, ... }:
pkgs.testers.nixosTest {
  name = "battery-care-stopped-binding";
  nodes.machine = {
    imports = [ ../../modules/nixos/battery-care.nix ];
    _module.args.horizon.node = {
      behavesAs.batteryCare = true;
      batteryCare = { resume = 70; limit = 85; fullEvery = 45; };
    };
    criomos.batteryCare = {
      powerSupplyDirectory = "/run/test-supplies";
      powerChangeMarker = "/run/test-power-event";
    };
    systemd.tmpfiles.rules = [ "f /run/test-power-event 0600 root root -" ];
    system.stateVersion = "26.05";
  };
  testScript = ''
    start_all()
    machine.wait_for_unit("battery-care.service")
    machine.wait_for_unit("battery-care-step.path")
    machine.wait_until_succeeds("test ! -e /run/test-power-event")
    machine.succeed("""
      mkdir -p /run/test-supplies/{AC,BAT0}
      cd /run/test-supplies/AC
      echo Mains > type
      echo 1 > online
      cd ../BAT0
      echo Battery > type
      echo Charging > status
      echo 75 > capacity
      echo 40 > charge_control_start_threshold
      echo 90 > charge_control_end_threshold
      echo '[auto] force-discharge' > charge_behaviour
      touch /run/test-power-event
    """)
    machine.wait_until_succeeds("grep -Fx Calibrating /var/lib/battery-care/phase")
    machine.succeed("cd /run/test-supplies/BAT0; echo 100 > capacity; echo Full > status; touch /run/test-power-event")
    machine.wait_until_succeeds("grep -Fx Returning /var/lib/battery-care/phase")
    machine.succeed("grep -Fx force-discharge /run/test-supplies/BAT0/charge_behaviour")
    machine.succeed("systemctl stop battery-care.service")
    machine.fail("systemctl is-active battery-care-step.path")
    machine.succeed("grep -Fx auto /run/test-supplies/BAT0/charge_behaviour; touch /run/test-power-event")
    for unit in ["battery-care-step.service", "battery-care-resume.service"]:
        machine.fail(f"systemctl start {unit}")
    machine.succeed("test -f /run/test-power-event; grep -Fx auto /run/test-supplies/BAT0/charge_behaviour")
    machine.succeed("systemctl start battery-care.service")
    machine.wait_for_unit("battery-care-step.path")
    machine.wait_until_succeeds("test ! -e /run/test-power-event && grep -Fx Holding /var/lib/battery-care/phase")
    machine.succeed("grep -Fx auto /run/test-supplies/BAT0/charge_behaviour; test $(cat /run/test-supplies/BAT0/charge_control_end_threshold) = 85")
  '';
}
