# vision:nix-builds:0 in a NixOS VM, on a builder that declares Headroom.
#
# - A store write starts the collector. Above Low it leaves the store alone.
# - The registry's editor lists a build under a label, which keeps it, and
#   releases it.
# - Below Low the collector prunes every profile to its kept generations,
#   wherever the profile is. It unregisters an out-link and keeps a Home's
#   root, and it reports a hand-made root and leaves it alone. Then it
#   deletes dead paths, least used first, until High. A build the hook
#   recorded outlasts a path that only arrived.
#
# The store is an image of the machine's closure alone, so the collector
# sees no host paths.
{ inputs, pkgs, ... }:
let
  inherit (inputs.nixpkgs) lib;
  collection = lib.importJSON ../../modules/nixos/nix/store-collection.json;

  # Large enough that deleting either of the two large paths reaches High.
  largeBytes = 300 * 1024 * 1024;

  # Instantiated and built in the machine, so the post-build hook records
  # it. Its tools are store paths the machine holds, so it needs no other
  # derivation.
  usedBuild = pkgs.writeText "used-build.nix" ''
    derivation {
      name = "used-build";
      system = builtins.currentSystem;
      builder = builtins.storePath "${pkgs.bash}" + "/bin/bash";
      args = [
        "-c"
        (builtins.storePath "${pkgs.coreutils}" + "/bin/head -c ${toString largeBytes} /dev/urandom > $out")
      ];
    }
  '';
