# The node's MediaCenter capability: Kodi, full screen, as a user of its own
# on a terminal of its own, and nothing else of that user anywhere.
#
# Resident starts it at boot. Auxiliary leaves it to be started and stopped by
# hand: `systemctl start media-center`.
#
# On a node that is not a desktop, one sound server serves the whole machine
# and alone holds the outputs, so Kodi and every user's own player are heard
# together. Two users' servers would race for the one output of the screen
# each time it comes back, and the loser drops it for good.
{
  config,
  constants,
  horizon,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  nodeServices = import ../../../nix-helpers/node-services.nix { inherit lib; };
  inherit (horizon.node) behavesAs;
  resident =
    (nodeServices.payload horizon.node.capabilities "mediaCenter").startup == "Resident";

  settings = lib.importJSON ../../../data/config/media-center/settings.json;
  kodi = pkgs.callPackage ../../../packages/kodi-chorus { inherit pkgs; };
  place = settings.warmth.machinePlace;
  session = import ./session.nix {
    inherit inputs kodi lib pkgs settings;
    warmthSchedule = inputs.criomos-home.lib.chromaWarmthSchedule;
  };
  inherit (settings)
    home
    remote
    terminal
    userName
    ;
  mediaDirectory = "${home}/${settings.mediaDirectory}";
  # What Kodi reads as its music library: links and cue sheets, made by
  # music-library.sh from the music of the other users.
  musicLibrary = "${home}/${settings.musicDirectory}";
  userdata = "${home}/.kodi/userdata";

  device = "tty${toString terminal}";
  getty = "getty@${device}.service";
  service = "${userName}.service";

  otherUsers = lib.filterAttrs (
    name: user: name != userName && user.isNormalUser
  ) config.users.users;
  # The others' Homes stay shut. Their music alone is seen, and only read.
  othersMusic = "/run/${userName}-music";
  sandbox = {
    InaccessiblePaths = lib.mapAttrsToList (_: user: "-${user.home}") otherUsers;
    TemporaryFileSystem = "${othersMusic}:ro";
    BindReadOnlyPaths = lib.mapAttrsToList (
      name: user: "-${user.home}/${settings.musicDirectory}:${othersMusic}/${name}"
    ) otherUsers;
  };

  source = name: path: ''
    <source><name>${name}</name><path pathversion="1">${path}/</path></source>
  '';
  ownMedia = source settings.mediaDirectory mediaDirectory;
  sources = pkgs.writeText "kodi-sources.xml" ''
    <sources>
      <video><default pathversion="1"></default>${ownMedia}</video>
      <music><default pathversion="1"></default>${source settings.musicDirectory musicLibrary}${ownMedia}</music>
      <pictures><default pathversion="1"></default>${ownMedia}</pictures>
    </sources>
  '';

  # Settings Kodi takes from here and does not show. Its web server is the
  # door the phone uses. The other two, the event server and the plain
  # JSON-RPC port, know no password, so they stay on this machine.
  password = config.sops.placeholder.${remote.passwordReference};
  advancedSettings = ''
    <advancedsettings version="1.0">
      <jsonrpc><tcpport>${toString settings.localPort}</tcpport></jsonrpc>
      <setting id="services.webserver">true</setting>
      <setting id="services.webserverport">${toString remote.port}</setting>
      <setting id="services.webserverauthentication">true</setting>
      <setting id="services.webserverusername">${remote.userName}</setting>
      <setting id="services.webserverpassword">${password}</setting>
      <setting id="services.esenabled">true</setting>
      <setting id="services.esallinterfaces">false</setting>
      <setting id="powermanagement.shutdowntime">0</setting>
    </advancedsettings>
  '';

  musicLibraryProgram = pkgs.writeShellApplication {
    name = "music-library";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.inotify-tools
    ];
    text = builtins.readFile ./music-library.sh;
  };
