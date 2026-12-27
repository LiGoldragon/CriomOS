setting() { jq -er --arg key "$1" '.[$key]' "$AUDIO_HANDOFF_INPUTS"; }
runtime=${XDG_RUNTIME_DIR:?}
unit=$(setting pulseUnit)
override=$(setting override)
stage="$runtime/$(setting runtimeDirectory)/pipewire"
drop="$runtime/systemd/user/$unit.d/$(setting dropInName)"
rule="$stage/pipewire-pulse.conf.d/$(setting dropInName)"
niri=$(setting niri)
old=$(setting old)
new=$(setting new)

niri_spawn_ready() {
  local probe marker result=0
  probe=$(mktemp -d -- "$runtime/$(setting spawnProbeDirectory)")
  marker="$probe/$(setting spawnProbeMarker)"
  # The positional arguments belong to the nested Bash.
  # shellcheck disable=SC2016
  timeout "$(setting spawnWait)" "$BASH" -c '
    "$1" msg action spawn -- "$2" "$3" || exit
    until [[ -f $3 ]]; do sleep "$4"; done
  ' -- "$niri" "$(setting touch)" "$marker" "$(setting processPoll)" || result=$?
  rm -f -- "$marker"
  rmdir -- "$probe"
  if (( result != 0 )); then
    printf '%s\n' "$(setting spawnUnavailable)" >&2
    return "$result"
  fi
}

pulse_prepare() {
  local data=${1:?policy datum path required} pending
  if [[ -e $drop || -L $drop ]]; then
    [[ $(readlink "$drop") == "$override" ]]
  fi
  umask 077
  mkdir -p "$stage/pipewire-pulse.conf.d" "${drop%/*}"
  ln -sfn -- "$(setting base)" "$stage/pipewire-pulse.conf"
  pending=$(mktemp "$stage/rule.XXXXXXXX")
  if ! microphone-volume-rule "$data" "$(setting readingBudget)" >"$pending"; then
    rm -- "$pending"
    return 1
  fi
  mv -f -- "$pending" "$rule"
}

pulse_start() {
  if [[ ! -L $drop ]]; then ln -s -- "$override" "$drop"; fi
  systemctl --user daemon-reload
  systemctl --user restart "$unit"
}

pulse_off() {
  [[ $(readlink "$drop") == "$override" ]]
  rm -- "$drop"
  systemctl --user daemon-reload
  systemctl --user restart "$unit"
  rm -- "$rule" "$stage/pipewire-pulse.conf"
}

shell_change() {
  local pid=${1:?Noctalia PID required} from=$2 to=$3
  [[ $pid =~ ^[1-9][0-9]*$ && -x $to/bin/noctalia ]]
  [[ $(readlink "/proc/$pid/exe") == "$from/bin/.noctalia-wrapped" ]]
  kill -TERM "$pid"
  timeout "$(setting exitWait)" tail --pid="$pid" -s "$(setting processPoll)" -f /dev/null
  "$niri" msg action spawn -- "$to/bin/noctalia"
}

case "${1:-}" in
  pulse-on) pulse_prepare "${2:?}"; pulse_start ;;
  pulse-off) pulse_off ;;
  apply) niri_spawn_ready; pulse_prepare "${2:?}"; shell_change "${3:?}" "$old" "$new"; pulse_start ;;
  rollback) niri_spawn_ready; shell_change "${2:?}" "$new" "$old"; pulse_off ;;
  restore-shell) niri_spawn_ready; "$niri" msg action spawn -- "$old/bin/noctalia" ;;
  *) printf '%s\n' 'audio-handoff apply DATOM OLD_PID | rollback NEW_PID | pulse-on DATOM | pulse-off | restore-shell' >&2; exit 2 ;;
esac
