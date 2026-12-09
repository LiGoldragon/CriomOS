operation=$1 active=$2 quarantine=$3 live_mode=$4 quarantine_mode=$5
template=$6 pattern=$7 replacement=$8 retired=$9

safe_quarantine() {
  test -d "$quarantine" && test ! -L "$quarantine" &&
    test "$(stat -c %u:%a -- "$quarantine")" = "$(id -u):$quarantine_mode"
}

case "$operation" in
  rotate)
    if [[ ! -e "$active" && ! -L "$active" ]]; then
      mkdir -m "$live_mode" -- "$active"
      exit 0
    fi
    [[ -d "$active" && ! -L "$active" ]]
    if mountpoint -q -- "$active"; then exit 1; fi
    if [[ ! -e "$quarantine" && ! -L "$quarantine" ]]; then
      mkdir -m "$quarantine_mode" -- "$quarantine"
    fi
    safe_quarantine
    slot=$(mktemp -d -- "$quarantine/$template")
    if ! mkdir -m "$live_mode" -- "$slot/$replacement"; then
      rmdir -- "$slot"
      exit 1
    fi
    if ! mv --no-copy -T -- "$active" "$slot/$retired"; then
      rmdir -- "$slot/$replacement" "$slot"
      exit 1
    fi
    if ! mv --no-copy -T -- "$slot/$replacement" "$active"; then
      mv --no-copy -T -- "$slot/$retired" "$active"
      rmdir -- "$slot/$replacement" "$slot"
      exit 1
    fi
    ;;
  reap)
    safe_quarantine
    find "$quarantine" -mindepth 1 -maxdepth 1 -type d -name "$pattern" \
      -exec rm -rf --one-file-system --preserve-root=all -- {} +
    ;;
  *) exit 2 ;;
esac
