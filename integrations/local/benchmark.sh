#!/bin/bash
# Runs each model once in forward order and once in reverse. No production service calls.
set -euo pipefail
cd "$(dirname "$0")"
py="$HOME/.ocu-referee/candidates/lfm3-vl-2b-mlx4/venv/bin/python"
out="${1:?supply an empty output directory}"
mkdir -p "$out"
for name in d1-8 d1-4 gsd1-action gsd1-action d1-4 d1-8; do
    suffix=a
    args=()
    if [[ -f "$out/$name-a.json" ]]; then suffix=b; args=(--reverse); fi
    target="$out/$name-$suffix.json"
    [[ ! -e "$target" ]] || exit 2
    nice -n 10 "$py" -I -B measure.py "$name" ${args[@]+"${args[@]}"} >"$target.tmp"
    mv "$target.tmp" "$target"
done
"$py" -I -B select_model.py "$out"
