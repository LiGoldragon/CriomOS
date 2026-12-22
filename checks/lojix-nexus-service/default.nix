{ inputs, pkgs, ... }:

# Witness the launch datum and keep reset a separate manual effect.
let
  inherit (inputs.nixpkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  lojixPackage = inputs.lojix.packages.${system}.default;
  mkConfiguration = package: startup: lib.nixosSystem {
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
          inherit package;
          user = "lojix-fixture";
          group = "lojix-fixture";
          stateDirectoryPath = "/var/lib/lojix-fixture";
          runtimeDirectoryPath = "/run/lojix-fixture";
          nexusHost = "fixture-nexus";
        } // startup;
      }
    ];
  };

  configuration = mkConfiguration lojixPackage { };
  lojixService = configuration.config.systemd.services.lojix;
  resetService = configuration.config.systemd.services.lojix-reset-store;
  settings = configuration.config.services.lojix;
  resetWriterCommand = builtins.elemAt resetService.serviceConfig.ExecStartPre 0;
  # The two directories the module declares it owns. A whole NixOS system
  # carries many other tmpfiles rules, so this names ours rather than counting
  # everything.
  expectedTmpfilesRules = [
    "d ${settings.stateDirectoryPath} 0750 ${settings.user} ${settings.group} -"
    "d ${settings.runtimeDirectoryPath} 0750 ${settings.user} ${settings.group} -"
  ];
  legacyStorePath = "/var/lib/lojix-fixture/lojix.memory";
  resetConfigurationRequest = "ConfigurationWriteRequest.{${settings.ordinarySocketPath} ${toString settings.ordinarySocketMode} ${settings.ownerSocketPath} ${toString settings.ownerSocketMode} ${settings.stateDirectoryPath} ${legacyStorePath} ${settings.nexusHost} NoTestDefaults ${settings.resetConfigurationPath}}";
  roundtripRequest = lib.replaceStrings [ settings.resetConfigurationPath ] [ "reset-configuration.rkyv" ] resetConfigurationRequest;
  capturePackage = (pkgs.writeShellScriptBin "lojix-nexus" ''
    test "$#" -eq 1 && test -z "''${NOTIFY_SOCKET+x}" || exit 1
    printf '%s\n' "$1"
  '').overrideAttrs (_: {
    passthru = { inherit (lojixPackage) storeFileName; };
  });
  capture = (mkConfiguration capturePackage {
    frameProgressDeadlineMilliseconds = 4321;
    predecessorWriter = "Writer0283.Writer02620";
  }).config.systemd.services.lojix.serviceConfig.ExecStart;
  expectedLaunch = readiness:
    "{ { /run/lojix-fixture /var/lib/lojix-fixture } ${readiness} { 4321 } Some.{ Some.Writer0283.Writer02620 { /run/current-system/sw/bin/systemd-run /run/current-system/sw/bin/bash } } }";
in
assert (resetService.wantedBy or [ ]) == [ ];
assert lib.all (
  rule: builtins.elem rule configuration.config.systemd.tmpfiles.rules
) expectedTmpfilesRules;
assert !(builtins.hasAttr "effectTimeoutSeconds" settings);
assert lojixService.serviceConfig.Type == "notify";
assert settings.storePath == "/var/lib/lojix-fixture/lojix.matrix";
assert (lojixService.serviceConfig.ExecStartPre or [ ]) == [ ];
assert
  settings.storeStartupDatum
  == "Some.{ None { /run/current-system/sw/bin/systemd-run /run/current-system/sw/bin/bash } }";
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
  test ${lib.escapeShellArg configuration.config.environment.variables.LOJIX_EXCHANGE_STARTUP} = '{ 30000 }'

  test "$(env -u NOTIFY_SOCKET ${capture})" = ${lib.escapeShellArg (expectedLaunch "None")}
  test "$(NOTIFY_SOCKET=/run/fixture/notify ${capture})" = \
    ${lib.escapeShellArg (expectedLaunch "Some.UnixPath.«/run/fixture/notify»")}
  test "$(NOTIFY_SOCKET=@/fixture/notify ${capture})" = \
    ${lib.escapeShellArg (expectedLaunch "Some.Abstract.«/fixture/notify»")}

  ${lojixPackage}/bin/lojix-write-configuration ${lib.escapeShellArg roundtripRequest} \
    | grep -F 'ConfigurationWritten.{'
  test -s reset-configuration.rkyv

  touch "$out"
''
