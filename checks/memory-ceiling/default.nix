# vision:criomos-memory-ceiling:0 in a NixOS VM: nothing a thread runs can
# take the machine down.
#
# The machine is the memory-ceiling module alone, on 1 GiB of memory with
# compressed swap at half of it, under the default cut (UserShare 62,
# SystemShare 15). A runaway grows in a user service and, apart, in a system
# service, each the child of a long-lived main process, beside a sibling that
# stands in for Herdr and its other threads. Each runaway must be killed by
# the kernel inside its own slice; its service, its main process and the
# siblings go on; and the machine answers throughout.
{ inputs, pkgs, ... }:
let
  inherit (inputs.nixpkgs) lib;

  ramGib = 1;
  compressedSwapPercent = 50;

  # Grows until killed, touching every page it takes.
  runaway = pkgs.writeShellScript "runaway" ''
    exec ${pkgs.python3}/bin/python3 -c '
    held = []
    while True:
        held.append(b"\x01" * (8 << 20))
    '
  '';

  # A main process that outlives its child: the shape of Herdr and a thread's
  # command. The main process stays small, so the runaway is the largest.
  holder = pkgs.writeShellScript "holder" ''
    ${runaway} &
    exec ${pkgs.coreutils}/bin/sleep infinity
  '';

  idle = "${pkgs.coreutils}/bin/sleep infinity";
in
pkgs.testers.runNixOSTest {
  name = "memory-ceiling";

  node.specialArgs.horizon.node.machine.hardware = { inherit ramGib; };

  nodes.machine =
    { ... }:
    {
      imports = [ ../../modules/nixos/memory-ceiling.nix ];

      virtualisation.memorySize = ramGib * 1024;
      zramSwap = {
        enable = true;
        memoryPercent = compressedSwapPercent;
      };

      users.users.alice = {
        isNormalUser = true;
        linger = true;
      };

      systemd.user.services = {
        user-runaway.serviceConfig.ExecStart = holder;
        user-sibling.serviceConfig.ExecStart = idle;
      };
      systemd.services = {
        system-runaway.serviceConfig.ExecStart = holder;
        system-sibling.serviceConfig.ExecStart = idle;
      };
    };

  testScript = ''
    import re

    mebibyte = 1024 * 1024
    swap_bytes = ${toString ramGib} * 1024 * mebibyte * ${toString compressedSwapPercent} // 100

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("user@1000.service")
    machine.wait_for_file("/run/user/1000/bus")
    user = "runuser -u alice -- env XDG_RUNTIME_DIR=/run/user/1000 systemctl --user "

    def show(prefix, unit, prop):
        return machine.succeed(f"{prefix}show {unit} -p {prop} --value").strip()

    def main_pid(prefix, unit):
        return show(prefix, unit, "MainPID")

    with subtest("the slices carry the ceiling, memory as a share and swap in bytes"):
        physical = int(machine.succeed("awk '/MemTotal/ {print $2 * 1024}' /proc/meminfo"))
        for slice_, share in (("user.slice", 62), ("system.slice", 15)):
            memory_max = int(show("systemctl ", slice_, "MemoryMax"))
            assert abs(memory_max - physical * share // 100) <= 4096, (slice_, memory_max, physical)
            swap_max = int(show("systemctl ", slice_, "MemorySwapMax"))
            assert abs(swap_max - swap_bytes * share // 100) <= 4096, (slice_, swap_max, swap_bytes)

    with subtest("a slice's OOM never panics the machine"):
        # The test instrumentation defaults vm.panic_on_oom to 2; the module's
        # own value must hold.
        assert machine.succeed("cat /proc/sys/vm/panic_on_oom").strip() == "0"

    with subtest("both managers default to continuing after an OOM kill"):
        assert show("systemctl ", "", "DefaultOOMPolicy") == "continue"
        assert show(user, "", "DefaultOOMPolicy") == "continue"

    for prefix, name in ((user, "user"), ("systemctl ", "system")):
        with subtest(f"a runaway in the {name} slice is killed there, and everything else goes on"):
            machine.succeed(f"{prefix}start {name}-sibling.service {name}-runaway.service")
            holder_pid = main_pid(prefix, f"{name}-runaway.service")
            sibling_pid = main_pid(prefix, f"{name}-sibling.service")
            machine.wait_until_succeeds(
                f"journalctl -k --grep 'oom_memcg=/{name}.slice' --no-pager", timeout=300
            )
            kills = machine.succeed("journalctl -k --grep 'Killed process' --no-pager")
            assert "python3" in kills, kills
            assert show(prefix, f"{name}-runaway.service", "ActiveState") == "active"
            assert main_pid(prefix, f"{name}-runaway.service") == holder_pid
            assert main_pid(prefix, f"{name}-sibling.service") == sibling_pid
            assert re.search(r"python3", machine.succeed(f"{prefix}status {name}-runaway.service --no-pager || true")) is None
            machine.succeed("true")
            machine.succeed(f"{prefix}stop {name}-runaway.service {name}-sibling.service")
  '';
}
