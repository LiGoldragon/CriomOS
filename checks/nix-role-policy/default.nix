{ inputs, pkgs, ... }:

let
  inherit (inputs.nixpkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  bool = value: if value then "true" else "false";

  baseNode = {
    behavesAs.center = false;
    buildCores = 2;
    builderConfigs = [ ];
    cacheUrls = [ ];
    dispatchersSshPublicKeys = [ ];
    isDispatcher = false;
    isNixCache = false;
    isRemoteNixBuilder = false;
    size = "Min";
  };

  serviceNode = baseNode // {
    behavesAs.center = true;
    buildCores = 8;
    builderConfigs = [
      {
        hostName = "builder.example";
        sshUser = "nix-ssh";
        sshKey = "/etc/ssh/ssh_host_ed25519_key";
        # The live horizon projection (horizon-rs BuilderConfig::from_node)
        # emits only `big-parallel` + `kvm` for a non-edge builder; it does not
        # add `nixos-test`. Mirror that real input here so the assertion below
        # proves the builder module supplies the missing `nixos-test`.
        supportedFeatures = [
          "big-parallel"
          "kvm"
        ];
        system = "X86_64Linux";
        systems = [ "X86_64Linux" ];
        maxJobs = 4;
        publicHostKey = "ssh-ed25519 AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
        publicHostKeyLine = "builder.example ssh-ed25519 AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
      }
    ];
    cacheUrls = [ "http://nix.cache.example" ];
    dispatchersSshPublicKeys = [
      "ssh-ed25519 BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
    ];
    isDispatcher = true;
    isNixCache = true;
    isRemoteNixBuilder = true;
    size = "Large";
  };

  headroom = {
    low = 40;
    high = 80;
  };
  collectingBaseNode = baseNode // {
    inherit headroom;
  };
  collectingServiceNode = serviceNode // {
    inherit headroom;
  };

  edgeBuilderNode = serviceNode // {
    behavesAs.center = false;
    buildCores = 1;
    maxJobs = 12;
  };

  configurationFor =
    node:
    lib.nixosSystem {
      inherit system;
      specialArgs = {
        # A cache node's signing key comes from the cluster secrets; the
        # check gives it a placeholder sops file, never decrypted here.
        inputs = inputs // {
          secrets.sopsFiles.nixCacheSigningKey = builtins.toFile "nixCacheSigningKey.sops" "";
        };
        horizon = {
          trustedBuildPublicKeys = [ "cache.example:CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC" ];
          inherit node;
        };
      };
      modules = [
        ../../modules/nixos/nix/default.nix
        inputs.sops-nix.nixosModules.sops
        { system.stateVersion = "26.05"; }
      ];
    };

  baseConfiguration = (configurationFor baseNode).config;
  serviceConfiguration = (configurationFor serviceNode).config;
  edgeBuilderConfiguration = (configurationFor edgeBuilderNode).config;

  collectingBaseConfiguration = (configurationFor collectingBaseNode).config;
  collectingServiceConfiguration = (configurationFor collectingServiceNode).config;

  baseExtraOptions = baseConfiguration.nix.extraOptions;
  serviceExtraOptions = serviceConfiguration.nix.extraOptions;

  collection = lib.importJSON ../../modules/nixos/nix/store-collection.json;
  collects = configuration: builtins.hasAttr collection.collectorUnit configuration.systemd.services;
  warnsOfNoHeadroom = configuration: builtins.elem collection.absentHeadroomWarning configuration.warnings;
  editsRegistry =
    configuration:
    builtins.any (
      package: (package.name or "") == collection.registryCommand
    ) configuration.environment.systemPackages;
  recordsBuilds = configuration: (configuration.nix.settings.post-build-hook or null) != null;
