# battery-care EVENT, EVENT one of: start stop step status.
#
# The levels, the directories arrive as environment
# variables:
#   BATTERY_CARE_RESUME            charging resumes below this percent
#   BATTERY_CARE_LIMIT             charging stops at this percent
#   BATTERY_CARE_FULL_EVERY_DAYS   a charge goes to full when the last full
#                                  charge is older than this many days
#   BATTERY_CARE_POWER_SUPPLY      the power_supply directory
#   BATTERY_CARE_STATE             the state directory: phase, last-full

resume=${BATTERY_CARE_RESUME:?BATTERY_CARE_RESUME is not set}
limit=${BATTERY_CARE_LIMIT:?BATTERY_CARE_LIMIT is not set}
full_every_days=${BATTERY_CARE_FULL_EVERY_DAYS:?BATTERY_CARE_FULL_EVERY_DAYS is not set}
supplies=${BATTERY_CARE_POWER_SUPPLY:?BATTERY_CARE_POWER_SUPPLY is not set}
state=${BATTERY_CARE_STATE:?BATTERY_CARE_STATE is not set}

phase_file=$state/phase
last_full_file=$state/last-full

shopt -s nullglob

# What a message says goes to the journal: standard error is the unit's.
say() { printf 'battery-care: %s\n' "$*" >&2; }

# One word of a file, empty when the file is absent or unreadable.
attribute() {
  local value=""
  if [ -r "$1" ]; then read -r value <"$1" || true; fi
  printf '%s' "$value"
}

