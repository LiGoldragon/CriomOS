{ inputs, pkgs, ... }:

# The runtime half of the Lojix service contract. `checks/lojix-nexus-service`
# asserts the evaluated unit; this boots a real NixOS machine carrying the same
# module, waits for the Nexus to bind both authority-tiered sockets at the paths
# CriomOS exports, and completes one ordinary Query against it.
#
# The Nexus is Type=notify; the oneshot `lojix-target-tools.service` seeds the
# three target tools through the owner socket after it, and the readback is
# the same after a restart of the Nexus.
#
# This is the gate that would have caught the `lojix-daemon <archive>` ExecStart:
# no argument-passing unit can reach a bound socket.
let
  inherit (pkgs.stdenv.hostPlatform) system;
  lojixPackage = inputs.lojix.packages.${system}.default;
in
pkgs.testers.nixosTest {
  name = "lojix-nexus-start";
  nodes.machine =
    { ... }:
    {
      imports = [ ../../modules/nixos/lojix.nix ];
      system.stateVersion = "26.05";
      networking.hostName = "lojix-nexus-start";
      users.groups.lojix = { };
      users.users.lojix = {
        isSystemUser = true;
        group = "lojix";
        home = "/var/lib/lojix";
      };
      services.lojix = {
        enable = true;
        package = lojixPackage;
        user = "lojix";
        group = "lojix";
        nexusHost = "lojix-nexus-start";
        targetTools = {
          loginctl = "/test/profile/bin/loginctl";
          systemdRun = "/test/profile/bin/systemd-run";
          bash = "/test/profile/bin/bash";
        };
      };
    };
  testScript = { nodes, ... }: ''
    start_all()
    machine.wait_for_unit("lojix.service")
    machine.wait_for_unit("lojix-target-tools.service")
    assert machine.succeed("systemctl show -p Type --value lojix.service").strip() == "notify"
    # The path CriomOS's reset unit names is the file the Nexus actually opened.
    store = "${nodes.machine.services.lojix.storePath}"
    machine.succeed(f"test -s {store}")
    assert machine.succeed(f"stat -c '%U:%G' {store}").strip() == "lojix:lojix"

    machine.wait_until_succeeds("test -S /run/lojix/ordinary.sock && test -S /run/lojix/meta.sock")

    # The unit runs the pinned package's Nexus with no argument at all.
    machine.succeed(
        "systemctl show lojix.service --property=ExecStart --value | grep -F 'argv[]=${lojixPackage}/bin/lojix-nexus ;'"
    )

    # The effects run the configured bash by its path, so the Nexus's PATH
    # carries no bash of its own.
    pid = machine.succeed("systemctl show lojix.service --property=MainPID --value").strip()
    environment = machine.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ").splitlines()
    search = next(entry[len("PATH="):] for entry in environment if entry.startswith("PATH="))
    assert "${pkgs.bash}/bin" not in search.split(":"), f"the running Nexus's PATH still carries bash: {search!r}"

    # The oneshot seeded the tools through the owner socket; the readback is
    # exactly the configured values, and the same after a restart of the Nexus.
    import shlex

    def owner(request):
        return machine.succeed(
            "runuser -u lojix -- env LOJIX_OWNER_SOCKET=/run/lojix/meta.sock "
            + "${lojixPackage}/bin/lojix-meta " + shlex.quote(request)
        ).strip()

    expected = "TargetToolsRead.{ Some./test/profile/bin/loginctl Some./test/profile/bin/systemd-run Some./test/profile/bin/bash }"
    assert owner("ReadTargetTools") == expected
    # A restart of the Nexus seeds again: a value changed behind the oneshot's
    # back is put back to the configured one.
    assert owner("SetTargetTool.Bash./elsewhere/bash").startswith("TargetToolSet.")
    machine.succeed("systemctl restart lojix.service")
    machine.wait_for_unit("lojix.service")
    machine.wait_for_unit("lojix-target-tools.service")
    assert owner("ReadTargetTools") == expected

    # One ordinary Query, over the ordinary socket, answered by the typed
    # vocabulary. A fresh store knows no node, so the reply is a typed
    # `GenerationsQueried` carrying nothing — an answer, not a client or frame failure.
    reply = machine.succeed(
        "LOJIX_ORDINARY_SOCKET=/run/lojix/ordinary.sock ${lojixPackage}/bin/lojix 'QueryGenerations.ByNode.{ fixture-cluster fixture-node None }'"
    )
    machine.log(reply)
    assert reply.startswith("GenerationsQueried.{"), f"ordinary Query did not return a typed GenerationsQueried reply: {reply!r}"
  '';
}
