from datetime import timedelta
import json
import shlex
import time

DEADLINE = timedelta(seconds=15)
PREFIX = "/run/fixture"
WORKSPACE = "/tmp/work-memory-fixture"


def ssh_args(machine):
    return (
        f"-i {PREFIX}-key -o BatchMode=yes -o IdentitiesOnly=yes "
        f"-o UserKnownHostsFile={PREFIX}-known -o StrictHostKeyChecking=yes "
        "-o ConnectTimeout=5"
    )


def ssh(machine, command):
    return machine.succeed(
        f"ssh -nT {ssh_args(machine)} worker@127.0.0.1 {shlex.quote(command)}",
        timeout=DEADLINE,
    ).strip()


def prepare(machine):
    machine.wait_for_unit("sshd.service")
    assert machine.succeed("cat /proc/sys/vm/panic_on_oom").strip() == "0"
    machine.succeed(
        f"install -d -m 0755 {PREFIX}-authorized; "
        f"ssh-keygen -q -t ed25519 -N '' -f {PREFIX}-key; "
        f"install -m 0644 {PREFIX}-key.pub {PREFIX}-authorized/worker; "
        f"{{ printf '127.0.0.1 '; cat /etc/ssh/ssh_host_ed25519_key.pub; }} >{PREFIX}-known; "
        f"install -d -o worker {WORKSPACE}"
    )
    user_id = machine.succeed("id -u worker").strip()
    root = f"/sys/fs/cgroup/user.slice/user-{user_id}.slice"
    physical = int(machine.succeed("awk '/MemTotal/ {print $2}' /proc/meminfo"))
    return root, physical * 1024


def events(machine, path, local=False):
    file = "memory.events.local" if local else "memory.events"
    return {key: int(value) for key, value in (
        line.split() for line in machine.succeed(f"cat {path}/{file}").splitlines()
    )}