in
pkgs.testers.runNixOSTest {
  name = "nix-store-collection";

  node.specialArgs.horizon.node = {
    isRemoteNixBuilder = true;
    behavesAs.center = true;
    headroom = {
      low = 1;
      high = 2;
    };
  };

  nodes.machine =
    { lib, ... }:
    {
      imports = [
        ../../modules/nixos/nix/retention-agent.nix
        ../../modules/nixos/nix/store-collection.nix
      ];

      virtualisation = {
        useNixStoreImage = true;
        writableStore = true;
        writableStoreUseTmpfs = false;
        diskSize = 4096;
        memorySize = 2048;
      };

      nix.settings = {
        experimental-features = [ "nix-command" ];
        substituters = lib.mkForce [ ];
      };

      system.extraDependencies = [
        usedBuild
        pkgs.bash
        pkgs.coreutils
      ];

      users.users.alice.isNormalUser = true;
    };

  testScript =
    { nodes, ... }:
    ''
      import json
      import shlex

      GIBIBYTE = 1 << 30
      collector = "${collection.collectorUnit}"
      editor = "${collection.registryCommand}"
      registry = "${collection.registry}"
      indirect = "${collection.indirectRootDirectory}"
      ledger = "/var/lib/${collection.stateDirectory}/${collection.ledgerFile}"
      command, settings = "${
        nodes.machine.systemd.services.${collection.collectorUnit}.serviceConfig.ExecStart
      }".rsplit(" ", 1)


      def added(name, size):
          return machine.succeed(
              f"head -c {size} /dev/urandom > /tmp/{name}"
              f" && nix-store --add /tmp/{name} && rm /tmp/{name}"
          ).strip()


      def as_alice(line):
          return machine.succeed("su - alice -c " + shlex.quote(line))


      def started():
          return machine.succeed(
              f"systemctl show -P ExecMainStartTimestampMonotonic {collector}.service"
          ).strip()


      def reports():
          return machine.succeed(f"journalctl --unit {collector}.service --output cat")


      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit(f"{collector}.path")

      with subtest("a store write starts the collector, which leaves the store alone above Low"):
          before = started()
          witness = added("witness", 1024)
          machine.wait_until_succeeds(
              f"test \"$(systemctl show -P ExecMainStartTimestampMonotonic {collector}.service)\" != {before}"
          )
          machine.succeed(f"test -e {witness}")

      with subtest("the registry lists a build under its label, and releases it"):
          kept = added("kept", 1024)
          machine.succeed(f"{editor} 'Keep.{{ alpha {kept} }}' | grep -Fx 'Kept.{{ alpha {kept} }}'")
          machine.succeed(f"test \"$(readlink {registry}/alpha)\" = {kept}")
          machine.fail(f"nix-store --delete {kept}")
          machine.succeed(f"{editor} 'Release.alpha' | grep -Fx Released.alpha")
          machine.succeed(f"test ! -e {registry}/alpha")
          machine.succeed(f"{editor} 'Release.alpha' | grep -Fx NotListed.alpha")
          machine.succeed(f"{editor} 'Keep.{{ beta {kept} }}' | grep -Fx 'Kept.{{ beta {kept} }}'")
          machine.fail(f"{editor} 'Keep.{{ a/b {kept} }}'")

      with subtest("links: a profile of no usual name, an out-link, a Home root, a hand-made root"):
          for number in range(3):
              as_alice(f"nix-env --profile ~/.odd --set {added(f'odd-{number}', 1024)}")
          as_alice(f"nix-store --add-root ~/result --realise {added('out-link', 1024)}")
          home = added("home", 1024)
          as_alice(
              "mkdir -p ~/.local/state/home-manager/gcroots && nix-store --add-root"
              f" ~/.local/state/home-manager/gcroots/current-home --realise {home}"
          )
          hand = added("hand", 1024)
          machine.succeed(f"ln -s {hand} /nix/var/nix/gcroots/hand-made")
          booted = machine.succeed("readlink -f /run/booted-system").strip()
          later = [added(f"system-{number}", 1024) for number in range(2)]
          for path in [booted, *later]:
              machine.succeed(f"nix-env --profile /nix/var/nix/profiles/system --set {path}")

      with subtest("a build the hook records, and a path that only arrived"):
          used_derivation = machine.succeed("nix-instantiate ${usedBuild}").strip()
          used = machine.succeed(f"nix-store --realise {used_derivation}").strip()
          machine.wait_until_succeeds(
              "journalctl --identifier ${collection.useIdentifier} --output cat"
              f" | grep -Fx {used_derivation}"
          )
          arrived = added("arrived", ${toString largeBytes})

      with subtest("below Low, the collector prunes links and deletes the least used until High"):
          blocks, block_size = machine.succeed("stat -f -c '%a %S' /nix/store").split()
          free = int(blocks) * int(block_size)
          forced = json.loads(machine.succeed(f"cat {settings}"))
          forced["low"] = forced["high"] = (free + ${toString largeBytes} // 2) / GIBIBYTE
          machine.succeed(f"echo {shlex.quote(json.dumps(forced))} > /run/forced-collection.json")
          machine.succeed(f"mkdir -p /run/systemd/system/{collector}.service.d")
          machine.succeed(
              f"printf '[Service]\\nExecStart=\\nExecStart={command} /run/forced-collection.json\\n'"
              f" > /run/systemd/system/{collector}.service.d/forced.conf"
          )
          machine.succeed("systemctl daemon-reload")
          added("trigger", 1024)
          machine.wait_until_succeeds(f"journalctl --unit {collector}.service --output cat | grep -E '^(Reached|Short)'")
          print(reports())
          assert any(line.startswith("Reached.") for line in reports().splitlines())

      with subtest("what the collection kept and removed"):
          machine.succeed(f"test -e {used}")
          machine.succeed(f"test ! -e {arrived}")
          as_alice("test -L ~/.odd-3-link && test ! -L ~/.odd-2-link && test ! -L ~/.odd-1-link")
          targets = machine.succeed(
              "for link in /nix/var/nix/profiles/system-*-link; do readlink $link; done"
          ).split()
          assert sorted(targets) == sorted([booted, later[-1]]), targets
          registered = machine.succeed(f"for entry in {indirect}/*; do readlink $entry; done").split()
          assert "/home/alice/result" not in registered, registered
          assert "/home/alice/.odd-3-link" in registered, registered
          assert "/home/alice/.local/state/home-manager/gcroots/current-home" in registered, registered
          machine.succeed("test -L /home/alice/result")
          machine.succeed(f"test -e {home}")
          machine.succeed(f"test -e {hand}")
          assert "/nix/var/nix/gcroots/hand-made" in reports()
          machine.succeed(f"test \"$(ls -d {registry}-*-link | wc -l)\" = 1")
          machine.succeed(f"test -e {kept}")
          machine.succeed(f"grep -F {used} {ledger}")
    '';
}
