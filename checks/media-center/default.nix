# The node's MediaCenter capability (modules/nixos/media-center), in a VM with
# a screen and a sound card, on the network of a phone: Kodi is started by
# hand, receives music from another user, is steered over the
# network with its password, and is heard together with a player of another
# user, through the one sound server of the machine.
{ inputs, pkgs, ... }:

let
  inherit (inputs.nixpkgs) lib;
  inherit (inputs.criomos-lib.lib) constants;
  settings = lib.importJSON ../../data/config/media-center/settings.json;
  inherit (settings) home remote userName;
  volume = lib.importJSON ./fixtures/volume.json;
  password = "fixture-password";

  horizonFor = capabilities: {
    node = {
      inherit capabilities;
      behavesAs = {
        edge = false;
        mediaCenter = capabilities != [ ];
      };
    };
  };
  mediaCenter = startup: [
    {
      kind = "mediaCenter";
      inherit startup;
    }
  ];
  specialArgsFor = capabilities: {
    inherit constants;
    horizon = horizonFor capabilities;
    inputs = inputs // {
      secrets.sopsFiles.${remote.passwordReference} = ./fixtures/mediaCenterRemotePassword.sops;
    };
  };
  secrets = {
    imports = [ inputs.sops-nix.nixosModules.sops ];
    # sops-nix refuses a key in the store.
    sops.age.keyFile = "/run/media-center-fixture/age.key";
    sops.age.sshKeyPaths = [ ];
    sops.gnupg.sshKeyPaths = [ ];
    system.activationScripts.mediaCenterFixtureAgeKey.text = ''
      install -D -m 0400 ${../tailnet-enrollment/fixtures/age.key} /run/media-center-fixture/age.key
    '';
    system.activationScripts.setupSecrets.deps = [ "mediaCenterFixtureAgeKey" ];
  };

  configurationFor =
    capabilities:
    (lib.nixosSystem {
      inherit pkgs;
      specialArgs = specialArgsFor capabilities;
      modules = [
        inputs.nixpkgs.nixosModules.readOnlyPkgs
        ../../modules/nixos/media-center
        secrets
        { system.stateVersion = "26.05"; }
      ];
    }).config;
  resident = configurationFor (mediaCenter "Resident");
  none = configurationFor [ ];

  # As a video site gives them: Opus in WebM, naming no title.
  music = pkgs.runCommand "fixture-music" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; } ''
    mkdir -p "$out/Christmas"
    tone() {
      ffmpeg -loglevel error -f lavfi -i "sine=frequency=$1:duration=600" -c:a libopus -f webm "$2"
    }
    tone 440 "$out/Santoor ｜ मन \"one\" [0FBX0iRgP1s].webm"
    tone 330 "$out/Christmas/O Tannenbaum [zecu1Ooz4Y0].webm"
  '';
  another = "another";
  titles = [
    "O Tannenbaum"
    "Santoor ｜ मन 'one'"
  ];
in
assert lib.elem "graphical.target" resident.systemd.services.${userName}.wantedBy;
assert resident.systemd.defaultUnit == "graphical.target";
assert resident.systemd.services.${userName}.serviceConfig.Restart == "always";
assert !(none.systemd.services ? ${userName});
assert !(none.users.users ? ${userName});
assert !none.services.pipewire.systemWide;

