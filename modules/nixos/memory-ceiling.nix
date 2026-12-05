# vision:criomos-memory-ceiling:0 — nothing a thread runs can take the
# machine down.
#
# The machine's memory, and likewise its swap, is cut in three: UserShare
# for `user.slice` (all a logged-in user runs: the desktop, Herdr, every
# thread and every command of a thread), SystemShare for `system.slice` (the
# machine's own services, the Nix daemon and its builds among them), and the
# rest left to the kernel. A process that grows until its slice's ceiling of
# memory and swap is reached is killed there by the kernel, the largest one,
# and under `DefaultOOMPolicy=continue` everything else goes on.
#
# The kernel gives the root group no ceiling, so the two slices carry it;
# only PID 1 and the kernel stay outside them.
#
# MemoryMax takes a share of physical memory directly (`62%`). The swap
# ceiling is written in bytes, computed from the swap this configuration
# declares: systemd 262 takes a MemorySwapMax percentage of physical memory,
# not of swap as its manual says (flows/c87c98/s1dn/vm-trial.md).
{
  config,
  lib,
  horizon,
  ...
}:
let
  inherit (lib)
    mkOption
    types
    mapAttrs
    optionalAttrs
    ;

  cfg = config.criomos.memoryCeiling;

  # A node's own ceiling, when its cluster data carries one.
  projected = horizon.node.memoryCeiling or null;

  mebibyte = 1024 * 1024;

  ramGib = horizon.node.machine.hardware.ramGib or null;

  # Every swap device must declare its size, and compressed swap needs the
  # node's memory, for the machine's swap to be known at evaluation.
  sizedSwapDevices = builtins.all (device: device.size != null) config.swapDevices;
  compressedSwapKnown = !config.zramSwap.enable || ramGib != null;
  swapKnown = sizedSwapDevices && compressedSwapKnown;

  swapFileBytes = lib.foldl' (sum: device: sum + device.size * mebibyte) 0 config.swapDevices;
  compressedSwapBytes =
    if config.zramSwap.enable then
      ramGib * 1024 * mebibyte * config.zramSwap.memoryPercent / 100
    else
      0;
  swapBytes = swapFileBytes + compressedSwapBytes;

  shareOf = total: percent: total * percent / 100;

  sliceCeiling =
    percent:
    {
      MemoryMax = "${toString percent}%";
    }
    // optionalAttrs swapKnown {
      MemorySwapMax = toString (shareOf swapBytes percent);
    };

  percentOption =
    default: description:
    mkOption {
      type = types.ints.between 1 99;
      inherit default description;
    };
in
{
  options.criomos.memoryCeiling = {
    enable = mkOption {
      type = types.bool;
      default = !(horizon.node.isRemoteNixBuilder or false);
      defaultText = lib.literalExpression "!horizon.node.isRemoteNixBuilder";
      description = ''
        Whether this node carries the memory ceiling. The build machine does
        not, until it is ruled how its builds are counted (direction, ewkq):
        under SystemShare every Nix build would share 15% of its memory.
      '';
    };
    userShare = percentOption (if projected != null then projected.userShare else 62) ''
      UserShare: the percent of the machine's memory, and likewise of its
      swap, that `user.slice` may hold. The node's own value comes from its
      cluster data's MemoryCeiling; the default is the big part of the golden
      cut, 62.
    '';
    systemShare = percentOption (if projected != null then projected.systemShare else 15) ''
      SystemShare: the percent of the machine's memory, and likewise of its
      swap, that `system.slice` may hold. The node's own value comes from its
      cluster data's MemoryCeiling; the default is the small part of what the
      golden cut leaves, 15.
    '';
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.userShare + cfg.systemShare < 100;
        message = "criomos.memoryCeiling: UserShare ${toString cfg.userShare} and SystemShare ${toString cfg.systemShare} leave the kernel no reserve; their sum must stay under 100.";
      }
    ];

    warnings = lib.optional (!swapKnown) (
      "criomos.memoryCeiling: this node's swap size is not known at evaluation "
      + "(a swap device without a declared size, or compressed swap on a node whose cluster data gives no RAM), "
      + "so its slices carry a memory ceiling and no swap ceiling."
    );

    systemd.slices = mapAttrs (_: percent: { sliceConfig = sliceCeiling percent; }) {
      user = cfg.userShare;
      system = cfg.systemShare;
    };

    # A ceiling reached is a kill inside its slice, never a panic of the
    # machine: panic_on_oom 2 would panic even on a slice's own OOM.
    boot.kernel.sysctl."vm.panic_on_oom" = 0;

    # A unit that loses a process to the OOM killer goes on, unless that
    # process is its main one.
    systemd.settings.Manager.DefaultOOMPolicy = "continue";
    systemd.user.settings.Manager.DefaultOOMPolicy = "continue";
  };
}
