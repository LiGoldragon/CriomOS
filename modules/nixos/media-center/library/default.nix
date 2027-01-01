{
  lib,
  pkgs,
  settings,
  policy,
  kodi,
}:
let
  profile = "${settings.home}/.kodi";
  configuration = pkgs.writeText "media-center-library.json" (
    builtins.toJSON (
      policy
      // {
        inherit (settings) localPort userName;
        inbox = "${settings.home}/${policy.inbox}";
        library = "${settings.home}/${policy.library}";
        work = "${settings.home}/${policy.work}";
        databaseDirectory = "${profile}/userdata/Database";
        kodiLogDirectory = "${profile}/temp";
        kodiSend = lib.getExe' kodi "kodi-send";
      }
    )
  );
  command =
    name: mode:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = [
        pkgs.coreutils
        pkgs.inotify-tools
        pkgs.nodejs
      ];
      text = ''
        exec node --disable-warning=ExperimentalWarning ${./.}/library.mjs ${configuration} ${mode} "$@"
      '';
    };
in
{
  submit = command "media-center-add" "submit";
  service = command "media-center-library" "serve";
  seed = command "media-center-seed" "seed";
  migrate = command "media-center-migrate" "migrate";
}
