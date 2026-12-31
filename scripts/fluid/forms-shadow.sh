#!/bin/bash
# Inputs are local, pinned snapshots. Compile only the form schema and local Core ML scorer.
set -euo pipefail
base="$(cd "$(dirname "$0")" && pwd)"
cd "${1:?pass the folder with the verified snapshots}"
src=FluidAudio/Sources/FluidAudio/Decision/CuaS1Forms
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
shasum -a 256 -c "$base/forms.sha256" >&2
# Drop the entire network overload. Keep the upstream local loader and scorer unchanged.
sed '/^    \/\/\/ Download and load/,/^    \/\/\/ Load a local/d' "$src/CuaS1FormsManager.swift" > "$tmp/Local.swift"
xcrun swiftc -O -whole-module-optimization -parse-as-library "$base/FormsShadow.swift" \
    "$src"/CuaS1Forms{Input,Output,Package,Types}.swift "$tmp/Local.swift" \
    FluidUse/Sources/FluidUse/FormSchema.swift -o "$tmp/FormsShadow"
/usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)' "$tmp/FormsShadow" cua_s1_forms_fp16_options32.mlmodelc test.jsonl
