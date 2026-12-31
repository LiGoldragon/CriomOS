{ pkgs, ... }:
let
  idle = "${pkgs.coreutils}/bin/sleep infinity";
  workload = pkgs.writeShellScript "ssh-memory-witness" ''
    set -eu
    "${pkgs.coreutils}/bin/sleep" infinity &
    sibling=$!
    trap 'kill "$sibling"' EXIT
    printf 'scope=%s\nsibling=%s\n' "$(cat /proc/self/cgroup)" "$sibling"
    result=0
    "${pkgs.python3}/bin/python3" -c '
    held = []
    while True:
        held.append(bytearray(b"\x01") * (8 << 20))
    ' || result=$?
    test "$result" = 137
    kill -0 "$sibling"
    printf 'greedy-exit=%s sibling-same-and-alive=%s\n' "$result" "$sibling"
  '';
  roles = [
    "fixture-kodi"
    "fixture-kiosk-pipewire"
    "fixture-router"
    "fixture-guest"
    "fixture-large-model"
  ];
in
pkgs.testers.runNixOSTest {
  name = "login-memory-budget";
  node.specialArgs.horizon.node = {
    isRemoteNixBuilder = true;
    behavesAs.largeAi = true;
  };
  nodes.machine =
    { lib, ... }:
    {
      imports = [ ../../modules/nixos/login-memory-budget ];
      virtualisation.memorySize = 1024;
      services.openssh = {
        enable = true;
        authorizedKeysFiles = [ "/run/test-authorized-keys/%u" ];
        settings = {
          PasswordAuthentication = false;
          KbdInteractiveAuthentication = false;
        };
      };
      users.users.worker = {
        isNormalUser = true;
        linger = true;
      };
      users.groups.kiosk = { };
      users.users.kiosk = {
        isSystemUser = true;
        group = "kiosk";
      };
      systemd.services = lib.genAttrs roles (name: {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = idle;
        }
        // lib.optionalAttrs (name == "fixture-kodi") {
          User = "kiosk";
          PAMName = "login";
        };
      });
      systemd.user.services.fixture-persists.serviceConfig.ExecStart = idle;
    };
  testScript = ''
    import shlex
    from datetime import timedelta

    machine.wait_for_unit("sshd.service")
    machine.wait_for_unit("multi-user.target")
    machine.succeed("install -d -m 0755 /run/test-authorized-keys")
    machine.succeed("ssh-keygen -q -t ed25519 -N " + shlex.quote("") + " -f /root/test-identity")
    machine.succeed("install -m 0644 /root/test-identity.pub /run/test-authorized-keys/worker")
    machine.succeed("{ printf '127.0.0.1 '; cat /etc/ssh/ssh_host_ed25519_key.pub; } >/root/test-known-hosts")

    client = (
        "ssh -nT -i /root/test-identity -o BatchMode=yes -o IdentitiesOnly=yes "
        "-o UserKnownHostsFile=/root/test-known-hosts -o StrictHostKeyChecking=yes worker@127.0.0.1 "
    )

    def ssh(command):
        return machine.succeed(client + shlex.quote(command), timeout=timedelta(seconds=45)).strip()

    def show(unit, field):
        return machine.succeed(f"systemctl show {unit} --property={field} --value").strip()

    worker_uid = machine.succeed("id -u worker").strip()
    slice_unit = f"user-{worker_uid}.slice"
    slice_path = f"/user.slice/{slice_unit}"
    cgroup = f"/sys/fs/cgroup{slice_path}"
    physical = int(machine.succeed("awk '/MemTotal/ {print $2 * 1024}' /proc/meminfo"))

    with subtest("actual logins and user services share the two data thresholds"):
        machine.wait_for_unit(f"user@{worker_uid}.service")
        ssh("systemctl --user start fixture-persists.service")
        session = ssh("cat /proc/self/cgroup")
        assert session.startswith(f"0::{slice_path}/session-"), session
        second = ssh("cat /proc/self/cgroup")
        assert second.startswith(f"0::{slice_path}/session-") and second != session, second
        assert show(f"user@{worker_uid}.service", "ControlGroup").startswith(slice_path + "/")
        for prop, filename, share in (("MemoryHigh", "memory.high", 40), ("MemoryMax", "memory.max", 50)):
            raw = show(slice_unit, prop)
            assert raw.isdecimal(), (slice_unit, prop, raw)
            value = int(raw)
            assert abs(value - physical * share // 100) <= 4096, (value, physical, share)
            effective = int(machine.succeed(f"cat {cgroup}/{filename}"))
            assert abs(effective - value) <= 4096, (effective, value)
            print(f"{slice_unit} {prop}: {effective} bytes ({share}%)")
        assert machine.succeed("cat /proc/sys/vm/panic_on_oom").strip() == "0"
        assert len(machine.succeed("cat /proc/swaps").splitlines()) == 1

    services = [unit + ".service" for unit in ${builtins.toJSON roles}] + ["nix-daemon.service"]
    machine.succeed("systemctl start nix-daemon.service")
    service_pids = {}
    with subtest("resident media and system work are outside the normal account"):
        for unit in services:
            machine.wait_for_unit(unit)
            pid = show(unit, "MainPID")
            assert int(pid) > 0, (unit, pid)
            path = machine.succeed(f"cat /proc/{pid}/cgroup").strip()
            assert not path.startswith(f"0::{slice_path}/"), (unit, path)
            service_pids[unit] = pid

    def events():
        return dict(line.split() for line in machine.succeed(f"cat {cgroup}/memory.events").splitlines())

    with subtest("reclaim first, then kill only the allocating process, not its session sibling"):
        initial = events()
        command = client + shlex.quote("${workload}")
        machine.succeed(
            "(set +e; " + command + " > /run/witness.stdout 2>&1; "
            "printf '%s\n' \"$?\" > /run/witness.status.tmp; "
            "mv /run/witness.status.tmp /run/witness.status) </dev/null >/dev/null 2>&1 &"
        )
        high = int(machine.succeed(f"cat {cgroup}/memory.high"))
        hard_limit = int(machine.succeed(f"cat {cgroup}/memory.max"))
        threshold = initial["high"]
        machine.wait_until_succeeds(
            f"awk '$1 == \"high\" && $2 > {threshold} {{ reached = 1 }} END {{ exit !reached }}' "
            f"{cgroup}/memory.events",
            timeout=timedelta(seconds=30),
        )
        throttled = events()
        assert throttled["oom_kill"] == initial["oom_kill"], throttled
        print(f"reclaim witnessed: {throttled}")

        # In this swapless guest the allocator stays throttled near MemoryHigh.
        # Exercise the unchanged, already-verified hard ceiling separately.
        machine.succeed(f"systemctl set-property --runtime {slice_unit} MemoryHigh=infinity")
        assert int(machine.succeed(f"cat {cgroup}/memory.max")) == hard_limit
        machine.wait_until_succeeds("test -f /run/witness.status", timeout=timedelta(seconds=30))
        witness = machine.succeed("cat /run/witness.stdout")
        assert machine.succeed("cat /run/witness.status").strip() == "0", witness
        machine.succeed(f"systemctl set-property --runtime {slice_unit} MemoryHigh={high}")
        assert f"scope=0::{slice_path}/session-" in witness, witness
        sibling = next(line.split("=")[1] for line in witness.splitlines() if line.startswith("sibling="))
        assert f"greedy-exit=137 sibling-same-and-alive={sibling}" in witness, witness
        after = events()
        assert int(after["high"]) > int(initial["high"]), (initial, after)
        assert int(after["oom_kill"]) > int(initial["oom_kill"]), (initial, after)
        print(witness)
        print(f"memory.events before={initial} after={after}")
        for unit, pid in service_pids.items():
            assert show(unit, "MainPID") == pid, (unit, pid)
        ssh("systemctl --user is-active fixture-persists.service")

    detached = (
        "nohup sleep 180 </dev/null >/dev/null 2>&1 & pid=$!; "
        "printf '%s\\n' \"$pid\"; kill -0 \"$pid\""
    )
    with subtest("cleanup stays off in the candidate; the ordinary nohup command survives disconnect"):
        loose = int(ssh(detached))
        machine.succeed(f"kill -0 {loose}")
        machine.succeed(f"kill {loose}")

    # An experiment confined to this guest. Turning this on in the candidate
    # would also end deliberate nohup/tmux sessions which were never migrated.
    with subtest("logout cleanup also kills deliberately detached jobs in that scope"):
        machine.succeed(
            "install -d /run/systemd/logind.conf.d; "
            "printf '[Login]\\nKillUserProcesses=yes\\nKillOnlyUsers=worker\\n' "
            ">/run/systemd/logind.conf.d/90-fixture-cleanup.conf; "
            "systemctl restart systemd-logind.service"
        )
        loose = int(ssh(detached))
        machine.wait_until_succeeds(f"! kill -0 {loose} 2>/dev/null", timeout=15)
        ssh("systemctl --user is-active fixture-persists.service")
  '';
}
