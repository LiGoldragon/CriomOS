{
  lib,
  horizon,
  config,
  pkgs,
  inputs,
  deployment ? {
    includeHome = true;
    includeAllFirmware = true;
  },
  ...
}:
let
  inherit (lib)
    mkIf
    optional
    optionals
    optionalString
    optionalAttrs
    ;
  inherit (horizon) node;
  inherit (node) behavesAs hibernatesOnBattery sizeAtLeast;
  disableSpuriousWakeups = import ./suspend-wake-policy.nix {
    inherit lib pkgs;
    inherit (node) wakeSuppression;
  };
  fixedLocation = horizon.node.fixedLocation or null;
  geoclueLocation =
    if fixedLocation == null then
      {
        latitude = 0;
        longitude = 0;
        altitude = 0;
        accuracy = 1;
      }
    else
      fixedLocation;

  # The physical resume target belongs to this installation, not the hardware catalogue.
  resume = if node.installation == null then null else node.installation.resume;
  suspendOnBattery = if hibernatesOnBattery then "suspend-then-hibernate" else "suspend";
  lidSwitch = {
    onBattery = if behavesAs.center then "ignore" else suspendOnBattery;
    onExternalPower =
      if behavesAs.center then
        "ignore"
      else if behavesAs.lowPower then
        "suspend"
      else
        "lock";
    docked = if behavesAs.edge then "lock" else "ignore";
  };

  useColemak = horizon.node.keyboard == "Colemak";

  brightnessCtl = inputs.brightness-ctl.packages.${pkgs.system}.default;
  includeHome = deployment.includeHome or true;
  includeAllFirmware = deployment.includeAllFirmware or includeHome;

  wisprKeyboardUaccessRule = ''
    # Physical keyboard capture belongs to the active local seat only.  uaccess
    # lets logind grant that session an ACL without exposing all input devices.
    SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_KEYBOARD}=="1", ATTRS{phys}=="?*", TAG+="uaccess"

    # keyd exclusively owns the selected physical keyboard and emits the
    # logical stream which the Wispr helper must read.  Its exact identity is
    # intentionally admitted without opening unrelated virtual keyboards.
    SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_KEYBOARD}=="1", ATTRS{name}=="keyd virtual keyboard", ATTRS{id/vendor}=="0fac", ATTRS{id/product}=="0ade", TAG+="uaccess"
  '';

  # This rule must precede systemd's 71-seat and 73-seat-late rules: the
  # former derives the `seat` tag and the latter invokes the uaccess builtin.
  wisprKeyboardUaccessRules = pkgs.writeTextFile {
    name = "wispr-physical-keyboard-uaccess-rules";
    destination = "/etc/udev/rules.d/70-wispr-physical-keyboard-uaccess.rules";
    text = wisprKeyboardUaccessRule;
  };

  lockActiveSessions = pkgs.writeShellScript "lock-active-sessions" ''
    set -eu

    ${pkgs.systemd}/bin/loginctl lock-sessions || true

    for runtime in /run/user/[0-9]*; do
      [ -d "$runtime" ] || continue

      uid="''${runtime##*/}"
      [ "$uid" -ge 1000 ] || continue
      [ -S "$runtime/bus" ] || continue

      user="$(${pkgs.gawk}/bin/awk -F: -v uid="$uid" '$3 == uid { print $1; exit }' /etc/passwd)"
      [ -n "$user" ] || continue

      ${pkgs.util-linux}/bin/runuser -u "$user" -- \
        env XDG_RUNTIME_DIR="$runtime" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" \
            WAYLAND_DISPLAY=wayland-1 \
            ${pkgs.systemd}/bin/systemctl --user start --wait criomos-lock-session.service \
        || true
    done
  '';

  # TODO
  hasTouchpad = true;

  thinkpadFanLevels = [
    [
      0
      0
      48
    ]
    [
      1
      45
      55
    ]
    [
      2
      50
      60
    ]
    [
      3
      55
      65
    ]
    [
      6
      60
      70
    ]
    [
      7
      65
      32767
    ]
  ];

  thermaldEightyDegreeConfiguration = pkgs.writeText "thermald-eighty-degree-processor-guard.xml" ''
    <?xml version="1.0"?>
    <ThermalConfiguration>
      <Platform>
        <Name>CriomOS Intel processor guard</Name>
        <ProductName>*</ProductName>
        <Preference>QUIET</Preference>
        <ThermalZones>
          <ThermalZone>
            <Type>x86_pkg_temp</Type>
            <TripPoints>
              <TripPoint>
                <SensorType>x86_pkg_temp</SensorType>
                <Temperature>80000</Temperature>
                <type>passive</type>
                <ControlType>SEQUENTIAL</ControlType>
                <CoolingDevice>
                  <type>Processor</type>
                </CoolingDevice>
              </TripPoint>
            </TripPoints>
          </ThermalZone>
        </ThermalZones>
        <CoolingDevices>
          <CoolingDevice>
            <Type>Processor</Type>
            <PidControl>
              <kp>0.0002</kp>
              <kd>0</kd>
              <ki>0</ki>
            </PidControl>
          </CoolingDevice>
        </CoolingDevices>
      </Platform>
    </ThermalConfiguration>
  '';

  waydroidPackages = with pkgs; [
    # Investigate: Clipboard passing still not working reliably
    wl-clipboard
    python3Packages.pyclip
  ];

  # Operator opt-in via the projected printing capability. The
  # bundle is ~300-500 MB (hplip, samsung, epson) — only worth installing
  # on nodes that actually have a printer reachable.
  printingDriversPkgs = lib.optionals behavesAs.printing (
    with pkgs;
    [
      gutenprint # Drivers for many different printers from many different vendors.
      gutenprintBin # Additional, binary-only drivers for some printers.
      hplip # Drivers for HP printers.
      hplipWithPlugin # Drivers for HP printers, with the proprietary plugin.
      postscript-lexmark # Postscript drivers for Lexmark
      samsung-unified-linux-driver # Proprietary Samsung Drivers
      splix # Drivers for printers supporting SPL (Samsung Printer Language).
      brlaser # Drivers for some Brother printers
      brgenml1lpr # Generic drivers for more Brother printers
      brgenml1cupswrapper # ^^^
      epson-escpr2 # Drivers for Epson AirPrint devices
      epson-escpr # Drivers for some other Epson devices
    ]
  );

  intelUtils = with pkgs; [
    libva-utils
    i7z
  ];

