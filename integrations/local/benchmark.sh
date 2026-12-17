#!/bin/bash
# Runs each model once in forward order and once in reverse. No production service calls.
set -euo pipefail
cd "$(dirname "$0")"
py="${GODSPEED_MLX_PYTHON:-python3}"
out="${1:?supply an empty output directory}"
mkdir -p "$out"
[[ -z "$(ls -A "$out")" ]] || { echo "Use an empty output directory" >&2; exit 2; }
models=()
while read -r name; do models+=("$name"); done < <("$py" -IB stage.py --available)
(( ${#models[@]} )) || { echo "No local checkpoints" >&2; exit 2; }
for ((i=${#models[@]}-1;i>=0;i--)); do models+=("${models[i]}"); done
for name in "${models[@]}"; do
    suffix=a
    args=()
    if [[ -f "$out/$name-a.json" ]]; then suffix=b; args=(--reverse); fi
    target="$out/$name-$suffix.json"
    [[ ! -e "$target" ]] || exit 2
    nice -n 10 "$py" -I -B measure.py "$name" ${args[@]+"${args[@]}"} >"$target.tmp"
    mv "$target.tmp" "$target"
done
"$py" -I -B stage.py --report "$out"