pkgs.testers.runNixOSTest {
  name = "media-center";
  node.specialArgs = specialArgsFor (mediaCenter "Auxiliary");

  nodes.machine = {
    imports = [
      ../../modules/nixos/media-center
      secrets
    ];
    virtualisation = {
      memorySize = 3072;
      cores = 4;
      qemu.options = [
        "-vga none -device virtio-gpu-pci"
        "-audiodev none,id=none -device intel-hda -device hda-duplex,audiodev=none"
      ];
    };
    networking = {
      firewall.enable = false;
      nftables.enable = true;
      interfaces.eth1.ipv4.addresses = [
        {
          address = constants.network.lan.gateway;
          prefixLength = 24;
        }
      ];
    };
    # normalize.nix turns the sound server on.
    services.pipewire = {
      enable = true;
      alsa.enable = true;
      pulse.enable = true;
      wireplumber.enable = true;
    };
    users.users.${another} = {
      isNormalUser = true;
      extraGroups = [ "audio" ];
      linger = true;
    };
    systemd.tmpfiles.rules = [
      "C+ /home/${another}/Music 0755 ${another} users - ${music}"
      "f /home/${another}/private 0644 ${another} users - -"
    ];
    environment.systemPackages = [
      pkgs.jq
      pkgs.sqlite
      pkgs.curl
    ];
  };

  nodes.phone = {
    networking.interfaces.eth1.ipv4.addresses = [
      {
        address = "${constants.network.lan.subnetPrefix}.50";
        prefixLength = 24;
      }
    ];
    environment.systemPackages = [ pkgs.curl ];
  };

  testScript =
    { nodes, ... }:
    ''
      import json

      titles = json.loads(${builtins.toJSON (builtins.toJSON titles)})
      gateway = "${constants.network.lan.gateway}"
      elsewhere = "${nodes.machine.networking.primaryIPAddress}"
      port = ${toString remote.port}

      def request(host, method, params, password):
          body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
          return (
              f"curl --silent --show-error --fail --max-time 10 --user '${remote.userName}:{password}'"
              f" --header 'Content-Type: application/json' --data '{body}' http://{host}:{port}/jsonrpc"
          )

      def kodi(method, params={}):
          reply = json.loads(phone.succeed(request(gateway, method, params, "${password}")))
          assert "error" not in reply, reply
          return reply["result"]

      def volume():
          return kodi("Application.GetProperties", {"properties": ["volume"]})["volume"]

      def change_volume(level):
          assert volume() != level, "fixture must change the saved volume"
          assert kodi("Application.SetVolume", {"volume": level}) == level
          assert volume() == level

      def songs(count):
          def have(_):
              found = kodi("AudioLibrary.GetSongs").get("songs", [])
              return len(found) == count
          retry(have, timeout_seconds=60)
          return sorted(song["label"] for song in kodi("AudioLibrary.GetSongs")["songs"])

      def inside(command):
          pid = machine.succeed("pgrep -u ${userName} -f kodi.bin | head -1").strip()
          return f"nsenter --target {pid} --mount runuser -u ${userName} -- {command}"

      start_all()
      phone.wait_for_unit("multi-user.target")

      with subtest("nothing is on the screen until it is started by hand"):
          machine.wait_for_unit("multi-user.target")
          machine.fail("systemctl is-active ${userName}.service")
          machine.fail("pgrep -u ${userName}")
          machine.succeed("systemctl start ${userName}.service")

      with subtest("a missing database starts, then offline seeding is repeatable"):
          phone.wait_until_succeeds(request(gateway, "JSONRPC.Ping", {}, "${password}"), timeout=180)
          change_volume(${toString volume.stop})
          machine.succeed("systemctl stop ${userName}.service")
          db = "${home}/.kodi/userdata/Database/MyVideos131.db"
          machine.succeed("test -f " + db)
          machine.succeed("systemctl start ${userName}.service")
          phone.wait_until_succeeds(request(gateway, "JSONRPC.Ping", {}, "${password}"), timeout=180)
          assert volume() == ${toString volume.stop}, "volume lost on stop and start"
          sql = "select strContent, scanRecursive from path where strPath like '${home}/Library/%' order by strContent"
          assert machine.succeed(f'sqlite3 {db} "{sql}"').splitlines() == ["movies|2147483647", "tvshows|0"]
          machine.succeed(f"test $(find {db}.before-* -name MyVideos131.db | wc -l) = 1")

      with subtest("the phone steers it from the house network, with the password"):
          phone.wait_until_succeeds(request(gateway, "JSONRPC.Ping", {}, "${password}"), timeout=180)
          phone.fail(request(gateway, "JSONRPC.Ping", {}, "wrong"))
          phone.succeed(f"ping -c 1 {elsewhere}")
          phone.fail(request(elsewhere, "JSONRPC.Ping", {}, "${password}"))
          for other in (${toString settings.localPort}, 9777):
              machine.fail(f"ss -lntuH 'sport = :{other}' | grep -v 127.0.0.1 | grep -v '\\[::1\\]' | grep .")

      def albums():
          return sorted(album["label"] for album in kodi("AudioLibrary.GetAlbums")["albums"])

      with subtest("closed music submissions arrive titled, without a manual scan"):
          import shlex
          music = "/home/${another}/Music"
          submit = "runuser -u ${another} -- media-center-add Music "
          def add(name):
              machine.succeed(submit + shlex.quote(music + "/" + name) + " " + shlex.quote(name))
          add('Santoor ｜ मन "one" [0FBX0iRgP1s].webm')
          add("Christmas/O Tannenbaum [zecu1Ooz4Y0].webm")
          assert songs(len(titles)) == sorted(titles), kodi("AudioLibrary.GetSongs")
          assert albums() == ["Christmas", "Music"], albums()

      with subtest("a reader keeps the source and cannot remove a song or see another Home from Kodi"):
          track = "${home}/Library/Music/Christmas/O Tannenbaum/O Tannenbaum.mka"
          original = music + "/Christmas/O Tannenbaum [zecu1Ooz4Y0].webm"
          machine.succeed("runuser -u ${another} -- cmp " + shlex.quote(original) + " " + shlex.quote(track))
          for who in ["${another}", "${userName}"]:
              machine.fail("runuser -u " + who + " -- rm -f " + shlex.quote(track))
              machine.fail("runuser -u " + who + " -- touch ${home}/Library/Music/forbidden")
          machine.fail(inside("cat /home/${another}/private"))
          machine.fail("runuser -u ${another} -- ls ${home}/.kodi")

      with subtest("an addition, administrator removal and Kodi restart refresh Music"):
          machine.succeed(submit + shlex.quote(original) + " 'Christmas/Added.webm'")
          assert songs(len(titles) + 1) == sorted(titles + ["Added"])
          machine.succeed("rm -r ${home}/Library/Music/Christmas/Added")
          assert songs(len(titles)) == sorted(titles)
          change_volume(${toString volume.restart})
          machine.succeed("systemctl restart ${userName}.service")
          phone.wait_until_succeeds(request(gateway, "JSONRPC.Ping", {}, "${password}"), timeout=180)
          assert volume() == ${toString volume.restart}, "volume lost on restart"
          assert songs(len(titles)) == sorted(titles)

      with subtest("a flat transfer waits for close; a collision keeps both; Videos follows actual files"):
          folder = "${home}/Library/Videos"
          incoming = "${home}/Inbox/Videos/Fixture.mkv"
          def videos_visible():
              labels = [f"Container(9000).ListItemAbsolute({i}).Label" for i in range(16)]
              return "Videos" in kodi("XBMC.GetInfoLabels", {"labels": labels}).values()
          kodi("GUI.ActivateWindow", {"window":"home"})
          retry(lambda _: not videos_visible(), timeout_seconds=45)
          machine.succeed(f"exec 3>{incoming}; printf first >&3; test ! -e {folder}/Fixture.mkv; exec 3>&-")
          machine.wait_until_succeeds(f"test -e {folder}/Fixture.mkv && test ! -e {incoming}")
          retry(lambda _: videos_visible(), timeout_seconds=45)
          machine.succeed("runuser -u ${another} -- media-center-add Videos " + shlex.quote(original) + " Fixture.mkv")
          machine.wait_until_succeeds(f"test -s '{folder}/Fixture (2).mkv'")
          machine.succeed(f"grep -qx first {folder}/Fixture.mkv; rm {folder}/*.mkv")
          retry(lambda _: not videos_visible(), timeout_seconds=45)

      with subtest("Kodi and another user's player are heard together, through one server"):
          song = kodi("AudioLibrary.GetSongs")["songs"][0]["songid"]
          kodi("Player.Open", {"item": {"songid": song}})
          machine.succeed(
              "systemd-run --machine=${another}@ --user --unit=player"
              " ${lib.getExe' pkgs.alsa-utils "aplay"} --quiet --format=cd --duration=600 /dev/zero"
          )
          streams = (
              "PIPEWIRE_RUNTIME_DIR=/run/pipewire pw-dump | jq -e '[.[]"
              ' | select(.type == "PipeWire:Interface:Node")'
              ' | select(.info.props["media.class"] == "Stream/Output/Audio" and .info.state == "running")]'
              " | length == 2'"
          )
          machine.wait_until_succeeds(streams, timeout=60)
          machine.succeed("grep -qx 'state: RUNNING' /proc/asound/card0/pcm0p/sub0/status")
          assert machine.succeed("ps -C pipewire -o user=").split() == ["pipewire"]
          assert kodi("Player.GetItem", {"playerid": 0})["item"]["id"] == song

      with subtest("Kodi can neither stop nor suspend the machine"):
          wanted = ["canshutdown", "cansuspend", "canhibernate", "canreboot"]
          assert not any(kodi("System.GetProperties", {"properties": wanted}).values())
          machine.fail(inside("systemctl poweroff"))
          machine.fail(inside("systemctl suspend"))

      machine.sleep(5)
      machine.screenshot("kodi")

      with subtest("it is stopped by hand, and the other player goes on"):
          machine.succeed("systemctl stop ${userName}.service")
          assert machine.succeed("systemctl show -p Result --value ${userName}.service").strip() == "success"
          machine.fail("coredumpctl list kodi.bin")
          machine.wait_until_fails("pgrep -u ${userName}", timeout=30)
          machine.succeed("systemctl --machine=${another}@ --user is-active player.service")
    '';
}
