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
  managedDirectories = lib.unique [
    cfg.stateDirectoryPath
    cfg.runtimeDirectoryPath
  ];

  # The Nexus starts with no arguments and self-configures: it opens its own
  # Matrix store at the built-in location, persists the built-in configuration on
  # a fresh store, and resumes the persisted configuration on a populated one.
  # Target-tool seeding leaves that configuration and authority alone. The values below are the
  # Nexus's own built-in defaults restated so that CriomOS's environment
  # variables, tmpfiles ownership and reset unit name exactly what the Nexus
  # opens; `checks/lojix-nexus-start` witnesses the agreement at runtime.
  nexusCommand = "${cfg.package}/bin/lojix-nexus";
  # The service user's logind runtime directory, read at start from the
  # account the unit runs as.
  serviceUserRuntime = "/run/user/$(${pkgs.coreutils}/bin/id -u)";
  serviceUserGpgAgentSocket = "${serviceUserRuntime}/gnupg/S.gpg-agent.ssh";
  serviceUserGpgAgent = cfg.sshAuthSocket != null && cfg.sshAuthSocket.mode == "service-user-gpg-agent";
  # The bus alone is given, not XDG_RUNTIME_DIR: the Nexus binds its sockets
  # under XDG_RUNTIME_DIR when it is set. A transient user unit started over
  # this bus receives XDG_RUNTIME_DIR from the user manager itself.
  serviceUserBus = cfg.userBus == "service-user";
  serviceUserWrapper = pkgs.writeShellScript "lojix-nexus-service-user" (
    lib.optionalString serviceUserGpgAgent ''
      export SSH_AUTH_SOCK=${serviceUserGpgAgentSocket}
    ''
    + lib.optionalString serviceUserBus ''
      export DBUS_SESSION_BUS_ADDRESS=unix:path=${serviceUserRuntime}/bus
    ''
    + ''
      exec ${nexusCommand}
    ''
  );
  nexusExecStart = if serviceUserGpgAgent || serviceUserBus then "${serviceUserWrapper}" else nexusCommand;

  # A datom string for a path: wrapped in guillemets, with `\` written `\\` and
  # `»` written `\»`, so any path is one string. Each setting is sent to the
  # owner socket as one shell argument, never as systemd command-line text.
  datomString =
    value:
    "«" + lib.replaceStrings [ "\\" "»" ] [ "\\\\" "\\»" ] value + "»";
  targetToolSettings = [
    {
      variant = "Loginctl";
      path = cfg.targetTools.loginctl;
    }
    {
      variant = "SystemdRun";
      path = cfg.targetTools.systemdRun;
    }
    {
      variant = "Bash";
      path = cfg.targetTools.bash;
    }
  ];
  lojixMeta = "${cfg.package}/bin/lojix-meta";
  # Writes the three target tools through the owner socket once the Nexus has
  # said it is ready, one write each, and confirms them by reading them back.
  # Only the three tool fields are written; no general Configure, so ordinary
  # authority is left as it is. Each write is answered TargetToolSet with all
  # three tools as stored, and no request unsets a tool, so three such answers
  # mean every tool holds its configured value; the readback, read-only, must
  # equal the last answer, so nothing wrote between. The text is compared
  # whole and never searched.
  seedTargetTools = pkgs.writeShellScript "lojix-target-tools-seed" ''
    set -eu
    last_set=
    ${lib.concatMapStringsSep "\n" (setting: ''
      reply=$(${lojixMeta} ${
        lib.escapeShellArg "SetTargetTool.${setting.variant}.${datomString setting.path}"
      })
      case "$reply" in
        TargetToolSet.*) last_set=''${reply#TargetToolSet.} ;;
        *)
          echo "SetTargetTool.${setting.variant} was not answered TargetToolSet: $reply" >&2
          exit 1
          ;;
      esac
    '') targetToolSettings}
    read_back=$(${lojixMeta} ReadTargetTools)
    case "$read_back" in
      TargetToolsRead.*) ;;
      *)
        echo "ReadTargetTools was not answered TargetToolsRead: $read_back" >&2
        exit 1
        ;;
    esac
    if [ "''${read_back#TargetToolsRead.}" != "$last_set" ]; then
      echo "the stored target tools differ from the last TargetToolSet answer: $read_back, after $last_set" >&2
      exit 1
    fi
    echo "$read_back"
  '';
  targetToolPath =
    tool:
    mkOption {
      type = types.addCheck types.str (lib.hasPrefix "/");
      description = "Absolute path of ${tool} on the activation target, as the host running a command has it. Set by the owner after the Nexus is ready; this module has no default.";
    };

  # `lojix-reset-store` takes no path: it reads the exact store from a generated
  # startup archive named by LOJIX_CONFIGURATION. That archive is the reset
  # unit's own private input, written immediately before the reset and never
  # read by the Nexus.
  resetConfigurationRequest = "ConfigurationWriteRequest.{${cfg.ordinarySocketPath} ${toString cfg.ordinarySocketMode} ${cfg.ownerSocketPath} ${toString cfg.ownerSocketMode} ${cfg.stateDirectoryPath} ${cfg.storePath} ${cfg.nexusHost} NoTestDefaults ${cfg.resetConfigurationPath}}";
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

    targetTools = {
      loginctl = targetToolPath "loginctl";
      systemdRun = targetToolPath "systemd-run";
      bash = targetToolPath "bash";
    };

    stateDirectoryPath = mkOption {
      type = types.str;
      default = "/var/lib/lojix";
      description = ''
        Absolute directory the Nexus opens as its state base. This must equal
        the Nexus's own built-in state directory: the Nexus derives it from
        XDG_STATE_HOME or falls back to this path, and nothing here can change
        that choice. Changing it requires a matching Lojix change.
      '';
    };

    runtimeDirectoryPath = mkOption {
      type = types.str;
      default = "/run/lojix";
      description = ''
        Absolute directory the Nexus binds both sockets in. This must equal the
        Nexus's own built-in runtime directory: the Nexus derives it from
        XDG_RUNTIME_DIR or falls back to this path.
      '';
    };

    nexusHost = mkOption {
      type = types.str;
      description = "Explicit Nexus host identity used only for self-switch safety.";
    };

    storePath = mkOption {
      type = types.str;
      readOnly = true;
      default = "${cfg.stateDirectoryPath}/${cfg.package.storeFileName}";
      description = "The exact Matrix file the Nexus opens. Derived: the package carries the basename the Nexus opens.";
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

    environment.systemPackages = [ cfg.package ];
    environment.variables = {
      LOJIX_ORDINARY_SOCKET = cfg.ordinarySocketPath;
      LOJIX_OWNER_SOCKET = cfg.ownerSocketPath;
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
        ExecStart = nexusExecStart;
        Restart = "on-failure";
        RestartSec = "5s";
        UMask = "0077";
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
    };

    # The Nexus sends READY=1 once both sockets are bound, so this oneshot,
    # ordered after it, finds the owner socket answering. A restart of the
    # Nexus restarts it (partOf) and seeds again; a failure here fails only
    # this unit, and the Nexus keeps serving.
    systemd.services.lojix-target-tools = {
      description = "Seed the Lojix target tools through the owner socket";
      wantedBy = [ "lojix.service" ];
      after = [ "lojix.service" ];
      partOf = [ "lojix.service" ];
      environment.LOJIX_OWNER_SOCKET = cfg.ownerSocketPath;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.user;
        Group = cfg.group;
        ExecStart = "${seedTargetTools}";
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
    };

    # This service has no wantedBy relationship and is never part of Nexus
    # startup. Starting it manually stops the Nexus through Conflicts, writes
    # its own private archive naming the exact configured store, and passes one
    # pathless reset object. It recreates recognised pre-v5 Lojix stores,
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
