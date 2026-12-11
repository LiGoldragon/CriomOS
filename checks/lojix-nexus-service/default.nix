{ inputs, pkgs, ... }:

# Build-time guard for the typed Lojix Nexus service. The Nexus starts with no
# arguments and self-configures from its own Sema store, so this unit gets no
# pre-start at all. A separate oneshot seeds the three target tools through the
# owner socket once the Nexus has said it is ready. Reset remains a separate
# manual service owning its own generated archive, and must never become an
# implicit startup mutation.
let
  inherit (inputs.nixpkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  lojixPackage = inputs.lojix.packages.${system}.default;
  configuration = lib.nixosSystem {
    inherit system;
    specialArgs = {
      inherit inputs;
      horizon = {
        node = { };
      };
    };
    modules = [
      ../../modules/nixos/lojix.nix
      {
        system.stateVersion = "26.05";
        networking.hostName = "roundtrip-check";
        users.groups.lojix-fixture = { };
        users.users.lojix-fixture = {
          isSystemUser = true;
          group = "lojix-fixture";
        };
        services.lojix = {
          enable = true;
          package = lojixPackage;
          user = "lojix-fixture";
          group = "lojix-fixture";
          stateDirectoryPath = "/var/lib/lojix-fixture";
          runtimeDirectoryPath = "/run/lojix-fixture";
          nexusHost = "fixture-nexus";
          # Paths with systemd specifiers, a quote and a closing guillemet:
          # they must reach the Nexus as one string each.
          targetTools = {
            loginctl = "/target/profile/bin/loginctl";
            systemdRun = "/target/with..separators/systemd-run";
            bash = "/target/user's %n/back\\slash/closing» glyph/bash";
          };
        };
      }
    ];
  };

  lojixService = configuration.config.systemd.services.lojix;
  resetService = configuration.config.systemd.services.lojix-reset-store;
  seedService = configuration.config.systemd.services.lojix-target-tools;
  settings = configuration.config.services.lojix;
  resetWriterCommand = builtins.elemAt resetService.serviceConfig.ExecStartPre 0;
  # The two directories the module declares it owns. A whole NixOS system
  # carries many other tmpfiles rules, so this names ours rather than counting
  # everything.
  expectedTmpfilesRules = [
    "d ${settings.stateDirectoryPath} 0750 ${settings.user} ${settings.group} -"
    "d ${settings.runtimeDirectoryPath} 0750 ${settings.user} ${settings.group} -"
  ];
  resetConfigurationRequest = "ConfigurationWriteRequest.{${settings.ordinarySocketPath} ${toString settings.ordinarySocketMode} ${settings.ownerSocketPath} ${toString settings.ownerSocketMode} ${settings.stateDirectoryPath} ${settings.storePath} ${settings.nexusHost} NoTestDefaults ${settings.resetConfigurationPath}}";
  roundtripRequest = "ConfigurationWriteRequest.{${settings.ordinarySocketPath} ${toString settings.ordinarySocketMode} ${settings.ownerSocketPath} ${toString settings.ownerSocketMode} ${settings.stateDirectoryPath} ${settings.storePath} ${settings.nexusHost} NoTestDefaults reset-configuration.rkyv}";
in
assert (resetService.wantedBy or [ ]) == [ ];
assert lib.all (
  rule: builtins.elem rule configuration.config.systemd.tmpfiles.rules
) expectedTmpfilesRules;
assert !(builtins.hasAttr "effectTimeoutSeconds" settings);
# The Nexus takes no argument and no pre-start. Both are asserted at evaluation
# so a reintroduced argument cannot reach a build.
assert lojixService.serviceConfig.ExecStart == "${lojixPackage}/bin/lojix-nexus";
assert (lojixService.serviceConfig.ExecStartPre or [ ]) == [ ];
assert (lojixService.serviceConfig.ExecStartPost or [ ]) == [ ];
# The Nexus says when it is ready; the owner socket is not in its environment.
assert lojixService.serviceConfig.Type == "notify";
assert !(lojixService.environment ? LOJIX_OWNER_SOCKET);
assert !(builtins.elem pkgs.bash lojixService.path);
assert seedService.wantedBy == [ "lojix.service" ];
assert seedService.after == [ "lojix.service" ];
assert seedService.partOf == [ "lojix.service" ];
assert seedService.serviceConfig.Type == "oneshot";
assert seedService.serviceConfig.RemainAfterExit;
assert seedService.serviceConfig.User == settings.user;
assert seedService.serviceConfig.Group == settings.group;
assert seedService.environment.LOJIX_OWNER_SOCKET == settings.ownerSocketPath;
pkgs.runCommand "lojix-nexus-service" { } ''
  set -eu

  test ${toString (builtins.length resetService.serviceConfig.ExecStartPre)} = 1
  test ${toString (builtins.length resetService.conflicts)} = 1
  test ${lib.escapeShellArg (builtins.elemAt resetService.conflicts 0)} = lojix.service
  test ${lib.escapeShellArg resetService.serviceConfig.ExecStart} = \
    ${lib.escapeShellArg "${lojixPackage}/bin/lojix-reset-store ResetStore"}
  test ${lib.escapeShellArg resetService.environment.LOJIX_CONFIGURATION} = \
    ${lib.escapeShellArg settings.resetConfigurationPath}
  test ${lib.escapeShellArg resetWriterCommand} = \
    ${lib.escapeShellArg "${lojixPackage}/bin/lojix-write-configuration ${lib.escapeShellArg resetConfigurationRequest}"}
  test ${lib.escapeShellArg configuration.config.environment.variables.LOJIX_ORDINARY_SOCKET} = \
    ${lib.escapeShellArg settings.ordinarySocketPath}
  test ${lib.escapeShellArg configuration.config.environment.variables.LOJIX_OWNER_SOCKET} = \
    ${lib.escapeShellArg settings.ownerSocketPath}

  ${lojixPackage}/bin/lojix-write-configuration ${lib.escapeShellArg roundtripRequest} \
    | grep -F 'ConfigurationWritten.{'
  test -s reset-configuration.rkyv

  # Run the seeding script on a private Nexus: the three paths, specifiers and
  # shell or datom syntax among them, are stored as written.
  export XDG_STATE_HOME="$TMPDIR/state" XDG_RUNTIME_DIR="$TMPDIR/run"
  export LOJIX_OWNER_SOCKET="$XDG_RUNTIME_DIR/lojix/meta.sock"
  mkdir -p "$XDG_RUNTIME_DIR/lojix"
  ${lojixPackage}/bin/lojix-nexus &
  nexus=$!
  trap 'kill "$nexus"; wait "$nexus" || true' EXIT
  for _ in $(seq 100); do
    test -S "$LOJIX_OWNER_SOCKET" && break
    sleep 0.1
  done
  ${seedService.serviceConfig.ExecStart}
  test "$(${lojixPackage}/bin/lojix-meta ReadTargetTools)" = \
    ${lib.escapeShellArg "TargetToolsRead.{ Some./target/profile/bin/loginctl Some.«/target/with..separators/systemd-run» Some.«/target/user's %n/back\\slash/closing\\» glyph/bash» }"}

  touch "$out"
''