in
pkgs.runCommand "nix-role-policy" { } ''
  set -eu

  test ${lib.escapeShellArg (bool (builtins.hasAttr "nixdev" baseConfiguration.users.groups))} = true
  test ${lib.escapeShellArg (toString baseConfiguration.nix.settings.cores)} = 2
  test ${lib.escapeShellArg (toString baseConfiguration.nix.settings.max-jobs)} = 0
  test ${lib.escapeShellArg (bool baseConfiguration.nix.settings.auto-optimise-store)} = true
  test ${lib.escapeShellArg (bool baseConfiguration.nix.gc.automatic)} = false
  test ${lib.escapeShellArg (bool baseConfiguration.nix.sshServe.enable)} = false
  test ${lib.escapeShellArg (bool baseConfiguration.nix.distributedBuilds)} = false
  test ${lib.escapeShellArg (bool baseConfiguration.services.harmonia.cache.enable)} = false
  test ${lib.escapeShellArg (builtins.toJSON baseConfiguration.nix.buildMachines)} = '[]'

  test ${lib.escapeShellArg (toString edgeBuilderConfiguration.nix.settings.cores)} = 2
  test ${lib.escapeShellArg (toString edgeBuilderConfiguration.nix.settings.max-jobs)} = 0

  test ${lib.escapeShellArg (bool edgeBuilderConfiguration.nix.sshServe.enable)} = false
  test ${
    lib.escapeShellArg (
      bool (builtins.any (entry: !entry.assertion) edgeBuilderConfiguration.assertions)
    )
  } = true

  test ${lib.escapeShellArg (toString serviceConfiguration.nix.settings.cores)} = 8
  test ${lib.escapeShellArg (toString serviceConfiguration.nix.settings.max-jobs)} = 4
  test ${lib.escapeShellArg (bool serviceConfiguration.nix.settings.builders-use-substitutes)} = true
  test ${lib.escapeShellArg (bool serviceConfiguration.nix.sshServe.enable)} = true
  test ${lib.escapeShellArg (bool serviceConfiguration.nix.distributedBuilds)} = true
  test ${lib.escapeShellArg (toString (builtins.length serviceConfiguration.nix.buildMachines))} = 1
  test ${lib.escapeShellArg (builtins.elemAt serviceConfiguration.nix.buildMachines 0).system} = ${lib.escapeShellArg system}
  test ${lib.escapeShellArg (builtins.toJSON (builtins.elemAt serviceConfiguration.nix.buildMachines 0).systems)} = ${
    lib.escapeShellArg (builtins.toJSON [ system ])
  }
  # A kvm builder must also advertise `nixos-test`, added by the builder module
  # so `runNixOSTest` (requiredSystemFeatures = [ "kvm" "nixos-test" ]) schedules
  # remotely instead of falling back to the QEMU-forbidden dispatcher.
  test ${lib.escapeShellArg (builtins.toJSON (builtins.elemAt serviceConfiguration.nix.buildMachines 0).supportedFeatures)} = ${
    lib.escapeShellArg (
      builtins.toJSON [
        "big-parallel"
        "kvm"
        "nixos-test"
      ]
    )
  }
  test ${lib.escapeShellArg (bool (builtins.hasAttr "builder.example" serviceConfiguration.programs.ssh.knownHosts))} = true
  test ${lib.escapeShellArg (bool serviceConfiguration.services.harmonia.cache.enable)} = true
  test ${lib.escapeShellArg serviceConfiguration.services.harmonia.cache.settings.bind} = '[::]:80'
  test ${lib.escapeShellArg (toString serviceConfiguration.services.harmonia.cache.settings.priority)} = 30
  test ${lib.escapeShellArg (builtins.toJSON serviceConfiguration.services.harmonia.cache.signKeyPaths)} = '["/run/secrets/nixCacheSigningKey"]'
  test ${lib.escapeShellArg (bool (builtins.elem "harmonia" serviceConfiguration.nix.settings.allowed-users))} = true
  test ${lib.escapeShellArg (bool (builtins.elem 80 serviceConfiguration.networking.firewall.allowedTCPPorts))} = true

  printf '%s' ${lib.escapeShellArg baseExtraOptions} | grep -F 'flake-registry ='
  printf '%s' ${lib.escapeShellArg baseExtraOptions} | grep -F 'experimental-features = nix-command flakes recursive-nix'
  # Retention follows role: only the builder keeps derivations, and no node
  # keeps outputs by rule.
  printf '%s' ${lib.escapeShellArg baseExtraOptions} | grep -F 'keep-derivations = false'
  printf '%s' ${lib.escapeShellArg baseExtraOptions} | grep -F 'keep-outputs = false'
  printf '%s' ${lib.escapeShellArg serviceExtraOptions} | grep -F 'keep-derivations = true'
  printf '%s' ${lib.escapeShellArg serviceExtraOptions} | grep -F 'keep-outputs = false'

  # A node with no Headroom collects nothing, and evaluation says so. The
  # builder carries the registry's editor whether or not it collects.
  test ${lib.escapeShellArg (bool (collects baseConfiguration))} = false
  test ${lib.escapeShellArg (bool (warnsOfNoHeadroom baseConfiguration))} = true
  test ${lib.escapeShellArg (bool (editsRegistry baseConfiguration))} = false
  test ${lib.escapeShellArg (bool (collects serviceConfiguration))} = false
  test ${lib.escapeShellArg (bool (editsRegistry serviceConfiguration))} = true
  test ${lib.escapeShellArg (bool (recordsBuilds serviceConfiguration))} = false

  # A node with Headroom collects, started by a write to Nix's database. Only
  # the builder records its builds.
  test ${lib.escapeShellArg (bool (collects collectingBaseConfiguration))} = true
  test ${lib.escapeShellArg (bool (warnsOfNoHeadroom collectingBaseConfiguration))} = false
  test ${lib.escapeShellArg collectingBaseConfiguration.systemd.paths.${collection.collectorUnit}.pathConfig.PathModified} = ${lib.escapeShellArg collection.database}
  test ${lib.escapeShellArg (bool (recordsBuilds collectingBaseConfiguration))} = false
  test ${lib.escapeShellArg (bool (editsRegistry collectingBaseConfiguration))} = false
  test ${lib.escapeShellArg (bool (collects collectingServiceConfiguration))} = true
  test ${lib.escapeShellArg (bool (recordsBuilds collectingServiceConfiguration))} = true

  touch "$out"
''
