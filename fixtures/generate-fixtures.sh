#!/bin/sh
# Run with horizon-compose and horizon-cli of the consumer's exact Horizon pin.
# Argument: the matching hardware library. No fix is selected in this script.
set -eu
cd "$(dirname "$0")"
library=$(realpath "$1")
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
for case in atlas models; do
  horizon-compose "Compose.{ «$PWD/inputs/configuration.datom» «$PWD/inputs/$case.datom» «$library» }" > "$scratch/$case"
done
horizon-cli --node atlas < "$scratch/atlas" > "$scratch/atlas.json"
for name in generic thinkpadGen2 thinkpadGen5 evoX2 pi3b; do
  horizon-cli --node "$name" < "$scratch/models" | jq '.node' > "$scratch/$name.json"
done
jq -s 'map({key: .name, value: .}) | from_entries' \
  "$scratch/generic.json" "$scratch/thinkpadGen2.json" "$scratch/thinkpadGen5.json" \
  "$scratch/evoX2.json" "$scratch/pi3b.json" > "$scratch/models.json"
cp "$scratch/atlas" horizon-definition.datom
cp "$scratch/atlas.json" horizon-projection.json
cp "$scratch/models.json" hardware-nodes.json
