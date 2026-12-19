# OpenCode for testing, on a node with the openCodeTesting capability.
#
# The owner's OpenCode server (API and web UI) listens on loopback alone,
# behind its password. Tailscale Serve carries it to the tailnet as plain
# HTTP on the same port: the tailnet is the only route in, WireGuard its
# encryption, and Funnel is never enabled. The Serve entry is set when its
# unit starts and removed when it stops, so the declaration is the whole of it.
{
  config,
  lib,
  pkgs,
  horizon,
  inputs,
  ...
}:

let
  cfg = config.criomos.openCodeTesting;
  nodeServices = import ../../nix-helpers/node-services.nix { inherit lib; };
  enabled = nodeServices.has horizon.node.capabilities "openCodeTesting";
  # The user who runs the node's OpenCode server and owns its password.
  owner = (nodeServices.payload horizon.node.capabilities "openCodeTesting").owner;
  secretName = "opencodeServerPassword";
  secretAvailable = inputs.secrets.sopsFiles ? ${secretName};
  inherit (lib.importJSON ../../data/config/opencode-testing/endpoint.json) listenAddress port;
  localUrl = "http://${listenAddress}:${toString port}";
  serverConfig = builtins.toJSON { share = "disabled"; };
  serve = pkgs.writeShellScript "opencode-serve" ''
    set -euo pipefail
    IFS= read -r OPENCODE_SERVER_PASSWORD < "$CREDENTIALS_DIRECTORY/opencode-server-password"
    export OPENCODE_SERVER_PASSWORD
    exec ${pkgs.opencode}/bin/opencode serve --hostname ${listenAddress} --port ${toString port}
  '';

  tailscale = lib.getExe' config.services.tailscale.package "tailscale";
  jq = lib.getExe pkgs.jq;
  sleep = lib.getExe' pkgs.coreutils "sleep";
  tailnetServe = pkgs.writeShellScript "opencode-tailnet-serve" ''
    set -euo pipefail
    # The daemon can accept status requests before it has a running backend.
    # Stay in the same start job; systemd bounds the entire one-shot.
    previous=
    while :; do
      state=$(${tailscale} status --json --peers=false | ${jq} -er '.BackendState | strings') || state=unavailable
      if [ "$state" = Running ]; then
        break
      fi
      if [ "$state" != "$previous" ]; then
        echo "opencode-tailnet-serve: waiting for Tailscale (backend: $state)"
        previous=$state
      fi
      ${sleep} ${toString cfg.tailnetServePollSeconds}
    done
    ${tailscale} serve --bg --yes --http=${toString port} ${localUrl}
    # Funnel would carry the server past the tailnet; refuse any.
    funnel=$(${tailscale} serve status --json | ${jq} -r '.AllowFunnel // {} | length')
    if [ "$funnel" != 0 ]; then
      echo "opencode-tailnet-serve: Funnel is enabled; refusing to serve"
      ${tailscale} serve --http=${toString port} off
      exit 1
    fi
  '';
in
{
  options.criomos.openCodeTesting = {
    enable = lib.mkEnableOption "OpenCode CLI for testing";
    tailnetServePollSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "Seconds between Tailscale backend readiness probes.";
    };
    tailnetServeStartTimeout = lib.mkOption {
      type = lib.types.str;
      default = "60s";
      description = "Systemd deadline for the Tailscale backend and installation of the Serve mapping.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      environment.systemPackages = [ pkgs.opencode ];
    })
    (lib.mkIf enabled {
      assertions = [
        {
          assertion = secretAvailable;
          message = "OpenCode testing requires inputs.secrets.sopsFiles.${secretName}";
        }
        {
          assertion = config.services.tailscale.enable;
          message = "OpenCode testing is served by Tailscale Serve, so the node must be a tailnet client";
        }
      ];
      criomos.openCodeTesting.enable = true;
      sops.secrets.${secretName} = {
        format = "binary";
        sopsFile = inputs.secrets.sopsFiles.${secretName};
        inherit owner;
        mode = "0400";
      };
      systemd.user.services.opencode = {
        description = "OpenCode server";
        wantedBy = [ "default.target" ];
        unitConfig.ConditionUser = owner;
        environment.OPENCODE_CONFIG_CONTENT = serverConfig;
        serviceConfig = {
          LoadCredential = [ "opencode-server-password:${config.sops.secrets.${secretName}.path}" ];
          ExecStart = serve;
          Restart = "on-failure";
          RestartSec = "5s";
        };
      };
      systemd.services.opencode-tailnet-serve = {
        description = "Serve the OpenCode server to the tailnet";
        wantedBy = [ "multi-user.target" ];
        wants = [ "tailscaled.service" ];
        after = [
          "tailscaled.service"
          "tailnet-enroll.service"
        ];
        startLimitIntervalSec = 0;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = cfg.tailnetServeStartTimeout;
          ExecStart = tailnetServe;
          ExecStop = "${tailscale} serve --http=${toString port} off";
          Restart = "on-failure";
          RestartSec = "30s";
        };
      };
    })
  ];
}
