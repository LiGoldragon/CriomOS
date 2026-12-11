{ inputs, pkgs, ... }:

let
  inherit (inputs.nixpkgs) lib;

  # The module reads the Horizon projection and the secrets input as module
  # arguments, so the fixture supplies them as specialArgs; a node without
  # the capability is the default.
  defaultNode = {
    behavesAs.openCodeTesting = false;
    capabilities = [ ];
  };

  configurationFor =
    {
      node ? defaultNode,
      sopsFiles ? { },
      settings ? { },
    }:
    lib.nixosSystem {
      inherit pkgs;
      specialArgs = {
        horizon.node = node;
        inputs.secrets.sopsFiles = sopsFiles;
      };
      modules = [
        ../../modules/nixos/testing/opencode.nix
        {
          options.sops.secrets = lib.mkOption {
            type = lib.types.attrsOf (
              lib.types.submodule {
                freeformType = lib.types.attrsOf lib.types.anything;
                options.path = lib.mkOption {
                  type = lib.types.str;
                  default = "/run/secrets/opencodeServerPassword";
                };
              }
            );
            default = { };
          };
        }
        { system.stateVersion = "26.05"; }
        settings
      ];
    };

  packagesFor = settings: (configurationFor settings).config.environment.systemPackages;
  hasOpenCode = settings: lib.elem pkgs.opencode (packagesFor settings);
  serviceFor = settings: (configurationFor settings).config.systemd.user.services.opencode;
  tailnetServeFor =
    settings: (configurationFor settings).config.systemd.services.opencode-tailnet-serve;
  enabledSettings = {
    node = {
      behavesAs.openCodeTesting = true;
      capabilities = [ { kind = "openCodeTesting"; owner = "example-user"; } ];
    };
    sopsFiles.opencodeServerPassword = "/dev/null";
    settings.services.tailscale.enable = true;
  };
  serveText = (serviceFor enabledSettings).serviceConfig.ExecStart.text;
  tailnetServeText = (tailnetServeFor enabledSettings).serviceConfig.ExecStart.text;
in
assert lib.assertMsg (!(hasOpenCode { })) "OpenCode testing must be disabled by default";
assert lib.assertMsg (hasOpenCode {
  settings.criomos.testing.opencode.enable = true;
}) "Enabling OpenCode testing must install pkgs.opencode";
assert lib.assertMsg (hasOpenCode enabledSettings) "OpenCode capability must install pkgs.opencode";
assert lib.assertMsg (
  (serviceFor enabledSettings).environment.OPENCODE_CONFIG_CONTENT == ''{"share":"disabled"}''
) "OpenCode server must disable sharing without replacing user configuration";
assert lib.assertMsg (
  (serviceFor enabledSettings).serviceConfig.LoadCredential == [
    "opencode-server-password:/run/secrets/opencodeServerPassword"
  ]
) "OpenCode server must receive its password through LoadCredential";
assert lib.assertMsg (
  lib.hasInfix "serve --hostname 127.0.0.1 --port 4096" serveText
) "OpenCode server must listen on loopback alone";
assert lib.assertMsg (
  lib.hasInfix "serve --bg --yes --http=4096 http://127.0.0.1:4096" tailnetServeText
) "Tailscale Serve must carry the loopback server to the tailnet as HTTP";
assert lib.assertMsg (
  !(lib.hasInfix "tailscale funnel" tailnetServeText) && lib.hasInfix ".AllowFunnel" tailnetServeText
) "Tailscale Serve must never enable Funnel, and must refuse to serve beside one";
assert lib.assertMsg (
  (tailnetServeFor enabledSettings).serviceConfig.ExecStop
  == "${lib.getExe' pkgs.tailscale "tailscale"} serve --http=4096 off"
) "Stopping the Serve unit must remove its Serve entry";
pkgs.runCommand "opencode-testing-policy" { } ''
  touch "$out"
''