is_number() {
  case $1 in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# The value written to a file; a refusal is said, never fatal.
write_value() {
  if ! printf '%s\n' "$2" 2>/dev/null >"$1"; then
    say "cannot write $2 to $1"
    return 1
  fi
}

# Every battery that can be cared for: type Battery, with an end threshold.
batteries=()
find_batteries() {
  local supply
  for supply in "$supplies"/*; do
    [ "$(attribute "$supply/type")" = Battery ] || continue
    if [ -e "$supply/charge_control_end_threshold" ]; then
      batteries+=("$supply")
    else
      say "$(basename "$supply") has no charge_control_end_threshold; left alone"
    fi
  done
}

# The charger is online when any Mains supply reports online 1.
charger_online() {
  local supply
  for supply in "$supplies"/*; do
    if [ "$(attribute "$supply/type")" = Mains ] && [ "$(attribute "$supply/online")" = 1 ]; then
      return 0
    fi
  done
  return 1
}

# The batteries as one: charging when any charges, full when all are full,
# the level the highest.
battery_charging=0
battery_full=0
battery_level=0
read_batteries() {
  local battery status level
  local all_full=1 any=0
  battery_charging=0
  battery_level=0
  for battery in "${batteries[@]}"; do
    any=1
    status=$(attribute "$battery/status")
    level=$(attribute "$battery/capacity")
    is_number "$level" || level=0
    [ "$level" -gt "$battery_level" ] && battery_level=$level
    [ "$status" = Charging ] && battery_charging=1
    if [ "$status" != Full ]; then all_full=0; fi
  done
  battery_full=0
  if [ "$any" = 1 ] && [ "$all_full" = 1 ]; then battery_full=1; fi
}

read_phase() {
  local phase
  phase=$(attribute "$phase_file")
  case $phase in
    Holding | Calibrating | Returning) printf '%s' "$phase" ;;
    *) printf Holding ;;
  esac
}

# A file replaced whole, so a reader never sees half a value.
store() {
  printf '%s\n' "$2" >"$1.tmp"
  mv "$1.tmp" "$1"
}

# The word offered by a charge_behaviour file, which lists its choices with
# the current one in brackets (`[auto] inhibit-charge force-discharge`) or
# holds the bare word.
offers() {
  local line word
  line=$(attribute "$1/charge_behaviour")
  # shellcheck disable=SC2086
  for word in $line; do
    word=${word#[}
    word=${word%]}
    [ "$word" = "$2" ] && return 0
  done
  return 1
}

# A driver advertises all choices, bracketing its current one. A write
# request alone does not mean a battery entered that mode.
select_behaviour() {
  local battery=$1 wanted=$2 value
  write_value "$battery/charge_behaviour" "$wanted" || :
  value=$(attribute "$battery/charge_behaviour")
  if [[ "$value" == "$wanted" || " $value " == *" [$wanted] "* ]]; then
    return 0
  fi
  say "$(basename "$battery") reads charge behaviour $value, wanted $wanted"
  return 1
}

begin_discharge() {
  local battery any=1
  for battery in "${batteries[@]}"; do
    if offers "$battery" force-discharge && select_behaviour "$battery" force-discharge; then
      any=0
    fi
  done
  return "$any"
}

return_to_firmware() {
  local battery failed=0
  for battery in "${batteries[@]}"; do
    [ -e "$battery/charge_behaviour" ] || continue
    select_behaviour "$battery" auto || failed=1
  done
  return "$failed"
}

# thinkpad_acpi requires start < end at every moment: the window is widened
# first, so a raised start writes the end first and a lowered start the start.
hold() {
  local battery=$1 want_start=$2 want_end=$3
  local start_file=$battery/charge_control_start_threshold
  local end_file=$battery/charge_control_end_threshold
  local has_start=0 now_start="" now_end
  [ -e "$start_file" ] && has_start=1
  now_end=$(attribute "$end_file")
  if [ "$has_start" = 1 ]; then now_start=$(attribute "$start_file"); fi
  if [ "$now_end" != "$want_end" ] || { [ "$has_start" = 1 ] && [ "$now_start" != "$want_start" ]; }; then
    if [ "$has_start" = 1 ] && is_number "$now_start" && [ "$want_start" -lt "$now_start" ]; then
      write_value "$start_file" "$want_start" || true
      write_value "$end_file" "$want_end" || true
    else
      write_value "$end_file" "$want_end" || true
      if [ "$has_start" = 1 ]; then write_value "$start_file" "$want_start" || true; fi
    fi
  fi
  [ "$(attribute "$end_file")" = "$want_end" ] ||
    say "$(basename "$battery") reads end threshold $(attribute "$end_file"), wanted $want_end"
  if [ "$has_start" = 1 ] && [ "$(attribute "$start_file")" != "$want_start" ]; then
    say "$(basename "$battery") reads start threshold $(attribute "$start_file"), wanted $want_start"
  fi
}

hold_all() {
  local battery
  for battery in "${batteries[@]}"; do hold "$battery" "$1" "$2"; done
}

do_step() {
  local phase now last_full charger=0
  charger_online && charger=1
  read_batteries
  now=$(date +%s)
  phase=$(read_phase)
  local was=$phase

  if [ "$battery_full" = 1 ]; then store "$last_full_file" "$now"; fi
  last_full=$(attribute "$last_full_file")

  if [ "$phase" = Calibrating ] && [ "$battery_full" = 1 ]; then
    if [ "$charger" = 1 ] && begin_discharge; then
      phase=Returning
    else
      phase=Holding
    fi
  fi

  if [ "$phase" = Returning ]; then
    if [ "$battery_level" -le "$limit" ] || [ "$charger" = 0 ]; then
      if return_to_firmware; then phase=Holding; fi
    fi
  fi

  if [ "$phase" = Calibrating ] && [ "$charger" = 0 ]; then
    phase=Holding
  fi

  if [ "$phase" = Holding ] && [ "$charger" = 1 ] && [ "$battery_charging" = 1 ]; then
    if ! is_number "$last_full" || [ $((now - last_full)) -gt $((full_every_days * 86400)) ]; then
      phase=Calibrating
    fi
  fi

  if [ "$phase" = Calibrating ]; then
    hold_all "$resume" 100
  else
    hold_all "$resume" "$limit"
  fi

  if [ "$phase" != "$was" ]; then say "phase $was to $phase"; fi
  store "$phase_file" "$phase"
}

do_status() {
  local battery last_full
  last_full=$(attribute "$last_full_file")
  echo "phase: $(read_phase)"
  echo "resume: $resume"
  echo "limit: $limit"
  echo "full-every-days: $full_every_days"
  if charger_online; then echo "charger: online"; else echo "charger: offline"; fi
  for battery in "${batteries[@]}"; do
    echo "$(basename "$battery"): start $(attribute "$battery/charge_control_start_threshold")" \
      "end $(attribute "$battery/charge_control_end_threshold")" \
      "level $(attribute "$battery/capacity")" \
      "status $(attribute "$battery/status")" \
      "behaviour $(attribute "$battery/charge_behaviour")"
  done
  if is_number "$last_full"; then
    echo "last-full: $(date -d "@$last_full" '+%F %T') ($last_full)"
  else
    echo "last-full: never"
  fi
}

event=${1:-}
case $event in
  start | stop | step | status) ;;
  *)
    echo "usage: battery-care start | stop | step | status" >&2
    exit 2
    ;;
esac

find_batteries

if [ "$event" = status ]; then
  do_status
  exit 0
fi

if [ "${#batteries[@]}" = 0 ]; then
  say "no battery with charge thresholds; nothing to do"
  exit 0
fi

mkdir -p "$state"
exec 9>"$state/lock"
flock 9

case $event in
  start)
    return_to_firmware || exit 1
    if [ "$(read_phase)" = Returning ]; then store "$phase_file" Holding; fi
    do_step
    ;;
  stop)
    return_to_firmware
    ;;
  step)
    do_step
    ;;
  *) ;;
esac