def assert_limit(machine, path, name, share, physical):
    actual = int(machine.succeed(f"cat {path}/{name}"))
    assert abs(actual - share * physical // 100) <= 8192, (name, share, actual)
    return actual


def launch(machine, label, amount, marked=False, gate="-"):
    report = f"{WORKSPACE}/{label}.json"
    command = shlex.join([work, report, str(amount), gate])
    if marked is not False:
        choice = "" if marked is True else f"--memory-percent {marked} -- "
        command = "run-disposable " + choice + command
    session = (
        f"ssh -nT {ssh_args(machine)} worker@127.0.0.1 {shlex.quote(command)}"
    )
    machine.succeed(
        f"(set +e; {session} >{PREFIX}-{label}.log 2>&1; "
        f"echo $? >{PREFIX}-{label}.exit) </dev/null >/dev/null 2>&1 &"
    )
    machine.wait_until_succeeds(
        f"test -s {report} || test -f {PREFIX}-{label}.exit", timeout=DEADLINE
    )
    if machine.execute(f"test -s {report}")[0] != 0:
        raise AssertionError(machine.succeed(f"cat {PREFIX}-{label}.log"))
    result = json.loads(machine.succeed(f"cat {report}"))
    return "/sys/fs/cgroup" + result["path"].removeprefix("0::"), result["companion"]


def fresh(machine, expected, note):
    start = time.monotonic()
    group = ssh(machine, "cat /proc/self/cgroup")
    elapsed = time.monotonic() - start
    print(f"{note}: fresh SSH took {elapsed:.3f}s")
    assert expected in group, group
    assert elapsed < 8, elapsed
    return group


def wait_gone(machine, pid, label):
    machine.wait_until_succeeds(f"test -f {PREFIX}-{label}.exit", timeout=DEADLINE)
    machine.wait_until_succeeds(f"! test -e /proc/{pid}/stat", timeout=DEADLINE)
    assert int(machine.succeed(f"cat {PREFIX}-{label}.exit")) != 0


serve_account, serve_ram = prepare(serving)
baseline_scope, baseline_companion = launch(serving, "small-sibling", 3)
serve_path = fresh(serving, "/disposable.slice/", "serving baseline")
serve_share = "/sys/fs/cgroup" + serve_path.removeprefix("0::").rsplit("/", 1)[0]
assert serve_share.startswith(serve_account + "/")
assert baseline_scope.startswith(serve_share + "/")
before_high = assert_limit(serving, serve_account, "memory.high", 40, serve_ram)
before_max = assert_limit(serving, serve_account, "memory.max", 50, serve_ram)
assert_limit(serving, serve_share, "memory.max", policy["serving"]["sharedPercent"], serve_ram)
serving.succeed(
    f"printf 'pwd\n' | sftp -b - {ssh_args(serving)} worker@127.0.0.1",
    timeout=DEADLINE,
)
assert ssh(serving, "echo $0 | grep -x zsh") == "zsh"
ssh(serving, 'base="$(cat /proc/self/cgroup)"; test "$base" = "$(run-disposable cat /proc/self/cgroup)"')
serving.succeed(
    f"ssh -tt {ssh_args(serving)} worker@127.0.0.1 'test -t 0' </dev/null",
    timeout=DEADLINE,
)
flow_id = ssh(serving, "systemctl --user show fixture-flow.service -p InvocationID --value")
assert flow_id
account_events = events(serving, serve_account, local=True)

with subtest("declared user service stays outside and arbitrary transient names stay inside"):
    flow_group = ssh(serving, "systemctl --user show fixture-flow.service -p ControlGroup --value")
    assert "/app.slice/" in flow_group, flow_group
    fixture_shell = ssh(serving, "cat /proc/self/cgroup protected-unison-fixture 2>/dev/null || true")
    assert "/session-" in fixture_shell, fixture_shell
    worker = policy["serving"]
    for kind in ("service", "scope"):
        flag = " --scope" if kind == "scope" else " --wait --pipe"
        command = (
            f"systemd-run --user --quiet --collect{flag} --unit=arbitrary-name.{kind} "
            "--slice=app.slice --property=MemoryMax=infinity bash -c "
            + shlex.quote("p=/sys/fs/cgroup$(sed 's/^0:://' /proc/self/cgroup); "
                          'printf \'%s %s %s\\n\' "$p" "$(cat "$p/memory.max")" "$(cat "$p/memory.oom.group")"')
        )
        group, limit, whole = ssh(serving, command).split()
        assert group.startswith(serve_share + "/"), group
        assert abs(int(limit) - worker["jobPercent"] * serve_ram // 100) <= 8192, limit
        assert whole == "1", whole
    for bad in (worker["markedJobMaxPercent"] + 1, 0):
        ssh(serving, f"run-disposable --memory-percent {bad} -- false; test $? = 2")
    less = ssh(serving, r"""run-disposable --memory-percent 5 -- bash -c 'cat "/sys/fs/cgroup$(cut -c4- /proc/self/cgroup)/memory.max"'""")
    assert abs(int(less) - 5 * serve_ram // 100) <= 8192, less

with subtest("unmarked login hits its own ceiling, ends whole and does not stall the account"):
    previous = events(serving, serve_share)
    gate = f"{WORKSPACE}/large-start"
    group, companion = launch(serving, "large", 300, gate=gate)
    assert group.startswith(serve_share + "/")
    assert_limit(serving, group, "memory.max", policy["serving"]["jobPercent"], serve_ram)
    serving.succeed(f"test \"$(cat {group}/memory.oom.group)\" = 1")
    serving.succeed(f"touch {gate}")
    fresh(serving, "/disposable.slice/", "serving single job")
    wait_gone(serving, companion, "large")
    current = events(serving, serve_share)
    assert current["oom_kill"] > previous["oom_kill"], (previous, current)

with subtest("simultaneous marked and unmarked work share a lower ceiling"):
    gate = f"{WORKSPACE}/second-start"
    previous = events(serving, serve_share, local=True)
    first, victim_companion = launch(serving, "bigger", 231, marked=policy["serving"]["markedJobMaxPercent"])
    second, survivor_companion = launch(serving, "smaller", 167, marked=True, gate=gate)
    assert first != second and all(p.startswith(serve_share + "/") for p in (first, second))
    assert_limit(serving, first, "memory.max", policy["serving"]["markedJobMaxPercent"], serve_ram)
    serving.wait_until_succeeds(f"test -f {WORKSPACE}/bigger.ready", timeout=DEADLINE)
    ssh(serving, "systemctl --user daemon-reload")
    assert_limit(serving, first, "memory.max", policy["serving"]["markedJobMaxPercent"], serve_ram)
    fresh(serving, "/disposable.slice/", "serving both scopes present")
    serving.succeed(f"touch {gate}")
    fresh(serving, "/disposable.slice/", "serving during aggregate crossing")
    wait_gone(serving, victim_companion, "bigger")
    serving.wait_until_succeeds(f"test -f {WORKSPACE}/smaller.ready", timeout=DEADLINE)
    serving.succeed(f"kill -0 {survivor_companion}")
    serving.succeed(f"kill -0 {baseline_companion}")
    current = events(serving, serve_share, local=True)
    assert current["oom"] > previous["oom"], (previous, current)
    assert ssh(serving, "systemctl --user show fixture-flow.service -p InvocationID --value") == flow_id
    for name in ("high", "max", "oom"):
        assert events(serving, serve_account, local=True)[name] == account_events[name], name
    assert assert_limit(serving, serve_account, "memory.high", 40, serve_ram) == before_high
    assert assert_limit(serving, serve_account, "memory.max", 50, serve_ram) == before_max

with subtest("recovery login keeps its own cap after abandoned shared memory fills the pool"):
    serving.succeed(f"kill -KILL {baseline_companion} {survivor_companion}")
    serving.succeed(f"echo 1 > {baseline_scope}/cgroup.kill; echo 1 > {second}/cgroup.kill")
    memory_max = policy["serving"]["sharedPercent"] * serve_ram // 100
    kib = memory_max * 96 // 100 // 1024
    mark = policy["serving"]["markedJobMaxPercent"]
    shmem = "/dev/shm/work-memory-login-fixture"
    ssh(serving, f"run-disposable --memory-percent {mark} -- dd if=/dev/zero of={shmem} bs=1024 count={kib} status=none")
    try:
        command = r"""p=/sys/fs/cgroup$(sed 's/^0:://' /proc/self/cgroup); echo "$p" "$(cat "$p/memory.max")" """
        group, limit = ssh(serving, command).split()
        assert "/app.slice/" in group and not group.startswith(serve_share + "/"), group
        recovery = policy["serving"]["recoveryPercent"]
        assert abs(int(limit) - recovery * serve_ram // 100) <= 8192, limit
        ssh(serving, f"rm -- {shmem}")
    finally:
        serving.succeed(f"if test -e {shmem}; then unlink {shmem}; fi")

with subtest("a silent user manager does not refuse login or fall through at once"):
    user_id = serving.succeed("id -u worker").strip()
    manager = int(serving.succeed(f"systemctl show user@{user_id}.service -p MainPID --value"))
    assert manager > 1
    serving.succeed(f"kill -STOP {manager}")
    try:
        started = time.monotonic()
        group = ssh(serving, "cat /proc/self/cgroup")
        elapsed = time.monotonic() - started
        assert "/session-" in group, group
        assert 4.5 <= elapsed < 10, elapsed
    finally:
        serving.succeed(f"kill -CONT {manager}")

with subtest("on interactive machine only explicitly marked work can be selected"):
    edge_account, edge_ram = prepare(interactive)
    fresh(interactive, "/session-", "interactive ordinary login")
    edge_flow_id = ssh(interactive, "systemctl --user show fixture-flow.service -p InvocationID --value")
    assert edge_flow_id
    edge_flow_cg = ssh(interactive, "systemctl --user show fixture-flow.service -p ControlGroup --value")
    assert "/app.slice/" in edge_flow_cg and "/disposable.slice/" not in edge_flow_cg
    ordinary, ordinary_pid = launch(interactive, "edge-ordinary", 4)
    assert "/session-" in ordinary and "/disposable.slice/" not in ordinary
    gate = f"{WORKSPACE}/edge-start"
    scope, companion = launch(interactive, "edge-marked", 180, marked=True, gate=gate)
    assert scope.startswith(edge_account + "/") and "/disposable.slice/" in scope
    assert_limit(interactive, scope, "memory.max", policy["interactive"]["jobPercent"], edge_ram)
    interactive.succeed(f"touch {gate}")
    fresh(interactive, "/session-", "interactive marked job")
    wait_gone(interactive, companion, "edge-marked")
    interactive.succeed(f"kill -0 {ordinary_pid}")
    assert ssh(interactive, "systemctl --user show fixture-flow.service -p InvocationID --value") == edge_flow_id
