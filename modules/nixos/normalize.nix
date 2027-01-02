{
  config,
  horizon,
  pkgs,
  lib,
  ...
}:
let
  inherit (lib)
    mapAttrsToList
    mkOverride
    optional
    optionals
    mkIf
    optionalString
    optionalAttrs
    ;

  concatSep = lib.concatStringsSep;
  inherit (pkgs) mksh;
  inherit (horizon) exNodes;
  inherit (horizon.node)
    behavesAs
    enableNetworkManager
    ;
  useColemak = horizon.node.keyboard == "Colemak";
  sizeMagnitude = horizon.node.size;
  size.min = builtins.elem sizeMagnitude [
    "Min"
    "Medium"
    "Large"
    "Max"
  ];

  # The retired hasVideoOutput projection was derived exactly from edge. Audio
  # is the only remaining system consumer, so state its desktop policy here.
  # A media center carries sound on its outputs too (media-center.nix).
  hasAudioOutput = behavesAs.edge || behavesAs.mediaCenter;

  jsonHorizonFail = pkgs.writeText "horizon.json" (builtins.toJSON horizon);

  criomosShell = mksh + mksh.shellPath;

  mkNodeKnownHost =
    n: node:
    concatSep " " [
      node.criomeDomainName
      node.sshPublicKeyLine
    ];

  sshKnownHosts = concatSep "\n" (mapAttrsToList mkNodeKnownHost exNodes);

  # Only the Bluetooth audio controllers already recorded in hardware facts.
  controller = import ./hardware-adjustments/bluetooth-controller.nix { inherit horizon lib; };
  bluetoothAudio = config.hardware.bluetooth.enable && behavesAs.edge && controller != null;
  unpatchedPipewire = pkgs.pipewire.override {
    libpulseaudio = pkgs.pulseaudioFull;
  };
  pipewireFull =
    if !bluetoothAudio then
      unpatchedPipewire
    else
      unpatchedPipewire.overrideAttrs (previous: {
        # PipeWire 1.6 maintenance branch: LC3 metadata and missing settings.
        patches = (previous.patches or [ ]) ++ [
          ./pipewire/4c71c16.patch
          ./pipewire/4e58c66.patch
          ./pipewire/a4c6c37.patch
          ./pipewire/transport-error.patch
        ];
      });

  retryOutputPolicy = {
    "wireplumber.components" = [
      {
        name = "criomos/retry-output.lua";
        type = "script/lua";
        provides = "criomos.retry-output";
        arguments = {
          limit = 3;
          window-ms = 60000;
        };
      }
    ];
    "wireplumber.profiles".main."criomos.retry-output" = "required";
  };

  desktopAudioPolicy = optionalAttrs bluetoothAudio retryOutputPolicy // {
    "monitor.bluez.properties" = {
      "bluez5.roles" = [
        "a2dp_sink"
        "a2dp_source"
        "bap_sink"
        "bap_source"
        # CriomOS uses Bluetooth microphones/headsets as peripherals.
        # The host is the audio gateway; advertising hands-free/headset
        # roles makes BlueZ probe the wrong direction on some devices.
        "hsp_ag"
        "hfp_ag"
      ];
      "bluez5.hfphsp-backend" = "native";
    };
  };

