{ inputs, pkgs, ... }:
let
  lib = inputs.nixpkgs.lib;
  system = pkgs.stdenv.hostPlatform.system;
  # Expectations come from the lock files themselves, never from retyped
  # revisions: the check tests ownership (who pins what, and that the pins
  # agree), so it keeps holding whenever the lock moves.
  rootLock = builtins.fromJSON (builtins.readFile ../../flake.lock);
  homeLock = builtins.fromJSON (builtins.readFile "${inputs.criomos-home}/flake.lock");
  lockedInput = lock: name: lock.nodes.${lock.nodes.${lock.root}.inputs.${name}}.locked;
  rootLocked = lockedInput rootLock;
  homeLocked = lockedInput homeLock;
  sourceIdentity = locked: "${locked.type}:${locked.owner}/${locked.repo}";
  lojix = inputs.lojix.packages.${system}.default;
  homePackages = inputs.criomos-home.packages.${system} or { };
  homeApps = inputs.criomos-home.apps.${system} or { };
  homeChecks = inputs.criomos-home.checks.${system} or { };
  homeProjectionBoundary = homeChecks.system-projection-boundary;
  mkProjectedUser = name: hasPublicKey: {
    inherit hasPublicKey name;
    role = "Unlimited";
    size = "Min";
    sizeAtLeast = {
      min = true;
      medium = false;
      large = false;
      max = false;
    };
    trust = "Min";
    capabilities = [ ];
    hasEnabled = {
      agentStack = false;
      codexCandidate = false;
      stableCodex = false;
      nexusDevelopment = false;
    };
    keyboard = "Colemak";
    style = "Emacs";
    githubId = name;
    publicKeys =
      if hasPublicKey then
        [
          {
            node = "lojix-ownership-fixture";
            ssh = "fixture-ssh-key";
            keygrip = "fixture-keygrip";
          }
        ]
      else
        [ ];
    emailAddress = "${name}@example.invalid";
    matrixId = "@${name}:example.invalid";
    gitSigningKey = if hasPublicKey then "&fixture-keygrip" else null;
    useColemak = true;
    useFastRepeat = true;
    isMultimediaDev = false;
    isCodeDev = true;
    preferredEditor = "Emacs";
    textSize = "Medium";
    resolvedTextSize = "Medium";
    sshPublicKeys = lib.optional hasPublicKey "ssh-ed25519 fixture-ssh-key";
    sshPublicKey = if hasPublicKey then "ssh-ed25519 fixture-ssh-key" else null;
    extraGroups = [ ];
    enableLinger = false;
    synchronizations = [ ];
  };
  horizon = {
    node = {
      name = "lojix-ownership-fixture";
      adminSshPublicKeys = [ ];
      # Horizon projects the machine record on every node; the Home min
      # profile reads machine.architecture.
      machine = {
        kind = "Metal";
        architecture = "x86_64";
        host = null;
        additionalHosts = [ ];
        user = null;
        diskGib = null;
        hardware = null;
      };
      # Horizon exports the builder role; the Rust iteration module, which
      # userHomes reads, takes its default from it.
      isDedicatedNixBuilder = false;
      behavesAs = {
        edge = false;
        largeAi = false;
        personaDevelopment = true;
      };
      capabilities = [
        {
          kind = "personaDevelopment";
          capabilities = [ ];
        }
      ];
    };
    exNodes = { };
    users = [
      (mkProjectedUser "li" true)
      (mkProjectedUser "remote" false)
    ];
  };
  multiUserHorizon = horizon // {
    users = [
      (mkProjectedUser "li" true)
      (mkProjectedUser "remote" true)
    ];
  };
  # The fixtures take the check's own package set, CriomOS-home's, as the
  # host target does; Home's modules name packages only it carries.
  multiUserHomeFixture = lib.nixosSystem {
    inherit pkgs;
    specialArgs = {
      inherit inputs;
      horizon = multiUserHorizon;
      constants = inputs.criomos-lib.lib.constants;
    };
    modules = [
      inputs.nixpkgs.nixosModules.readOnlyPkgs
      inputs.home-manager.nixosModules.home-manager
      ../../modules/nixos/users.nix
      ../../modules/nixos/userHomes.nix
      ../../modules/nixos/rust-iteration.nix
      {
        system.stateVersion = "26.05";
        networking.hostName = "lojix-ownership-multi-user-fixture";
      }
    ];
  };
  fixture = lib.nixosSystem {
    inherit pkgs;
    specialArgs = {
      inherit horizon inputs;
      constants = inputs.criomos-lib.lib.constants;
    };
    modules = [
      inputs.nixpkgs.nixosModules.readOnlyPkgs
      inputs.home-manager.nixosModules.home-manager
      ../../modules/nixos/lojix.nix
      ../../modules/nixos/lojix-persona-development.nix
      ../../modules/nixos/users.nix
      ../../modules/nixos/userHomes.nix
      ../../modules/nixos/rust-iteration.nix
      {
        system.stateVersion = "26.05";
        networking.hostName = "lojix-ownership-fixture";
      }
    ];
  };
  nexus = fixture.config.systemd.services.lojix;
  codexRemoteControl =
    fixture.config.home-manager.users.li.systemd.user.services.codex-remote-control-next;
  liHomeActivation = fixture.config.home-manager.users.li.home.activationPackage;
  servicePathEnvironment =
    service: lib.makeBinPath service.path + ":" + lib.makeSearchPath "sbin" service.path;
  nexusEnvironment = nexus.environment;
  seedService = fixture.config.systemd.services.lojix-target-tools;
  localUserName = fixture.config.services.lojix.user;
  localUserUid = fixture.config.users.users.${localUserName}.uid;
  expectedRuntimeSshAuthSocket = "/run/user/$(${pkgs.coreutils}/bin/id -u)/gnupg/S.gpg-agent.ssh";
  expectedRuntimeUserBus = "unix:path=/run/user/$(${pkgs.coreutils}/bin/id -u)/bus";
  expectedNexusCommand = "${lojix}/bin/lojix-nexus";
  explicitSshAuthSocket = "/run/user/explicit/gnupg/S.gpg-agent.ssh";
  explicitSocketFixture = lib.nixosSystem {
    inherit system;
    modules = [
      ../../modules/nixos/lojix.nix
      {
        system.stateVersion = "26.05";
        users.groups.lojix-explicit = { };
        users.users.lojix-explicit = {
          isNormalUser = true;
          group = "lojix-explicit";
        };
        services.lojix = {
          enable = true;
          package = lojix;
          user = "lojix-explicit";
          group = "lojix-explicit";
          stateDirectoryPath = "/var/lib/lojix-explicit";
          runtimeDirectoryPath = "/run/lojix-explicit";
          nexusHost = "lojix-explicit";
          targetTools = builtins.fromJSON (builtins.readFile ../../data/config/lojix/target-tools.json);
          sshAuthSocket = {
            mode = "path";
            path = explicitSshAuthSocket;
          };
        };
      }
    ];
  };
  explicitSocketNexus = explicitSocketFixture.config.systemd.services.lojix;
  invalidIdentityFixture =
    users:
    lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit inputs;
        horizon = {
          node = {
            behavesAs.personaDevelopment = true;
            capabilities = [
              {
                kind = "personaDevelopment";
                capabilities = [ ];
              }
            ];
          };
          inherit users;
        };
      };
      modules = [
        ../../modules/nixos/lojix.nix
        ../../modules/nixos/lojix-persona-development.nix
        {
          system.stateVersion = "26.05";
        }
      ];
    };
  noLocalUserAssertions = (invalidIdentityFixture [ ]).config.assertions;
  multipleLocalUserAssertions =
    (invalidIdentityFixture [
      (mkProjectedUser "alpha" true)
      (mkProjectedUser "beta" true)
    ]).config.assertions;
