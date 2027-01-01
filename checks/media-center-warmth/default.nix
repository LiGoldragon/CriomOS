# A real DRM gamma LUT on a virtual connector, with no physical GPU, TV,
# sound device or host Kodi in the test.
{
  inputs,
  pkgs,
  lib,
  ...
}:
let
  inherit (inputs.criomos-lib.lib) constants;
  inherit (lib.importJSON ../../data/config/media-center/settings.json) home remote userName;
  place = (lib.importJSON ../../data/config/warm-screen.json).machinePlace;
  chroma = inputs.chroma-kiosk.packages.${pkgs.stdenv.hostPlatform.system}.default;
  clip = pkgs.runCommand "warmth-test-video.mkv" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; } ''
    ffmpeg -loglevel error -f lavfi -i testsrc2=size=640x360:rate=24:duration=120 \
      -an -c:v libx264 -threads 2 -preset ultrafast -f matroska "$out"
  '';
in
pkgs.testers.runNixOSTest {
  name = "media-center-warmth";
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
      memorySize = 3072;
      cores = 4;
      qemu.options = [ "-vga none" ];
    };
    time.timeZone = "UTC";
    networking.firewall.enable = false;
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
      pkgs.curl
      pkgs.libdrm.bin
      chroma
    ];
    systemd.tmpfiles.rules = [
      "C+ ${home}/Library/Videos/pattern.mkv 0644 root root - ${clip}"
    ];
  };
  testScript = ''
    import json
    import re
    import shlex
    import struct
    import time

    def rpc(method, params=None):
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}})
        return (
            f"curl -fsS --max-time 5 --user '${remote.userName}:fixture-password' "
            f"--header 'Content-Type: application/json' --data {shlex.quote(body)} "
            "http://localhost:${toString remote.port}/jsonrpc"
        )

    def kodi(method, params=None):
        response = json.loads(machine.succeed(rpc(method, params)))
        assert "error" not in response, response
        return response["result"]

    def player():
        props = kodi("Player.GetProperties", {"playerid": 1, "properties": ["speed", "time"]})
        assert props["speed"] == 1, props
        clock = props["time"]
        return clock["seconds"] + clock["milliseconds"] / 1000

    def lut():
        # Read the committed CRTC property; the client's D-Bus temperature
        # alone would also pass with the broken, unpatched Cage.
        output = machine.succeed("modetest -M vkms -a -p")
        match = re.search(r"(?ms)^\s*\d+ GAMMA_LUT:\n.*?^\s*value:[^\n]*\n((?:[ \t]+[0-9a-fA-F]+\n)+)", output)
        if not match:
            return None
        values = list(struct.iter_unpack("<HHHH", bytes.fromhex(match[1])))
        return values[-1][:3]

    def has_lut(test):
        triplet = lut()
        return triplet is not None and test(triplet)

    def chroma(request):
        return "CHROMA_SOCKET=/run/user/$(id -u ${userName})/chroma.sock chroma " + shlex.quote(request)

    place = ${builtins.toJSON place.path}

    def replace_place(latitude, longitude):
        text = shlex.quote(f"{{ {latitude:.1f} {longitude:.1f} }}")
        machine.succeed(
            f"printf '%s\n' {text} > {place}.new",
            f"chown root:${place.readerGroup} {place}.new",
            f"chmod 0640 {place}.new",
            f"mv -T {place}.new {place}",
        )

        machine.succeed(
            f"test $(stat -c %U:%G:%a {place}) = root:${place.readerGroup}:640",
            f"runuser -u ${userName} -- test -r {place}",
            f"runuser -u ${userName} -- test ! -w {place}",
            f"runuser -u ${userName} -- test ! -w {place.rsplit('/', 1)[0]}",
        )

    def daylight():
        retry(lambda _: has_lut(lambda rgb: min(rgb) > 64000), timeout_seconds=30)

    def warm():
        retry(lambda _: has_lut(lambda rgb: rgb[2] < 25000), timeout_seconds=30)

    def unlocated():
        machine.wait_until_succeeds(chroma("GetSolarClock") + " | grep -Fx SolarClockUnavailable", timeout=60)
        daylight()

    def kodi_pid():
        return machine.succeed("pgrep -u ${userName} -x kodi.bin").strip()

    machine.wait_for_unit("multi-user.target")
    machine.succeed("date -u -s '2026-12-30 12:00:00'")
    machine.succeed(f"test -d {place.rsplit('/', 1)[0]} && test ! -e {place}")
    machine.succeed("systemctl start ${userName}.service")
    machine.wait_until_succeeds(rpc("JSONRPC.Ping"), timeout=150)

    with subtest("an absent machine place gives a daylight LUT and logs the absence"):
        unlocated()
        # PAM places the kiosk in its own login scope; its journal record
        # need not carry the system unit even when Cage logged the message.
        machine.succeed("journalctl -b --grep 'chroma-daemon machine place is absent'")
        machine.fail("systemctl is-active --quiet geoclue.service")
        print("Daylight menu LUT:", lut())

    with subtest("creating, replacing and removing the machine place changes the LUT without a Kodi restart"):
        kodi("Player.Open", {"item": {"file": "${home}/Library/Videos/pattern.mkv"}})
        retry(lambda _: "video" in machine.succeed(rpc("Player.GetActivePlayers")), timeout_seconds=45)
        pid = kodi_pid()
        t0 = player()
        started = time.monotonic()
        replace_place(0.0, 179.0)
        machine.wait_until_succeeds(chroma("GetSolarClock") + " | grep -F 'SolarClock.{'", timeout=30)
        warm()
        print("Night during continuous playback:", lut())
        replace_place(0.0, 0.0)
        daylight()
        print("Day after atomic replacement:", lut())
        replace_place(0.0, 179.0)
        warm()
        machine.succeed(f"rm {place}")
        unlocated()
        print("Daylight after removal:", lut())
        elapsed = time.monotonic() - started
        advanced = player() - t0
        print(f"Machine-place changes: playback advanced {advanced:.2f}s in {elapsed:.2f}s")
        assert advanced >= elapsed - 2, (advanced, elapsed)
        assert kodi_pid() == pid

    with subtest("Kodi plays continuously while the output LUT warms in steps"):
        t0 = player()
        started = time.monotonic()
        machine.succeed(chroma("StartWarmthRamp.{ Warmest Seconds.12 }"))
        samples = []
        while time.monotonic() - started < 16:
            rgb = lut()
            if rgb is not None:
                samples.append(rgb)
            time.sleep(0.5)
        print("VKMS ramp RGB samples:", samples)
        assert len({rgb[2] for rgb in samples if 40000 < rgb[2] < 63500}) >= 3, samples
        assert samples[-1][2] < 40000, samples
        elapsed = time.monotonic() - started
        advanced = player() - t0
        print(f"Playback advanced {advanced:.2f}s in {elapsed:.2f}s")
        assert advanced >= elapsed - 2, (advanced, elapsed)
        kodi("Player.Stop", {"playerid": 1})
        assert has_lut(lambda rgb: rgb[2] < 40000)

    with subtest("the black screen saver keeps the same output LUT"):
        assert kodi("Settings.SetSettingValue", {"setting": "screensaver.mode", "value": "screensaver.xbmc.builtin.black"})
        kodi("Input.ExecuteAction", {"action": "noop"})
        kodi("GUI.ActivateScreenSaver")
        machine.wait_until_succeeds(
            rpc("XBMC.GetInfoBooleans", {"booleans": ["System.ScreenSaverActive"]}) + " | grep -E ': *true'",
            timeout=20,
        )
        assert has_lut(lambda rgb: rgb[2] < 40000)

    with subtest("a previous warm state cannot supply a place or warmth after restart"):
        replace_place(0.0, 179.0)
        warm()
        machine.succeed("systemctl stop ${userName}.service", f"rm {place}")
        uid = machine.succeed("id -u ${userName}").strip()
        machine.wait_until_succeeds(f"! pgrep -u {uid} -x chroma-daemon", timeout=30)
        try:
            machine.wait_until_succeeds(f"test ! -d /run/user/{uid}", timeout=30)
        except Exception:
            print(machine.succeed(f"ps -u {uid} -o pid,ppid,sid,comm || true"))
            raise
        machine.succeed("systemctl start ${userName}.service")
        machine.wait_until_succeeds(rpc("JSONRPC.Ping"), timeout=150)
        unlocated()
        print("Daylight after starting again with no machine place:", lut())
  '';
}
