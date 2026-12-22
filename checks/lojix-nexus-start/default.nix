{ inputs, pkgs, ... }:

# Witness systemd readiness, the daemon's argv, and both installed clients
# from a service with no login environment.
let
  inherit (pkgs.stdenv.hostPlatform) system;
  lojixPackage = inputs.lojix.packages.${system}.default;
  runtimeDirectory = "/run/lojix-launch-check";
  stateDirectory = "/var/lib/lojix-launch-check";
  deadline = 3197;
in
pkgs.testers.nixosTest {
  name = "lojix-nexus-start";
  nodes.machine =
    { config, ... }:
    {
      imports = [ ../../modules/nixos/lojix.nix ];
      system.stateVersion = "26.05";
      networking.hostName = "lojix-nexus-start";
      users.groups.lojix = { };
      users.users.lojix = {
        isSystemUser = true;
        group = "lojix";
        home = stateDirectory;
      };
      services.lojix = {
        enable = true;
        package = lojixPackage;
        user = "lojix";
        group = "lojix";
        nexusHost = "lojix-nexus-start";
        stateDirectoryPath = stateDirectory;
        runtimeDirectoryPath = runtimeDirectory;
        frameProgressDeadlineMilliseconds = deadline;
      };
      # The daemon must ignore even an incorrect startup environment.
      systemd.services.lojix.environment = {
        XDG_RUNTIME_DIR = "/run/not-the-nexus";
        XDG_STATE_HOME = "/var/lib/not-the-nexus";
        LOJIX_EXCHANGE_STARTUP = "not a datum";
        LOJIX_STORE_STARTUP = "not a datum";
      };
      systemd.services.lojix-client-check = {
        requires = [ "lojix.service" ];
        after = [ "lojix.service" ];
        path = config.environment.systemPackages;
        serviceConfig = {
          Type = "oneshot";
          User = config.services.lojix.user;
          Group = config.services.lojix.group;
        };
        script = ''
          set -eu
          ordinary=$(${pkgs.coreutils}/bin/env -i PATH="$PATH" lojix 'QueryGenerations.ByNode.{ fixture-cluster fixture-node None }')
          case "$ordinary" in GenerationsQueried.*) printf '%s\n' "$ordinary" ;; *) exit 1 ;; esac
          tools=$(${pkgs.coreutils}/bin/env -i PATH="$PATH" lojix-meta ReadTargetTools)
          test "$tools" = 'TargetToolsRead.{ Some./run/current-system/sw/bin/systemd-run Some./run/current-system/sw/bin/bash }'
          printf '%s\n' "$tools"
        '';
      };
    };
  testScript = ''
    start_all()
    machine.wait_for_unit("lojix.service")
    machine.succeed("test -S ${runtimeDirectory}/ordinary.sock && test -S ${runtimeDirectory}/meta.sock")
    machine.succeed("test -s ${stateDirectory}/lojix.matrix && test ! -e ${stateDirectory}/lojix.memory")
    machine.succeed("test -x /run/current-system/sw/bin/systemd-run && test -x /run/current-system/sw/bin/bash")

    pid = machine.succeed("systemctl show lojix.service --property=MainPID --value").strip()
    argv = machine.succeed(f"tr '\\000' '\\n' < /proc/{pid}/cmdline").splitlines()
    executable = machine.succeed(f"readlink -f /proc/{pid}/exe").strip()
    assert len(argv) == 2 and argv[0] == executable and executable.endswith("/bin/lojix-nexus"), argv
    assert argv[1].startswith("{ { ${runtimeDirectory} ${stateDirectory} } Some."), argv
    assert argv[1].endswith(" { ${toString deadline} } Some.{ None { /run/current-system/sw/bin/systemd-run /run/current-system/sw/bin/bash } } }"), argv
    machine.fail(f"tr '\\000' '\\n' < /proc/{pid}/environ | grep '^NOTIFY_SOCKET='")

    def check_clients():
        machine.succeed("systemctl start lojix-client-check.service")
        reply = machine.succeed("journalctl -u lojix-client-check.service -o cat --no-pager")
        assert "GenerationsQueried." in reply, reply
        assert "TargetToolsRead.{ Some./run/current-system/sw/bin/systemd-run Some./run/current-system/sw/bin/bash }" in reply, reply

    check_clients()
    machine.succeed("systemctl restart lojix.service")
    machine.wait_for_unit("lojix.service")
    check_clients()
  '';
}
