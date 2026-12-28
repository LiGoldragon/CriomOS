{
  config,
  lib,
  pkgs,
  horizon,
  ...
}:
let
  mounts = lib.concatMap (
    user: map (mount: mount // { inherit (user) name; }) (user.localMounts or [ ])
  ) horizon.users;
  mountHelper = lib.getExe' (import ../../packages/local-mounts { inherit pkgs; }) "local-mount";
  unitName =
    mount: "local-mount-${builtins.substring 0 32 (builtins.hashString "sha256" mount.destination)}";
  byUnit =
    makeUnit:
    builtins.listToAttrs (map (mount: lib.nameValuePair (unitName mount) (makeUnit mount)) mounts);
  readyPaths = mount: [
    mount.source
    (dirOf mount.destination)
  ];
  unitPath = builtins.replaceStrings [ "%" ] [ "%%" ];
in
{
  systemd.paths = byUnit (mount: {
    description = "Watch prerequisites for the local mount at ${mount.destination}";
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = map unitPath (readyPaths mount);
  });

  systemd.services = byUnit (
    mount:
    let
      account = config.users.users.${mount.name};
      runtime = unitName mount;
      paths = lib.escapeShellArgs [
        account.home
        mount.destination
      ];
      access = if mount.writable then "ReadWrite" else "ReadOnly";
    in
    {
      description = "Bind ${mount.source} at ${mount.destination}";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      # A helper update must not detach a bind during a system switch.
      # The replacement helper is used when this service next starts.
      restartIfChanged = false;
      unitConfig.ConditionPathIsDirectory = map unitPath (readyPaths mount);
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        ExecStart = pkgs.writeShellScript runtime ''
          exec ${mountHelper} attach ${paths} "$RUNTIME_DIRECTORY/mount-id" ${
            lib.escapeShellArgs [
              mount.source
              account.name
              access
            ]
          }
        '';
        ExecStop = pkgs.writeShellScript runtime ''
          exec ${mountHelper} detach ${paths} "$RUNTIME_DIRECTORY/mount-id"
        '';
      };
    }
  );
}
