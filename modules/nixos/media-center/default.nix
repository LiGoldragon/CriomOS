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
  resident = (nodeServices.payload horizon.node.capabilities "mediaCenter").startup == "Resident";

  settings = lib.importJSON ../../../data/config/media-center/settings.json;
  kodi = pkgs.callPackage ../../../packages/kodi-chorus { inherit pkgs; };
  place = config.criomos.warmScreen.machinePlace;
  session = import ./session.nix {
    inherit
      inputs
      kodi
      lib
      pkgs
      settings
      place
      ;
    inherit (inputs.criomos-home.lib) chromaWarmthSchedule warmScreenDefaults;
  };
  inherit (settings)
    home
    remote
    terminal
    userName
    ;
  policy = lib.importJSON ../../../data/config/media-center/library.json;
  programs = import ./library {
    inherit
      lib
      pkgs
      settings
      policy
      kodi
      ;
  };
  inbox = "${home}/${policy.inbox}";
  library = "${home}/${policy.library}";
  work = "${home}/${policy.work}";
  kinds = builtins.attrNames policy.kinds;
  userdata = "${home}/.kodi/userdata";

  device = "tty${toString terminal}";
  getty = "getty@${device}.service";
  service = "${userName}.service";

  otherUsers = lib.filterAttrs (name: user: name != userName && user.isNormalUser) config.users.users;
  sandbox = {
    InaccessiblePaths = lib.mapAttrsToList (_: user: "-${user.home}") otherUsers ++ [
      inbox
      work
    ];
    ReadOnlyPaths = [ library ];
  };

  source = name: path: ''
    <source><name>${name}</name><path pathversion="1">${path}/</path></source>
  '';
  sourcesFor =
    media:
    lib.concatMapStrings (kind: source kind "${library}/${kind}") (
      builtins.filter (kind: policy.kinds.${kind}.media == media) kinds
    );
  sources = pkgs.writeText "kodi-sources.xml" ''
    <sources>
      <video><default pathversion="1"></default>${sourcesFor "video"}${sourcesFor "files"}</video>
      <music><default pathversion="1"></default>${sourcesFor "audio"}</music>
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

in
{
  imports = [ ../warm-screen.nix ];
  config = lib.mkIf behavesAs.mediaCenter {
    criomos.warmScreen.machinePlace.enable = true;
    users.groups.${userName} = { };
    users.users.${userName} = {
      inherit home;
      description = "Media center";
      group = userName;
      extraGroups = [
        "audio"
        place.readerGroup
      ];
      isSystemUser = true;
      createHome = false;
    };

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
        "${home}/${settings.mediaDirectory}" = directory;
        "${home}/${settings.musicDirectory}" = directory;
        "${home}/.cache" = directory;
        "${home}/.config" = directory;
        "${home}/.local" = directory;
        "${home}/.kodi/temp" = directory;
        "${userdata}/Database" = directory;
        "${home}/.kodi" = directory;
        ${userdata} = directory;
        "${userdata}/sources.xml"."L+".argument = "${sources}";
        "${userdata}/advancedsettings.xml"."L+".argument =
          config.sops.templates."${userName}-advancedsettings.xml".path;
      };

    systemd.tmpfiles.rules = [
      "d ${home} ${policy.libraryMode} root root -"
      "d ${work} ${policy.privateMode} root root -"
      "d ${inbox} ${policy.libraryMode} root root -"
      "d ${library} ${policy.libraryMode} root root -"
    ]
    ++ lib.concatMap (kind: [
      "d ${inbox}/${kind} ${policy.inboxMode} root root -"
      "d ${library}/${kind} ${policy.libraryMode} root root -"
    ]) kinds;
    environment.systemPackages = [
      programs.submit
      programs.migrate
    ];

    hardware.graphics.enable = true;
    security.pam.services.${userName}.startSession = true;

    systemd.defaultUnit = lib.mkIf resident "graphical.target";
    systemd.services.${userName} = {
      description = "Kodi media center on ${device}";
      wantedBy = lib.optional resident "graphical.target";
      wants = [
        "dbus.socket"
        "systemd-logind.service"
        "${userName}-library.service"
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
        # TTYVHangup also runs before the stop helpers: it would hang up
        # Cage before Kodi receives TERM and saves its profile.
        TTYVHangup = false;
        TTYVTDisallocate = true;
        StandardInput = "tty-fail";
        StandardOutput = "journal";
        StandardError = "journal";
        UtmpIdentifier = "%n";
        UtmpMode = "user";
        ExecStartPre = [
          (lib.getExe programs.seed)
          "+${lib.getExe' pkgs.kbd "chvt"} ${toString terminal}"
        ];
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

    systemd.services."${userName}-library" = {
      description = "Receive completed submissions and update Kodi's library";
      after = [ "systemd-tmpfiles-setup.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = lib.getExe programs.service;
        Restart = "on-failure";
        ProtectSystem = "strict";
        # One writable mount: the private receipt crosses the Inbox boundary
        # by rename and the completed file enters the Library by hard link.
        ReadWritePaths = [ home ];
        ReadOnlyPaths = [ "${home}/.kodi" ];
        InaccessiblePaths = lib.mapAttrsToList (_: user: "-${user.home}") otherUsers;
        PrivateTmp = true;
        NoNewPrivileges = true;
        UMask = "0022";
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
  };
}
