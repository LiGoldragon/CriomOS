# A second Kodi with its own home, video and virtual display. The browser uses
# Kodi's own HTTP server, not a mock or a CSS injection in DevTools.
{
  inputs,
  pkgs,
  lib,
  ...
}:
let
  inherit (inputs.criomos-lib.lib) constants;
  inherit (lib.importJSON ../../data/config/media-center/settings.json) home remote userName;
  stock = pkgs.kodi-wayland;
  unrecognized = pkgs.callPackage ../../packages/kodi-chorus {
    inherit pkgs;
    supportedVersion = "fixture-not-supported";
  };
  css = "share/kodi/addons/webinterface.default/themes/base/css/base.css";
  js = "share/kodi/addons/webinterface.default/js/kodi-webinterface.js";
  clip = pkgs.runCommand "chorus-fixture-video" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; } ''
    ffmpeg -loglevel error -f lavfi -i testsrc2=size=480x270:rate=24:duration=90 \
      -an -c:v libx264 -threads 2 -preset ultrafast -f matroska "$out"
  '';
in
pkgs.testers.runNixOSTest {
  name = "media-center-chorus";
  node.specialArgs = {
    inherit constants;
    inputs = inputs // {
      secrets.sopsFiles.${remote.passwordReference} =
        ../media-center/fixtures/mediaCenterRemotePassword.sops;
    };
    horizon.node = {
      behavesAs = {
        edge = false;
        mediaCenter = true;
      };
      capabilities = [
        {
          kind = "mediaCenter";
          startup = "Auxiliary";
        }
      ];
    };
  };
  nodes.machine = {
    imports = [
      inputs.sops-nix.nixosModules.sops
      ../../modules/nixos/media-center
    ];
    boot.kernelModules = [ "vkms" ];
    virtualisation = {
      memorySize = 4096;
      cores = 4;
      qemu.options = [ "-vga none" ];
    };
    services.pipewire = {
      enable = true;
      pulse.enable = true;
      wireplumber.enable = true;
    };
    systemd.services.${userName}.environment = {
      WLR_RENDERER = "pixman";
      WLR_LIBINPUT_NO_DEVICES = "1";
    };
    sops.age = {
      keyFile = "/run/media-center-fixture/age.key";
      sshKeyPaths = [ ];
    };
    sops.gnupg.sshKeyPaths = [ ];
    system.activationScripts.mediaCenterFixtureAgeKey.text = ''
      install -D -m 0400 ${../tailnet-enrollment/fixtures/age.key} /run/media-center-fixture/age.key
    '';
    system.activationScripts.setupSecrets.deps = [ "mediaCenterFixtureAgeKey" ];
    environment.systemPackages = [
      pkgs.chromium
      pkgs.curl
      pkgs.nodejs
    ];
    systemd.tmpfiles.rules = [ "C+ ${home}/Library/Videos/Signal-Study.mkv 0644 root root - ${clip}" ];
  };
  testScript = ''
    from datetime import timedelta
    import json
    import shlex

    origin = "http://127.0.0.1:${toString remote.port}"
    fixture_login = "${remote.userName}:fixture-password"
    curl = f"curl --fail --silent --show-error --max-time 10 --user {fixture_login}"
    movie = "${home}/Library/Videos/Signal-Study.mkv"

    def kodi(method, params=None):
        request = shlex.quote(json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}))
        result = json.loads(machine.succeed(f"{curl} -H 'Content-Type: application/json' --data {request} {origin}/jsonrpc"))
        assert "error" not in result, result
        return result["result"]

    machine.wait_for_unit("multi-user.target")
    machine.succeed("test -L ${unrecognized}/bin/kodi-standalone")
    machine.succeed("test -L ${unrecognized}/${css}; cmp ${stock}/${css} ${unrecognized}/${css}")
    machine.succeed("test -L ${unrecognized}/${js}; cmp ${stock}/${js} ${unrecognized}/${js}")
    machine.succeed("systemctl start ${userName}.service")
    machine.wait_until_succeeds(f"{curl} {origin}/ | grep -F 'Chorus 2'", timeout=150)
    machine.succeed(f"{curl} {origin}/themes/base/css/base.css > /tmp/chorus.css")
    machine.succeed("grep -F 'Supplemental palette for Chorus2' /tmp/chorus.css")
    machine.succeed("cmp -n $(wc -c < ${stock}/${css}) ${stock}/${css} /tmp/chorus.css")
    machine.succeed(f"install -d /tmp/chorus-evidence; test -f {shlex.quote(movie)}")
    kodi("Player.Open", {"item": {"file": movie}})
    machine.succeed(
        f"dbus-run-session -- node ${./browser.mjs} {origin} {fixture_login} /tmp/chorus-evidence {shlex.quote(movie)}",
        timeout=timedelta(seconds=160),
    )
    machine.copy_from_machine("/tmp/chorus-evidence")
  '';
}
