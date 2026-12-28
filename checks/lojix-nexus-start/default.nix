{ inputs, pkgs, ... }:

# The runtime half of the Lojix service contract. `checks/lojix-nexus-service`
# asserts the evaluated unit; this boots a real NixOS machine carrying the same
# module, waits for the Nexus to bind both authority-tiered sockets at the paths
# CriomOS exports, and completes one ordinary Query against it.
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
  testScript = ''
    start_all()
    machine.wait_for_unit("lojix.service")
    machine.wait_until_succeeds("test -S /run/lojix/ordinary.sock && test -S /run/lojix/meta.sock")

    machine.succeed("test \"$(systemctl show lojix.service -P Type)\" = notify")
    reply = machine.succeed(
        "runuser -u lojix -- /run/current-system/sw/bin/lojix 'QueryGenerations.ByNode.{ fixture-cluster fixture-node None }'"
    )
    machine.log(reply)
    assert reply.startswith("GenerationsQueried."), f"ordinary query was not answered: {reply!r}"
    tools = machine.succeed("runuser -u lojix -- /run/current-system/sw/bin/lojix-meta ReadTargetTools")
    assert tools.startswith("TargetToolsRead."), f"owner query was not answered: {tools!r}"
  '';
}