in
assert sourceIdentity (rootLocked "lojix") == "github:LiGoldragon/lojix";
assert (rootLocked "lojix").rev == inputs.lojix.rev;
assert lib.getName lojix == "lojix";
assert sourceIdentity (rootLocked "criomos-home") == "github:LiGoldragon/CriomOS-home";
assert !(builtins.hasAttr "lojix" (rootLock.nodes.${rootLock.nodes.${rootLock.root}.inputs."criomos-home"}.inputs or { }));
assert !(builtins.hasAttr "lojix" homeLock.nodes);
assert sourceIdentity (rootLocked "orchestrate") == sourceIdentity (homeLocked "orchestrate");
assert (rootLocked "orchestrate").rev == (homeLocked "orchestrate").rev;
# schema-rust-source is a transitive node (not a root input) in both locks.
assert sourceIdentity rootLock.nodes."schema-rust-source".locked == sourceIdentity homeLock.nodes."schema-rust-source".locked;
assert rootLock.nodes."schema-rust-source".locked.rev == homeLock.nodes."schema-rust-source".locked.rev;
assert fixture.config.services.lojix.package == lojix;
assert !(builtins.hasAttr "lojix" homePackages);
assert !(builtins.hasAttr "lojix-client" homePackages);
assert !(builtins.hasAttr "lojix-bootstrap" homePackages);
assert !(builtins.hasAttr "lojix" homeApps);
assert !(builtins.hasAttr "lojix-bootstrap" homeApps);
assert !(builtins.hasAttr "lojix-ownership" homeChecks);
assert fixture.config.services.lojix.user == "li";
assert fixture.config.services.lojix.user == fixture.config.users.users.li.name;
assert fixture.config.services.lojix.group == fixture.config.users.users.li.group;
assert fixture.config.users.users.li.group == "users";
# Claude Remote Control is removed from Home: no user gets a persistent
# Claude session owner, and no per-user working root is projected for one.
assert !(fixture.config.home-manager.users.li.systemd.user.services ? claude-remote-control);
assert
  !(multiUserHomeFixture.config.home-manager.users.li.systemd.user.services ? claude-remote-control);
