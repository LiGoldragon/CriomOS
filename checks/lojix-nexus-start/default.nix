{ inputs, pkgs, ... }:

# The runtime half of the Lojix service contract. `checks/lojix-nexus-service`
# asserts the evaluated unit; this boots a real NixOS machine carrying the same
# module, waits for the Nexus to bind both authority-tiered sockets at the paths
# CriomOS exports, and completes one ordinary Query against it.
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
      };
    };
  testScript = { nodes, ... }: ''
    start_all()
    machine.wait_for_unit("lojix.service")
    # The path CriomOS's reset unit names is the file the Nexus actually opened.
    store = "${nodes.machine.services.lojix.storePath}"
    machine.succeed(f"test -s {store}")
    assert machine.succeed(f"stat -c '%U:%G' {store}").strip() == "lojix:lojix"

    machine.wait_until_succeeds("test -S /run/lojix/ordinary.sock && test -S /run/lojix/meta.sock")

    # The unit runs the pinned package's Nexus with no argument at all.
    machine.succeed(
        "systemctl show lojix.service --property=ExecStart --value | grep -F 'argv[]=${lojixPackage}/bin/lojix-nexus ;'"
    )

    # A local Home activation spawns bash through the running Nexus's own PATH.
    # The first bash on that PATH is the one the module declares.
    pid = machine.succeed("systemctl show lojix.service --property=MainPID --value").strip()
    environment = machine.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ").splitlines()
    search = next(entry[len("PATH="):] for entry in environment if entry.startswith("PATH="))
    bash = next((f"{directory}/bash" for directory in search.split(":") if machine.execute(f"test -x {directory}/bash")[0] == 0), None)
    assert bash == "${pkgs.bash}/bin/bash", f"the running Nexus's PATH reaches {bash!r}, not the declared bash: {search!r}"

    # One ordinary Query, over the ordinary socket, answered by the typed
    # vocabulary. A fresh store knows no node, so the reply is a typed
    # `Queried` carrying nothing — an answer, not a client or frame failure.
    reply = machine.succeed(
        "LOJIX_ORDINARY_SOCKET=/run/lojix/ordinary.sock ${lojixPackage}/bin/lojix 'Query.ByNode.{ fixture-cluster fixture-node None }'"
    )
    machine.log(reply)
    assert reply.startswith("Queried"), f"ordinary Query did not return a typed Queried reply: {reply!r}"
  '';
}
