{ config, horizon, lib, pkgs, ... }:
let
  inherit (lib) mkIf mkOption types;
  budget = config.criomos.workMemoryBudget;
  accountBudget = config.criomos.loginMemoryBudget.enable && config.services.openssh.enable;
  systemCeiling = config.criomos.memoryCeiling.enable or false;
  percent = types.ints.between 1 99;
  share = value: "${toString value}%";
  slice = "disposable";
  defaultDropIn = "40-criomos-work-memory.conf";
  recoveryName = "work-memory-recovery";
  # What fills the shared limit stays, so a recovery login may only use half of
  # what is left below the account's brake: with more it would reach the brake,
  # where every command of the account waits, before a limit of its own.
  recoveryPercent =
    if budget.recoveryPercent != null then
      budget.recoveryPercent
    else if accountBudget then
      lib.max 1 (lib.min budget.jobPercent
        ((config.criomos.loginMemoryBudget.highPercent - budget.sharedPercent) / 2))
    else
      budget.jobPercent;
  retryWindow = 5;
  timeout = lib.getExe' pkgs.coreutils "timeout";
  recoveryAttach = pkgs.writeShellScript "work-memory-recovery-attach" ''
    unit=$1
    pid=$2
    ${lib.getExe' pkgs.systemd "systemctl"} --user start "$unit" &&
      exec ${lib.getExe' pkgs.systemd "busctl"} --user --quiet call \
        org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager \
        AttachProcessesToUnit ssau "$unit" "" 1 "$pid"
  '';
  markedMax = if budget.markedJobMaxPercent == null then budget.jobPercent else budget.markedJobMaxPercent;
  managerPolicy = pkgs.writeShellScript "work-memory-user-generator" ''
    record=$(${lib.getExe pkgs.getent} -s files passwd "$UID") || exit 0
    user=''${record%%:*}
    case "$user" in
      ${lib.concatMapStringsSep "|" lib.escapeShellArg (lib.attrNames budget.sshAccounts)}) ;;
      *) exit 0 ;;
    esac
    # A real declared fragment, not the caller's choice of a transient name,
    # opts out. Keep any slice, limits and OOM policy that declaration owns.
    # What is set aside is written before the defaults, and the defaults only
    # when it could be listed: cut short, this bounds nothing, never a service.
    aside=(init.scope)
    units=$(${lib.getExe' pkgs.systemd "systemd-analyze"} --user unit-paths) || exit
    while IFS= read -r directory; do
      case "$directory" in
        /run/current-system/sw/* | /run/user/*/systemd/user) ;;
        /run/*) continue ;;
      esac
      for fragment in "$directory"/*.service; do
        [[ -e "$fragment" || -L "$fragment" ]] && aside+=("''${fragment##*/}")
      done
    done <<< "$units"
    aside=("''${aside[@]/#/"$1/"}")
    ${lib.getExe' pkgs.coreutils "mkdir"} -p "$1/service.d" "$1/scope.d" "''${aside[@]/%/.d}" || exit
    for name in "''${aside[@]}"; do
      : > "$name.d/${defaultDropIn}" || exit
    done
    for section in Service Scope; do
      printf '%s\n' "[$section]" Slice=${slice}.slice MemoryMax=${share budget.jobPercent} OOMPolicy=kill \
        > "$1/''${section,,}.d/${defaultDropIn}"
    done
  '';
  setMarkedLimit = pkgs.writeShellScript "work-memory-marked-limit" ''
    unit=$1
    percent=$2
    shift 2
    ${lib.getExe' pkgs.systemd "systemctl"} --user set-property --runtime "$unit" "MemoryMax=$percent%" || exit
    exec "$@"
  '';
  runner = pkgs.writeShellScriptBin "run-disposable" ''
    requested=
    if [[ ''${1-} == --memory-percent ]]; then
      requested=''${2-}
      if [[ ! "$requested" =~ ^[1-9][0-9]?$ ]] ||
        (( requested > ${toString markedMax} )); then
        printf '%s\n' 'Requested memory is outside this node’s marked-job range.' >&2
        exit 2
      fi
      shift 2
    fi
    if [[ ''${1-} == -- ]]; then shift; fi
    (( $# > 0 )) || exit 2
    IFS=: read -r _ _ group < /proc/self/cgroup
    case "$group" in
      */${slice}.slice/*.scope) [[ -n $requested ]] || exec "$@" ;;
    esac
    # A name of its own: systemd-run names a scope after its process, and what
    # the job executes in turn may be a systemd-run with the same one.
    unit="disposable-$$-''${EPOCHREALTIME//[.,]/}"
    if [[ -n $requested ]]; then
      set -- ${setMarkedLimit} "$unit.scope" "$requested" "$@"
    fi
    exec ${lib.getExe' pkgs.systemd "systemd-run"} --user --scope --quiet --collect \
      --unit="$unit" \
      --slice=${slice}.slice --expand-environment=no --description="Disposable work" \
      --property=MemoryMax=${share budget.jobPercent} --property=OOMPolicy=kill -- "$@"
  '';
  encodeShell = spec: if lib.isDerivation spec then lib.getExe spec else spec;
  loginDefault = encodeShell config.users.defaultUserShell;
  mkLoginShell =
    configuredShell:
    let
      realShell = if configuredShell == null then loginDefault else configuredShell;
      name = baseNameOf realShell;
      dispatcher = pkgs.writeShellScript "work-memory-dispatch" ''
        invokedAs=$1
        shift
        # The login moves itself into its scope and stays the same process, so a
        # manager that does not answer cannot refuse it. A switch renews the
        # manager: it is asked again for five seconds, and only then is the login
        # let in without a limit of its own.
        enterScope() {
          local key value max tries slice=${slice}.slice
          local unit="disposable-$$-''${EPOCHREALTIME//[.,]/}.scope"
          local work="/sys/fs/cgroup''${group%/session-*}/user@$UID.service/${slice}.slice"
          # Files that jobs left in memory are freed by no kill. Where they fill
          # the shared limit, the login leaves it for a small one of its own, so
          # that they can be removed.
          if [[ -r $work/memory.stat ]] && read -r max < "$work/memory.max" && [[ $max != max ]]; then
            while read -r key value && [[ $key != shmem ]]; do :; done < "$work/memory.stat"
            if ((value > max / 20 * 19)); then
              local recovery="${recoveryName}@$$-''${EPOCHREALTIME//[.,]/}.service"
              echo "Files left in memory (/dev/shm, /run/user/$UID) fill the limit all logins share: remove them." >&2
              while ((SECONDS < ${toString retryWindow})); do
                if ${timeout} "$((${toString retryWindow} - SECONDS))" ${recoveryAttach} "$recovery" "$$" 2>/dev/null; then
                  IFS=: read -r _ _ group < /proc/self/cgroup
                  [[ $group == */"$recovery" ]] && return
                fi
                read -rt 0.01 <> <(:)
              done
              echo "This login has no memory limit of its own: the account's manager gave no answer." >&2
              return
            fi
          fi
          while ((SECONDS < ${toString retryWindow})); do
            ${timeout} "$((${toString retryWindow} - SECONDS))" ${lib.getExe' pkgs.systemd "busctl"} --user --quiet call \
              org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager \
              StartTransientUnit 'ssa(sv)a(sa(sv))' "$unit" fail 6 \
              Description s "Login over SSH" PIDs au 1 "$$" Slice s "$slice" \
              MemoryMaxScale u ${toString (budget.jobPercent * 4294967295 / 100)} \
              OOMPolicy s kill CollectMode s inactive-or-failed 0 2>/dev/null
            for ((tries = 0; tries < 20; tries++)); do
              IFS=: read -r _ _ group < /proc/self/cgroup
              [[ $group == */session-*.scope ]] || return
              read -rt 0.01 <> <(:)
            done
          done
          echo "This login has no memory limit of its own: the account's manager gave no answer." >&2
        }
        if [[ -n ''${SSH_CONNECTION-} ]]; then
          IFS=: read -r _ _ group < /proc/self/cgroup
          case "$group" in
            */user-"$UID".slice/session-*.scope)
              outside=
              if [[ ''${1-} == -c ]]; then
                for command in ${lib.escapeShellArgs budget.outsideCommands}; do
                  [[ ''${2-} == "$command" || ''${2-} == "$command "* ]] && outside=1
                done
              fi
              [[ -n $outside ]] || enterScope
              ;;
          esac
        fi
        exec -a "$invokedAs" ${lib.escapeShellArg realShell} "$@"
      '';
      packaged = pkgs.runCommandCC "bounded-login-shell" { } ''
        mkdir -p "$out/bin"
        "$CC" $CFLAGS -Wall -Wextra -Werror ${./shell-entry.c} -o "$out/bin/${name}"
        ln -s ${dispatcher} "$out/bin/.work-memory-dispatch"
      '';
    in
    "${packaged}/bin/${name}";
  selectedShells = lib.mapAttrs (_: mkLoginShell) budget.sshAccounts;
in
{
  options.criomos.workMemoryBudget = mkOption {
    default = horizon.node.workMemoryBudget or null;
    type = types.nullOr (types.submodule {
      options = {
        sharedPercent = mkOption {
          type = percent;
          description = "Maximum percent of physical RAM shared by eligible work in one account.";
        };
        jobPercent = mkOption {
          type = percent;
          description = "Maximum percent of physical RAM for one eligible job or SSH login.";
        };
        markedJobMaxPercent = mkOption {
          type = types.nullOr percent;
          default = null;
          description = "Largest cap an explicitly marked job may request, or null to keep the ordinary cap.";
        };
        recoveryPercent = mkOption {
          type = types.nullOr percent;
          default = null;
          description = "Separate cap for a recovery login; null derives it from the account and work ceilings.";
        };
        swapMax = mkOption {
          type = types.nullOr types.ints.unsigned;
          default = null;
          description = "Byte ceiling of swap for eligible work, or null to inherit.";
        };
        outsideCommands = mkOption {
          type = types.listOf types.str;
          default = [ "/run/current-system/sw/bin/unison -server" ];
          description = "Commands over SSH, by how they begin, that are no work to be ended: they stay in their session.";
        };
        sshAccounts = mkOption {
          type = types.attrsOf (types.nullOr types.str);
          default = { };
          description = ''
            Only these normal accounts' SSH payloads and undeclared transient units
            are eligible automatically.
            The value is the otherwise configured shell path, or null for the system default.
          '';
        };
      };
    });
    description = "Node data for early OOM local to explicitly bounded work.";
  };

  config = mkIf (budget != null) {
    assertions = [
      {
        assertion = budget.jobPercent < budget.sharedPercent;
        message = "One work scope must be smaller than the shared work ceiling.";
      }
      {
        assertion = budget.jobPercent <= markedMax && markedMax <= budget.sharedPercent;
        message = "The marked-job ceiling must lie between the ordinary and shared ceilings.";
      }
      {
        assertion =
          !accountBudget
          || budget.sharedPercent < config.criomos.loginMemoryBudget.highPercent;
        message = "The shared work ceiling must be below the account's reclaim brake.";
      }
      {
        assertion = lib.all (name: config.users.users.${name}.isNormalUser or false)
          (lib.attrNames selectedShells);
        message = "Only declared normal accounts may put their SSH work inside the work budget.";
      }
    ];

    # The existing ceilings already declare this unique sysctl when enabled.
    # Without either ceiling, a local workload OOM still must not panic.
    boot.kernel.sysctl."vm.panic_on_oom" = mkIf (!accountBudget && !systemCeiling) 0;

    systemd.user.slices.${slice} = {
      # A switch to a system without this slice, the way back among them, would
      # stop it, and with it every login and job of the account.
      unitConfig.X-StopOnRemoval = false;
      sliceConfig = {
        MemoryMax = share budget.sharedPercent;
      } // lib.optionalAttrs (budget.swapMax != null) {
        MemorySwapMax = budget.swapMax;
      };
    };

    systemd.user.services."${recoveryName}@" = mkIf (selectedShells != { }) {
      description = "Individually bounded SSH recovery login";
      # Somebody's login runs in it: no switch restarts or stops it.
      restartIfChanged = false;
      unitConfig.X-StopOnRemoval = false;
      serviceConfig = {
        Type = "exec";
        ExitType = "cgroup";
        Slice = "app.slice";
        MemoryMax = share recoveryPercent;
        OOMPolicy = "kill";
        Delegate = "memory";
        ExecStart = "${lib.getExe' pkgs.coreutils "sleep"} ${toString retryWindow}";
      };
    };
    systemd.user.generators = mkIf (selectedShells != { }) {
      criomos-work-memory = managerPolicy;
    };
    environment.systemPackages = [ runner ];
    environment.shells = lib.attrValues selectedShells;
    users.users = lib.mapAttrs (_: shell: { inherit shell; }) selectedShells;
    # An in-process subsystem would bypass the login-shell entry. Use the
    # same OpenSSH SFTP server as an external program, under the job scope.
    services.openssh.sftpServerExecutable = mkIf (selectedShells != { })
      "${config.services.openssh.package}/libexec/sftp-server";
  };
}
