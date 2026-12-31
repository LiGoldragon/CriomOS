set -eu

output=$1
percentages=$4
accounts=$5
getent=$6
mkdir=$7

read -r high maximum < "$percentages"
while IFS= read -r account; do
    # NixOS may allocate the UID at activation. Only the local passwd database
    # is available to a system generator; no DNS or NSS network lookup is used.
    if ! record=$("$getent" -s files passwd "$account"); then
        printf 'login-memory-budget: no local uid for %s\n' "$account" >&2
        continue
    fi
    IFS=: read -r _ _ uid _ _ _ _ <<< "$record"
    unit="$output/user-$uid.slice.d"
    "$mkdir" -p -- "$unit"
    printf '[Slice]\nMemoryHigh=%s%%\nMemoryMax=%s%%\n' "$high" "$maximum" \
        > "$unit/50-criomos-login-memory-budget.conf"
done < "$accounts"
