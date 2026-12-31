#!/bin/bash
set -euo pipefail

if [[ $# != 3 || ( "$1" != fetch && "$1" != build && "$1" != run ) ]]; then
    echo "Usage: $0 {fetch|build|run} FLUIDUSE_SOURCE SCRATCH_DIRECTORY" >&2
    exit 64
fi

stage=$1
source_dir=$(cd "$2" && pwd -P)/Sources/FluidUse
mkdir -p "$3"
work_dir=$(cd "$3" && pwd -P)
script_dir=$(cd "$(dirname "$0")" && pwd -P)
model_dir="$work_dir/model"
model_revision=835208c443699f1f95c4bed1b177dc916300cffe
base="https://huggingface.co/FluidInference/verdict-coreml/resolve/$model_revision"
package=verdict_fp16_L128_candidates25.mlpackage

checksum_matches() {
    [[ -f "$1" && $(/usr/bin/shasum -a 256 < "$1") == "$2  -" ]]
}

assets() {
    local relative expected destination temporary
    while read -r expected relative; do
        destination="$model_dir/$relative"
        if checksum_matches "$destination" "$expected"; then
            continue
        fi
        if [[ "$stage" != fetch ]]; then
            echo "Missing or unverified model asset: $relative. Run the fetch stage first." >&2
            return 65
        fi
        mkdir -p "$(dirname "$destination")"
        temporary=$(mktemp "$destination.XXXXXXXX")
        if ! /usr/bin/curl -q --proto '=https' --proto-redir '=https' --fail --silent \
            --show-error --location --retry 2 --max-time 240 \
            --output "$temporary" "$base/$relative?download=true" ||
            ! checksum_matches "$temporary" "$expected"; then
            /bin/rm -f "$temporary"
            echo "Could not download and verify $relative" >&2
            return 65
        fi
        if [[ "$relative" == "$package/"* && -e "$model_dir/${package%.mlpackage}.mlmodelc" ]]; then
            # Keep the prior compiled copy out of the verified model path.
            mv "$model_dir/${package%.mlpackage}.mlmodelc" \
                "$(mktemp -d "$work_dir/stale-compiled.XXXXXXXX")/"
        fi
        mv -f "$temporary" "$destination"
    done <<ASSETS
8bb449eb0c037aae44115b65905bb339b8f3f74eb37067c19127feb3c0755723 tokenizer.json
af2a876993148efa0726b6ccf710fe2303897d20c0ce8c7c9036eb50f64d23de calibrator.json
fc5d31df174a9f450bfb9ba406307c379c30fabba5cad38fcaf8717b806c69a8 $package/Manifest.json
6cc079930a63c1069a7a2c259f4c086879981021047767f2bb4d68b6d1f02b00 $package/Data/com.apple.CoreML/model.mlmodel
a982e14147982df9abb99a3637075a0193835c6b99edc396a52c1a43c2a4854a $package/Data/com.apple.CoreML/weights/weight.bin
ASSETS
}

case "$stage" in
    fetch)
        assets
        ;;
    build)
        # Use the reviewed FluidUse b51f7ad snapshot and Apple SDK only.
        source_files=()
        while read -r expected relative; do
            source_file="$source_dir/$relative"
            if ! checksum_matches "$source_file" "$expected"; then
                echo "Missing or unverified FluidUse source: $relative" >&2
                exit 65
            fi
            source_files+=("$source_file")
        done <<'SOURCES'
423aac9c95f8ab3b0038d23856a3ade1d901fc997072e29fd02f67042f041b4c GLiClass/GLiClassManager.swift
8e258ce71181a1e7a98db79986015fb825c54b7a7dfb688645c0d6e6e1fa69d3 GLiClass/GLiClassModelStore.swift
a4f0e25c012a7af5f5b9ff45553de69b7497e63eeb86991a01dd0385d2c7f759 GLiClass/GLiClassTokenizer.swift
b48acd5e010cc1419fd087cb271317e247dbf68a6272841f1ccc23d392e3b91a GLiClass/GLiClassTypes.swift
a29ff372397a1c2b5f5e2594d5ced7034718874670dc5981ea1de26841ec47be Laya/LayaManager.swift
d3fd73ffc474ec2eab02409632dc5acbf69a8abaece5378084d728959d51023c Laya/LayaModelStore.swift
bdb099463633e1a1ff28d52750912aaff1e80e93c98a9bdafb44809d88c8b2fc Laya/LayaSequenceBuilder.swift
da8803da6b7c9d23436a8c2e370c980b935874c12bc9c20a647139f4be6258b0 Laya/LayaTokenizer.swift
a3274897a2f7d0b75f23dc3fd94347391e6a677edbc8ac1ccc48cad93f6eadb4 Laya/LayaTypes.swift
3071019da4cab07a97897b6185b7694105eb4436295d16f6cfff187e3bb6d0dd Verdict/VerdictManager.swift
d8f930798377e96ad0ac113025fdbf171481f58940511129a71aad505b0c6ce8 Verdict/VerdictModelStore.swift
7edbd33261be74ba63b501ff1df996c09dc0bbe777d35157b3254c2e63af4419 Verdict/VerdictTypes.swift
SOURCES
        /usr/bin/swiftc -O -j 1 -module-cache-path "$work_dir/swift-cache" \
            "${source_files[@]}" "$script_dir/VerdictBench.swift" -o "$work_dir/verdict-bench"
        ;;
    run)
        assets
        exec /usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)' \
            "$work_dir/verdict-bench" "$model_dir" "$script_dir/verdict-fixtures.json"
        ;;
esac
