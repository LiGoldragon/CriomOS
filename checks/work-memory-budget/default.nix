{ pkgs, ... }:
let
  machines = builtins.fromJSON (builtins.readFile ./machines.json);
  child = pkgs.writeShellScript "memory-guest-work" ''
    exec ${lib.getExe pkgs.python3} ${./allocate.py} "${lib.getExe' pkgs.coreutils "sleep"}" "$@"
  '';
  inherit (pkgs) lib;
  node = name: { ... }: {
    imports = [
      ../../modules/nixos/login-memory-budget
      ../../modules/nixos/work-memory-budget
    ];
    _module.args.horizon = (projection name).horizon;
    virtualisation.memorySize = 1280;
    services.openssh = {
      enable = true;
      authorizedKeysFiles = [ "/run/fixture-authorized/%u" ];
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
      };
    };
    users.users.worker = {
      isNormalUser = true;
      linger = true;
    };
    users.defaultUserShell = pkgs.zsh;
    programs.zsh.enable = true;
    systemd.user.services.fixture-flow = {
      wantedBy = [ "default.target" ];
      serviceConfig = {
        Slice = "app.slice";
        ExecStart = "${lib.getExe' pkgs.coreutils "sleep"} infinity";
      };
    };
  };
  projection = name: {
    horizon.node = {
      behavesAs.center = name == "serving";
      workMemoryBudget = machines.${name};
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "work-memory-budget";
  nodes.serving = node "serving";
  nodes.interactive = node "interactive";
  testScript = ''
    work = "${child}"
    import json
    policy = json.loads(${builtins.toJSON (builtins.toJSON machines)})
  '' + builtins.readFile ./trial.py;
}