assert
  !(
    multiUserHomeFixture.config.home-manager.users.remote.systemd.user.services ? claude-remote-control
  );
assert codexRemoteControl.Service.WorkingDirectory == "/home/li/primary";
assert
  multiUserHomeFixture.config.home-manager.users.li.systemd.user.services.codex-remote-control-next.Service.WorkingDirectory
  == "/home/li/primary";
assert
  multiUserHomeFixture.config.home-manager.users.remote.systemd.user.services.codex-remote-control-next.Service.WorkingDirectory
  == "/home/remote/primary";
assert localUserUid == null;
assert
  fixture.config.services.lojix.sshAuthSocket == {
    mode = "service-user-gpg-agent";
    path = null;
  };
assert fixture.config.services.lojix.userBus == "service-user";
assert
  nexusEnvironment == {
    PATH = servicePathEnvironment nexus;
  };
assert nexus.serviceConfig.User == localUserName;
# The Nexus sends READY=1 once both sockets are bound; the target tools are
# seeded by a oneshot ordered after it, and bash is no longer needed on the
# service PATH since the effects run the configured bash by its path.
assert nexus.serviceConfig.Type == "notify";
assert !(builtins.elem pkgs.bash nexus.path);
assert seedService.wantedBy == [ "lojix.service" ];
assert seedService.after == [ "lojix.service" ];
assert seedService.partOf == [ "lojix.service" ];
assert seedService.serviceConfig.Type == "oneshot";
assert seedService.serviceConfig.RemainAfterExit;
assert seedService.serviceConfig.User == localUserName;
assert seedService.environment.LOJIX_OWNER_SOCKET == "/run/lojix/meta.sock";
assert
  fixture.config.services.lojix.targetTools
  == builtins.fromJSON (builtins.readFile ../../data/config/lojix/target-tools.json);
assert
  explicitSocketNexus.environment == {
    PATH = servicePathEnvironment explicitSocketNexus;
    SSH_AUTH_SOCK = explicitSshAuthSocket;
  };
# An explicit SSH-agent path needs no wrapper, so this one starts the Nexus
# directly - still with no argument.
assert explicitSocketNexus.serviceConfig.ExecStart == "${lojix}/bin/lojix-nexus";
assert builtins.attrNames fixture.config."home-manager".users == [ "li" ];
assert builtins.any (
  assertion:
  !assertion.assertion
  &&
    assertion.message
    == "PersonaDevelopment Lojix identity requires exactly one projected local horizon.users user (hasPublicKey); found none"
) noLocalUserAssertions;
assert builtins.any (
  assertion:
  !assertion.assertion
  &&
    assertion.message
    == "PersonaDevelopment Lojix identity requires exactly one projected local horizon.users user (hasPublicKey); found multiple: alpha, beta"
) multipleLocalUserAssertions;
assert fixture.config.services.lojix.ordinarySocketPath == "/run/lojix/ordinary.sock";
assert fixture.config.services.lojix.ordinarySocketMode == 432;
assert fixture.config.services.lojix.ownerSocketPath == "/run/lojix/meta.sock";
assert fixture.config.services.lojix.ownerSocketMode == 384;
assert fixture.config.services.lojix.stateDirectoryPath == "/var/lib/lojix";
assert fixture.config.services.lojix.storePath == "/var/lib/lojix/${lojix.storeFileName}";
assert fixture.config.services.lojix.runtimeDirectoryPath == "/run/lojix";
assert
  fixture.config.services.lojix.resetConfigurationPath == "/var/lib/lojix/reset-configuration.rkyv";
assert !(builtins.hasAttr "effectTimeoutSeconds" fixture.config.services.lojix);
assert
  !(builtins.elem "lojix.service" (fixture.config.systemd.services.home-manager-li.requires or [ ]));
assert
  !(builtins.elem "lojix.service" (fixture.config.systemd.services.home-manager-li.after or [ ]));
pkgs.runCommand "lojix-ownership"
  {
    inherit
      lojix
      homeProjectionBoundary
      liHomeActivation
      ;
    nexusWrapper = nexus.serviceConfig.ExecStart;
  }
  ''
    test -x "$lojix/bin/lojix"
    test -x "$lojix/bin/lojix-meta"
    test -e "$homeProjectionBoundary"
    test -e "$liHomeActivation"
    test -x "$nexusWrapper"
    grep -F ${lib.escapeShellArg "export SSH_AUTH_SOCK=${expectedRuntimeSshAuthSocket}"} "$nexusWrapper"
    grep -F ${lib.escapeShellArg "export DBUS_SESSION_BUS_ADDRESS=${expectedRuntimeUserBus}"} "$nexusWrapper"
    if grep -F XDG_RUNTIME_DIR "$nexusWrapper"; then
      echo "The Nexus must not be given XDG_RUNTIME_DIR: it would bind its sockets there." >&2
      exit 1
    fi
    grep -F ${lib.escapeShellArg "exec ${expectedNexusCommand}"} "$nexusWrapper"
    touch "$out"
  ''
