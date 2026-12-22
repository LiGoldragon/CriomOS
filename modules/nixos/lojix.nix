{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    optionalAttrs
    types
    ;
  cfg = config.services.lojix;
  isDotosAtom = value: builtins.match "^[A-Za-z0-9_./:@+?=&%,-]+$" value != null;
  exchange = builtins.fromJSON (builtins.readFile ../../data/config/lojix/exchange.json);
  storeStartup = builtins.fromJSON (builtins.readFile ../../data/config/lojix/store-startup.json);
  legacyReset = builtins.fromJSON (builtins.readFile ../../data/config/lojix/legacy-reset.json);
  legacyResetStorePath = "${cfg.stateDirectoryPath}/${legacyReset.storeFileName}";
  exchangeDatum = "{ ${toString cfg.frameProgressDeadlineMilliseconds} }";
  writerDatum =
    if cfg.predecessorWriter == null then "None" else "Some.${cfg.predecessorWriter}";
  targetTool = name: default: mkOption {
    type = types.addCheck types.str (path: lib.hasPrefix "/" path && isDotosAtom path);
    inherit default;
    description = "Absolute path of ${name} on the activation target.";
  };
  managedDirectories = lib.unique [
    cfg.stateDirectoryPath
    cfg.runtimeDirectoryPath
  ];

  # Launch directories locate the store and seed a fresh configuration.
  # An existing store retains its own desired configuration.
  nexusCommand = "${cfg.package}/bin/lojix-nexus";
  # The service user's logind runtime directory, read at start from the
  # account the unit runs as.
  serviceUserRuntime = "/run/user/$(${pkgs.coreutils}/bin/id -u)";
  serviceUserGpgAgentSocket = "${serviceUserRuntime}/gnupg/S.gpg-agent.ssh";
  serviceUserGpgAgent = cfg.sshAuthSocket != null && cfg.sshAuthSocket.mode == "service-user-gpg-agent";
  # A transient user unit started over this bus receives XDG_RUNTIME_DIR
  # from the user manager itself.
  serviceUserBus = cfg.userBus == "service-user";
  nexusLauncher = pkgs.writeShellScript "lojix-nexus-launcher" (
    lib.optionalString serviceUserGpgAgent ''
      export SSH_AUTH_SOCK=${serviceUserGpgAgentSocket}
    ''
    + lib.optionalString serviceUserBus ''
      export DBUS_SESSION_BUS_ADDRESS=unix:path=${serviceUserRuntime}/bus
    ''
    + ''
      case "''${NOTIFY_SOCKET-}" in
        "") readiness=None ;;
        @*) readiness="Some.Abstract.«''${NOTIFY_SOCKET#@}»" ;;
        *) readiness="Some.UnixPath.«$NOTIFY_SOCKET»" ;;
      esac
      unset NOTIFY_SOCKET
      exec ${lib.escapeShellArg nexusCommand} \
        "{ { ${cfg.runtimeDirectoryPath} ${cfg.stateDirectoryPath} } $readiness ${exchangeDatum} ${cfg.storeStartupDatum} }"
    ''
  );

  # The installed command paths also work outside a login shell. Callers may
  # select another socket explicitly; the exchange deadline is the same datum
  # used by the daemon.
  clientPackage = pkgs.symlinkJoin {
    name = "lojix-client-startup";
    paths = [ cfg.package ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram "$out/bin/lojix" \
        --set-default LOJIX_ORDINARY_SOCKET ${lib.escapeShellArg cfg.ordinarySocketPath} \
        --set LOJIX_EXCHANGE_STARTUP ${lib.escapeShellArg exchangeDatum}
      wrapProgram "$out/bin/lojix-meta" \
        --set-default LOJIX_OWNER_SOCKET ${lib.escapeShellArg cfg.ownerSocketPath} \
        --set LOJIX_EXCHANGE_STARTUP ${lib.escapeShellArg exchangeDatum}
    '';
  };

  # `lojix-reset-store` takes no path: it reads the exact store from a generated
  # startup archive named by LOJIX_CONFIGURATION. That archive is the reset
  # unit's own private input, written immediately before the reset and never
  # read by the Nexus.
  resetConfigurationRequest = "ConfigurationWriteRequest.{${cfg.ordinarySocketPath} ${toString cfg.ordinarySocketMode} ${cfg.ownerSocketPath} ${toString cfg.ownerSocketMode} ${cfg.stateDirectoryPath} ${legacyResetStorePath} ${cfg.nexusHost} NoTestDefaults ${cfg.resetConfigurationPath}}";
in
{
  options.services.lojix = {
    enable = mkEnableOption "the Lojix Nexus";

    package = mkOption {
      type = types.package;
      description = "The versioned Lojix package providing the Nexus, clients, writer, and reset primitive.";
    };

    user = mkOption {
      type = types.str;
      description = "Existing unprivileged account that owns the Lojix Nexus and store.";
    };

    group = mkOption {
      type = types.str;
      description = "Existing group used by the Lojix Nexus and owner socket.";
    };

    frameProgressDeadlineMilliseconds = mkOption {
      type = types.ints.positive;
      default = exchange.frameProgressDeadlineMilliseconds;
      description = "Positive write and in-progress frame deadline, in milliseconds, shared by the Nexus and both clients.";
    };

    predecessorWriter = mkOption {
      type = types.nullOr (types.enum [
        "Writer02620"
        "Writer0283.NoRetainedJobs"
        "Writer0283.Writer02620"
      ]);
      default = storeStartup.predecessorWriter;
      description = "Verified predecessor writer for a cutover activation; null for a current store.";
    };

    targetTools = {
      systemdRun = targetTool "systemd-run" storeStartup.targetTools.systemdRun;
      bash = targetTool "Bash" storeStartup.targetTools.bash;
    };

    storeStartupDatum = mkOption {
      type = types.str;
      readOnly = true;
      default = "Some.{ ${writerDatum} { ${cfg.targetTools.systemdRun} ${cfg.targetTools.bash} } }";
      description = "Exact daemon store startup input, reusable for a cold TrialOpen.";
    };

    stateDirectoryPath = mkOption {
      type = types.str;
      default = "/var/lib/lojix";
      description = "Absolute startup directory locating the Nexus store.";
    };

    runtimeDirectoryPath = mkOption {
      type = types.str;
      default = "/run/lojix";
      description = "Absolute startup directory seeding a fresh store's socket paths.";
    };

    nexusHost = mkOption {
      type = types.str;
      description = "Explicit Nexus host identity used only for self-switch safety.";
    };

    storePath = mkOption {
      type = types.str;
      readOnly = true;
      default = "${cfg.stateDirectoryPath}/${cfg.package.storeFileName}";
      description = "The Matrix file the Nexus opens. Its basename comes from the pinned Lojix source.";
    };

    ordinarySocketPath = mkOption {
      type = types.str;
      readOnly = true;
      default = "${cfg.runtimeDirectoryPath}/ordinary.sock";
      description = "The ordinary socket the Nexus binds. Derived; the Nexus fixes the basename.";
    };

    ownerSocketPath = mkOption {
      type = types.str;
      readOnly = true;
      default = "${cfg.runtimeDirectoryPath}/meta.sock";
      description = "The owner (meta) socket the Nexus binds. Derived; the Nexus fixes the basename.";
    };

    ordinarySocketMode = mkOption {
      type = types.ints.between 0 511;
      readOnly = true;
      default = 432;
      description = "The ordinary socket mode the Nexus applies (0o660). Restated for the reset archive.";
    };

    ownerSocketMode = mkOption {
      type = types.ints.between 0 504;
      readOnly = true;
      default = 384;
      description = "The owner socket mode the Nexus applies (0o600). Restated for the reset archive.";
    };

    resetConfigurationPath = mkOption {
      type = types.str;
      readOnly = true;
      default = "${cfg.stateDirectoryPath}/reset-configuration.rkyv";
      description = "Private generated archive naming the store for the manual reset unit.";
    };

    sshAuthSocket = mkOption {
      type = types.nullOr (
        types.submodule {
          options = {
            mode = mkOption {
              type = types.enum [
                "path"
                "service-user-gpg-agent"
              ];
              description = "Whether to use an explicit absolute SSH-agent socket path or the configured service user's GPG-agent socket.";
            };
            path = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Explicit absolute SSH-agent socket path when mode is path.";
            };
          };
        }
      );
      default = null;
      description = "Optional SSH-agent endpoint supplied to the Nexus.";
    };

    userBus = mkOption {
      type = types.enum [
        "none"
        "service-user"
      ];
      default = "none";
      description = ''
        The systemd user bus the Nexus holds. A local user-environment
        activation runs through `systemd-run --user`, which reaches the user
        manager only over this bus: `service-user` gives the Nexus the bus of
        the account it runs as, `none` gives it none.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.hasAttr cfg.user config.users.users;
        message = "services.lojix.user must name an existing user";
      }
      {
        assertion = builtins.hasAttr cfg.group config.users.groups;
        message = "services.lojix.group must name an existing group";
      }
      {
        assertion = lib.hasPrefix "/" cfg.stateDirectoryPath && lib.hasPrefix "/" cfg.runtimeDirectoryPath;
        message = "services.lojix state and runtime directories must be absolute";
      }
      {
        assertion =
          cfg.sshAuthSocket == null
          || (cfg.sshAuthSocket.mode == "service-user-gpg-agent" && cfg.sshAuthSocket.path == null)
          || (
            cfg.sshAuthSocket.mode == "path"
            && cfg.sshAuthSocket.path != null
            && lib.hasPrefix "/" cfg.sshAuthSocket.path
          );
        message = "services.lojix.sshAuthSocket must be service-user-gpg-agent or an explicit absolute path";
      }
      {
        assertion = lib.all (directory: directory != "/") managedDirectories;
        message = "services.lojix managed state and runtime directories must not be the filesystem root";
      }
      {
        assertion =
          lib.all isDotosAtom [
            cfg.ordinarySocketPath
            cfg.ownerSocketPath
            cfg.stateDirectoryPath
            cfg.storePath
            legacyResetStorePath
            cfg.resetConfigurationPath
            cfg.nexusHost
          ]
          && (
            cfg.sshAuthSocket == null
            || cfg.sshAuthSocket.mode == "service-user-gpg-agent"
            || isDotosAtom cfg.sshAuthSocket.path
          );
        message = "services.lojix paths and nexusHost must be nonempty DATOM atoms without whitespace or control syntax";
      }
    ];

    environment.systemPackages = [ clientPackage ];
    environment.variables = {
      LOJIX_ORDINARY_SOCKET = cfg.ordinarySocketPath;
      LOJIX_OWNER_SOCKET = cfg.ownerSocketPath;
      LOJIX_EXCHANGE_STARTUP = exchangeDatum;
    };

    systemd.tmpfiles.rules = map (
      directory: "d ${directory} 0750 ${cfg.user} ${cfg.group} -"
    ) managedDirectories;

    systemd.services.lojix = {
      description = "Lojix Nexus";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      path = [
        pkgs.coreutils
        pkgs.hostname
        pkgs.gitMinimal
        pkgs.nix
        pkgs.openssh
        pkgs.util-linux
      ];
      environment = optionalAttrs (cfg.sshAuthSocket != null && cfg.sshAuthSocket.mode == "path") {
        SSH_AUTH_SOCK = cfg.sshAuthSocket.path;
      };
      serviceConfig = {
        Type = "notify";
        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = cfg.stateDirectoryPath;
        ExecStart = "${nexusLauncher}";
        Restart = "on-failure";
        RestartSec = "5s";
        UMask = "0077";
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
    };

    # This service has no wantedBy relationship and is never part of Nexus
    # startup. Starting it manually stops the Nexus through Conflicts, writes
    # its own private archive naming the exact configured store, and passes one
    # pathless reset object. It targets the legacy Memory path, not Matrix,
    # and recreates recognised pre-v5 Lojix stores,
    # reports current v5 stores without touching their data, and never names or
    # touches a Spirit database.
    systemd.services.lojix-reset-store = {
      description = "Recreate the exact configured pre-v5 Lojix store";
      conflicts = [ "lojix.service" ];
      after = [ "lojix.service" ];
      environment = {
        LOJIX_CONFIGURATION = cfg.resetConfigurationPath;
      };
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = cfg.stateDirectoryPath;
        ExecStartPre = [
          "${cfg.package}/bin/lojix-write-configuration ${lib.escapeShellArg resetConfigurationRequest}"
        ];
        ExecStart = "${cfg.package}/bin/lojix-reset-store ResetStore";
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
    };
  };
}