in
{
  boot = {
    kernelParams = [
      "consoleblank=300"
    ];

    kernelPackages = pkgs.linuxPackages_latest;

    # /tmp lives on the root disk, so a build that outgrows memory still
    # fits; it is emptied at every boot, so what an interrupted run leaves
    # there does not outlive the boot it was made in.
    tmp.cleanOnBoot = true;

    supportedFilesystems = mkOverride 50 (
      [
        "xfs"
        "btrfs"
        "ntfs"
      ]
      ++ (optional size.min "exfat")
    );
  };

  documentation = {
    enable = !config.boot.isContainer && !behavesAs.iso;
    nixos.enable = !config.boot.isContainer && !behavesAs.iso;
  };

  environment = {
    # Home Manager owns the legacy user profile for this declarative desktop.
    # NixOS otherwise exports both it and the XDG compatibility profile into
    # PATH, NIX_PROFILES, and XDG resource search paths. Those independent
    # profiles can contain different revisions of the same command or desktop
    # service, so an old ad-hoc profile can shadow or duplicate the declared
    # user environment on every new login. Keep the system profiles plus the
    # one Home Manager-owned user profile; do not mutate or delete an old XDG
    # profile here.
    profiles = lib.mkForce [
      "/run/current-system/sw"
      "/nix/var/nix/profiles/default"
      "/etc/profiles/per-user/$USER"
      "$HOME/.nix-profile"
    ];

    binsh = criomosShell;
    shells = [ "/run/current-system/sw${mksh.shellPath}" ];

    etc = {
      "ssh/ssh_known_hosts".text = sshKnownHosts;
      "horizon.json" = {
        source = jsonHorizonFail;
        mode = "0600";
      };
    };

    systemPackages =
      with pkgs;
      [
        openssh
        ntfs3g
        fuse
        # A safe delete threads may use: trash-put (fem0, afpn).
        trash-cli
      ]
      ++ (
        if behavesAs.iso then
          [
            btrfs-progs
            dosfstools
            parted
            nmap
            vim
            htop
          ]
        else
          [
            tcpdump
            librist
            ifmetric
            networkmanager_strongswan
          ]
      )
      ++ (optionals (size.min && !behavesAs.iso) [
        git
        curl
        jq
        htop
        pciutils
        usbutils
      ]);

    interactiveShellInit = optionalString useColemak "stty -ixon";
    sessionVariables = (
      optionalAttrs useColemak {
        XKB_DEFAULT_LAYOUT = "us";
        XKB_DEFAULT_VARIANT = "";
      }
    );
  };

  # Overlays are bad - force them off
  nixpkgs.overlays = mkOverride 0 [ ];

  networking.networkmanager = {
    enable = enableNetworkManager;
  };

  # The system switch and Home Manager apply user units separately.
  # Keep the sound server and its active streams until the next start.
  systemd.user.services = mkIf (hasAudioOutput && !config.services.pipewire.systemWide) {
    pipewire.restartIfChanged = false;
    pipewire-pulse.restartIfChanged = false;
    wireplumber.restartIfChanged = false;
  };

  programs = {
    zsh.enable = true;
  };

  services = {
    openssh = {
      enable = true;
      # Keys only — no password auth, ever. Keys come from the criosphere.
      settings.PasswordAuthentication = false;
      ports = [ 22 ];
    };

    pipewire = mkIf hasAudioOutput {
      enable = true;
      package = pipewireFull;
      alsa.enable = true;
      jack.enable = false;
      pulse.enable = true;
      extraConfig.pipewire-pulse."10-criomos-source-volume" = builtins.fromJSON (
        builtins.readFile ./desktop-pulse-source-volume-policy.json
      );
      wireplumber = {
        enable = true;
        # The Bluetooth monitor loads SPA plugins in WirePlumber itself.
        package = mkIf bluetoothAudio (pkgs.wireplumber.override { pipewire = pipewireFull; });
        extraScripts."criomos/retry-output.lua" = mkIf bluetoothAudio (
          builtins.readFile ./pipewire/retry-output.lua
        );
        extraConfig."10-criomos-desktop-audio" = desktopAudioPolicy;
      };
    };

    # IKEv2 support
    strongswan.enable = !behavesAs.iso;

    udev = {
      extraRules = ''
        ATTRS{idVendor}=="067b", ATTRS{idProduct}=="2303", GROUP="dialout", MODE="0660"
      '';
    };

  };

  system.stateVersion = "26.05";

  users = {
    defaultUserShell = "/run/current-system/sw/bin/zsh";
    groups.dialout = { };
  };
}
