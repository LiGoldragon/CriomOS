{ inputs, pkgs, ... }:

# The system embeds its Homes and activates none (j24k part 1). A machine
# carrying userHomes.nix has two generations whose embedded Homes differ by
# one file. A boot starts no Home unit, a switch each way starts none, and the
# Home stays the one last activated through both switches and a reboot;
# starting the unit activates the Home its generation embeds. Each
# generation's closure names its own Home in its home-activations datom.
let
  inherit (pkgs) lib;
  fixture = lib.importJSON ./fixture.json;
  user = fixture.user;
  activations = lib.importJSON ../../modules/nixos/home-activations.json;
in
pkgs.testers.runNixOSTest {
  name = "home-activator";

  node.specialArgs = {
    constants = { };
    horizon.node = {
      isRemoteNixBuilder = false;
      behavesAs.center = false;
    };
    horizon.users.${user.name} = {
      hasPublicKey = true;
      capabilities = [ ];
    };
    inputs = inputs // {
      criomos-home = {
        horizonUsersByName = users: users;
        homeModules.default =
          { lib, ... }:
          {
            options.criomosHome = {
              curriculum.enable = lib.mkEnableOption "fixture curriculum";
              codexNextCandidate.enable = lib.mkEnableOption "fixture candidate";
              rustIteration.enable = lib.mkEnableOption "fixture iteration Cargo";
            };
          };
      };
    };
  };

  nodes.machine =
    { lib, ... }:
    {
      imports = [
        inputs.home-manager.nixosModules.home-manager
        ../../modules/nixos/userHomes.nix
        ../../modules/nixos/rust-iteration.nix
      ];
      system.stateVersion = "26.05";
      users.users.${user.name} = {
        isNormalUser = true;
        uid = user.id;
        # A user manager runs, as for a user with a session.
        linger = true;
      };
      virtualisation.memorySize = 2048;
      # The writable store survives the reboot: the Nix database does, and a
      # tmpfs upper layer would lose the paths an activation adds.
      virtualisation.writableStoreUseTmpfs = false;

      home-manager.users.${user.name}.home.file.${fixture.marker}.text = fixture.generations.base;
      specialisation.${fixture.specialisation}.configuration = {
        home-manager.users.${user.name}.home.file.${fixture.marker}.text =
          lib.mkForce fixture.generations.second;
      };
    };

  testScript =
    { nodes, ... }:
    let
      base = nodes.machine;
      second = base.specialisation.${fixture.specialisation}.configuration;
      package = configuration: configuration.home-manager.users.${user.name}.home.activationPackage;
      entry = configuration: "[ { ${user.name} home-manager-${user.name}.service ${package configuration} } ]\n";
    in
    ''
      USER = ${builtins.toJSON user.name}
      UNIT = f"home-manager-{USER}.service"
      MARKER = ${builtins.toJSON "/home/${user.name}/${fixture.marker}"}
      DATOM = ${builtins.toJSON activations.fileName}
      BASE = ${builtins.toJSON fixture.generations.base}
      SECOND = ${builtins.toJSON fixture.generations.second}
      BASE_DATOM = ${builtins.toJSON (entry base)}
      SECOND_DATOM = ${builtins.toJSON (entry second)}
      SPECIALISATION = ${builtins.toJSON fixture.specialisation}
      UNIT_STARTING = ${builtins.toJSON fixture.unitStartingMessageId}


      def starts():
          """How many times systemd started the unit in this boot, from the
          journal: an inactive oneshot is unloaded, and its timestamps with it."""
          machine.succeed("journalctl --sync")
          return int(machine.succeed(
              f"journalctl -b --no-pager -o cat MESSAGE_ID={UNIT_STARTING} UNIT={UNIT} | wc -l"
          ).strip())


      def home():
          """The marker the active Home links, or None when no Home is linked."""
          status, text = machine.execute(f"cat {MARKER}")
          return text if status == 0 else None


      def no_wants_link():
          machine.fail(f"find /etc/systemd/system -path '*.wants/{UNIT}' | grep -q .")


      def switch(toplevel):
          """A switch's activation and unit changes; the VM boots no bootloader
          that a switch could install."""
          machine.succeed(f"{toplevel}/bin/switch-to-configuration test")


      def activate(expected):
          before = starts()
          machine.succeed(f"systemctl start {UNIT}")
          assert starts() == before + 1, "the started unit did not run"
          assert home() == expected, f"the started unit activated {home()!r}, not {expected!r}"
          machine.succeed(f"test \"$(systemctl show {UNIT} -p Result --value)\" = success")


      machine.wait_for_unit("multi-user.target")
      base_toplevel = machine.succeed("readlink -f /run/current-system").strip()
      second_toplevel = f"{base_toplevel}/specialisation/{SPECIALISATION}"

      with subtest("each closure names its embedded Home"):
          assert machine.succeed(f"cat {base_toplevel}/{DATOM}") == BASE_DATOM
          assert machine.succeed(f"cat {second_toplevel}/{DATOM}") == SECOND_DATOM
          machine.succeed(f"test -f {base_toplevel}/{DATOM} -a ! -L {base_toplevel}/{DATOM}")

      with subtest("a boot starts no Home unit"):
          no_wants_link()
          assert starts() == 0, "the boot started the Home unit"
          assert home() is None, "a Home is linked before any activation"

      with subtest("starting the unit activates the embedded Home"):
          activate(BASE)
      last = starts()

      with subtest("a switch to the second generation starts no Home unit"):
          switch(second_toplevel)
          no_wants_link()
          assert starts() == last, "the switch started the Home unit"
          assert home() == BASE, f"the switch changed the Home to {home()!r}"

      with subtest("starting the unit activates the second generation's Home"):
          activate(SECOND)
      last = starts()

      with subtest("a switch back starts no Home unit"):
          switch(base_toplevel)
          no_wants_link()
          assert starts() == last, "the switch back started the Home unit"
          assert home() == SECOND, f"the switch back changed the Home to {home()!r}"

      with subtest("a reboot starts no Home unit and keeps the last activated Home"):
          machine.shutdown()
          machine.start()
          machine.wait_for_unit("multi-user.target")
          assert starts() == 0, "the reboot started the Home unit"
          assert home() == SECOND, f"after the reboot the Home is {home()!r}"
    '';
}
