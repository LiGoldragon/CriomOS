{
  config,
  horizon,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.criomos.loginMemoryBudget;
  defaults = builtins.fromJSON (builtins.readFile ./defaults.json);
  node = horizon.node;
  serving =
    lib.any (field: (node.behavesAs or { }).${field} or false) defaults.servingRoles
    || lib.any (field: node.${field} or false) defaults.servingNodeFields;
  percentages = pkgs.writeText "login-memory-budget-percentages" ''
    ${toString cfg.highPercent} ${toString cfg.maxPercent}
  '';
  accounts = pkgs.writeText "login-memory-budget-accounts" (
    lib.concatLines (lib.attrNames (lib.filterAttrs (_: user: user.isNormalUser) config.users.users))
  );
  generate = pkgs.writeShellScript "login-memory-budget-generator" ''
    exec ${pkgs.runtimeShell} ${./generate.sh} "$@" ${percentages} ${accounts} ${lib.getExe pkgs.getent} ${lib.getExe' pkgs.coreutils "mkdir"}
  '';
  percent =
    field: description:
    lib.mkOption {
      type = lib.types.ints.between 1 99;
      default = defaults.${field};
      inherit description;
    };
in
{
  options.criomos.loginMemoryBudget = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = serving;
      description = "Bound normal login accounts on a serving node. A normal account's SSH sessions, other logins, and user services share one limit.";
    };
    highPercent = percent "highPercent" "Percent of physical memory where reclamation and allocation throttling start.";
    maxPercent = percent "maxPercent" "Hard cap as a percent of physical memory, enforced separately for each normal account.";
  };

  config = lib.mkIf (cfg.enable && config.services.openssh.enable) {
    assertions = [
      {
        assertion = cfg.highPercent < cfg.maxPercent;
        message = "The login memory budget's high percentage must be below its hard ceiling.";
      }
    ];

    systemd.generators.criomos-login-memory-budget = generate;

    # Kernel cgroup OOM must not panic the machine; systemd must not extend the
    # kernel's selection of a process to every process in its login session.
    boot.kernel.sysctl."vm.panic_on_oom" = 0;
    systemd.units."session-.scope" = {
      overrideStrategy = "asDropin";
      text = ''
        [Scope]
        OOMPolicy=continue
      '';
    };
  };
}