in
mkIf behavesAs.bareMetal {
  criomos.modelAudioOutput = node.hasModelAudioOutput;

  systemd.sleep.settings.Sleep = mkIf hibernatesOnBattery {
    HibernateDelaySec = config.criomos.sleep.hibernateDelay;
  };
  boot.resumeDevice = mkIf (resume != null) resume.device;

  assertions = optional node.usesThinkpadFanControl {
    assertion = !(builtins.any (level: builtins.elem "level auto" level) thinkpadFanLevels);
    message = "ThinkPad fan policy must keep user-space fan control at high temperatures; do not use `level auto`.";
  };

  hardware = {
    cpu.intel.updateMicrocode = node.needsIntelMicrocode;

    # Broad firmware remains enabled for normal deployments, while
    # synthetic/home-off builds can opt out and rely on model-specific
    # firmware below.
    enableAllFirmware = includeAllFirmware;

    firmware =
      optional node.needsLinuxFirmware pkgs.linux-firmware
      ++ optional node.needsSofFirmware pkgs.sof-firmware
      ++ optional node.needsRaspberryPiWirelessFirmware pkgs.raspberrypiWirelessFirmware;

    ledger.enable = behavesAs.edge;

    graphics.enable = true;
    graphics.extraPackages =
      optional node.usesIntelVaapiDriver pkgs.intel-vaapi-driver
      ++ optional node.usesIntelMediaDriver pkgs.intel-media-driver
      ++ optional node.needsVplRuntime pkgs.vpl-gpu-rt;
  };

  location.provider = if sizeAtLeast.min then "geoclue2" else "manual";

  boot = {
    extraModulePackages =
      [ ]
      ++ (optional node.needsAcpiCall config.boot.kernelPackages.acpi_call)
      ++ (optional sizeAtLeast.large config.boot.kernelPackages.v4l2loopback);

    initrd = {
      availableKernelModules = [
        "xhci_pci"
        "usb_storage"
      ];
    };

    kernelModules = [
      "coretemp"
    ]
    ++ optional node.loadsNvme "nvme"
    ++ optional node.loadsMt7925e "mt7925e"
    ++ optional node.loadsThunderbolt "thunderbolt"
    ++ optional node.loadsSdMod "sd_mod"
    ++ optional node.loadsI915 "i915"
    ++ optional node.loadsUsbStorage "usb_storage"
    ++ optional node.loadsRtsxPciSdmmc "rtsx_pci_sdmmc"
    ++ optional node.usesAmdGpuDriver "amdgpu"
    ++ (optional (sizeAtLeast.min && behavesAs.edge) "uinput");

    extraModprobeConfig =
      (optionalString sizeAtLeast.large ''
        options v4l2loopback devices=2 card_label="camera","obs" exclusive_caps=1
      '')
      # The modem and camera have separate suspend workarounds.
      + optionalString node.needsMhiBlacklisted ''
        blacklist mhi
        blacklist mhi_ep
        blacklist mhi_net
        blacklist mhi_pci_generic
        blacklist mhi_wwan_ctrl
        blacklist mhi_wwan_mbim
      ''
      + optionalString node.needsIpu6Blacklisted ''
        blacklist intel_ipu6
        blacklist intel_ipu6_psys
      '';

    kernelParams = lib.concatLists [
      (
        if node.needsRpi3bBootParameters then
          [
            "cma=32M"
            "console=ttyS0,115200n8"
            "console=ttyAMA0,11520n8"
            "console=tty0"
            "dtparam=audio=on"
          ]
        else
          [ ]
      )
      # RDNA 3.5 (gfx1150/1151/1152) stability — MES hang + PSR2-SU freeze workarounds.
      # cwsr_enable=0: prevents MES "failed to respond" hangs during compute.
      # gpu_recovery=1: auto-recover from GPU hangs instead of hard-lock.
      # dcdebugmask=0x200: disables PSR2-SU (keeps legacy PSR for battery).
      (optional node.disablesAmdComputeWaveSaveRestore "amdgpu.cwsr_enable=0")
      (optional node.needsAmdGpuRecovery "amdgpu.gpu_recovery=1")
      (optional node.needsAmdPanelWorkaround "amdgpu.dcdebugmask=0x200")
      # largeAI GPU tuning — expose 5/6 of unified RAM to GPU via TTM
      # Without this, Vulkan only sees ~64GB on 128GB Strix Halo.
      (optionals (behavesAs.center) [
        "ttm.page_pool_size=27787264"
        "ttm.pages_limit=27787264"
      ])
      # T14 Gen2 Intel (Tiger Lake) — touchpad and suspend fixes.
      # i8042.nomux: fixes erratic cursor / ghost touches from AUX mux conflict.
      # acpi.ec_no_wakeup: prevents spurious EC wakeups on ThinkPads.
      (optional node.disablesAuxMultiplexing "i8042.nomux=1")
      (optional node.disablesEcWakeup "acpi.ec_no_wakeup=1")
      (optional node.needsAcpiGpe6dMasked "acpi_mask_gpe=0x6D")
      (optional (
        resume != null && resume.swapFileOffset != null
      ) "resume_offset=${toString resume.swapFileOffset}")
    ];

  };

  systemd.services.lock-before-sleep = mkIf behavesAs.edge {
    description = "Lock all sessions before sleep";
    before = [ "sleep.target" ];
    wantedBy = [ "sleep.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lockActiveSessions}";
    };
  };

  # Reapply model-specific device wake policy at boot and before every sleep.
  # Do not mask shared GPEs: Ethernet/USB wake requests are disabled at source.
  systemd.services.disable-spurious-wakeups = mkIf node.suppressesSpuriousWake {
    description = "Disable model-specific spurious suspend wake sources";
    before = [ "sleep.target" ];
    wantedBy = [ "multi-user.target" ];
    requiredBy = [ "sleep.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = disableSpuriousWakeups;
    };
  };

  systemd.services.wispr-keyboard-uaccess-refresh = {
    description = "Refresh physical keyboard uaccess state";
    wantedBy = [ "multi-user.target" ];
    wants = [ "systemd-udevd.service" ];
    after = [ "systemd-udevd.service" ];
    restartTriggers = [ wisprKeyboardUaccessRules ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.systemd}/bin/udevadm trigger --action=add --subsystem-match=input --sysname-match=event* --property-match=ID_INPUT_KEYBOARD=1
      ${pkgs.systemd}/bin/udevadm settle
    '';
  };

  # Headless nodes: set EPP to "power" for aggressive idle downclocking.
  # The sysfs file only exists on CPUs with EPP support (AMD amd-pstate,
  # Intel intel_pstate HWP), so the rule is a no-op on unsupported hardware.
  systemd.tmpfiles.rules =
    optionals behavesAs.center [
      "w /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference - - - - power"
    ]
    # Disable XHCI wakeup at PCI level. Gen5 firmware shares GPE 0x6D with
    # other devices: disable this observed wake source, not the shared GPE.
    ++ optional node.disablesXhciPciWake "w /sys/devices/pci0000:00/0000:00:14.0/power/wakeup - - - - disabled";

  powerManagement = {
    powertop.enable = true;
  }
  // optionalAttrs node.disablesThinkpadPowerLed {
    powerUpCommands = ''
      echo 0 > /sys/devices/platform/thinkpad_acpi/leds/tpacpi::power/brightness
    '';
    powerDownCommands = "";
  };

  programs = { };

  console.useXkbConfig = true;

  environment = {
    systemPackages =
      with pkgs;
      [ lm_sensors ]
      ++ optionals node.usesIntelTools intelUtils
      ++ optionals sizeAtLeast.large [ v4l-utils ]
      ++ optionals (sizeAtLeast.max && behavesAs.edge) waydroidPackages;

  };

  users.groups.plugdev = { };

  services = {
    # TODO
    fwupd.enable = true;

    geoclue2 = {
      enable = sizeAtLeast.min;
      enableDemoAgent = lib.mkOverride 0 true;
      enableStatic = fixedLocation != null;
      staticLatitude = geoclueLocation.latitude;
      staticLongitude = geoclueLocation.longitude;
      staticAltitude = geoclueLocation.altitude;
      staticAccuracy = geoclueLocation.accuracy;
      geoProviderUrl = "https://beacondb.net/v1/geolocate";
      appConfig.redshift = {
        isAllowed = true;
        isSystem = true;
      };
      appConfig.chroma = {
        isAllowed = true;
        isSystem = false;
      };
    };

    localtimed = {
      enable = sizeAtLeast.min;
    };

    printing = {
      enable = true;
      cups-pdf.enable = sizeAtLeast.min;
      drivers = printingDriversPkgs;
    };

    throttled.enable = node.needsIntelThrottlingFix;

    udev = {
      packages = [ wisprKeyboardUaccessRules ];
      extraRules = ''
        # whisrs virtual-keyboard injection
        KERNEL=="uinput", SUBSYSTEM=="misc", MODE="0660", GROUP="uinput", TAG+="uaccess"
        KERNEL=="uinput", SUBSYSTEM=="misc", RUN+="${pkgs.acl}/bin/setfacl -m g:uinput:rw /dev/$name"
        # USBasp - USB programmer for Atmel AVR controllers
        SUBSYSTEM=="usb", ATTRS{idVendor}=="16c0", ATTRS{idProduct}=="05dc", GROUP="plugdev"
        # Pro-micro kp-boot-bootloader - Ergodone keyboard
        SUBSYSTEM=="usb", ATTRS{idVendor}=="1209", ATTRS{idProduct}=="bb05", GROUP="plugdev"
      '';
    };

    libinput = {
      enable = hasTouchpad;
      touchpad = {
        naturalScrolling = true;
        tapping = true;
      };
    };

    xserver = {
      xkb.variant = "";
      xkb.options = "caps:ctrl_modifier, altwin:swap_alt_win";

      autoRepeatDelay = 200;
      autoRepeatInterval = 28;

      digimend.enable = false; # Broken
    };

    logind.settings.Login = {
      HandleSuspendKey = suspendOnBattery;
      HandleLidSwitch = lidSwitch.onBattery;
      HandleLidSwitchExternalPower = lidSwitch.onExternalPower;
      HandleLidSwitchDocked = lidSwitch.docked;
    };

    thinkfan = mkIf node.usesThinkpadFanControl {
      enable = true;
      levels = thinkpadFanLevels;
      sensors = [
        {
          type = "tpacpi";
          query = "/proc/acpi/ibm/thermal";
        }
      ];
    };

    thermald = mkIf node.needsThinkpadThermalGuard {
      enable = true;
      configFile = thermaldEightyDegreeConfiguration;
      ignoreCpuidCheck = true;
    };

    udisks2.enable = true;

    acpid = {
      enable = true;

      handlers = {
        mute = {
          action = ''
            wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle
          '';
          event = "button/mute";
        };
        volumeup = {
          action = ''
            wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%+
          '';
          event = "button/volumeup";
        };
        volumedown = {
          action = ''
            wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-
          '';
          event = "button/volumedown";
        };
        mutemic = {
          action = ''
            wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle
          '';
          event = "button/f20";
        };
        brightnessup = {
          action = ''
            ${brightnessCtl}/bin/brightness-ctl up
          '';
          event = "video/brightnessup";
        };
        brightnessdown = {
          action = ''
            ${brightnessCtl}/bin/brightness-ctl down
          '';
          event = "video/brightnessdown";
        };
      };

    };
  };

  virtualisation = {
    # libvirtd + waydroid: Max-tier per Li (heavy: ~100MB libvirt,
    # ~2GB waydroid). isLargeEdge now means sizeAtLeast.large so these go
    # inline gated on Max + edge instead.
    libvirtd.enable = sizeAtLeast.max && behavesAs.edge;
    waydroid.enable = sizeAtLeast.max && behavesAs.edge;
    spiceUSBRedirection.enable = sizeAtLeast.large;
  };
}
