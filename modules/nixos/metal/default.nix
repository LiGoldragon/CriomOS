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
  inherit (horizon.node.machine.hardware) model;
  suspendWakePolicy = import ./suspend-wake-policy.nix { inherit lib pkgs model; };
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
  inherit (horizon.node) behavesAs;
  sizeMagnitude = horizon.node.size;
  size = {
    min = builtins.elem sizeMagnitude [
      "Min"
      "Medium"
      "Large"
      "Max"
    ];
    large = builtins.elem sizeMagnitude [
      "Large"
      "Max"
    ];
    max = sizeMagnitude == "Max";
  };
  nodeServices = import ../../../nix-helpers/node-services.nix { inherit lib; };
  capabilities = horizon.node.capabilities;

  # A Horizon projection says what the machine is: `machine.hardware.model` is
  # an operator-supplied string.  What it means for this system is CriomOS's
  # own business.
  # horizon-rs f1a5eca retired `KnownModel`, `ComputerIs` and `TypeIs` as
  # "enum-shadow structs" — consumer policy booleans living in the producer's
  # contract — so the classification sits here, beside the systemd units and
  # kernel branches that read it.  Add a row when a machine warrants a config
  # branch.  An unrecognised or absent model is an evaluation error below,
  # never an all-false default: a default would silently disable every
  # ThinkPad's battery, thermal and lid handling.
  modelFactsIndex = {
    "all-x86-64" = {
      isThinkpad = false;
      chipIsIntel = false;
      isRpi3b = false;
    };
    "GMKtec EVO-X2" = {
      isThinkpad = false;
      chipIsIntel = false;
      isRpi3b = false;
      # In its deep sleep (IPS), entered as soon as no screen is left, the
      # display hardware forgets that it waits for a screen to come back:
      # the driver is never told, and the screen stays dark.
      displaySleepLosesScreen = true;
    };
    rock64 = {
      isThinkpad = false;
      chipIsIntel = false;
      isRpi3b = false;
    };
    rpi3B = {
      isThinkpad = false;
      chipIsIntel = false;
      isRpi3b = true;
    };
    ThinkPadE15Gen2Intel = {
      isThinkpad = true;
      chipIsIntel = true;
      isRpi3b = false;
    };
    ThinkPadT14Gen1Intel = {
      isThinkpad = true;
      chipIsIntel = true;
      isRpi3b = false;
      # Its touchpad (Synaptics TM3471-020) shows a short tap for one report
      # or not at all; the likely cause is that the driver writes its doze
      # holdoff back as zero.
      touchpadLosesTapsOnZeroDozeHoldoff = true;
    };
    ThinkPadT14Gen2Intel = {
      isThinkpad = true;
      chipIsIntel = true;
      isRpi3b = false;
    };
    ThinkPadT14Gen5Intel = {
      isThinkpad = true;
      chipIsIntel = true;
      isRpi3b = false;
      # Its s2idle stops short of the deepest substate, so a suspend on
      # battery hibernates after a while instead of draining it.
      hibernatesOnBattery = true;
      # Where the hibernation image starts inside the swap file on the root
      # disk: the first physical block of /swapfile, read with
      # `filefrag -v /swapfile` (row 0, physical_offset, in 4 KiB blocks).
      # It is the placement of one file on one disk, so it belongs with the
      # swap device in the cluster data; it is here until Horizon carries it.
      swapFileResumeOffset = 139919360;
      # Its cable card damages a frame now and then in its power state K1:
      # nine in 8 GB with it, none in 6 GB without it.
      ethernetDamagesFramesInK1 = true;
    };
    ThinkPadX230 = {
      isThinkpad = true;
      chipIsIntel = true;
      isRpi3b = false;
    };
    ThinkPadX240 = {
      isThinkpad = true;
      chipIsIntel = true;
      isRpi3b = false;
    };
    ThinkPadX250 = {
      isThinkpad = true;
      chipIsIntel = true;
      isRpi3b = false;
    };
  };

  modelFacts =
    if model == null then
      throw ''
        This bare-metal node's Horizon projection leaves machine.hardware.model unset.
        CriomOS metal policy (battery thresholds, thinkfan, microcode, kernel modules)
        is selected by model, so there is nothing to select.  Give the node a model in
        its Horizon definition.
      ''
    else
      modelFactsIndex.${model} or (throw ''
        CriomOS does not classify the machine model ${model}.
        Add a row for it to modelFactsIndex in modules/nixos/metal/default.nix
        saying whether it is a ThinkPad, whether its chip is Intel, and whether
        it is a Raspberry Pi 3B.
      '');

  # `chipIsIntel` is a model fact, so it comes from the same row.  The retired
  # projection derived it as `resolved_arch.is_intel()` — true across the whole
  # x86_64 architecture — which claimed Intel microcode and Intel GPU drivers
  # for every AMD machine in the estate.  Reading it per model is both the
  # correction and one mechanism fewer.
  inherit (modelFacts) isThinkpad chipIsIntel isRpi3b;

  # systemd-logind lid policy.  This was never hardware classification: the
  # derivation horizon-rs carried as `BehavesAs::lid_switch_policy` before
  # f1a5eca reads only center/lowPower/edge, all three of which the current
  # projection still carries, and its outputs are logind.conf strings.  So it
  # is reproduced verbatim here, where logind lives.
  # A model whose s2idle drains the battery suspends then hibernates on
  # battery: the image goes to the swap file on the root disk, whose device
  # and offset are declared below. On mains, suspend-then-hibernate does
  # not hibernate, and the external-power lid policy below stays as it is.
  hibernatesOnBattery = modelFacts.hibernatesOnBattery or false;
  # The hibernation image is resumed from the swap file on the root disk,
  # declared here: the root file system's device and the file's offset.
  rootDisk = lib.findFirst (disk: disk.mount == "/") null (horizon.node.installation.disks or [ ]);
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

  batteryCtl = pkgs.writeShellScriptBin "battery-ctl" ''
    set -eu
    usage() { echo "usage: battery-ctl care | full | restore | status"; exit 1; }
    bat=/sys/class/power_supply/BAT0
    mode_file=/run/battery-charge-mode
    lock_file=/run/battery-charge-mode.lock
    [ -d "$bat" ] || { echo "no battery found"; exit 1; }
    set_thresholds() {
      # thinkpad_acpi requires start < end at all times.
      # Write whichever direction widens the window first.
      local cur_start cur_end
      cur_start=$(cat "$bat/charge_control_start_threshold")
      cur_end=$(cat "$bat/charge_control_end_threshold")
      if [ "$cur_start" = "$1" ] && [ "$cur_end" = "$2" ]; then
        return 0
      fi
      if [ "$1" -ge "$cur_start" ]; then
        echo "$2" > "$bat/charge_control_end_threshold"
        echo "$1" > "$bat/charge_control_start_threshold"
      else
        echo "$1" > "$bat/charge_control_start_threshold"
        echo "$2" > "$bat/charge_control_end_threshold"
      fi
      [ "$(cat "$bat/charge_control_start_threshold")" = "$1" ] &&
        [ "$(cat "$bat/charge_control_end_threshold")" = "$2" ]
    }
    case "''${1:-status}" in
      care|full|restore)
        exec 9<>"$lock_file"
        ${pkgs.util-linux}/bin/flock -x 9
        mode="$1"
        if [ "$mode" = restore ]; then
          if [ -r "$mode_file" ]; then mode=$(cat "$mode_file"); else mode=care; fi
        else
          printf '%s\n' "$mode" > "$mode_file"
        fi
        case "$mode" in
          care) set_thresholds 75 80; echo "battery care: 75–80%" ;;
          full) set_thresholds 90 95; echo "full charge: 90–95%" ;;
          *) echo "invalid recorded battery mode" >&2; exit 1 ;;
        esac
        ;;
      status)
        echo "start: $(cat "$bat/charge_control_start_threshold")%"
        echo "stop:  $(cat "$bat/charge_control_end_threshold")%"
        echo "level: $(cat "$bat/capacity")%"
        echo "state: $(cat "$bat/status")"
        ;;
      *) usage ;;
    esac
  '';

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

  needsThinkpadThermalGuard = isThinkpad && chipIsIntel;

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

  modelFirmwareIndex = with pkgs; {
    ThinkPadE15Gen2Intel = [ sof-firmware ];
    ThinkPadT14Gen1Intel = [ sof-firmware ];
    ThinkPadT14Gen2Intel = [ sof-firmware ];
    # ThinkPad T14 Gen 5 Intel / Meteor Lake CNVi exposes Intel AX211
    # Bluetooth as USB 8087:0033 and needs linux-firmware's
    # intel/ibt-0180-0041.{sfi,ddc} after resume or module reload. Keep
    # it in the model-specific firmware set so BaseHost generations do not
    # drop Bluetooth firmware.
    ThinkPadT14Gen5Intel = [
      linux-firmware
      sof-firmware
    ];
    rpi3B = [ raspberrypiWirelessFirmware ];
  };

  modelSpecificFirmware = modelFirmwareIndex."${model}" or [ ];

  modelSpecificPowerTweaks = {
    ThinkPadE15Gen2Intel = {
      powerUpCommands = ''
        echo 0 > /sys/devices/platform/thinkpad_acpi/leds/tpacpi::power/brightness
      '';
      powerDownCommands = "";
    };
  };

  hasModelSpecificPowerTweaks = model != null && builtins.hasAttr model modelSpecificPowerTweaks;

  intelT14StorageAndThunderboltModules = [
    "nvme"
    "thunderbolt"
    "sd_mod"
  ];

  modelKernelModulesIndex = {
    "GMKtec EVO-X2" = [
      "nvme"
      "mt7925e"
    ];
    ThinkPadE15Gen2Intel = [
      "nvme"
      "thunderbolt"
    ];
    ThinkPadT14Gen1Intel = intelT14StorageAndThunderboltModules;
    ThinkPadT14Gen2Intel = intelT14StorageAndThunderboltModules;
    ThinkPadT14Gen5Intel = [
      "nvme"
      "thunderbolt"
      "sd_mod"
      "i915"
    ];
    ThinkPadX250 = [
      "usb_storage"
      "rtsx_pci_sdmmc"
    ];
  };

  modelSpecificKernelModules = modelKernelModulesIndex."${model}" or [ ];

  waydroidPackages = with pkgs; [
    # Investigate: Clipboard passing still not working reliably
    wl-clipboard
    python3Packages.pyclip
  ];

  # Operator opt-in via the projected printing capability. The
  # bundle is ~300-500 MB (hplip, samsung, epson) — only worth installing
  # on nodes that actually have a printer reachable.
  printingDriversPkgs = lib.optionals (nodeServices.has capabilities "printing") (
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

  isGenericModel = model == "all-x86-64";

  amdGpuModels = [
    "GMKtec EVO-X2"
  ];

  gpuUsesAmdGpu = isGenericModel || builtins.elem model amdGpuModels;

  treatAsIntel = chipIsIntel && !gpuUsesAmdGpu;

  gpuUsesVaapi =
    isGenericModel
    || builtins.elem model [
      "ThinkPadX230"
      "ThinkPadX240"
      "ThinkPadX250"
    ];

  # Codec driver decision per Li 2026-04-25 + agent research:
  # - intel-media-driver (~80MB) is the modern iHD VAAPI backend. Always
  #   install on Intel iGPU systems; software fallback is silent if
  #   VAAPI isn't engaged.
  # - vpl-gpu-rt (~500MB) is the modern VPL runtime — only useful at
  #   Gen 12+ (Tiger Lake / Alder Lake / Meteor Lake / newer); add only
  #   when wantsHwVideoAccel is set AND the iGPU is new enough.
  # - intel-compute-runtime (~100MB OpenCL) is essentially niche on
  #   Intel iGPUs (Darktable disables by default; Blender doesn't
  #   support); dropped from default closure pending a real consumer.
  chipGen = horizon.node.machine.hardware.chipGeneration;
  igpuIsModern = chipGen != null && chipGen >= 12;
  wantsHwVideoAccel = nodeServices.has capabilities "hardwareVideo";

  intelGpuDrivers =
    if gpuUsesVaapi then
      [ pkgs.intel-vaapi-driver ]
    else if treatAsIntel then
      [ pkgs.intel-media-driver ] ++ optionals (wantsHwVideoAccel && igpuIsModern) [ pkgs.vpl-gpu-rt ]
    else
      [ ];

in
mkIf behavesAs.bareMetal {
  systemd.sleep.settings.Sleep = mkIf hibernatesOnBattery {
    HibernateDelaySec = config.criomos.sleep.hibernateDelay;
  };
  boot.resumeDevice = mkIf (hibernatesOnBattery && rootDisk != null) rootDisk.device;

  assertions = optional isThinkpad {
    assertion = !(builtins.any (level: builtins.elem "level auto" level) thinkpadFanLevels);
    message = "ThinkPad fan policy must keep user-space fan control at high temperatures; do not use `level auto`.";
  };

  hardware = {
    cpu.intel.updateMicrocode = chipIsIntel;

    # Broad firmware remains enabled for normal deployments, while
    # synthetic/home-off builds can opt out and rely on model-specific
    # firmware below.
    enableAllFirmware = includeAllFirmware;

    firmware = modelSpecificFirmware;

    ledger.enable = behavesAs.edge;

    graphics.enable = true;
    graphics.extraPackages = optionals treatAsIntel intelGpuDrivers;
  };

  location.provider = if size.min then "geoclue2" else "manual";

  boot = {
    extraModulePackages =
      [ ]
      ++ (optional isThinkpad config.boot.kernelPackages.acpi_call)
      ++ (optional (modelFacts.touchpadLosesTapsOnZeroDozeHoldoff or false) (
        config.boot.kernelPackages.callPackage ./synaptics-rmi4-doze { }
      ));

    initrd = {
      availableKernelModules = [
        "xhci_pci"
        "usb_storage"
      ];
    };

    kernelModules = [
      "coretemp"
    ]
    ++ modelSpecificKernelModules
    ++ (optional gpuUsesAmdGpu "amdgpu")
    ++ (optional (size.min && behavesAs.edge) "uinput");

    # T14 Gen2 Intel (Tiger Lake) suspend fixes:
    # MHI (Quectel WWAN modem) returns -EBUSY on suspend, aborting sleep.
    # IPU6 camera driver breaks s2idle on kernel 6.16+.
    extraModprobeConfig = optionalString (model == "ThinkPadT14Gen2Intel") ''
      blacklist mhi
      blacklist mhi_ep
      blacklist mhi_net
      blacklist mhi_pci_generic
      blacklist mhi_wwan_ctrl
      blacklist mhi_wwan_mbim
      blacklist intel_ipu6
      blacklist intel_ipu6_psys
    '';

    kernelParams = lib.concatLists [
      (
        if isRpi3b then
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
      # dcdebugmask=0x800, with it where the model needs it: no deep sleep of
      # the display hardware (IPS).
      (optionals gpuUsesAmdGpu [
        "amdgpu.cwsr_enable=0"
        "amdgpu.gpu_recovery=1"
        "amdgpu.dcdebugmask=${if modelFacts.displaySleepLosesScreen or false then "0xa00" else "0x200"}"
      ])
      # largeAI GPU tuning — expose 5/6 of unified RAM to GPU via TTM
      # Without this, Vulkan only sees ~64GB on 128GB Strix Halo.
      (optionals (behavesAs.center) [
        "ttm.page_pool_size=27787264"
        "ttm.pages_limit=27787264"
      ])
      # T14 Gen2 Intel (Tiger Lake) — touchpad and suspend fixes.
      # i8042.nomux: fixes erratic cursor / ghost touches from AUX mux conflict.
      # acpi.ec_no_wakeup: prevents spurious EC wakeups on ThinkPads.
      (optionals (model == "ThinkPadT14Gen2Intel") [
        "i8042.nomux=1"
        "acpi.ec_no_wakeup=1"
      ])
      (optionals (model == "ThinkPadT14Gen5Intel") [
        "acpi_mask_gpe=0x6D"
      ])
      (optionals (hibernatesOnBattery && modelFacts ? swapFileResumeOffset) [
        "resume_offset=${toString modelFacts.swapFileResumeOffset}"
      ])
    ];

  };

  # Boot applies care; post-resume and power-supply events reapply it.
  systemd.services.battery-charge-default = mkIf isThinkpad {
    description = "Set battery charge thresholds to care mode";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${batteryCtl}/bin/battery-ctl care";
    };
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
  systemd.services.disable-spurious-wakeups = mkIf suspendWakePolicy.enabled {
    description = "Disable model-specific spurious suspend wake sources";
    before = [ "sleep.target" ];
    wantedBy = [ "multi-user.target" ];
    requiredBy = [ "sleep.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = suspendWakePolicy.script;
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
    ++ optionals isThinkpad [
      "f /run/battery-charge-mode 0660 root power - care"
      "f /run/battery-charge-mode.lock 0660 root power -"
    ]
    # Disable XHCI wakeup at PCI level. Gen5 firmware shares GPE 0x6D with
    # other devices: disable this observed wake source, not the shared GPE.
    ++
      optionals
        (builtins.elem model [
          "ThinkPadT14Gen2Intel"
          "ThinkPadT14Gen5Intel"
        ])
        [
          "w /sys/devices/pci0000:00/0000:00:14.0/power/wakeup - - - - disabled"
        ];

  powerManagement =
    let
      pmBase = {
        powertop.enable = true;
        resumeCommands = optionalString isThinkpad "${batteryCtl}/bin/battery-ctl restore";
      };
    in
    pmBase // (optionalAttrs hasModelSpecificPowerTweaks modelSpecificPowerTweaks."${model}");

  programs = { };

  console.useXkbConfig = true;

  environment = {
    systemPackages =
      with pkgs;
      [ lm_sensors ]
      ++ optionals chipIsIntel intelUtils
      ++ optionals size.large [ v4l-utils ]
      ++ optionals (size.max && behavesAs.edge) waydroidPackages
      ++ optional isThinkpad batteryCtl;

  };

  users.groups.plugdev = { };
  users.groups.power = mkIf isThinkpad { };

  services = {
    # TODO
    fwupd.enable = true;

    geoclue2 = {
      enable = size.min;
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
      enable = size.min;
    };

    printing = {
      enable = true;
      cups-pdf.enable = size.min;
      drivers = printingDriversPkgs;
    };

    udev = {
      packages = [ wisprKeyboardUaccessRules ];
      extraRules = ''
        # Battery charge threshold — grant group write so unprivileged users can toggle
        SUBSYSTEM=="power_supply", KERNEL=="BAT*", RUN+="${pkgs.bash}/bin/bash -c '${pkgs.coreutils}/bin/chgrp power /sys%p/charge_control_start_threshold /sys%p/charge_control_end_threshold 2>/dev/null; ${pkgs.coreutils}/bin/chmod g+w /sys%p/charge_control_start_threshold /sys%p/charge_control_end_threshold 2>/dev/null'"
        # Power-supply events answer charger connection and battery reappearance.
        ${optionalString isThinkpad ''
          ACTION=="add|change", SUBSYSTEM=="power_supply", ATTR{online}=="1", RUN+="${batteryCtl}/bin/battery-ctl restore"
          ACTION=="add", SUBSYSTEM=="power_supply", ATTR{type}=="Battery", RUN+="${batteryCtl}/bin/battery-ctl restore"
        ''}
        ${optionalString (modelFacts.ethernetDamagesFramesInK1 or false) ''
          # The Intel cable card keeps out of its power state K1.
          ACTION=="add", SUBSYSTEM=="net", DRIVERS=="e1000e", RUN+="${pkgs.ethtool}/bin/ethtool --set-priv-flags $name disable-k1 on"
        ''}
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

    thinkfan = mkIf isThinkpad {
      enable = true;
      levels = thinkpadFanLevels;
      sensors = [
        {
          type = "tpacpi";
          query = "/proc/acpi/ibm/thermal";
        }
      ];
    };

    thermald = mkIf needsThinkpadThermalGuard {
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
    # ~2GB waydroid). isLargeEdge now means size.large so these go
    # inline gated on Max + edge instead.
    libvirtd.enable = size.max && behavesAs.edge;
    waydroid.enable = size.max && behavesAs.edge;
    spiceUSBRedirection.enable = size.large;
  };
}