in
lib.mkIf behavesAs.mediaCenter {
  users.groups.${userName} = { };
  users.groups.${place.readerGroup} = { };
  users.users.${userName} = {
    inherit home;
    description = "Media center";
    group = userName;
    extraGroups = [ "audio" place.readerGroup ];
    isSystemUser = true;
    createHome = true;
    homeMode = "0700";
  };

  # Declare access to the directory, never the state file or its contents.
  systemd.tmpfiles.rules = [ "d ${builtins.dirOf place.path} 0750 root ${place.readerGroup} -" ];

  sops.secrets.${remote.passwordReference} = {
    format = "binary";
    sopsFile =
      inputs.secrets.sopsFiles.${remote.passwordReference}
        or (throw "media-center: inputs.secrets.sopsFiles.${remote.passwordReference} is required");
  };
  sops.templates."${userName}-advancedsettings.xml" = {
    owner = userName;
    content = advancedSettings;
  };

  systemd.tmpfiles.settings.${userName} =
    let
      directory.d = {
        user = userName;
        group = userName;
        mode = "0700";
      };
    in
    {
      ${mediaDirectory} = directory;
      "${home}/.kodi" = directory;
      ${userdata} = directory;
      "${userdata}/sources.xml"."L+".argument = "${sources}";
      "${userdata}/advancedsettings.xml"."L+".argument =
        config.sops.templates."${userName}-advancedsettings.xml".path;
    };

  hardware.graphics.enable = true;
  security.pam.services.${userName}.startSession = true;

  systemd.defaultUnit = lib.mkIf resident "graphical.target";
  systemd.services.${userName} = {
    description = "Kodi media center on ${device}";
    wantedBy = lib.optional resident "graphical.target";
    wants = [
      "dbus.socket"
      "systemd-logind.service"
      "${userName}-music.service"
    ];
    after = [
      "systemd-user-sessions.service"
      "systemd-logind.service"
      "systemd-tmpfiles-setup.service"
      "sound.target"
      getty
    ];
    conflicts = [ getty ];
    # A new system never takes the screen away from who is watching.
    restartIfChanged = false;
    environment.KODI_AE_SINK = "PIPEWIRE";
    serviceConfig = sandbox // {
      User = userName;
      PAMName = userName;
      TTYPath = "/dev/${device}";
      TTYReset = true;
      TTYVHangup = true;
      TTYVTDisallocate = true;
      StandardInput = "tty-fail";
      StandardOutput = "journal";
      StandardError = "journal";
      UtmpIdentifier = "%n";
      UtmpMode = "user";
      ExecStartPre = "+${lib.getExe' pkgs.kbd "chvt"} ${toString terminal}";
      ExecStart = session;
      # Kodi ends first and keeps what it knows; the compositor ends with it.
      ExecStop = [
        "-${lib.getExe' pkgs.procps "pkill"} --uid ${userName} --exact kodi.bin"
        "-${lib.getExe' pkgs.procps "pidwait"} --uid ${userName} --exact kodi.bin"
      ];
      TimeoutStopSec = "20s";
      Restart = lib.mkIf resident "always";
    };
  };

  systemd.services."${userName}-music" = {
    description = "Kodi's music library, from the music of this machine's users";
    after = [ service ];
    bindsTo = [ service ];
    serviceConfig = sandbox // {
      User = userName;
      ExecStart = lib.escapeShellArgs [
        (lib.getExe musicLibraryProgram)
        othersMusic
        musicLibrary
        settings.localPort
      ];
      Restart = "on-failure";
      RestartSec = "10s";
    };
  };

  # The phone reaches Kodi from the house network alone, whatever else the
  # node admits. A node that is not a router keeps the port shut by its
  # ordinary firewall.
  networking.nftables.tables = lib.mkIf config.networking.nftables.enable {
    ${userName} = {
      family = "inet";
      content = ''
        chain input {
          type filter hook input priority filter - 1; policy accept;
          tcp dport ${toString remote.port} ip saddr { 127.0.0.0/8, ${constants.network.lan.subnet} } accept
          tcp dport ${toString remote.port} drop
        }
      '';
    };
  };

  # The machine is not Kodi's to stop: not by its menu, not when idle, and not
  # by the power or sleep key of a keyboard or a remote plugged into it. The
  # case's own button still works.
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (subject.user == "${userName}" &&
          /^org\.freedesktop\.login1\.(power-off|reboot|halt|suspend|hibernate)/.test(action.id)) {
        return polkit.Result.NO;
      }
    });
  '';
  services.udev.extraRules = ''
    SUBSYSTEM=="input", KERNEL=="event*", SUBSYSTEMS=="usb|bluetooth", TAG-="power-switch"
  '';

  services.pipewire = {
    systemWide = !behavesAs.edge;
    # The screen is the output while it is there, and again when it is back.
    wireplumber.extraConfig."20-screen-first"."monitor.alsa.rules" = [
      {
        matches = [ { "node.name" = "~alsa_output.*hdmi.*"; } ];
        actions.update-props = {
          "priority.driver" = 2000;
          "priority.session" = 2000;
        };
      }
    ];
  };
  # Whoever may use the sound hardware may hand the server its sound: by the
  # group they have, since a login that is open would not get a new one. The
  # service has it too, for it takes over the directory of the socket.
  systemd.sockets = lib.mkIf config.services.pipewire.systemWide {
    pipewire.socketConfig.SocketGroup = "audio";
    pipewire-pulse.socketConfig.SocketGroup = "audio";
  };
  systemd.services.pipewire = lib.mkIf config.services.pipewire.systemWide {
    serviceConfig.Group = "audio";
  };
}
